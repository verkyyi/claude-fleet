#!/usr/bin/env python3
# selftest-entry
"""fleet-cred-logrotate-selftest.py — `fleet-credsep.py machine logrotate` (and the
same pass at the start of `machine enforce`) keeps /var/log/fleet-cred/ bounded
without touching the proxy (issue #5883), in a sandbox FLEET_CREDSEP_LOG_BASE:

  A  a <login>.log / shared.log / enforce.log past FLEET_CRED_LOG_MAX_MB becomes
     <name>.1.gz (its mode kept, decompresses to the same bytes); one under the line,
     a *.launch.log, another name — untouched
  B  the chain shifts: .1.gz → .2.gz …, never more than FLEET_CRED_LOG_KEEP
  C  a writer appending one line per open(O_APPEND) — the proxy's log_line — loses
     no line across rotations: current file + every .gz hold all of them
  D  `machine enforce` runs the rotation first, and a failing rotation never
     changes enforce's verdict (source check: enforce touches real logins)
"""
import gzip
import os
import subprocess
import sys
import tempfile
import threading

BIN = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(BIN, "fleet-credsep.py")
FAILS = []


def check(ok, what):
    print(("ok   " if ok else "FAIL ") + what)
    if not ok:
        FAILS.append(what)


def rot(base, **extra):
    env = dict(os.environ, FLEET_CREDSEP_TEST="1", FLEET_CREDSEP_LOG_BASE=base, FLEET_CRED_LOG_MAX_MB="0.01")
    env.update(extra)
    return subprocess.run([sys.executable, "-I", SRC, "machine", "logrotate"], env=env,
                          capture_output=True, text=True, timeout=60)


def fill(path, n=400, mode=0o600):
    with open(path, "w") as f:
        for i in range(n):
            f.write('{"t": %d, "msg": "%s"}\n' % (i, "x" * 40))
    os.chmod(path, mode)


def gzlines(path):
    with gzip.open(path, "rt") as f:
        return f.read().splitlines()


def main():
    base = tempfile.mkdtemp(prefix="fclr.")
    try:
        # A
        for n in ("alice.log", "shared.log", "enforce.log"):
            fill(os.path.join(base, n))
        want = open(os.path.join(base, "alice.log")).read().splitlines()
        fill(os.path.join(base, "bob.log"), n=2)
        fill(os.path.join(base, "alice.launch.log"), mode=0o644)
        fill(os.path.join(base, "Notes.log"))
        p = rot(base)
        names = sorted(os.listdir(base))
        check(p.returncode == 0 and "3 log(s) rotated" in p.stdout, "A run says what it rotated: %r" % p.stdout)
        check(all(n + ".1.gz" in names and n not in names for n in ("alice.log", "shared.log", "enforce.log")),
              "A the three over the line are .1.gz now: %s" % names)
        check(gzlines(os.path.join(base, "alice.log.1.gz")) == want, "A .1.gz decompresses to the same lines")
        check(oct(os.stat(os.path.join(base, "alice.log.1.gz")).st_mode & 0o777) == "0o600", "A the mode is kept")
        check(all(n in names for n in ("bob.log", "alice.launch.log", "Notes.log")),
              "A under the line, a launch log, another name: untouched")
        check(not [n for n in names if ".rotating" in n or n.endswith(".tmp")], "A nothing half-done left")
        # B
        for i in range(7):
            fill(os.path.join(base, "alice.log"), n=300 + i)
            rot(base, FLEET_CRED_LOG_KEEP="3")
        gz = sorted(n for n in os.listdir(base) if n.startswith("alice.log.") and n.endswith(".gz"))
        check(gz == ["alice.log.1.gz", "alice.log.2.gz", "alice.log.3.gz"], "B kept 3: %s" % gz)
        check(len(gzlines(os.path.join(base, "alice.log.1.gz"))) == 306
              and len(gzlines(os.path.join(base, "alice.log.2.gz"))) == 305, "B newest is .1.gz, then .2.gz")
        # C
        c = tempfile.mkdtemp(prefix="fclrc.")
        path = os.path.join(c, "carol.log")
        stop = threading.Event()
        count = [0]

        def writer():
            while not stop.is_set():
                fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
                with os.fdopen(fd, "a") as f:
                    f.write('{"n": %d, "pad": "%s"}\n' % (count[0], "y" * 60))
                count[0] += 1

        th = threading.Thread(target=writer)
        th.start()
        for _ in range(4):
            rot(c, FLEET_CRED_LOG_KEEP="50")
        stop.set()
        th.join()
        got = []
        for n in os.listdir(c):
            fp = os.path.join(c, n)
            if n.endswith(".gz"):
                got += gzlines(fp)
            elif n == "carol.log":
                got += open(fp).read().splitlines()
        nums = sorted(int(l.split(",")[0].split(":")[1]) for l in got)
        check(count[0] > 0 and nums == list(range(count[0])),
              "C a per-line writer loses no line across 4 rotations (%d lines, %d found)" % (count[0], len(nums)))
        subprocess.run(["rm", "-rf", c])
        # D
        src = open(SRC).read()
        body = src[src.index("def machine_enforce(a):"):]
        body = body[:body.index("\ndef ", 10)]
        check("rotate_logs()" in body and "except Exception" in body.split("rotate_logs()")[1][:200],
              "D enforce rotates first, inside a guard")
    finally:
        subprocess.run(["rm", "-rf", base])
    if FAILS:
        print("selftest FAIL: %d" % len(FAILS))
        return 1
    print("selftest OK: fleet-credsep.py machine logrotate")
    return 0


if __name__ == "__main__":
    sys.exit(main())
