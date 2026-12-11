#!/usr/bin/env python3
# selftest-entry
"""fleet-gocache-cap-selftest.py — bin/fleet-gocache-cap.py keeps a Go build cache
bounded without breaking it (a sandbox cache named by FLEET_GOCACHE_DIR):

  A  entries unused past FLEET_GOCACHE_MAX_AGE_HOURS go, recent ones stay; the cache's
     README / trim.txt / testexpire.txt and any file not shaped like an entry stay
  B  still over FLEET_GOCACHE_MAX_GB: oldest first until under it — never an entry
     under 2 hours old, even when that leaves the cache over the cap
  C  knobs: an age under 2 h reads as 2 h; MAX_GB=0 = no size cap
  D  --run logs a pass that removed something every time, an empty pass at most once
     a day; a second --run while one holds the lock exits 0 and does nothing
  E  a cache in use keeps working (needs `go`; said `skip` without it): a real build
     fills it, every entry is aged and removed while a second build runs against it,
     both builds succeed, and a build afterwards still succeeds
"""
import fcntl
import os
import shutil
import subprocess
import sys
import tempfile
import time

BIN = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(BIN, "fleet-gocache-cap.py")
FAILS = []
MB = 1 << 20


def check(ok, what):
    print(("ok   " if ok else "FAIL ") + what)
    if not ok:
        FAILS.append(what)


def ent(cache, i, hours_old, size=MB, kind="d"):
    h = "%064x" % (i + 1)
    p = os.path.join(cache, h[:2], h + "-" + kind)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "wb") as f:
        f.write(os.urandom(size))
    t = time.time() - hours_old * 3600
    os.utime(p, (t, t))
    return p


def run(home, cache, *args, **env):
    e = {"HOME": home, "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
         "FLEET_CONF_DIR": os.path.join(home, "conf"), "FLEET_GOCACHE_DIR": cache}
    e.update(env)
    return subprocess.run([sys.executable, SRC] + list(args), env=e, capture_output=True, text=True, timeout=120)


def fresh(home, name):
    cache = os.path.join(home, name)
    os.makedirs(cache)
    for n in ("README", "trim.txt", "testexpire.txt"):
        with open(os.path.join(cache, n), "w") as f:
            f.write("keep\n")
        os.utime(os.path.join(cache, n), (0, 0))
    return cache


