#!/usr/bin/env python3
"""fleet-gocache-cap.py — keep this login's Go build cache bounded, every hour.

A managed Mac, 2026-12-10: free space fell 48 → 21 GB in ~19 h while ~/Library/Caches/go-build
reached 30 GB, 23.5 GB of it written in the last 24 h (sessions' Go builds and tests).
Go itself trims only entries unused for 5 days, and bin/fleet-cache-reclaim.py empties
the cache only under the diskguard warn line, so between those the cache grows
without bound. The diskguard tick runs `--run` hourly (detached), at any free space:

  1  every entry unused for FLEET_GOCACHE_MAX_AGE_HOURS (24, min 2) goes — Go moves an
     entry's mtime forward when it uses it and the mtime is over an hour old
     (cmd/go/internal/cache: mtimeInterval), so an old mtime is an unused entry
  2  still over FLEET_GOCACHE_MAX_GB (8; 0 = no size cap): oldest first until under it,
     never an entry whose mtime is within the last 2 hours (a build in progress may
     have just written it or used it without moving its mtime)

Only individual entry files (`<2-hex dir>/<hex>-a|-d`) are removed — never `go clean
-cache` (it pulls the cache out from under a build in progress), never the cache's
own README / trim.txt / testexpire.txt. A removed entry is a cache miss for Go, never
an error. FLEET_GOCACHE_CAP=0 turns it off (checked by the tick).

  fleet-gocache-cap.py --plan             print `<bytes>\\t<why>\\t<path>` per entry it would remove
  fleet-gocache-cap.py --run [--log F]    remove them; one line to F (or stdout) when
                                          something went, else at most once a day

The cache is FLEET_GOCACHE_DIR (a selftest's), else `go env GOCACHE`, else $GOCACHE,
else the platform default under HOME. One run at a time (an flock under the diskguard
dir); a second exits 0 quietly.
"""
import fcntl
import os
import re
import shutil
import subprocess
import sys
import time

HOME = os.path.expanduser("~")
DARWIN = sys.platform == "darwin"
FLOOR_SECS = 2 * 3600
ENTRY = re.compile(r"^[0-9a-f]{2}$")
FILE = re.compile(r"^[0-9a-f]{64}-[ad]$")
QUIET_LOG_SECS = 86400


def knob(name, default, lo=None):
    try:
        v = float(os.environ.get(name) or default)
    except ValueError:
        v = float(default)
    return max(v, lo) if lo is not None else v


def gocache():
    seam = os.environ.get("FLEET_GOCACHE_DIR")
    if seam:
        return seam
    go = shutil.which("go")
    if go:
        try:
            out = subprocess.run([go, "env", "GOCACHE"], capture_output=True, text=True, timeout=20).stdout.strip()
            if out and out != "off":
                return out
        except (OSError, subprocess.SubprocessError):
            pass
    env = os.environ.get("GOCACHE")
    if env and env != "off":
        return env
    if DARWIN:
        return os.path.join(HOME, "Library", "Caches", "go-build")
    return os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.join(HOME, ".cache"), "go-build")


def entries(root):
    """[(mtime, bytes, path)] for every entry file of the cache."""
    out = []
    try:
        subs = os.listdir(root)
    except OSError:
        return out
    for d in subs:
        if not ENTRY.match(d):
            continue
        dp = os.path.join(root, d)
        try:
            names = os.listdir(dp)
        except OSError:
            continue
        for n in names:
            if not FILE.match(n):
                continue
            p = os.path.join(dp, n)
            try:
                st = os.lstat(p)
            except OSError:
                continue
            if not os.path.isfile(p) or os.path.islink(p):
                continue
            out.append((st.st_mtime, st.st_blocks * 512, p))
    return out


def plan(root, now):
    """(removals [(bytes, why, path)], total bytes before, kept bytes after)."""
    age = knob("FLEET_GOCACHE_MAX_AGE_HOURS", 24, 2) * 3600
    cap = int(knob("FLEET_GOCACHE_MAX_GB", 8, 0) * (1 << 30))
    ents = entries(root)
    total = sum(e[1] for e in ents)
    gone, keep = [], []
    for e in ents:
        (gone if now - e[0] > age else keep).append(e)
    rm = [(b, "age", p) for _, b, p in gone]
    size = sum(e[1] for e in keep)
    if cap > 0 and size > cap:
        keep.sort()
        for m, b, p in keep:
            if size <= cap or now - m < FLOOR_SECS:
                break
            rm.append((b, "size", p))
            size -= b
    return rm, total, size


def say(line, log):
    if not log:
        print(line)
        return
    with open(log, "a") as f:
        f.write(line + "\n")


def main(argv):
    if argv[:1] not in (["--plan"], ["--run"]):
        print("usage: fleet-gocache-cap.py --plan | --run [--log FILE]", file=sys.stderr)
        return 2
    log = argv[argv.index("--log") + 1] if "--log" in argv[:-1] else None
    root = gocache()
    if not os.path.isdir(root):
        return 0
    if argv[0] == "--plan":
        for b, why, p in plan(root, time.time())[0]:
            print("%d\t%s\t%s" % (b, why, p))
        return 0
    gdir = os.path.join(os.environ.get("FLEET_CONF_DIR") or os.path.join(HOME, ".config", "claude-fleet"), "diskguard")
    os.makedirs(gdir, exist_ok=True)
    lk = open(os.path.join(gdir, "gocache-cap.lock"), "a")
    try:
        fcntl.flock(lk, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        return 0
    now = time.time()
    rm, total, _ = plan(root, now)
    n, freed, by = 0, 0, {"age": 0, "size": 0}
    for b, why, p in rm:
        try:
            os.unlink(p)
        except OSError:
            continue
        n += 1
        freed += b
        by[why] += 1
    if not n and log:
        try:
            if now - os.stat(log).st_mtime < QUIET_LOG_SECS:
                return 0
        except OSError:
            pass
    say("%s go-build %s: removed %d (age %d, size %d) freed %dM · now %dM" % (
        time.strftime("%Y-%m-%dT%H:%M:%S", time.localtime(now)), root, n, by["age"], by["size"],
        freed >> 20, (total - freed) >> 20), log)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
