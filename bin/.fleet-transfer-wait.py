#!/usr/bin/env python3
"""Detached, bounded wait for a /fleet-handoff transfer's final Stop hook (any agent pair)."""

import argparse
import json
import os
from pathlib import Path
import shlex
import runpy
import subprocess
import sys
import tempfile
import time


# The agent adapter table (T620, C4; C7's transfer_* columns): never a test of a name.
_TABLE = runpy.run_path(str(Path(__file__).with_name('fleet_agent_adapter.py')))
ADAPTER, AGENTS = _TABLE['get'], tuple(_TABLE['ADAPTERS'])
sys.path.insert(0, str(Path(__file__).absolute().parent))
import fleet_clients  # noqa: E402  whose client is a person's


def tm(session, *args):
    return subprocess.check_output(["tmux", "-L", session, *args], stderr=subprocess.PIPE,
                                   timeout=10).decode().rstrip("\n")


def notice(r, level, text):
    """One notice on the pane's clients (T675, bin/fleet_notice.py): held and recorded."""
    clients = tm(r["session"], "list-clients", "-F", "#{client_name}\t#{pane_id}").splitlines()
    mine = [c.split("\t")[0] for c in clients if c.endswith("\t" + r["pane"])]
    for c in mine or [""]:
        subprocess.run([sys.executable, os.path.join(os.path.dirname(os.path.abspath(__file__)), "fleet_notice.py"),
                        "notify", level, text, "--sock", r["session"], "--source", "transfer"]
                       + (["--client", c] if c else []), stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, timeout=15)


def option(r, key):
    return tm(r["session"], "display-message", "-p", "-t", r["pane"], "#{" + key + "}")


def stamp(r, key, value):
    tm(r["session"], "set-option", "-w", "-t", r["window"], key, str(value))


def save(path, value):
    temp = path.with_suffix(".tmp")
    temp.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    temp.replace(path)


def state(request, status, detail=""):
    save(request / "state.json", {"state": status, "detail": detail})


def same_thread_source(r):
    """A thread-identity source (transfer_source=thread) still runs the armed thread."""
    if ADAPTER(r.get('source_agent', 'claude'), 'transfer_source') != 'thread':
        return False
    try:
        identity = json.loads(option(r, '@codex_identity') or '{}')
        os.kill(r['pid'], 0)
        return (option(r, 'window_id') == r['window']
                and option(r, '@cc_agent') == r['source_agent']
                and option(r, '@cc_launcher_pid') == str(r['pid'])
                and isinstance(identity, dict)
                and identity.get('session_id') == r['sid']
                and identity.get('owner') == str(r['pid']))
    except (OSError, ValueError, subprocess.SubprocessError):
        return False


def release(r, request, retry_source=False):
    # Never clear another controller's marker, even if this window was reused.
    try:
        if option(r, "@agent_transfer_request") == str(request):
            # A failed cycle leaves the OLD context alive. Release its nudge
            # latch so the next real Stop may try again. Never unlatch a new
            # launcher/thread, even if it reused this window during the wait.
            if retry_source and same_thread_source(r):
                tm(r['session'], 'set-option', '-wu', '-t', r['window'], '@handoff_armed')
            for key in ("@agent_transfer_ready", "@agent_transfer_pending_until", "@agent_transfer_request"):
                tm(r["session"], "set-option", "-wu", "-t", r["window"], key)
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    lock = Path(r["lock"])
    if (lock / "request").exists() and (lock / "request").read_text() == str(request):
        (lock / "request").unlink()
        (lock / "pid").unlink(missing_ok=True)
        lock.rmdir()


