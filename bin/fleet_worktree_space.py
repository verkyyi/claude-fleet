#!/usr/bin/env python3
"""What a fleet worktree may give back without losing anyone's work.

One place for the questions the disk-space rails ask of a worktree:

  release_check(wt, cwds)  may the whole worktree go (its branch kept, a wake
                           makes it again at the same path)? Only when it is
                           clean (no tracked change, no untracked file), every
                           ignored file is regenerable build output, every
                           commit of HEAD is on a remote-tracking ref (merged
                           into the base, or its branch pushed), it is not
                           locked and no process has its cwd inside.
  cwd_scan()               one table of every live process's cwd (ours).
  holder_inside(wt, cwds)  a process works inside wt.
  strip(mains, …)          diskguard's first tier (fleet-diskguard.sh space_watch):
                           take the regenerable build output STRIP_DIRS out of
                           every linked worktree of those main checkouts that has
                           no process inside (a live pane's shell included), is not
                           locked and was not written for idle seconds — git's own
                           index / HEAD log, the worktree root and each candidate
                           and its direct entries (an install or a build writes
                           there). A candidate is an IGNORED directory git reports
                           (never a tracked one) whose name is in STRIP_DIRS.
                           Bounded by a time budget, one pass at a time
                           (a lock), one log line a worktree with what it freed.

REGEN_DIRS / REGEN_FILES are the regenerable build output: a worktree whose
ignored files are all of it loses nothing a build or an install cannot make
again. Anything else ignored — an .env, a session's .claude state, a log a
person may want — keeps the worktree.
"""
import fnmatch
import os
from pathlib import Path
import subprocess
import sys

REGEN_DIRS = frozenset("""node_modules dist build .next .nuxt .output .turbo .cache .parcel-cache
.vite .svelte-kit coverage .nyc_output .pytest_cache __pycache__ .mypy_cache .ruff_cache
.tox venv .venv test-results playwright-report .gradle""".split())
REGEN_FILES = ("*.pyc", "*.pyo", ".DS_Store", "*.tsbuildinfo", ".eslintcache")
# what the strip tier takes: the build output a reinstall / rebuild makes again
STRIP_DIRS = frozenset("node_modules dist build .next .turbo".split())


def git(wt, *args, timeout=60):
    try:
        # no optional locks: a status must not rewrite the index (its mtime is
        # one of the writes the strip tier reads)
        p = subprocess.run(["git", "-C", str(wt)] + list(args), capture_output=True, text=True,
                           timeout=timeout, stdin=subprocess.DEVNULL, env=dict(os.environ, GIT_OPTIONAL_LOCKS="0"))
    except (OSError, subprocess.SubprocessError):
        return None
    return p.stdout if p.returncode == 0 else None


def regenerable(rel):
    """A path relative to the worktree (git's porcelain spelling, a trailing /
    for a directory) that is build output: a component is a REGEN_DIRS name, or
    the file's name matches REGEN_FILES."""
    parts = [x for x in rel.rstrip("/").split("/") if x]
    if not parts:
        return False
    if any(x in REGEN_DIRS for x in parts):
        return True
    return not rel.endswith("/") and any(fnmatch.fnmatch(parts[-1], g) for g in REGEN_FILES)


def status(wt):
    """(changes, ignored) of a worktree — porcelain paths, or None when git cannot say.
    Ignored = what an ignore pattern matches (a `node_modules/` as itself, a
    `sub/.next/` under a directory of nothing else), not the collapsed parent."""
    out = git(wt, "status", "--porcelain", "-z", "--ignored=matching", "--untracked-files=normal", timeout=120)
    if out is None:
        return None
    changes, ignored, recs, i = [], [], out.split("\0"), 0
    while i < len(recs):
        rec = recs[i]
        i += 1
        if len(rec) < 4:
            continue
        (ignored if rec[:2] == "!!" else changes).append(rec[3:])
        if rec[0] in "RC":
            i += 1          # a rename / copy carries its source as the next record
    return changes, ignored


def cwd_scan():
    """Every live process's cwd we can read, as a set of real paths. None when
    the machine will not say (then nothing is released: unknown is in use)."""
    out = set()
    proc = Path("/proc")
    if (proc / "self" / "cwd").exists():
        for d in proc.iterdir():
            if d.name.isdigit():
                try:
                    out.add(os.path.realpath(os.readlink(d / "cwd")))
                except OSError:
                    pass
        return out
    try:
        p = subprocess.run(["lsof", "-w", "-n", "-P", "-d", "cwd", "-Fn"], capture_output=True, text=True,
                           timeout=60, stdin=subprocess.DEVNULL)
    except (OSError, subprocess.SubprocessError):
        return None
    if p.returncode not in (0, 1) or not p.stdout:
        return None
    for line in p.stdout.splitlines():
        if line.startswith("n/"):
            out.add(os.path.realpath(line[1:]))
    return out


