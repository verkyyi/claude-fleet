#!/usr/bin/env python3
"""A new fleet worktree as an APFS clone of a fleet-owned base tree.

A worktree of a big repo is a full checkout: ~650 MB for a 27k-file monorepo,
written again for every session. On APFS a file can be CLONED (clonefile(2)):
the copy shares the original's blocks until one of them is written, so a
worktree cloned from a tree of the same commit costs almost no disk and no
write. This module makes that the way a worktree's files arrive, and changes
nothing a session can see: the result is the same checkout `git worktree add`
makes — same HEAD, same index content, clean `git status`, nothing ignored.

The base (one per main checkout, per login — it lives beside the worktrees):

  <root>/.fleet-clonebase/<basename main>-<hash>/
      tree/    the files of one commit, tracked files only (no .git)
      index    its git index (GIT_INDEX_FILE), written by read-tree
      commit   the commit tree/ holds (written last; absent = being rebuilt)
      lock     flock: exclusive while refreshing, shared while cloning

  `base-refresh` brings it to a ref (origin/<base branch>) with read-tree, so
  only the files that changed are rewritten. Nobody else writes it: it is not a
  git worktree (it never shows in `git worktree list`) and not a session's cwd.

  `fill` (a worktree made with --no-checkout, HEAD already the wanted commit):
    1. clone base/tree into the worktree (clonefile on each top-level entry —
       a directory clones whole; an entry already there is left alone);
    2. copy base/index into the worktree's index, with each entry's stat data
       rewritten to its clone's — but only when the base file still matches its
       index entry (ctime, mtime, inode, size, mode) AND the clone kept its
       mtime and size; any other entry is smudged so git looks at the file;
    3. `git update-index --refresh` (hashes only the smudged entries), then
       `git reset --hard` — the index (the base commit) goes to HEAD, rewriting
       only the files that differ — and `git clean -ffdx`.
  Without step 2 git would hash all 27k files (16 s measured; a plain checkout
  is 11 s). Correctness never rests on the base being right: a base file that
  changed is a smudged entry, a missing one is restored by the reset, a stray
  one is removed by the clean.

Exit codes of `fill`: 0 cloned · 3 not applicable here (no base, not APFS, no
clonefile, sparse checkout, a lock held) — nothing was written · 1 failed after
writing — the cloned paths were taken back out; the caller takes the plain
road. One line on stdout says which and why.
"""
import ctypes
import ctypes.util
import fcntl
import hashlib
import os
import stat
import struct
import subprocess
import sys
import time

NA = 3
ENTRY_FIXED = 62  # 10 x u32 stat fields + 20-byte oid + u16 flags (sha1)


def _out(*words):
    sys.stdout.write(" ".join(str(w) for w in words) + "\n")
    sys.stdout.flush()


def git(cwd, *args, env=None, timeout=900, check=True, inp=None):
    e = dict(os.environ)
    # a caller's GIT_DIR / GIT_WORK_TREE / GIT_INDEX_FILE would aim every
    # command at someone else's tree
    for k in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR"):
        e.pop(k, None)
    if env:
        e.update(env)
    r = subprocess.run(["git", *args], cwd=cwd, env=e, input=inp,
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)
    if check and r.returncode != 0:
        raise RuntimeError("git %s: %s" % (" ".join(args[:3]),
                                           r.stderr.decode("utf-8", "replace").strip()[:300]))
    return r


def common_dir(main):
    return git(main, "rev-parse", "--path-format=absolute", "--git-common-dir").stdout.decode().strip()


def base_dir(main, root):
    rp = os.path.realpath(main)
    h = hashlib.sha1(rp.encode()).hexdigest()[:10]
    return os.path.join(root, ".fleet-clonebase", "%s-%s" % (os.path.basename(rp), h))


# ---- clonefile -------------------------------------------------------------
_CLONE = None


def _clonefile():
    global _CLONE
    if _CLONE is None:
        _CLONE = False
        if sys.platform == "darwin":
            try:
                libc = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True)
                f = libc.clonefile
                f.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint32]
                f.restype = ctypes.c_int
                _CLONE = f
            except (OSError, AttributeError):
                _CLONE = False
    return _CLONE