def arm(a):
    notes = Path(a.notes).read_text(encoding="utf-8")
    if not notes.strip():
        raise ValueError("after-turn handoff notes are empty")
    timeout = a.idle_wait
    defer = a.defer
    if not 1 <= timeout <= 240 or not 0 <= defer <= 240:
        raise ValueError("wait bounds: idle 1..240 seconds, typing deferral 0..240 seconds")
    root = (Path(a.conf_dir) / "handoffs").resolve()
    if a.norepo != '1' and any(root == Path(p).resolve() or Path(p).resolve() in root.parents for p in (a.worktree, a.main)):
        raise ValueError("handoff storage must be outside the repository and worktree")
    r = vars(a).copy()
    r.update(deadline=time.time() + timeout, defer=defer)
    lock = Path(a.lock)
    lock.mkdir()  # Atomic double-arm refusal; a killed worker's lock needs inspection.
    request = None
    try:
        if a.norepo == '1':
            reader = runpy.run_path(str(Path(__file__).with_name('.fleet-transfer-norepo.py')))
            reader['preparation_check'](a.session, a.pane, a.pid, a.sid, a.to,
                                        a.preparation_id, a.notes)
        root.mkdir(parents=True, exist_ok=True, mode=0o700)
        request = Path(tempfile.mkdtemp(prefix=a.session + "-pending-", dir=root))
        (lock / "request").write_text(str(request))
        (request / "notes.md").write_text(notes, encoding="utf-8")
        if a.loop:
            # Freeze the source's chosen cadence/prompt before it ends its turn.
            (request / 'loop-spec.json').write_text(Path(a.loop).read_text(), encoding='utf-8')
        for field, filename in (('target_file', 'target.json'), ('draft_file', 'unsent-draft.txt')):
            if getattr(a, field):
                (request / filename).write_text(Path(getattr(a, field)).read_text(), encoding='utf-8')
        # Create before the tmux shell redirects output: its inherited umask may
        # be 022, while conversation-adjacent files here must remain 0600.
        (request / "wait.log").touch(mode=0o600)
        save(request / "request.json", r)
        state(request, "waiting", "Waiting for the source turn's Stop hook.")
        stamp(r, "@agent_transfer_request", request)
        stamp(r, "@agent_transfer_pending_until", int(r["deadline"]))
        # tmux run-shell outlives the source tool call. Carry only the path/config
        # settings needed to resolve the SAME installation and source registry;
        # never serialize the caller's full environment or authentication values.
        keep = ("PATH", "HOME", "FLEET_CC_SESSIONS_DIR", "FLEET_CC_PROJECTS_DIR", "CLAUDE_PROJECTS_DIR",
                "FLEET_TRANSFER_EXIT_WAIT", "FLEET_TRANSFER_BOOT_WAIT")
        env = {k: os.environ[k] for k in keep if k in os.environ}
        env["FLEET_CONF_DIR"] = a.conf_dir
        cmd = ["env", *(k + "=" + v for k, v in env.items()), sys.executable,
               str(Path(__file__).absolute()), "wait", str(request)]
        body = shlex.join(cmd) + " >> " + shlex.quote(str(request / "wait.log")) + " 2>&1"
        tm(a.session, "run-shell", "-b", "( " + body + " ) >/dev/null 2>&1 || :")
    except BaseException:
        if request:
            state(request, "failed", "Could not arm the detached waiter; notes preserved.")
            release(r, request)
        else:
            lock.rmdir()
        raise
    print("after-turn request: " + str(request))
    print("Armed for this source session. End this turn now; inspect state.json / wait.log for the result.")


