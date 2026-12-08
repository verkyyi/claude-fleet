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


def git(wt, *args, timeout=60):
    try:
        # no optional locks: a status must not rewrite the index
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


if __name__ == "__main__":
    # fleet_worktree_space.py check <wt> — the verdict, for a person or a test
    if len(sys.argv) == 3 and sys.argv[1] == "check":
        ok, why, info = release_check(sys.argv[2], cwd_scan())
        print(why, info.get("branch", ""), info.get("head", ""))
        sys.exit(0 if ok else 1)
    sys.stderr.write("usage: fleet_worktree_space.py check <worktree>\n")
    sys.exit(2)