def holder_inside(wt, cwds):
    if cwds is None:
        return True
    root = os.path.realpath(str(wt))
    return any(c == root or c.startswith(root + os.sep) for c in cwds)


def locked(wt):
    gd = git(wt, "rev-parse", "--absolute-git-dir")
    if gd is None:
        return None
    return os.path.lexists(os.path.join(gd.strip(), "locked"))


def main_checkout(wt):
    """The main checkout a linked worktree belongs to (its common git dir's parent)."""
    cd = git(wt, "rev-parse", "--path-format=absolute", "--git-common-dir")
    if not cd:
        return ""
    cd = Path(cd.strip())
    return str(cd.parent) if cd.name == ".git" and cd.is_dir() else ""


def release_check(wt, cwds):
    """(ok, reason, info). info = {branch, head, main} when the answer came that far."""
    wt = Path(wt)
    if not wt.is_dir():
        return False, "gone", {}
    lk = locked(wt)
    if lk is None:
        return False, "not-a-worktree", {}
    if lk:
        return False, "locked", {}
    main = main_checkout(wt)
    if not main or os.path.realpath(main) == os.path.realpath(str(wt)):
        return False, "not-a-linked-worktree", {}
    st = status(wt)
    if st is None:
        return False, "status-unreadable", {}
    changes, ignored = st
    if changes:
        return False, "dirty", {}
    keep = [p for p in ignored if not regenerable(p)]
    if keep:
        return False, "ignored:" + keep[0], {}
    head = (git(wt, "rev-parse", "HEAD") or "").strip()
    if not head:
        return False, "no-head", {}
    branch = (git(wt, "symbolic-ref", "--quiet", "--short", "HEAD") or "").strip()
    n = git(wt, "rev-list", "--count", "HEAD", "--not", "--remotes")
    if n is None or n.strip() != "0":
        return False, "unpushed", {}
    if holder_inside(wt, cwds):
        return False, "in-use", {}
    return True, "ok", dict(branch=branch, head=head, main=main)


def linked_worktrees(main):
    out, wt, lk = [], None, False
    text = git(main, "worktree", "list", "--porcelain")
    for line in (text or "").splitlines() + [""]:
        if line.startswith("worktree "):
            wt, lk = line[9:], False
        elif line.startswith("locked"):
            lk = True
        elif not line and wt:
            if os.path.realpath(wt) != os.path.realpath(main) and not lk:
                out.append(wt)
            wt = None
    return out


def _mtime(p):
    try:
        return os.lstat(p).st_mtime
    except OSError:
        return 0


def last_write(wt, cands):
    """The newest write the strip tier looks at (see the module doc)."""
    gd = (git(wt, "rev-parse", "--absolute-git-dir") or "").strip()
    ts = [_mtime(wt)]
    if gd:
        ts += [_mtime(os.path.join(gd, "index")), _mtime(os.path.join(gd, "logs", "HEAD"))]
    for c in cands:
        ts.append(_mtime(c))
        if os.path.isdir(c) and not os.path.islink(c):
            try:
                with os.scandir(c) as it:
                    for i, e in enumerate(it):
                        if i >= 2000:
                            break
                        ts.append(_mtime(e.path))
            except OSError:
                pass
    return max(ts)


def strip_scan(wt):
    """(candidates, borrowed link targets) of one worktree: its ignored STRIP_DIRS
    directories, and where each of its ignored links of those names points (a
    borrowed node_modules — fleet-deps-link, or a hand-made one — is a link into
    another checkout; it is never removed and what it points into is never stripped)."""
    st = status(wt)
    if st is None:
        return None, []
    cands, links = [], []
    # a link is a file to git: ignored by a `node_modules` pattern, untracked under
    # a `node_modules/` one — so links are looked for in both lists
    for rel in st[0] + st[1]:
        name = rel.rstrip("/").rsplit("/", 1)[-1]
        if name not in STRIP_DIRS:
            continue
        full = os.path.join(str(wt), rel.rstrip("/"))
        if os.path.islink(full):
            links.append(os.path.realpath(full))
    for rel in st[1]:
        full = os.path.join(str(wt), rel.rstrip("/"))
        if (rel.endswith("/") and rel.rstrip("/").rsplit("/", 1)[-1] in STRIP_DIRS
                and os.path.isdir(full) and not os.path.islink(full)):
            cands.append(full)
    return cands, links


