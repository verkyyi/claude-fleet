#!/usr/bin/env python3
# selftest-entry
"""fleet-tmp-sweep-selftest.py — bin/fleet-tmp-sweep.py removes only stale,
unprotected top-level entries of the login's temp dir (issue #5883):

  A  --plan / --run remove a file and a dir in which nothing changed for 3 days;
     keep a dir with one fresh file deep inside, a fresh file, a dir holding a
     socket, a top-level socket, and every protected name (tmux- ssh- claude-
     codex- fleet- com.apple. TemporaryItems) however old; the run says how many
     entries and bytes it removed
  B  FLEET_TMP_SWEEP_DAYS moves the line; under 1 day reads as 1
  C  a sandbox HOME with no FLEET_TMP_SWEEP_DIR sweeps nothing (never the real
     login's dir); a second --run under the lock does nothing
"""
import fcntl
import os
import socket
import subprocess
import sys
import tempfile
import time

BIN = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(BIN, "fleet-tmp-sweep.py")
FAILS = []
OLD = time.time() - 5 * 86400


def check(ok, what):
    print(("ok   " if ok else "FAIL ") + what)
    if not ok:
        FAILS.append(what)


def put(path, mtime=OLD, data=b"x" * 8192):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)
    os.utime(path, (mtime, mtime))


def age_dirs(root):
    for r, dirs, _ in os.walk(root, topdown=False):
        for d in dirs:
            os.utime(os.path.join(r, d), (OLD, OLD))


def run(home, tmp, *args, **extra):
    env = {"HOME": home, "PATH": "/usr/bin:/bin", "FLEET_CONF_DIR": os.path.join(home, "conf")}
    if tmp:
        env["FLEET_TMP_SWEEP_DIR"] = tmp
    env.update(extra)
    return subprocess.run([sys.executable, SRC] + list(args), env=env, capture_output=True, text=True, timeout=60)


def main():
    home = os.path.realpath(tempfile.mkdtemp(prefix="fts-selftest."))
    tmp = os.path.join(home, "T")
    socks = []
    try:
        os.makedirs(tmp)
        put(os.path.join(tmp, "old.txt"))
        put(os.path.join(tmp, "pytest-of-x", "a", "b", "c.py"))
        put(os.path.join(tmp, "tsx-501", "d", "old.js"))
        put(os.path.join(tmp, "tsx-501", "d", "e", "new.js"))
        put(os.path.join(tmp, "fresh.txt"))
        put(os.path.join(tmp, "withsock", "old.log"))
        for name in ("tmux-501", "ssh-abc", "claude-1", "codex-2", "fleet-x", "com.apple.y", "TemporaryItems"):
            put(os.path.join(tmp, name, "old"))
        # sockets: short paths (AF_UNIX's 104-byte limit), linked in
        sd = tempfile.mkdtemp(prefix="fts.", dir="/tmp")
        for i, where in enumerate(("withsock/s", "top.sock")):
            s = socket.socket(socket.AF_UNIX)
            s.bind(os.path.join(sd, "s%d" % i))
            socks.append(s)
            os.rename(os.path.join(sd, "s%d" % i), os.path.join(tmp, where))
        os.rmdir(sd)
        for p in (os.path.join(tmp, "withsock", "s"), os.path.join(tmp, "top.sock")):
            os.utime(p, (OLD, OLD))
        age_dirs(tmp)
        # A ctime cannot be set back and every ctime here is "just now"; the script's
        # line is max(mtime, ctime) against its clock, so the test moves the clock 4 days
        # ahead (FLEET_TMP_SWEEP_NOW) and dates the fresh files there too.
        ahead = str(int(time.time() + 4 * 86400))
        for f in ("fresh.txt", "tsx-501/d/e/new.js"):
            os.utime(os.path.join(tmp, f), (int(ahead),) * 2)
        # A
        p = run(home, tmp, "--plan", FLEET_TMP_SWEEP_NOW=ahead)
        names = sorted(l.split("\t")[2] for l in p.stdout.splitlines())
        check(p.returncode == 0, "A --plan exits 0")
        check(names == ["old.txt", "pytest-of-x"], "A plan: the stale entries only: %s" % names)
        p = run(home, tmp, "--run", FLEET_TMP_SWEEP_NOW=ahead)
        check(p.returncode == 0 and p.stdout.startswith("tmp-sweep: removed 2 entries"),
              "A --run says what it removed: %r" % p.stdout)
        left = sorted(os.listdir(tmp))
        check("old.txt" not in left and "pytest-of-x" not in left, "A stale file and dir gone")
        check(all(n in left for n in ("tsx-501", "fresh.txt", "withsock", "top.sock", "tmux-501", "ssh-abc",
                                      "claude-1", "codex-2", "fleet-x", "com.apple.y", "TemporaryItems")),
              "A fresh-inside, fresh, socket-holding, socket and protected names kept: %s" % left)
        # B
        p = run(home, tmp, "--plan", FLEET_TMP_SWEEP_NOW=ahead, FLEET_TMP_SWEEP_DAYS="10")
        check(p.returncode == 0 and not p.stdout.strip(), "B a 10-day line keeps the 5-day-old")
        p = run(home, tmp, "--plan", FLEET_TMP_SWEEP_DAYS="0")
        check(p.returncode == 0 and not p.stdout.strip(), "B a 0-day line reads as 1: nothing just written goes")
        # C
        put(os.path.join(tmp, "old2.txt"))
        p = run(home, None, "--run", FLEET_TMP_SWEEP_NOW=ahead)
        check(p.returncode == 0 and not p.stdout.strip() and os.path.exists(os.path.join(tmp, "old2.txt")),
              "C a sandbox HOME without FLEET_TMP_SWEEP_DIR sweeps nothing")
        os.makedirs(os.path.join(home, "conf", "diskguard"), exist_ok=True)
        lk = open(os.path.join(home, "conf", "diskguard", "tmp-sweep.lock"), "a")
        fcntl.flock(lk, fcntl.LOCK_EX)
        p = run(home, tmp, "--run", FLEET_TMP_SWEEP_NOW=ahead)
        check(p.returncode == 0 and not p.stdout.strip() and os.path.exists(os.path.join(tmp, "old2.txt")),
              "C a run under someone else's lock does nothing")
        lk.close()
    finally:
        for s in socks:
            s.close()
        subprocess.run(["rm", "-rf", home])
    if FAILS:
        print("selftest FAIL: %d" % len(FAILS))
        return 1
    print("selftest OK: fleet-tmp-sweep.py")
    return 0


if __name__ == "__main__":
    sys.exit(main())
