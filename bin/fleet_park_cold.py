#!/usr/bin/env python3
"""Cold park: a parked session that keeps no window and no process (step 1).

A parked window still holds a tmux window, two wrapper shells and the hold page
(fleet-park-page.py). Dozens of them make every tmux query on the login slower
(one server, one thread) and keep ~40 MB each. With FLEET_PARK_COLD=1 the idle
reaper (fleet-cleanup-idle.py) closes a park older than FLEET_PARK_COLD_AFTER
seconds — every park but the FLEET_PARK_WARM newest on the fleet — after the
same live checks as a retention reap, writing `cold.json` beside the park's
saved screen first. The conversation's ID stays open (no `closed`), so a wake
reopens the same ID: `fleet-id.sh reopen <fid> --exec` with
FLEET_PARK_RESTORE_FID, which lands the new wrapper straight in park_hold (the
saved screen, no agent) and then takes the wake as any parked window does.

    fleet_park_cold.py take --fid F [--sid S]   the wrapper's: rc 0 = a cold park
                                                of F (and S) was waiting; it is
                                                consumed, hold the window parked
    fleet_park_cold.py warm --fid F             reopen F's window if it is cold;
                                                rc 0 once the window holds parked
    fleet_park_cold.py status --fid F           the record, or rc 1
    fleet_park_cold.py release-due [--session S] [--min-age SECS] [--limit N]
                                   [--dry-run] [--by-size]
                                                release the worktrees of cold parks
                                                parked past the age, oldest first
                                                (--by-size: most own bytes first)
    fleet_park_cold.py released --fid F         `<branch>\t<head>` of a released
                                                worktree, or rc 1

A cold park stops pinning its worktree (FLEET_PARK_COLD_RELEASE_AFTER, 3 days;
0 = never): once it has been parked that long and its worktree is clean, every
ignored file in it is build output, every commit is on a remote-tracking ref
(merged, or its branch pushed), nothing runs inside and it is not locked
(fleet_worktree_space.release_check), the worktree goes (fleet_worktree_drop)
and its branch stays; cold.json keeps `released` {at, branch, head, main}. A
wake makes it again at the recorded path on that branch (`fleet-id.sh reopen
--exec --rebuild`) before the window reopens — and so does a cold park whose
worktree went some other way while its branch survived. Dirty or unpushed work
is never released. BREAK-IT `park-cold-pins-worktree`.

FLEET_PARK_COLD gates creation only. Existing cold records remain recoverable
even after cooling is disabled. BREAK-IT `park-cold-wake`.
"""
import argparse
import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import time

BIN = Path(__file__).resolve().parent
sys.path.insert(0, str(BIN))
import fleet_session_gate as gate  # noqa: E402
import fleet_worktree_space as space  # noqa: E402

NAME = "cold.json"


def enabled():
    return os.environ.get("FLEET_PARK_COLD", "0") == "1"


def env_int(name, default, low=0):
    try:
        return max(low, int(os.environ.get(name, "") or default))
    except ValueError:
        return default


def after():
    """Seconds parked before a park goes cold (≥ 60)."""
    return env_int("FLEET_PARK_COLD_AFTER", 1800, 60)


def warm_keep():
    """How many of the newest parks on a fleet stay warm (a window kept)."""
    return env_int("FLEET_PARK_WARM", 10, 0)


def path(fid):
    if not gate.FID_RE.fullmatch(fid or ""):
        raise ValueError("invalid session identity")
    return gate.fid_dir(fid) / NAME


def read(fid):
    try:
        r = json.loads(path(fid).read_text())
    except (OSError, ValueError):
        return None
    return r if isinstance(r, dict) and r.get("fid") == fid else None


