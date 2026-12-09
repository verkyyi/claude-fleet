#!/usr/bin/env python3
# selftest-entry
"""fleet-cache-reclaim-selftest.py — bin/fleet-cache-reclaim.py touches only its
fixed list of rebuildable caches, under a sandbox HOME (task T1253):

  A  --plan names go-build, the older playwright builds, yarn, npm and the pycache
     prefix; never the newest playwright build, never another cache
  B  --run empties them: older browsers gone (one a process names in its argv
     kept), yarn emptied (dir kept), npm's _cacache gone, .pyc older than 7 days
     gone and a fresh one kept; a neighbour cache and the newest browsers untouched
  C  a second --run while one holds the lock exits 0 and does nothing
  D  uv (issue #5883): while a process of this login runs `uv tool uvx` (or out
     of the cache) the run never calls `uv cache clean` — it says `uv skipped (in
     use by N)` — and with no such process it cleans and names what it freed
"""
import fcntl
import os
import subprocess
import sys
import tempfile
import time

BIN = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(BIN, "fleet-cache-reclaim.py")
FAILS = []


def check(ok, what):
    print(("ok   " if ok else "FAIL ") + what)
    if not ok:
        FAILS.append(what)


def put(path, data=b"x" * 4096, mtime=None):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)
    if mtime:
        os.utime(path, (mtime, mtime))


def run(home, *args, path="/usr/bin:/bin", ps=None):
    env = {"HOME": home, "PATH": path, "FLEET_CONF_DIR": os.path.join(home, "conf")}
    if ps:
        env["FLEET_CACHE_RECLAIM_PS"] = ps
    return subprocess.run([sys.executable, SRC] + list(args), env=env, capture_output=True, text=True, timeout=120)


def main():
    home = tempfile.mkdtemp(prefix="fcr-selftest.")
    home = os.path.realpath(home)
    cache = os.path.join(home, "Library", "Caches") if sys.platform == "darwin" else os.path.join(home, ".cache")
    pw = os.path.join(cache, "ms-playwright")
    old = time.time() - 30 * 86400
    put(os.path.join(cache, "go-build", "00", "a-d"))
    for n in ("chromium-1217", "chromium-1248", "chromium-1300", "webkit-2368", "webkit-2370", "ffmpeg-1011"):
        put(os.path.join(pw, n, "bin"))
    put(os.path.join(cache, "Yarn" if sys.platform == "darwin" else "yarn", "v6", "pkg"))
    put(os.path.join(home, ".npm", "_cacache", "index"))
    put(os.path.join(cache, "claude-fleet", "pycache", "a", "old.pyc"), mtime=old)
    put(os.path.join(cache, "claude-fleet", "pycache", "a", "new.pyc"))
    put(os.path.join(cache, "SomeApp", "keep.db"))
    held = os.path.join(pw, "chromium-1248")
    holder = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)", held])
    try:
        # A
        p = run(home, "--plan")
        names = {}
        for line in p.stdout.splitlines():
            size, name, path = line.split("\t")
            names.setdefault(name, []).append(path)
        check(p.returncode == 0, "A --plan exits 0")
        check(set(names) == {"go-build", "playwright", "yarn", "npm", "pycache"},
              "A the fixed list, nothing else: %s" % sorted(names))
        check(sorted(os.path.basename(x) for x in names.get("playwright", []))
              == ["chromium-1217", "webkit-2368"],
              "A playwright: older builds only, the one in use kept: %s" % names.get("playwright"))
        # C
        os.makedirs(os.path.join(home, "conf", "diskguard"), exist_ok=True)
        lk = open(os.path.join(home, "conf", "diskguard", "cache-reclaim.lock"), "a")
        fcntl.flock(lk, fcntl.LOCK_EX)
        p = run(home, "--run")
        check(p.returncode == 0 and not p.stdout.strip() and os.path.isdir(os.path.join(home, ".npm", "_cacache")),
              "C a run under someone else's lock does nothing")
        fcntl.flock(lk, fcntl.LOCK_UN)
        lk.close()
        # B
        p = run(home, "--run")
        check(p.returncode == 0 and p.stdout.startswith("freed "), "B --run says what it freed: %r" % p.stdout)
        check(not os.path.exists(os.path.join(pw, "chromium-1217")) and not os.path.exists(os.path.join(pw, "webkit-2368")),
              "B older browser builds gone")
        check(all(os.path.isdir(os.path.join(pw, n)) for n in ("chromium-1248", "chromium-1300", "webkit-2370", "ffmpeg-1011")),
              "B newest builds and the one in use kept")
        yarn = os.path.join(cache, "Yarn" if sys.platform == "darwin" else "yarn")
        check(os.path.isdir(yarn) and not os.listdir(yarn), "B yarn emptied, its dir kept")
        check(not os.path.exists(os.path.join(home, ".npm", "_cacache")), "B npm's _cacache gone")
        check(not os.listdir(os.path.join(cache, "go-build")), "B go-build emptied (no go on PATH)")
        check(not os.path.exists(os.path.join(cache, "claude-fleet", "pycache", "a", "old.pyc"))
              and os.path.exists(os.path.join(cache, "claude-fleet", "pycache", "a", "new.pyc")),
              "B pycache: stale .pyc gone, fresh kept")
        check(os.path.exists(os.path.join(cache, "SomeApp", "keep.db")), "B a cache off the list untouched")
        # D
        uvc = os.path.join(home, ".cache", "uv") if sys.platform == "darwin" else os.path.join(cache, "uv")
        put(os.path.join(uvc, "archive-v0", "pkg"), data=b"x" * (2 << 20))
        sh = os.path.join(home, "shim")
        os.makedirs(sh)
        calls = os.path.join(home, "uv.calls")
        with open(os.path.join(sh, "uv"), "w") as f:
            f.write('#!/bin/sh\necho "$*" >> %s\n[ "$1 $2" = "cache clean" ] && rm -rf %s/*\nexit 0\n' % (calls, uvc))
        os.chmod(os.path.join(sh, "uv"), 0o755)
        ps = os.path.join(home, "ps.txt")
        me = os.getuid()
        with open(ps, "w") as f:
            f.write("%d /opt/homebrew/bin/uv tool uvx mcp-server-fetch\n%d %s/archive-v0/x/bin/python a\n"
                    "%d uvx other-login\n%d /bin/zsh\n" % (me, me, uvc, me + 1, me))
        p = run(home, "--run", path=sh + ":/usr/bin:/bin", ps=ps)
        check(p.returncode == 0 and "uv skipped (in use by 2)" in p.stdout and not os.path.exists(calls)
              and os.path.exists(os.path.join(uvc, "archive-v0", "pkg")),
              "D uv in use: skipped and said, never `uv cache clean`: %r" % p.stdout)
        with open(ps, "w") as f:
            f.write("%d /bin/zsh\n%d uvx other-login\n" % (me, me + 1))
        p = run(home, "--run", path=sh + ":/usr/bin:/bin", ps=ps)
        with open(calls) if os.path.exists(calls) else open(os.devnull) as f:
            got = f.read()
        check(p.returncode == 0 and "cache clean" in got and "uv 2M" in p.stdout and "skipped" not in p.stdout,
              "D uv not in use: cleaned and named: %r %r" % (p.stdout, got))
    finally:
        holder.kill()
        subprocess.run(["rm", "-rf", home])
    if FAILS:
        print("selftest FAIL: %d" % len(FAILS))
        return 1
    print("selftest OK: fleet-cache-reclaim.py")
    return 0


if __name__ == "__main__":
    sys.exit(main())