def _fake_clone(src, dst):
    """FLEET_CLONE_FAKE=copy (selftest seam): a copy that keeps mtime, the part of
    a clone the index rewrite relies on — so a filesystem without clonefile still
    tests every other step. =fail: the second call fails (the undo road)."""
    import shutil
    global _FAKE_N
    _FAKE_N += 1
    if os.environ.get("FLEET_CLONE_FAKE") == "fail" and _FAKE_N >= 2:
        raise OSError(5, "fake clone failure", src)
    if os.path.islink(src):
        os.symlink(os.readlink(src), dst)
        st = os.lstat(src)
        if os.utime in os.supports_follow_symlinks:
            os.utime(dst, ns=(st.st_atime_ns, st.st_mtime_ns), follow_symlinks=False)
    elif os.path.isdir(src):
        shutil.copytree(src, dst, symlinks=True)
    else:
        shutil.copy2(src, dst)


_FAKE_N = 0


def clone(src, dst):
    if os.environ.get("FLEET_CLONE_FAKE"):
        return _fake_clone(src, dst)
    f = _clonefile()
    if not f:
        raise OSError(45, "clonefile unavailable", src)  # ENOTSUP
    if f(os.fsencode(src), os.fsencode(dst), 1) != 0:  # CLONE_NOFOLLOW
        e = ctypes.get_errno()
        raise OSError(e, os.strerror(e), src)


def clone_tree(src, dst, made):
    """Clone every entry of src into dst that dst lacks; recurse into a directory
    both have. Appends each path it made to `made`."""
    for name in sorted(os.listdir(src)):
        sp, dp = os.path.join(src, name), os.path.join(dst, name)
        if not os.path.lexists(dp):
            clone(sp, dp)
            made.append(dp)
        elif (os.path.isdir(dp) and not os.path.islink(dp)
              and os.path.isdir(sp) and not os.path.islink(sp)):
            clone_tree(sp, dp, made)


# ---- the index -------------------------------------------------------------
def _u32(v):
    return int(v) & 0xFFFFFFFF


