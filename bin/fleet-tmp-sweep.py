#!/usr/bin/env python3
"""fleet-tmp-sweep.py — give back the per-user temp dir's leftovers (issue #5883).

macOS empties `$(getconf DARWIN_USER_TEMP_DIR)` only at boot; a node up for a month
held ~110,000 top-level entries, 5.8 GB (pytest-of-<login>, tsx-*, agent scratch).
The diskguard tick runs `--run` (detached, hourly) for its own login. A top-level
entry is removed only when NOTHING in it changed for FLEET_TMP_SWEEP_DAYS (3) —
the newest mtime / ctime of the entry and of every file and dir under it — and it
is none of:

  a socket / FIFO, or a tree holding one     (a live server's endpoint)
  tmux-* ssh-* claude-* codex-* fleet-* com.apple.* TemporaryItems
                                             (live session dirs, the OS's own)

  fleet-tmp-sweep.py --plan     print `<bytes>\\t<age days>\\t<name>` per entry it would remove
  fleet-tmp-sweep.py --run      remove them; one summary line on stdout

The dir is the login's own: DARWIN_USER_TEMP_DIR on macOS; elsewhere $TMPDIR only
when it is a private dir of this login's (never /tmp itself). A HOME that is not
this login's passwd home (a selftest's sandbox) sweeps nothing unless
FLEET_TMP_SWEEP_DIR names the dir. One run at a time (an flock under the diskguard
dir); a second exits 0 quietly.
"""
import fcntl
import os
import pwd
import shutil
import stat
import subprocess
import sys
import time

SKIP_PREFIX = ("tmux-", "ssh-", "claude-", "codex-", "fleet-", "com.apple.")
SKIP_NAMES = ("TemporaryItems",)


def tmp_dir():
    seam = os.environ.get("FLEET_TMP_SWEEP_DIR")
    if seam:
        return seam
    home = os.path.realpath(os.path.expanduser("~"))
    try:
        if os.path.realpath(pwd.getpwuid(os.getuid()).pw_dir) != home:
            return None                     # a sandbox HOME: never the real login's dir
    except KeyError:
        return None
    if sys.platform == "darwin":
        try:
            d = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], capture_output=True,
                               text=True, timeout=10).stdout.strip()
        except (OSError, subprocess.SubprocessError):
            return None
        return d or None
    d = os.environ.get("TMPDIR", "")
    if not d:
        return None
    d = os.path.realpath(d)
    if d in ("/tmp", "/var/tmp", "/dev/shm"):
        return None
    try:
        st = os.lstat(d)
    except OSError:
        return None
    if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid() or st.st_mode & 0o077:
        return None
    return d


def skipped(name):
    return name.startswith(SKIP_PREFIX) or name in SKIP_NAMES


def judge(path, cutoff):
    """(stale, bytes, newest): stale only when nothing under path changed since
    cutoff and it holds no socket / FIFO; stops at the first fresh one."""
    total, newest = 0, 0.0
    stack = [path]
    while stack:
        p = stack.pop()
        try:
            st = os.lstat(p)
        except FileNotFoundError:
            continue
        except OSError:
            return False, 0, 0
        if stat.S_ISSOCK(st.st_mode) or stat.S_ISFIFO(st.st_mode):
            return False, 0, 0
        t = max(st.st_mtime, st.st_ctime)
        if t >= cutoff:
            return False, 0, t
        newest = max(newest, t)
        total += st.st_blocks * 512
        if stat.S_ISDIR(st.st_mode):
            try:
                with os.scandir(p) as it:
                    for e in it:
                        stack.append(e.path)
            except OSError:
                return False, 0, 0              # cannot read it all: never guess
    return True, total, newest


def remove(path):
    try:
        st = os.lstat(path)
    except OSError:
        return
    if stat.S_ISDIR(st.st_mode):
        shutil.rmtree(path, ignore_errors=True)
    else:
        try:
            os.unlink(path)
        except OSError:
            pass


def candidates(d, now, days):
    cutoff = now - days * 86400
    out, fresh, skip = [], 0, 0
    try:
        names = os.listdir(d)
    except OSError:
        return None, 0, 0
    for n in names:
        if skipped(n):
            skip += 1
            continue
        stale, size, newest = judge(os.path.join(d, n), cutoff)
        if stale:
            out.append((n, size, newest))
        else:
            fresh += 1
    return out, fresh, skip


def clock():
    """Now; FLEET_TMP_SWEEP_NOW (an epoch) only for the selftest, whose files'
    ctimes cannot be set back."""
    try:
        return float(os.environ["FLEET_TMP_SWEEP_NOW"])
    except (KeyError, ValueError):
        return time.time()


def main(argv):
    if argv[:1] not in (["--plan"], ["--run"]):
        print("usage: fleet-tmp-sweep.py --plan | --run", file=sys.stderr)
        return 2
    try:
        days = float(os.environ.get("FLEET_TMP_SWEEP_DAYS") or 3)
    except ValueError:
        days = 3.0
    if days < 1:
        days = 1.0                          # never sweep what changed in the last day
    d = tmp_dir()
    if not d or not os.path.isdir(d):
        return 0
    now = clock()
    if argv[0] == "--plan":
        got, _, _ = candidates(d, now, days)
        for n, size, newest in got or []:
            print("%d\t%.1f\t%s" % (size, (now - newest) / 86400, n))
        return 0
    gdir = os.path.join(os.environ.get("FLEET_CONF_DIR") or os.path.join(
        os.path.expanduser("~"), ".config", "claude-fleet"), "diskguard")
    os.makedirs(gdir, exist_ok=True)
    lk = open(os.path.join(gdir, "tmp-sweep.lock"), "a")
    try:
        fcntl.flock(lk, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        return 0
    got, fresh, skip = candidates(d, now, days)
    if got is None:
        print("tmp-sweep: cannot read %s" % d)
        return 0
    freed = removed = 0
    for n, _, _ in got:
        p = os.path.join(d, n)
        # judged again just before it goes: a run of 100,000 entries takes a while
        stale, size, _ = judge(p, clock() - days * 86400)
        if not stale:
            fresh += 1
            continue
        remove(p)
        if not os.path.lexists(p):          # one it could not remove is not counted
            removed += 1
            freed += size
    print("tmp-sweep: removed %d entries, %dM (kept %d changed within %gd, %d skipped by name) in %s"
          % (removed, freed >> 20, fresh, days, skip, d))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
