#!/usr/bin/env python3
"""Sessions left in a tmux server nobody can reach any more (BREAK-IT `tmux-server-orphaned`).

A tmux server whose socket FILE went away keeps running — its windows, their
wrappers, hold pages and agents with it — while the next `tmux -L <label> …`
starts a second, empty server on the same path. Every fleet tool talks to the
new one: the old server's sessions can be neither parked, cooled, reaped, woken
nor looked at, and they stay for as long as the machine is up (one mini,
2026-11-29: a 22-day-old server behind a 2-day-old one still held 45 windows,
~250 processes, a third of them parked for days).

    fleet-tmux-orphans.py list    [--socket L]            what is out there (read-only)
    fleet-tmux-orphans.py release [--socket L] [--server PID] [--busy] [--dry-run]
                                                          end the orphaned panes

`list` prints one `server` line per unreachable server and one `pane` line per
pane it still runs:

    pane <pid> <state> <fleet id|-> <where> <age> <what>

state   parked  only the wrapper and its hold page: no agent, the conversation is on disk
        page    only the wrapper and its sleep page (the agent exited)
        shell   a bare shell
        busy    anything else runs there — an agent, a tool (<what> names it)
where   window  the same ID has a window in the reachable server (a twin)
        cold    the same ID has a cold-park record
        none    neither: after a release, `fleet-id.sh reopen <id> --exec` reopens it

`release` signals the processes of the orphaned panes (HUP, then TERM, then KILL
— never a tmux command, the server cannot hear one) and lets the old server exit
by itself once its last pane is gone. Default: `parked`, `page` and `shell` panes
only; `--busy` takes the rest too. It never runs unless a reachable server
exists on that label: a server that merely LOST its socket and has no successor
is not orphaned — `kill -USR1 <pid>` makes tmux create the socket again, and
`list` says so (never when several servers share the label and none answers:
`ambiguous`). No tmux to ask (not found, cannot run, an unknown error) ⇒ exit 3,
nothing classified: a missing binary must not read as a lost socket. Each release is one line in `$FLEET_CONF_DIR/logs/tmux-orphans.log`.
"""
import argparse
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import time

FID = re.compile(r"@fleet_id '([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})'")
SHELLS = {"zsh", "bash", "sh", "dash", "ksh", "fish", "env", "sleep", "login"}
PARKED, PAGE, WRAP = "fleet-park-page.py", "fleet-session-page.py", "fleet-session-wrap.sh"


def processes():
    """{pid: row} of this user's processes: ppid, pgid, tty, etime, cmd."""
    out = subprocess.run(["ps", "-U", str(os.getuid()), "-o", "pid=,ppid=,pgid=,tty=,etime=,command="],
                         capture_output=True, text=True, timeout=60).stdout
    rows = {}
    for line in out.splitlines():
        f = line.split(None, 5)
        if len(f) == 6 and f[0].isdigit():
            rows[int(f[0])] = dict(pid=int(f[0]), ppid=int(f[1]), pgid=int(f[2]), tty=f[3], age=f[4], cmd=f[5])
    return rows


def label_of(cmd):
    """The -L label of a tmux command line, '' when it is not one."""
    argv = cmd.split()
    if not argv or os.path.basename(argv[0]).rstrip(":") != "tmux":
        return ""
    m = re.match(r"tmux: server \((.+)\)", cmd)
    if m:
        return os.path.basename(m.group(1))
    i = 1
    while i < len(argv) - 1:
        a = argv[i]
        if a == "-L":
            return argv[i + 1]
        if a.startswith("-L") and len(a) > 2:
            return a[2:]
        if not a.startswith("-"):
            break
        i += 2 if a in ("-f", "-S", "-c", "-T") else 1
    return ""


class CannotJudge(Exception):
    """tmux could not be asked: no verdict is better than a wrong one."""


def tmux_bin():
    """tmux as the fleet finds it (fleet_find_tool): FLEET_TMUX_BIN, the vendored
    static one, PATH, FLEET_TOOL_DIRS, then the managed runtime's tools/bin — a
    non-login shell has none of those on PATH. None when there is none."""
    home = Path.home()
    data = Path(os.environ.get("XDG_DATA_HOME") or home / ".local/share")
    here = Path(__file__).resolve().parent.parent
    dirs = (os.environ.get("FLEET_TOOL_DIRS") or
            "%s/.local/bin /opt/homebrew/bin /usr/local/bin" % home).split()
    tried = [os.environ.get("FLEET_TMUX_BIN") or "", str(data / "claude-fleet-vendor/bin/tmux"),
             shutil.which("tmux") or ""]
    tried += [d + "/tmux" for d in dirs]
    tried += [str(here / "tools/bin/tmux"), "/Library/Application Support/claude-fleet/current/tools/bin/tmux"]
    for t in tried:
        if t and os.path.isfile(t) and os.access(t, os.X_OK):
            return t
    return None