def parse_index(data, hlen):
    """(version, [(offset, fields, path)], end_of_entries) of an index v2/v3.
    fields = the 10 stat words. Raises ValueError for anything else."""
    if data[:4] != b"DIRC":
        raise ValueError("not an index")
    ver, n = struct.unpack(">II", data[4:12])
    if ver not in (2, 3):
        raise ValueError("index v%d" % ver)
    off, out = 12, []
    fixed = 40 + hlen + 2
    for _ in range(n):
        f = struct.unpack(">10I", data[off:off + 40])
        flags = struct.unpack(">H", data[off + 40 + hlen:off + fixed])[0]
        p = off + fixed
        if flags & 0x4000:
            if ver < 3:
                raise ValueError("extended flag in v2")
            p += 2
        end = data.index(b"\0", p)
        path = data[p:end]
        elen = end - off
        nxt = off + ((elen + 8) // 8) * 8  # 1..8 NULs, entry padded to 8
        out.append((off, f, path, flags))
        off = nxt
    # extensions: refuse the ones that change what an entry means
    p = off
    while p + 8 <= len(data) - hlen:
        sig = data[p:p + 4]
        size = struct.unpack(">I", data[p + 4:p + 8])[0]
        if sig in (b"link", b"sdir"):
            raise ValueError("index extension %s" % sig.decode("ascii", "replace"))
        p += 8 + size
    return ver, out, off


def _stat_words(st):
    return (_u32(st.st_ctime_ns // 1000000000), _u32(st.st_ctime_ns % 1000000000),
            _u32(st.st_mtime_ns // 1000000000), _u32(st.st_mtime_ns % 1000000000),
            _u32(st.st_dev), _u32(st.st_ino))


def _git_mode(st):
    m = st.st_mode
    if stat.S_ISLNK(m):
        return 0o120000
    if stat.S_ISREG(m):
        return 0o100755 if m & 0o100 else 0o100644
    return None


def matches(f, st):
    """A base file still is what its index entry describes."""
    ct_s, ct_n, mt_s, mt_n, dev, ino = _stat_words(st)
    return (f[0] == ct_s and f[1] == ct_n and f[2] == mt_s and f[3] == mt_n
            and f[5] == ino and f[9] == _u32(st.st_size) and f[6] == _git_mode(st))


def rewrite_index(data, hlen, entries, base_tree, wt, verified):
    """The base index with each entry's stat data taken from the worktree's
    clone, or smudged. Returns (bytes, n_clean, n_smudged)."""
    buf = bytearray(data)
    clean = smudged = 0
    for off, f, path, _flags in entries:
        if f[6] == 0o160000:  # a gitlink: its stat words mean nothing
            continue
        ok = False
        if verified.get(off):
            try:
                st = os.lstat(os.path.join(wt, os.fsdecode(path)))
                ct_s, ct_n, mt_s, mt_n, dev, ino = _stat_words(st)
                ok = (mt_s == f[2] and mt_n == f[3] and _u32(st.st_size) == f[9]
                      and _git_mode(st) == f[6])
            except OSError:
                ok = False
        if ok:
            struct.pack_into(">10I", buf, off, ct_s, ct_n, mt_s, mt_n, dev, ino,
                             f[6], _u32(st.st_uid), _u32(st.st_gid), _u32(st.st_size))
            clean += 1
        else:
            # smudged: mtime 0 and size 0 never match a real file, so git looks
            struct.pack_into(">4I", buf, off, 0, 0, 0, 0)
            struct.pack_into(">I", buf, off + 36, 0)
            smudged += 1
    body = bytes(buf[:-hlen])
    if data[-hlen:] == b"\0" * hlen:  # index.skipHash
        trailer = b"\0" * hlen
    else:
        trailer = (hashlib.sha1 if hlen == 20 else hashlib.sha256)(body).digest()
    return body + trailer, clean, smudged


def write_index(path, data):
    lock = path + ".lock"
    fd = os.open(lock, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
        os.rename(lock, path)
    except BaseException:
        try:
            os.unlink(lock)
        except OSError:
            pass
        raise


def _hash_len(main):
    r = git(main, "rev-parse", "--show-object-format", check=False)
    fmt = r.stdout.decode().strip() if r.returncode == 0 else "sha1"
    return 32 if fmt == "sha256" else 20


def _sparse(cwd):
    r = git(cwd, "config", "--bool", "core.sparseCheckout", check=False)
    return r.stdout.decode().strip() == "true"


def _lock(path, mode, wait):
    fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o644)
    deadline = time.time() + wait
    while True:
        try:
            fcntl.flock(fd, mode | fcntl.LOCK_NB)
            return fd
        except BlockingIOError:
            if time.time() >= deadline:
                os.close(fd)
                return None
            time.sleep(0.1)


# ---- base-refresh ----------------------------------------------------------
BASE_CFG = ["-c", "index.version=2", "-c", "core.splitIndex=false",
            "-c", "core.untrackedCache=false", "-c", "core.fsmonitor=false",
            "-c", "index.skipHash=false"]


def _can_clone():
    return bool(os.environ.get("FLEET_CLONE_FAKE")) or bool(_clonefile())


def base_refresh(main, root, ref):
    if not _can_clone():
        _out("skip", "no clonefile here")
        return NA
    if _sparse(main):
        _out("skip", "sparse checkout")
        return NA
    commit = ""
    for one in [x for x in ref.split(",") if x]:  # the first that resolves
        r = git(main, "rev-parse", "--verify", "-q", one + "^{commit}", check=False)
        if r.returncode == 0:
            commit = r.stdout.decode().strip()
            break
    if not commit:
        _out("skip", "no", ref)
        return NA
    bd = base_dir(main, root)
    os.makedirs(bd, exist_ok=True)
    lk = _lock(os.path.join(bd, "lock"), fcntl.LOCK_EX, 0)
    if lk is None:
        _out("skip", "busy")
        return 0
    try:
        cfile, tree = os.path.join(bd, "commit"), os.path.join(bd, "tree")
        try:
            have = open(cfile).read().strip()
        except OSError:
            have = ""
        if have == commit and os.path.isdir(tree):
            _out("fresh", commit[:12])
            return 0
        t0 = time.time()
        try:
            os.unlink(cfile)
        except OSError:
            pass
        os.makedirs(tree, exist_ok=True)
        env = {"GIT_DIR": common_dir(main), "GIT_WORK_TREE": tree,
               "GIT_INDEX_FILE": os.path.join(bd, "index")}
        git(tree, *BASE_CFG, "read-tree", "--reset", "-u", commit, env=env)
        # past the racy second, so the refresh below records clean entries
        time.sleep(max(0.0, 1.1 - (time.time() - t0)))
        git(tree, *BASE_CFG, "update-index", "-q", "--refresh", env=env, check=False)
        dirty = git(tree, *BASE_CFG, "diff-files", "--name-only", "-z", env=env, check=False).stdout
        if dirty:
            git(tree, *BASE_CFG, "checkout-index", "-f", "-z", "--stdin", env=env, inp=dirty)
        git(tree, *BASE_CFG, "clean", "-ffdxq", env=env, check=False)
        with open(cfile + ".tmp", "w") as fh:
            fh.write(commit + "\n")
        os.rename(cfile + ".tmp", cfile)
        _out("refreshed", (have or "-")[:12], "->", commit[:12], "%.1fs" % (time.time() - t0))
        return 0
    finally:
        os.close(lk)


# ---- fill ------------------------------------------------------------------
def fill(main, root, wt):
    t0 = time.time()
    if not _can_clone():
        _out("plain", "no clonefile here")
        return NA
    bd = base_dir(main, root)
    tree, bindex, cfile = (os.path.join(bd, n) for n in ("tree", "index", "commit"))
    if not os.path.isdir(tree):
        _out("plain", "no base yet")
        return NA
    if _sparse(wt):
        _out("plain", "sparse checkout")
        return NA
    if os.stat(tree).st_dev != os.stat(wt).st_dev:
        _out("plain", "base on another volume")
        return NA
    idx = git(wt, "rev-parse", "--path-format=absolute", "--git-path", "index").stdout.decode().strip()
    # a refresh holds the lock exclusively for its whole run: wait it out a little
    lk = _lock(os.path.join(bd, "lock"), fcntl.LOCK_SH, int(os.environ.get("FLEET_WORKTREE_CLONE_WAIT", "5")))
    if lk is None:
        _out("plain", "base busy (a refresh is running)")
        return NA
    made = []
    try:
        if not (os.path.isfile(cfile) and os.path.isfile(bindex)):
            _out("plain", "no base yet")
            return NA
        try:
            base_commit = open(cfile).read().strip()
            data = open(bindex, "rb").read()
            hlen = _hash_len(main)
            _ver, entries, _end = parse_index(data, hlen)
        except (OSError, ValueError, RuntimeError) as e:
            _out("plain", "base index:", e)
            return NA
        verified = {}
        for off, f, path, _flags in entries:
            if f[6] == 0o160000:
                continue
            try:
                verified[off] = matches(f, os.lstat(os.path.join(tree, os.fsdecode(path))))
            except OSError:
                verified[off] = False
        try:
            clone_tree(tree, wt, made)
        except OSError as e:
            undo(made)
            if not made and e.errno in (18, 45, 1):  # EXDEV ENOTSUP EPERM
                _out("plain", "clone refused:", e.strerror)
                return NA
            _out("failed", "clone:", e)
            return 1
        try:
            new, clean, smudged = rewrite_index(data, hlen, entries, tree, wt, verified)
            write_index(idx, new)
        except (OSError, ValueError) as e:
            undo(made)
            _out("failed", "index:", e)
            return 1
    finally:
        os.close(lk)
    try:
        if smudged:
            git(wt, "update-index", "-q", "--refresh", check=False)
        git(wt, "reset", "-q", "--hard")
        git(wt, "clean", "-ffdxq")
    except (RuntimeError, subprocess.TimeoutExpired) as e:
        undo(made)
        _out("failed", "reset:", e)
        return 1
    _out("clone", "base", base_commit[:12], "entries", len(entries), "clean", clean,
         "smudged", smudged, "%.1fs" % (time.time() - t0))
    return 0


def undo(made):
    import shutil
    for p in reversed(made):
        try:
            if os.path.isdir(p) and not os.path.islink(p):
                shutil.rmtree(p)
            else:
                os.unlink(p)
        except OSError:
            pass


def main(argv):
    if len(argv) < 2 or argv[1] in ("-h", "--help"):
        sys.stdout.write(__doc__)
        return 0
    cmd, a = argv[1], argv[2:]
    if cmd == "fill" and len(a) == 3:
        return fill(*a)
    if cmd == "base-refresh" and len(a) == 3:
        return base_refresh(*a)
    if cmd == "base-path" and len(a) == 2:
        _out(base_dir(*a))
        return 0
    sys.stderr.write("usage: fleet_worktree_clone.py fill <main> <root> <wt> | "
                     "base-refresh <main> <root> <ref[,ref…]> | base-path <main> <root>\n")
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