def main():
    home = os.path.realpath(tempfile.mkdtemp(prefix="gocap-selftest."))
    try:
        # A — age
        c = fresh(home, "a")
        old = [ent(c, i, 30) for i in range(3)]
        new = [ent(c, 10 + i, 3) for i in range(3)]
        odd = os.path.join(c, "00", "not-an-entry")
        with open(odd, "w") as f:
            f.write("x")
        os.utime(odd, (0, 0))
        r = run(home, c, "--run")
        check(r.returncode == 0, "A --run exits 0 (%s)" % r.stderr.strip())
        check(not any(os.path.exists(p) for p in old), "A entries unused 30 h are gone")
        check(all(os.path.exists(p) for p in new), "A entries used 3 h ago stay")
        check(all(os.path.exists(os.path.join(c, n)) for n in ("README", "trim.txt", "testexpire.txt")),
              "A README / trim.txt / testexpire.txt stay")
        check(os.path.exists(odd), "A a file not shaped like an entry stays")
        check("removed 3 (age 3, size 0)" in r.stdout, "A the pass says what it removed: %r" % r.stdout.strip())

        # B — size cap, oldest first, 2 h floor
        c = fresh(home, "b")
        byage = [ent(c, i, 20 - i, size=2 * MB) for i in range(8)]     # 20 h .. 13 h old
        young = [ent(c, 50 + i, 0.5, size=2 * MB) for i in range(4)]   # 30 min old
        gb = 12 * MB / float(1 << 30)                                   # cap = 12 MB of 24
        r = run(home, c, "--plan", FLEET_GOCACHE_MAX_GB=str(gb))
        gone = [l.split("\t")[2] for l in r.stdout.splitlines()]
        check(gone == byage[:6], "B the size cap takes the oldest first, just enough (%d planned)" % len(gone))
        r = run(home, c, "--run", FLEET_GOCACHE_MAX_GB=str(gb))
        check([os.path.exists(p) for p in byage] == [False] * 6 + [True] * 2, "B --run removes exactly those")
        tiny = 1.0 / 1024 / 1024                                        # 1 KB: everything over
        r = run(home, c, "--run", FLEET_GOCACHE_MAX_GB=str(tiny))
        check(all(os.path.exists(p) for p in young), "B never an entry under 2 hours old, even over the cap")
        check(not any(os.path.exists(p) for p in byage), "B ... while every older one goes")

        # C — knobs
        c = fresh(home, "c")
        a = ent(c, 1, 1.5)
        b = ent(c, 2, 2.5)
        r = run(home, c, "--plan", FLEET_GOCACHE_MAX_AGE_HOURS="0")
        check([l.split("\t")[2] for l in r.stdout.splitlines()] == [b], "C an age under 2 h reads as 2 h")
        r = run(home, c, "--plan", FLEET_GOCACHE_MAX_GB="0", FLEET_GOCACHE_MAX_AGE_HOURS="100")
        check(r.stdout == "", "C MAX_GB=0 is no size cap")
        r = run(home, c, "--plan", FLEET_GOCACHE_MAX_GB="garbage", FLEET_GOCACHE_MAX_AGE_HOURS="x")
        check(r.returncode == 0 and r.stdout == "", "C an unreadable knob reads as its default")
        del a

        # D — logging + lock
        c = fresh(home, "d")
        log = os.path.join(home, "cap.log")
        ent(c, 1, 30)
        run(home, c, "--run", "--log", log)
        run(home, c, "--run", "--log", log)                             # empty pass, log fresh: quiet
        with open(log) as f:
            lines = f.read().splitlines()
        check(len(lines) == 1 and "removed 1" in lines[0], "D a pass that removed something is logged; a quiet one is not")
        t = time.time() - 2 * 86400
        os.utime(log, (t, t))
        run(home, c, "--run", "--log", log)
        with open(log) as f:
            lines = f.read().splitlines()
        check(len(lines) == 2 and "removed 0" in lines[1], "D an empty pass is logged once the log is a day old")
        p = ent(c, 2, 30)
        gdir = os.path.join(home, "conf", "diskguard")
        os.makedirs(gdir, exist_ok=True)
        with open(os.path.join(gdir, "gocache-cap.lock"), "a") as lk:
            fcntl.flock(lk, fcntl.LOCK_EX)
            r = run(home, c, "--run")
        check(r.returncode == 0 and os.path.exists(p), "D a second --run under the lock exits 0 and removes nothing")

        # E — a cache in use keeps working
        go = shutil.which("go")
        if not go:
            print("skip E: no go on PATH")
        else:
            c = fresh(home, "e")
            mod = os.path.join(home, "mod")
            os.makedirs(mod)
            with open(os.path.join(mod, "go.mod"), "w") as f:
                f.write("module gocapselftest\n\ngo 1.20\n")
            with open(os.path.join(mod, "main.go"), "w") as f:
                f.write('package main\n\nimport (\n\t"fmt"\n\t"net/http"\n)\n\n'
                        'func main() { fmt.Println(http.StatusOK) }\n')
            genv = dict(os.environ, GOCACHE=c, GOFLAGS="-mod=mod", GOPATH=os.path.join(home, "gopath"),
                        GOTOOLCHAIN="local", GOTELEMETRY="off")

            def build(*extra):
                return subprocess.Popen([go, "build", "-o", os.path.join(home, "out")] + list(extra) + ["."],
                                        cwd=mod, env=genv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            b1 = build()
            out1 = b1.communicate(timeout=600)[0]
            check(b1.returncode == 0, "E a build fills the cache (%s)" % out1.decode(errors="replace")[-200:])
            filled = sum(len(fs) for _, _, fs in os.walk(c))
            t = time.time() - 30 * 3600
            for root, _, fs in os.walk(c):
                for n in fs:
                    if n not in ("README", "trim.txt", "testexpire.txt"):
                        os.utime(os.path.join(root, n), (t, t))
            b2 = build("-a")
            r = run(home, c, "--run")
            out2 = b2.communicate(timeout=600)[0]
            check("removed 0 " not in r.stdout, "E the aged entries are removed mid-build (%s; %d files before)"
                  % (r.stdout.strip(), filled))
            check(b2.returncode == 0, "E the build running meanwhile succeeds (%s)" % out2.decode(errors="replace")[-200:])
            b3 = build()
            out3 = b3.communicate(timeout=600)[0]
            check(b3.returncode == 0, "E a build afterwards still succeeds (%s)" % out3.decode(errors="replace")[-200:])
            check(os.path.exists(os.path.join(c, "README")), "E the cache's README stays")
    finally:
        subprocess.run(["chmod", "-R", "u+w", home], capture_output=True)
        shutil.rmtree(home, ignore_errors=True)
    print("fleet-gocache-cap-selftest: %s" % ("FAIL (%d)" % len(FAILS) if FAILS else "PASS"))
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