def wait(request):
    r = json.loads((request / "request.json").read_text())
    (Path(r["lock"]) / "pid").write_text(str(os.getpid()))
    succeeded = False
    try:
        # Wall time is in the durable request; monotonic time also bounds the loop
        # if the wall clock moves backwards after launch.
        end = time.monotonic() + max(0, min(240, r["deadline"] - time.time()))
        while time.monotonic() < end:
            if option(r, "@agent_transfer_request") != str(request):
                raise ValueError("transfer request was replaced or cancelled")
            if (option(r, "window_id") != r["window"] or option(r, "pane_dead") == "1"
                    or Path(option(r, "pane_current_path" if r.get("norepo") == "1" else "@worktree")).resolve() != Path(r["worktree"])):
                raise ValueError("source pane or worktree changed")
            if r.get('norepo') == '1':
                reader = runpy.run_path(str(Path(__file__).with_name('.fleet-transfer-norepo.py')))
                if reader['identity'](r['session'], r['pane']) != json.loads(r['identity']):
                    raise ValueError('managed HOME identity or role changed after arming')
                reader['preparation_check'](r['session'], r['pane'], r['pid'], r['sid'], r['to'],
                                            r.get('preparation_id', ''), str(request/'notes.md'))
            os.kill(r["pid"], 0)
            agent = r.get('source_agent', 'claude')
            if ADAPTER(agent, 'transfer_source') == 'thread':
                if not same_thread_source(r):
                    raise ValueError('%s source session changed after arming' % agent)
            elif json.loads(Path(r["registry"]).read_text()).get("sessionId") != r["sid"]:
                raise ValueError("source session changed after arming")
            if ADAPTER(agent, 'armed_cycle') == '1' and option(r, "@handoff_armed") == "1":
                raise ValueError("a %s context cycle became pending" % agent)
            ready = (option(r, "@agent_transfer_ready") == str(request)
                     and option(r, "@claude_state") == "done")
            if ready and r["defer"]:
                # a PERSON's client only (fleet_clients): the fleet's own resident
                # control client's activity is its attach time, never a keypress
                clients = tm(r["session"], "list-clients", "-F", fleet_clients.fmt("#{client_activity} #{window_id}"))
                for line in fleet_clients.persons(clients):
                    fields = line.split()
                    if (len(fields) == 2 and fields[1] == r["window"] and fields[0].isdigit()
                            and time.time() - int(fields[0]) <= r["defer"]):
                        ready = False
            if ready:
                break
            time.sleep(0.5)
        else:
            raise ValueError("source did not reach a clean Stop without operator activity before the deadline")
        state(request, "transferring")
        cmd = ["bash", str(Path(__file__).parent / "fleet-transfer.sh"),
               "--session", r["session"], "--window", r["window"], "--to", r.get('to', 'codex'),
               "--handoff", str(request / "notes.md"), "--armed-request", str(request),
               "--expected-source", "%s:%s:%s" % (r["pane"], r["pid"], r["sid"])]
        if r.get('loop'):
            cmd.extend(['--loop', str(request / 'loop-spec.json')])
        for field, flag, filename in (('target_file', '--target-file', 'target.json'), ('draft_file', '--draft-file', 'unsent-draft.txt')):
            if r.get(field):
                cmd.extend([flag, str(request / filename)])
        if r.get('codex_home'):
            cmd.extend(['--codex-home', r['codex_home']])
        if r.get('preparation_id'):
            cmd.extend(['--preparation-id', r['preparation_id']])
        env = dict(os.environ)
        env.pop("TMUX_PANE", None)
        env.pop("TMUX", None)  # All calls use the explicit fleet socket.
        # The actual controller rechecks the live process, session and snapshot;
        # the snapshot includes the final handoff turn, never the arming-time tail.
        subprocess.run(cmd, env=env, check=True, timeout=180)
        manifest = option(r, "@handoff_manifest")
        state(request, "started", manifest)
        succeeded = True
        notice(r, "info", "Codex handoff started: " + manifest)
        return 0
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        state(request, "failed", str(error))
        print("fleet-transfer: " + str(error), file=sys.stderr)
        try:
            notice(r, "error", "Agent transfer incomplete; inspect " + str(request))
        except (OSError, subprocess.SubprocessError):
            pass
        return 1
    finally:
        if not succeeded and r.get('preparation_id'):
            try:
                subprocess.run(['python3', str(Path(__file__).with_name('.fleet-transfer-norepo.py')),
                                'abort-request', r['session'], r['pane'], r['preparation_id']],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=40)
            except (OSError, subprocess.SubprocessError):
                pass  # An uncertain result stays blocked, but release our waiter.
        release(r, request, retry_source=not succeeded)


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    a = sub.add_parser("arm")
    for key in ("session", "window", "pane", "sid", "worktree", "main", "registry", "transcript", "notes", "conf-dir", "lock"):
        a.add_argument("--" + key, required=True)
    a.add_argument("--source-agent", choices=AGENTS, default="claude")
    a.add_argument("--pid", type=int, required=True)
    a.add_argument("--idle-wait", type=int, required=True)
    a.add_argument("--defer", type=int, required=True)
    a.add_argument('--norepo', default='')
    a.add_argument('--identity', default='')
    a.add_argument('--preparation-id', default='')
    a.add_argument("--loop", default='')
    a.add_argument('--to', choices=AGENTS, default='codex')
    a.add_argument('--target-file', default=''); a.add_argument('--draft-file', default='')
    a.add_argument("--codex-home", default='')
    w = sub.add_parser("wait")
    w.add_argument("request", type=Path)
    args = parser.parse_args()
    try:
        if args.command == "arm":
            arm(args)
            return 0
        return wait(args.request)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print("fleet-transfer: " + str(error), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