def ask(label, *args):
    """tmux's answer, or None when it says no server is there. Anything else — no
    tmux, a client that could not run, an error that is not «no server» — raises:
    a missing binary must never read as a lost socket."""
    tmux = tmux_bin()
    if not tmux:
        raise CannotJudge("tmux not found (FLEET_TMUX_BIN, PATH, FLEET_TOOL_DIRS, the runtime's tools/bin)")
    try:
        p = subprocess.run([tmux, "-L", label, *args], capture_output=True, text=True, timeout=20,
                           stdin=subprocess.DEVNULL)
    except (OSError, subprocess.SubprocessError) as exc:
        raise CannotJudge("%s could not be run: %s" % (tmux, exc))
    if p.returncode == 0:
        return p.stdout
    err = p.stderr.strip()
    if any(w in err for w in ("no server running", "error connecting", "No such file or directory")):
        return None
    raise CannotJudge("%s -L %s %s failed: %s" % (tmux, label, args[0], err or "rc %d" % p.returncode))


def live_pid(label):
    """The pid of the server that answers on this label, None when none does.
    display-message never starts a server."""
    out = ask(label, "display-message", "-p", "#{pid}")
    if out is None:
        return None
    if not out.strip().isdigit():
        raise CannotJudge("tmux -L %s gave no server pid: %r" % (label, out))
    return int(out.strip())


def live_fids(label):
    return set((ask(label, "list-windows", "-a", "-F", "#{@fleet_id}") or "").split())