def write(fid, record):
    p = path(fid)
    r = dict(record, v=1, fid=fid, at=int(time.time()))
    tmp = p.with_suffix(".tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(r, f)
    tmp.replace(p)
    return r


def records(session=None):
    """Every cold park of this login (of one fleet session, when named)."""
    out = []
    try:
        dirs = sorted(gate.gate_root().iterdir())
    except OSError:
        return out
    for d in dirs:
        r = read(d.name) if gate.FID_RE.fullmatch(d.name) else None
        if r and (session is None or r.get("session") == session):
            out.append(r)
    return out


def clear(fid):
    try:
        path(fid).unlink()
    except (OSError, ValueError):
        pass


def due(parks, now=None):
    """The fids to cool, from [(fid, park_since)] of one fleet's held parks:
    every park but the warm_keep() newest, parked at least after() seconds."""
    now = int(time.time()) if now is None else now
    ranked = sorted((p for p in parks if gate.FID_RE.fullmatch(p[0] or "")),
                    key=lambda p: p[1], reverse=True)
    return [fid for fid, since in ranked[warm_keep():] if since and now - since >= after()]


def release_after():
    """Seconds parked before a cold park's worktree may be released (0 = never)."""
    return env_int("FLEET_PARK_COLD_RELEASE_AFTER", 259200, 0)


REBUILDABLE = __import__("re").compile(r"-(scratch|issue)-[0-9]+$")


def parked_since(r):
    s = str(r.get("since") or "")
    return int(s) if s.isdigit() else int(r.get("at") or 0)


def release(fid, cwds, dry=False):
    """Release one cold park's worktree under the rules above: (done, reason)."""
    r = read(fid)
    if not r:
        return False, "no-record"
    wt = r.get("worktree") or ""
    if not wt or r.get("released"):
        return False, "no-worktree" if not wt else "released"
    if not REBUILDABLE.search(Path(wt).name):
        return False, "not-rebuildable"    # a wake can make only a -scratch-N / -issue-N again
    if not Path(wt).is_dir():
        return False, "gone"
    if gate.window(fid) is not None:
        return False, "warm"
    with (path(fid).parent / 'warm.lock').open('a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return False, "waking"
        if gate.window(fid) is not None:
            return False, "warm"
        ok, why, info = space.release_check(wt, cwds)
        if not ok:
            return False, why
        if dry:
            return False, "would-release"
        rec = read(fid) or {}
        rec["released"] = dict(at=int(time.time()), **info)
        write(fid, rec)
        try:
            p = subprocess.run(["bash", "-c", '. "$1/fleet-lib.sh" >/dev/null 2>&1 && fleet_worktree_drop "$2" "$3"',
                                "cold-release", str(BIN), info["main"], wt],
                               capture_output=True, text=True, timeout=300, stdin=subprocess.DEVNULL)
            token, rc = p.stdout.strip(), p.returncode
        except (OSError, subprocess.SubprocessError) as exc:
            token, rc = "error:%s" % exc, 2
        if rc != 0 or Path(wt).exists():
            rec.pop("released", None)
            write(fid, rec)
            gate_log(fid, "cold-release-failed", token[-200:])
            return False, token or "drop-failed"
        gate_log(fid, "cold-release", "%s %s %s" % (wt, info.get("branch") or info["head"][:12], token[:200]))
        return True, token


def release_due(session=None, min_age=None, limit=None, dry=False, by_size=False):
    """Release the worktrees of this login's cold parks (one fleet's, when named)
    parked at least min_age seconds (default release_after(); 0 there = never),
    oldest first, at most limit of them: [(fid, done, reason)].

    by_size (diskguard's release tier, when what counts is the space): the ones
    that give back the most first — each worktree's size with APFS clones counted
    at their private bytes (fleet_disk_private.py), so a cloned worktree that
    holds a few MB is not released before one holding a GB of its own. Measured
    within FLEET_PARK_RELEASE_SIZE_BUDGET seconds (120); the rest follow oldest
    first. Each released line says what it gave back (≈MB)."""
    age = release_after() if min_age is None else min_age
    if min_age is None and age <= 0:
        return []
    now = int(time.time())
    recs = {r["fid"]: r for r in records(session)
            if r.get("worktree") and not r.get("released") and now - parked_since(r) >= age}
    due = sorted((parked_since(r), fid) for fid, r in recs.items())
    sizes = {}
    if by_size and due:
        import fleet_disk_private as dp
        try:
            budget = float(os.environ.get("FLEET_PARK_RELEASE_SIZE_BUDGET", "120"))
        except ValueError:
            budget = 120.0
        deadline = time.time() + budget
        for _since, fid in due:
            left = deadline - time.time()
            if left <= 0:
                break
            r = dp.tree(recs[fid]["worktree"], budget=left)
            if r is not None:
                sizes[fid] = r[1]
        due.sort(key=lambda x: (x[1] not in sizes, -sizes.get(x[1], 0), x[0]))
    out, cwds, done = [], None, 0
    for _since, fid in due:
        if limit is not None and done >= limit:
            break
        if cwds is None:
            cwds = space.cwd_scan()
            if cwds is None:
                out.append((fid, False, "cwd-scan-unavailable"))
                break
        ok, why = release(fid, cwds, dry)
        done += ok
        if fid in sizes:
            why = "%s (≈%dMB of its own)" % (why, sizes[fid] >> 20)
        out.append((fid, ok, why))
    return out


def take(fid, sid=""):
    """The wrapper's check (FLEET_PARK_RESTORE_FID): a cold park of this fid —
    and, when both say one, this conversation — waits for its window."""
    r = read(fid)
    if not r:
        return False
    if sid and r.get("sid") and r["sid"] != sid:
        return False
    w = gate.window(fid)
    if w:
        for key in ("name_manual", "task_line", "pin", "born", "from_fid"):
            value = r.get(key)
            if value:
                gate.tmux(w['sock'], 'set-option', '-w', '-t', w['win'], '@' + key, str(value))
        for key, opt in (("reap", "@reap_policy"), ("source", "@session_source")):
            if r.get(key):
                gate.tmux(w['sock'], 'set-option', '-w', '-t', w['win'], opt, str(r[key]))
    clear(fid)
    return True


def restore_titles(fid, sock, win):
    """Restore before releasing the spawner's launch barrier, including old records."""
    import fleet_id
    opened = fleet_id.fold(fleet_id.read(fid))['opened']
    r = read(fid) or {}
    manual = r.get('name_manual') or (opened.get('title') if opened.get('title_source') == 'manual' else '')
    title = r.get('task_line') or (opened.get('title') if opened.get('title_source') != 'default' else '')
    for opt, value in (('@name_manual', manual), ('@task_line', title)):
        if value:
            gate.tmux(sock, 'set-option', '-w', '-t', win, opt, value)


def doctor():
    """One login's local ledgers vs actual windows; no cached remote ID is ours."""
    import fleet_id
    script = '. "$1/fleet-lib.sh"; for s in $(fleet_sockets); do fleet_lw "#{@fleet_id}" tmux -L "$s"; done'
    try:
        p = subprocess.run(['bash', '-c', script, 'cold-doctor', str(BIN)],
                           capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.SubprocessError):
        print('WARN window census unavailable; retry fleet doctor --park')
        return
    live = set(p.stdout.split())
    failures = {}
    try:
        with (gate.conf_dir() / 'logs/park.ndjson').open() as log:
            for line in log:
                try:
                    event = json.loads(line)
                except ValueError:
                    continue
                if str(event.get('event', '')).startswith('cold-warm'):
                    failures[event.get('fid')] = event
    except OSError:
        pass
    count = 0
    for fid in fleet_id.ledger_ids():
        rec = fleet_id.fold(fleet_id.read(fid))
        if rec['closed'] is not None or fid in live:
            continue
        r = read(fid)
        fail = failures.get(fid, {})
        failed = r and bool(fail) and fail.get('event') != 'cold-warm' and fail.get('ts', 0) >= r.get('at', 0)
        if r and not failed and (not r.get('worktree') or r.get('released') or Path(r['worktree']).is_dir()):
            continue
        reason = ('cold wake failed: ' + (fail.get('detail') or fail.get('event', 'unknown'))) if failed else (
            'cold worktree missing' if r else 'open ID has no window or cold record')
        print('WARN %s %s — %s; Restore: fleet-id.sh reopen %s --exec --rebuild' %
              (fid, rec['opened'].get('title', ''), reason, fid))
        count += 1
    if not count:
        print('INFO no orphaned open IDs or missing cold worktrees on this login')


def warm(fid, wait=None):
    """Reopen a cold park's window into park_hold; True once it holds."""
    # A separate lock: the wrapper must be free to take the gate lock while it
    # acknowledges park_hold. Concurrent select/chat/relay requests join one reopen.
    if not read(fid):
        return gate.window(fid) is not None
    wait = env_int("FLEET_PARK_COLD_WAKE_SECS", 20, 1) if wait is None else wait
    with (path(fid).parent / 'warm.lock').open('a') as lock:
        end = time.monotonic() + max(30, wait) + wait
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= end:
                    return False
                time.sleep(0.1)
        return _warm(fid, wait)


def _warm(fid, wait):
    if gate.window(fid) is not None:
        return True
    r = read(fid)
    if not r:
        return False
    env = dict(os.environ, FLEET_PARK_RESTORE_FID=fid)
    if r.get("session"):
        env.update(FLEET_SESSION=r["session"], TARGET_SESS=r["session"])
    # The requested login/fleet owns the reopen, never a caller's tmux pane.
    env.pop('TMUX', None)
    env.pop('TMUX_PANE', None)
    seam = os.environ.get("FLEET_PARK_COLD_REOPEN_CMD")
    # --rebuild: a worktree released (or gone) with its branch kept is made again
    # at its recorded path before the window reopens
    argv = seam.split() + [fid] if seam else ["bash", str(BIN / "fleet-id.sh"), "reopen", fid, "--exec", "--rebuild"]
    try:
        p = subprocess.run(argv, env=env, capture_output=True, text=True, timeout=max(30, wait),
                           stdin=subprocess.DEVNULL)
    except (OSError, subprocess.SubprocessError) as exc:
        gate_log(fid, "cold-warm-failed", str(exc))
        return False
    if p.returncode != 0:
        gate_log(fid, "cold-warm-failed", (p.stderr or p.stdout).strip()[-200:])
        return False
    end = time.monotonic() + wait
    while time.monotonic() < end:
        w = gate.window(fid)
        if w is not None and w.get("park_held"):
            gate_log(fid, "cold-warm", "")
            return True
        time.sleep(0.2)
    gate_log(fid, "cold-warm-timeout", "")
    return False


def gate_log(fid, event, detail):
    try:
        d = gate.conf_dir() / "logs"
        d.mkdir(parents=True, exist_ok=True)
        with (d / "park.ndjson").open("a") as f:
            f.write(json.dumps(dict(ts=time.time(), fid=fid, event=event, detail=detail)) + "\n")
    except OSError:
        pass


def main():
    p = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    p.add_argument("command", choices=("take", "warm", "status", "titles", "doctor", "protect-worktree",
                                       "release-due", "released"))
    p.add_argument("--min-age", type=int, default=None)
    p.add_argument("--limit", type=int, default=None)
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--by-size", action="store_true")
    p.add_argument("--fid")
    p.add_argument("--sid", default="")
    p.add_argument("--session", default="")
    p.add_argument("--socket", default="")
    p.add_argument("--window", default="")
    p.add_argument("--worktree", default="")
    a = p.parse_args()
    if a.command == 'doctor':
        doctor()
        return 0
    if a.command == 'release-due':
        for fid, ok, why in release_due(a.session or None, a.min_age, a.limit, a.dry_run, a.by_size):
            print("%s:%s %s" % ("released-cold" if ok else "kept-cold", fid, why))
        return 0
    if a.command == 'protect-worktree':
        return 0 if a.worktree and any(r.get('worktree') and Path(r['worktree']).resolve() == Path(a.worktree).resolve()
                                      for r in records()) else 1
    if not gate.FID_RE.fullmatch(a.fid or ''):
        return 2
    if a.command == 'released':
        rel = (read(a.fid) or {}).get('released') or {}
        if not rel.get('head'):
            return 1
        print("%s\t%s" % (rel.get('branch') or '-', rel['head']))
        return 0
    if a.command == 'titles':
        restore_titles(a.fid, a.socket, a.window)
        return 0
    if a.command == "take":
        return 0 if take(a.fid, a.sid) else 1
    if a.command == "warm":
        if a.session:
            r = read(a.fid)
            if not r or r.get('session') != a.session:
                return 1
        return 0 if warm(a.fid) else 1
    r = read(a.fid)
    if r:
        print(json.dumps(r))
    return 0 if r else 1


if __name__ == "__main__":
    raise SystemExit(main())