def _free_bytes(p):
    try:
        v = os.statvfs(p)
        return v.f_bavail * v.f_frsize
    except OSError:
        return 0


def strip(mains, idle=21600, budget=600, dry=False, log=print, now=None):
    """The strip tier over every linked worktree of mains: [(wt, verdict, freedMB)]."""
    import shutil
    import time
    now = time.time() if now is None else now
    end = time.monotonic() + budget
    cwds = cwd_scan()
    if cwds is None:
        log("strip: process table unavailable — nothing stripped")
        return []
    out = []
    for main in mains:
        scans = {}
        targets = set()
        for wt in [main] + linked_worktrees(main):
            if time.monotonic() >= end:
                break
            c, links = strip_scan(wt)
            scans[wt] = c
            targets.update(links)
        for wt in linked_worktrees(main):
            if time.monotonic() >= end:
                log("strip: budget %ss spent — the rest waits for the next pass" % budget)
                return out
            if holder_inside(wt, cwds):
                continue
            cands = scans.get(wt)
            if not cands:
                continue
            lent = [c for c in cands if any(t == os.path.realpath(c) or t.startswith(os.path.realpath(c) + os.sep)
                                            for t in targets)]
            cands = [c for c in cands if c not in lent]
            if not cands:
                out.append((wt, "lent", 0))
                continue
            age = now - last_write(wt, cands)
            if age < idle:
                out.append((wt, "recent", 0))
                continue
            if dry:
                out.append((wt, "would-strip " + " ".join(os.path.relpath(c, wt) for c in cands), 0))
                continue
            before = _free_bytes(wt)
            for c in cands:
                if os.path.isdir(c) and not os.path.islink(c):
                    shutil.rmtree(c, ignore_errors=True)
            mb = max(0, (_free_bytes(wt) - before) // (1 << 20))
            rels = " ".join(os.path.relpath(c, wt) for c in cands)
            log("strip %s (idle %dh) %s freed=%dMB" % (wt, age // 3600, rels, mb))
            out.append((wt, "stripped " + rels, mb))
    return out


def _locked_run(lockpath, fn):
    import fcntl
    try:
        os.makedirs(os.path.dirname(lockpath), exist_ok=True)
        fd = os.open(lockpath, os.O_RDWR | os.O_CREAT, 0o600)
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        print("strip: another pass holds %s — skipped" % lockpath)
        return 0
    return fn()


if __name__ == "__main__":
    # fleet_worktree_space.py strip [--idle S] [--budget S] [--dry-run] [--lock F] <main>…
    if len(sys.argv) > 1 and sys.argv[1] == "strip":
        import argparse
        import time as _t
        ap = argparse.ArgumentParser(prog="fleet_worktree_space.py strip")
        ap.add_argument("--idle", type=int, default=21600)
        ap.add_argument("--budget", type=int, default=600)
        ap.add_argument("--dry-run", action="store_true")
        ap.add_argument("--lock", default="")
        ap.add_argument("mains", nargs="*")
        a = ap.parse_args(sys.argv[2:])
        stamp = lambda m: print("%s %s" % (_t.strftime("%Y-%m-%dT%H:%M:%S"), m), flush=True)

        def go():
            rows = strip([m for m in a.mains if os.path.isdir(m)], a.idle, a.budget, a.dry_run, stamp)
            if a.dry_run:
                for wt, v, _mb in rows:
                    print("%s %s" % (wt, v))
            stamp("strip: %d worktree(s) stripped, %dMB freed" % (
                sum(1 for r in rows if r[1].startswith("stripped")), sum(r[2] for r in rows)))
            return 0
        sys.exit(_locked_run(a.lock, go) if a.lock else go())

    # fleet_worktree_space.py check <wt> — the verdict, for a person or a test
    if len(sys.argv) == 3 and sys.argv[1] == "check":
        ok, why, info = release_check(sys.argv[2], cwd_scan())
        print(why, info.get("branch", ""), info.get("head", ""))
        sys.exit(0 if ok else 1)
    sys.stderr.write("usage: fleet_worktree_space.py check <worktree>\n")
    sys.exit(2)