def gate_root():
    conf = os.environ.get("FLEET_CONF_DIR") or str(
        Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config") / "claude-fleet")
    return Path(os.environ.get("FLEET_GATE_DIR") or Path(conf) / "session-gate")


def log_dir():
    conf = os.environ.get("FLEET_CONF_DIR") or str(
        Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config") / "claude-fleet")
    return Path(conf) / "logs"


def tree(rows, kids, root):
    """root and everything under it, parents first."""
    out, todo = [], [root]
    while todo:
        pid = todo.pop(0)
        if pid in rows:
            out.append(rows[pid])
        todo.extend(kids.get(pid, []))
    return out


def quiet(cmd):
    """A process that is part of a session's shell / wrapper / page, not work."""
    if WRAP in cmd or PARKED in cmd or PAGE in cmd:
        return True
    argv = cmd.split()
    return bool(argv) and os.path.basename(argv[0]).lstrip("-") in SHELLS


def classify(procs):
    loud = [p for p in procs if not quiet(p["cmd"])]
    if loud:
        argv = loud[0]["cmd"].split()
        name = os.path.basename(argv[0])
        if name.lower().startswith("python") and len(argv) > 1:
            name = os.path.basename(next((a for a in argv[1:] if not a.startswith("-")), name))
        return "busy", name
    cmds = " ".join(p["cmd"] for p in procs)
    if PARKED in cmds:
        return "parked", "hold page"
    if PAGE in cmds:
        return "page", "sleep page"
    return "shell", os.path.basename(procs[0]["cmd"].split()[0]) if procs else "-"


def scan(only=""):
    """[{pid, label, state: orphan|lost, live, age, panes: [...]}] — every tmux
    -L server of this user that the socket of its label does not lead to."""
    rows = processes()
    kids = {}
    for r in rows.values():
        kids.setdefault(r["ppid"], []).append(r["pid"])
    servers = {}
    for r in rows.values():
        label = label_of(r["cmd"])
        # a server: daemonised (its own group, no terminal) and it runs panes
        if label and r["pgid"] == r["pid"] and r["tty"] in ("?", "??", "-") and kids.get(r["pid"]):
            if not only or label == only:
                servers.setdefault(label, []).append(r)
    found = []
    for label, group in sorted(servers.items()):
        live = live_pid(label)
        fids = live_fids(label) if live else set()
        for srv in sorted(group, key=lambda r: r["pid"]):
            if srv["pid"] == live:
                continue
            panes = []
            for pid in sorted(kids.get(srv["pid"], [])):
                procs = tree(rows, kids, pid)
                state, what = classify(procs)
                m = FID.search(rows[pid]["cmd"])
                fid = m.group(1) if m else ""
                where = "none"
                if fid and fid in fids:
                    where = "window"
                elif fid and (gate_root() / fid / "cold.json").is_file():
                    where = "cold"
                panes.append(dict(pid=pid, state=state, what=what, fid=fid, where=where,
                                  age=rows[pid]["age"], procs=procs))
            # several servers and none answers: which one a recreated socket should
            # belong to is not ours to guess
            state = "orphan" if live else ("lost" if len(group) == 1 else "ambiguous")
            found.append(dict(pid=srv["pid"], label=label, live=live, age=srv["age"], state=state, panes=panes))
    return found


def show(found):
    if not found:
        print("none: every tmux -L server of this login answers on its socket")
        return
    for s in found:
        n = sum(len(p["procs"]) for p in s["panes"])
        if s["state"] == "orphan":
            print("server %d %s orphan age=%s panes=%d procs=%d — socket now leads to server %d"
                  % (s["pid"], s["label"], s["age"], len(s["panes"]), n, s["live"]))
        elif s["state"] == "ambiguous":
            print("server %d %s ambiguous age=%s panes=%d procs=%d — no server answers on this label and it "
                  "has several server processes; do NOT `kill -USR1` any of them before a person has "
                  "decided which one keeps the socket" % (s["pid"], s["label"], s["age"], len(s["panes"]), n))
        else:
            print("server %d %s lost age=%s panes=%d procs=%d — no server answers on its socket; "
                  "`kill -USR1 %d` makes tmux create the socket again (nothing to release)"
                  % (s["pid"], s["label"], s["age"], len(s["panes"]), n, s["pid"]))
        for p in s["panes"]:
            print("pane %d %s %s %s %s %s" % (p["pid"], p["state"], p["fid"] or "-", p["where"], p["age"], p["what"]))


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def send(procs, sig):
    """Signal only what is still the process that was scanned (one ps a pass):
    a pid recycled since then is somebody else's."""
    current = processes()
    for p in procs:
        now = current.get(p["pid"])
        if now and now["cmd"] == p["cmd"] and now["ppid"] in (p["ppid"], 1):
            try:
                os.kill(p["pid"], sig)
            except OSError:
                pass


def end(procs, grace=3.0):
    """HUP (what a closing terminal sends), TERM for what ignores it (the
    wrapper's Ctrl+Z guard), KILL for what is left."""
    send(procs, signal.SIGHUP)
    for sig, wait in ((signal.SIGTERM, 0.5), (signal.SIGKILL, grace)):
        until = time.monotonic() + wait
        while time.monotonic() < until and any(alive(p["pid"]) for p in procs):
            time.sleep(0.1)
        left = [p for p in procs if alive(p["pid"])]
        if not left:
            return True
        send(left, sig)
    until = time.monotonic() + grace
    while time.monotonic() < until and any(alive(p["pid"]) for p in procs):
        time.sleep(0.1)
    return not any(alive(p["pid"]) for p in procs)


def note(line):
    try:
        d = log_dir()
        d.mkdir(parents=True, exist_ok=True)
        with (d / "tmux-orphans.log").open("a") as f:
            f.write("%s %s\n" % (time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), line))
    except OSError:
        pass


def release(found, server=0, busy=False, dry=False):
    rc = 0
    acted = False
    for s in found:
        if server and s["pid"] != server:
            continue
        if s["state"] != "orphan":
            print("refused server %d %s: no reachable server on this label — it is not orphaned, its socket is "
                  "lost%s" % (s["pid"], s["label"], "; `kill -USR1 %d` brings it back" % s["pid"]
                              if s["state"] == "lost" else "; several servers, none answers — a person decides"),
                  file=sys.stderr)
            rc = 2
            continue
        for p in s["panes"]:
            if p["state"] == "busy" and not busy:
                print("kept pane %d busy %s %s (%s) — --busy to end it too"
                      % (p["pid"], p["fid"] or "-", p["where"], p["what"]))
                continue
            acted = True
            if dry:
                print("would-release pane %d %s %s %s procs=%d"
                      % (p["pid"], p["state"], p["fid"] or "-", p["where"], len(p["procs"])))
                continue
            ok = end(p["procs"])
            line = "%s pane %d server %d %s %s %s %s procs=%d" % (
                "released" if ok else "release-failed", p["pid"], s["pid"], s["label"], p["state"],
                p["fid"] or "-", p["where"], len(p["procs"]))
            note(line)
            print(line + (" — reopen: fleet-id.sh reopen %s --exec" % p["fid"]
                          if ok and p["fid"] and p["where"] == "none" else ""))
            if not ok:
                rc = 1
        if not dry:
            until = time.monotonic() + 3
            while time.monotonic() < until and alive(s["pid"]):
                time.sleep(0.1)
            left = [r for r in processes().values() if r["ppid"] == s["pid"]]
            print("server %d %s" % (s["pid"], "gone" if not alive(s["pid"]) else "still holds %d pane(s)" % len(left)))
    if not acted and rc == 0:
        print("nothing to release")
    return rc


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    ap.add_argument("command", choices=("list", "release"))
    ap.add_argument("--socket", default="", help="only this -L label")
    ap.add_argument("--server", type=int, default=0, help="release: only this orphaned server's panes")
    ap.add_argument("--busy", action="store_true", help="release: panes that still run an agent or a tool too")
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args()
    try:
        found = scan(a.socket)
    except CannotJudge as exc:
        print("fleet-tmux-orphans: %s — cannot judge which server is reachable; nothing listed, nothing "
              "released" % exc, file=sys.stderr)
        return 3
    if a.command == "list":
        show(found)
        return 0
    return release(found, a.server, a.busy, a.dry_run)


if __name__ == "__main__":
    raise SystemExit(main())
