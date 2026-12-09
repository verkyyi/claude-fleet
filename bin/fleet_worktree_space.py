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

  stale_lock(wt, cwds)     a worktree lock whose owner is gone: `claude agent …
                           (pid N …)` with N dead (or no longer a claude); a
                           `T<n> …` note whose hub record is closed; git's own
                           `added with --lock` (no owner named) once nothing runs
                           inside and nothing was written for LOCK_IDLE. Any other
                           reason is a person's and is never touched.
  unlock_stale(mains, …)   `git worktree unlock` every stale lock of those repos
                           (worktree-autoclean.sh, before its pass decides).
  archive(wt, dest)        save what a long-abandoned scratch holds before it is
                           dropped (worktree-autoclean.sh, FLEET_SCRATCH_ARCHIVE_AFTER):
                           its uncommitted changes and untracked files as one
                           binary patch against HEAD, its commits no remote has as
                           a git bundle, its ignored files that are not build
                           output as a tar (refused over ARCHIVE_IGNORED_MAX), and
                           meta.json saying how to put it back. Every part is
                           verified before the caller may drop anything.
  transition_stale(conf)   free a fleet TRANSITION lock (`rotating/<wt>.transfer-lock`,
                           fleet_transition_lock_take's mkdir) whose owner died:
                           only the `pid` file inside, that pid gone, the lock
                           older than TRANSITION_MIN_AGE. One with a `request`
                           (an unknown completion kept for recovery, #4775) or
                           anything else inside, or a live (or recycled) pid, is
                           never touched. A held lock keeps the worktree from every
                           reaper («transition retained») and every mover.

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


import re as _re
AGENT_LOCK = _re.compile(r"^claude agent \S+ \(pid (\d+)")
TASK_LOCK = _re.compile(r"^(T[1-9][0-9]*)\b")


def lock_reason(wt):
    """The lock's reason text, None when the worktree is not locked."""
    gd = (git(wt, "rev-parse", "--absolute-git-dir") or "").strip()
    p = os.path.join(gd, "locked") if gd else ""
    if not p or not os.path.lexists(p):
        return None
    try:
        with open(p, errors="replace") as f:
            return f.read().strip()
    except OSError:
        return ""


def pid_alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True         # another login's process: alive, and not ours to judge
    except OSError:
        return True
    try:
        p = subprocess.run(["ps", "-o", "command=", "-p", str(pid)], capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return True
    cmd = p.stdout.strip()
    return not cmd or "claude" in cmd.lower()    # a recycled pid that is not a claude: the owner is gone


def task_closed(task):
    """0 closed · 1 open · 3 unknown — fleet_task_closed's contract (its seam too)."""
    lib = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fleet-lib.sh")
    try:
        p = subprocess.run(["bash", "-c", '. "$1" >/dev/null 2>&1 && fleet_task_closed "$2" >/dev/null', "lock", lib, task],
                           capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL)
    except (OSError, subprocess.SubprocessError):
        return 3
    return p.returncode if p.returncode in (0, 1) else 3


def lock_idle():
    try:
        return max(3600, int(os.environ.get("FLEET_WORKTREE_LOCK_IDLE", "") or 259200))
    except ValueError:
        return 259200


def stale_lock(wt, cwds, now=None):
    """(stale, why) of a locked worktree — see the module doc."""
    import time
    why = lock_reason(wt)
    if why is None:
        return False, "not-locked"
    m = AGENT_LOCK.match(why)
    if m:
        pid = int(m.group(1))
        return (False, "agent pid %d alive" % pid) if pid_alive(pid) else (True, "agent pid %d gone" % pid)
    m = TASK_LOCK.match(why)
    if m:
        rc = task_closed(m.group(1))
        return (True, "task %s closed" % m.group(1)) if rc == 0 else (False, "task %s %s" % (m.group(1), "open" if rc == 1 else "unknown"))
    if why in ("", "added with --lock"):
        if holder_inside(wt, cwds):
            return False, "ownerless, in use"
        age = (time.time() if now is None else now) - last_write(wt, [])
        if age < lock_idle():
            return False, "ownerless, written %dh ago" % (age // 3600)
        return True, "ownerless, idle %dh, nothing inside" % (age // 3600)
    return False, "a person's lock"


def locked_worktrees(main):
    out, wt = [], None
    for line in (git(main, "worktree", "list", "--porcelain") or "").splitlines():
        if line.startswith("worktree "):
            wt = line[9:]
        elif line.startswith("locked") and wt and os.path.isdir(wt):
            out.append(wt)
    return out


def unlock_stale(mains, dry=False):
    """[(wt, unlocked, why)] over every locked worktree of mains."""
    cwds = cwd_scan()
    out = []
    for main in mains:
        for wt in locked_worktrees(main):
            stale, why = stale_lock(wt, cwds)
            if stale and not dry:
                if git(main, "worktree", "unlock", wt) is None:
                    out.append((wt, False, why + " — unlock failed"))
                    continue
            out.append((wt, stale, why))
    return out


# what archive() will tar of a worktree's ignored files that are not build output;
# more than this and the worktree is kept (a person decides what such data is)
ARCHIVE_IGNORED_MAX = 256 * 1024 * 1024


def _tree_bytes(p):
    if os.path.islink(p) or not os.path.isdir(p):
        try:
            return os.lstat(p).st_size
        except OSError:
            return 0
    n = 0
    for root, _dirs, files in os.walk(p):
        for f in files:
            try:
                n += os.lstat(os.path.join(root, f)).st_size
            except OSError:
                pass
    return n


def archive(wt, dest, now=None):
    """(ok, why, info) — save wt's unsaved work into the new directory dest.

    uncommitted.patch  every change against HEAD, untracked files included, as
                       one `git diff --binary` (through a throwaway index, so the
                       worktree's own index is not touched): `git apply` puts it
                       back on HEAD.
    commits.bundle     HEAD's commits no remote-tracking ref has (`git bundle
                       verify`ed): `git fetch commits.bundle HEAD:<branch>`.
    ignored.tar.gz     ignored files that are not REGEN build output (.env, a
                       local db …), at most ARCHIVE_IGNORED_MAX bytes — more and
                       nothing is archived (ok False).
    meta.json          worktree, branch, head, when, and the lines above.
    Nothing is dropped here; the caller drops only on ok, and a refused or
    failed archive leaves no directory behind (the next pass tries afresh)."""
    made = not os.path.exists(dest)
    r = _archive(wt, dest, now)
    if not r[0] and made and os.path.isdir(dest):
        import shutil
        shutil.rmtree(dest, ignore_errors=True)
    return r


def _archive(wt, dest, now=None):
    import json
    import tempfile
    import time
    wt = str(wt)
    st = status(wt)
    if st is None:
        return False, "unreadable", {}
    changes, ignored = st
    keep = [r for r in ignored if not regenerable(r)]
    big = sum(_tree_bytes(os.path.join(wt, r.rstrip("/"))) for r in keep)
    if big > ARCHIVE_IGNORED_MAX:
        return False, "ignored files %dMB > %dMB" % (big >> 20, ARCHIVE_IGNORED_MAX >> 20), {}
    head = (git(wt, "rev-parse", "HEAD") or "").strip()
    if not head:
        return False, "no HEAD", {}
    branch = (git(wt, "symbolic-ref", "-q", "--short", "HEAD") or "").strip()
    try:
        os.makedirs(dest, mode=0o700)
    except OSError as e:
        return False, "cannot make %s: %s" % (dest, e), {}
    info = {"worktree": wt, "branch": branch, "head": head,
            "at": int(time.time() if now is None else now), "parts": []}
    env = dict(os.environ, GIT_OPTIONAL_LOCKS="0")

    def run(args, **kw):
        return subprocess.run(["git", "-C", wt] + args, capture_output=True, timeout=600,
                              stdin=subprocess.DEVNULL, **kw)
    if changes:
        fd, idx = tempfile.mkstemp(prefix="fleet-archive-index.")
        os.close(fd)
        os.unlink(idx)
        e2 = dict(env, GIT_INDEX_FILE=idx)
        try:
            ok = run(["read-tree", "HEAD"], env=e2).returncode == 0 and run(["add", "-A"], env=e2).returncode == 0
            d = run(["diff", "--cached", "--binary", "HEAD"], env=e2) if ok else None
        finally:
            try:
                os.unlink(idx)
            except OSError:
                pass
        if d is None or d.returncode != 0 or not d.stdout:
            return False, "could not write the patch", info
        with open(os.path.join(dest, "uncommitted.patch"), "wb") as f:
            f.write(d.stdout)
        info["parts"].append("uncommitted.patch: git -C <worktree> apply uncommitted.patch (on %s)" % head[:12])
    ahead = (git(wt, "rev-list", "--count", "HEAD", "--not", "--remotes") or "").strip()
    if ahead not in ("", "0"):
        b = os.path.join(dest, "commits.bundle")
        r = run(["bundle", "create", b, "HEAD", "--not", "--remotes"], env=env)
        if r.returncode != 0 or run(["bundle", "verify", b], env=env).returncode != 0:
            return False, "could not write a verified bundle", info
        info["parts"].append("commits.bundle (%s commit(s)): git fetch commits.bundle HEAD:%s"
                             % (ahead, branch or "restored"))
    if keep:
        t = os.path.join(dest, "ignored.tar.gz")
        p = subprocess.run(["tar", "-czf", t, "-C", wt, "--"] + [r.rstrip("/") for r in keep],
                           capture_output=True, timeout=600, stdin=subprocess.DEVNULL)
        if p.returncode != 0:
            return False, "could not tar the ignored files", info
        info["parts"].append("ignored.tar.gz: tar -xzf ignored.tar.gz -C <worktree>")
    with open(os.path.join(dest, "meta.json"), "w") as f:
        json.dump(info, f, indent=1)
    return True, "archived", info


TRANSITION_MIN_AGE = 600


def _pid_gone(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    except OSError:
        return False        # another login's, or unreadable: alive
    return False


def transition_stale(conf_dir, dry=False, now=None):
    """[(lock, freed, why)] over $conf_dir/rotating/*.transfer-lock — see the module doc."""
    import shutil
    import time
    now = time.time() if now is None else now
    d = os.path.join(conf_dir, "rotating")
    try:
        names = sorted(os.listdir(d))
    except OSError:
        return []
    out = []
    for n in names:
        lock = os.path.join(d, n)
        if not n.endswith(".transfer-lock") or os.path.islink(lock) or not os.path.isdir(lock):
            continue
        try:
            inside = set(os.listdir(lock))
            age = now - os.lstat(lock).st_mtime
        except OSError:
            continue
        if "request" in inside:
            out.append((lock, False, "a kept request — recovery's, not ours"))
            continue
        if inside - {"pid"}:
            out.append((lock, False, "holds %s" % ",".join(sorted(inside - {"pid"}))))
            continue
        if age < TRANSITION_MIN_AGE:
            out.append((lock, False, "taken %ds ago" % age))
            continue
        try:
            with open(os.path.join(lock, "pid")) as f:
                pid = int(f.read().strip() or "0")
        except (OSError, ValueError):
            pid = 0
        if pid > 0 and not _pid_gone(pid):
            out.append((lock, False, "owner pid %d alive" % pid))
            continue
        why = ("owner pid %d gone" % pid if pid > 0 else "no owner recorded") + ", %dh old" % (age // 3600)
        if dry:
            out.append((lock, True, why))
            continue
        # one rename takes it out of every taker's way; then the dir goes
        tomb = "%s.stale-%d-%d" % (lock, pid, int(now))
        try:
            os.rename(lock, tomb)
        except OSError as e:
            out.append((lock, False, why + " — could not free: %s" % e))
            continue
        shutil.rmtree(tomb, ignore_errors=True)
        out.append((lock, True, why))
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


if __name__ == "__main__" and len(sys.argv) > 1 and sys.argv[1] == "archive":
    # fleet_worktree_space.py archive <worktree> <dest dir> — prints the dest on success
    if len(sys.argv) != 4:
        sys.stderr.write("usage: fleet_worktree_space.py archive <worktree> <dest>\n")
        sys.exit(2)
    _ok, _why, _info = archive(sys.argv[2], sys.argv[3])
    print(sys.argv[3] if _ok else _why)
    sys.exit(0 if _ok else 1)

if __name__ == "__main__" and len(sys.argv) > 1 and sys.argv[1] == "transition-stale":
    # fleet_worktree_space.py transition-stale [--dry-run] <FLEET_CONF_DIR> — one line a lock
    _dry = "--dry-run" in sys.argv[2:]
    _cd = [a for a in sys.argv[2:] if a != "--dry-run"]
    for _l, _done, _why in transition_stale(_cd[0] if _cd else "", _dry):
        print("%s %s (%s)" % ("FREE" if _done and not _dry else "would-free" if _done else "HELD", os.path.basename(_l), _why))
    sys.exit(0)

if __name__ == "__main__" and len(sys.argv) > 1 and sys.argv[1] == "unlock-stale":
    # fleet_worktree_space.py unlock-stale [--dry-run] <main>… — one line a locked worktree
    _dry = "--dry-run" in sys.argv[2:]
    for _wt, _done, _why in unlock_stale([m for m in sys.argv[2:] if m != "--dry-run" and os.path.isdir(m)], _dry):
        print("%s %s (%s)" % ("UNLOCK" if _done and not _dry else "would-unlock" if _done else "LOCKED", _wt, _why))
    sys.exit(0)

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
