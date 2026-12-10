#!/usr/bin/env python3
"""How much disk a tree really holds once APFS clones share blocks.

A fleet worktree is a clone of a base tree (bin/fleet_worktree_clone.py), and a
worktree's node_modules may be a clone of the base checkout's
(fleet-deps-share.sh). `du` counts every clone at its full size, so ten
monorepo worktrees read 6.5 GB when they hold a few hundred MB. APFS keeps,
per file, the bytes NOT shared with any clone: ATTR_CMNEXT_PRIVATESIZE.

The rule — each shared block counted once, at its source:

  inside a linked worktree (a directory whose `.git` is a FILE: what
  `git worktree add` makes) a file counts its private bytes; everywhere else
  (the base checkout, the clone base, the rest of a home) a file counts its
  allocated blocks, as `du` does.

So the base checkout / clone base carries the shared blocks once and every
worktree adds only what it changed. Where private size cannot be read (not
macOS, not APFS, an error) a file counts its allocated blocks: the old `du`
number, never less.

  fleet_disk_private.py tree <dir>   →  "<du bytes> <counted bytes>" (one volume, like du -x)
  fleet_disk_private.py size <path>…          →  "<du bytes> <private bytes> <path>" per path
"""
import ctypes
import ctypes.util
import os
import stat
import struct
import sys

ATTR_CMNEXT_PRIVATESIZE = 0x00000008
FSOPT_NOFOLLOW = 0x00000001
FSOPT_ATTR_CMN_EXTENDED = 0x00000020


class _AttrList(ctypes.Structure):
    _fields_ = [("bitmapcount", ctypes.c_ushort), ("reserved", ctypes.c_uint16),
                ("commonattr", ctypes.c_uint32), ("volattr", ctypes.c_uint32),
                ("dirattr", ctypes.c_uint32), ("fileattr", ctypes.c_uint32),
                ("forkattr", ctypes.c_uint32)]


_GA = None


def _getattrlist():
    global _GA
    if _GA is None:
        _GA = False
        if sys.platform == "darwin" and not os.environ.get("FLEET_DISK_PRIVATE_OFF"):
            try:
                libc = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True)
                f = libc.getattrlist
                f.argtypes = [ctypes.c_char_p, ctypes.POINTER(_AttrList), ctypes.c_void_p,
                              ctypes.c_size_t, ctypes.c_uint32]
                f.restype = ctypes.c_int
                _GA = f
            except (OSError, AttributeError):
                _GA = False
    return _GA


def alloc_bytes(st):
    return getattr(st, "st_blocks", 0) * 512


def private_bytes(path, st=None):
    """The bytes of path no clone shares; its allocated bytes when that cannot be read."""
    if st is None:
        st = os.lstat(path)
    ga = _getattrlist()
    if ga and stat.S_ISREG(st.st_mode):
        al = _AttrList(5, 0, 0, 0, 0, 0, ATTR_CMNEXT_PRIVATESIZE)
        buf = ctypes.create_string_buffer(16)
        if ga(os.fsencode(path), ctypes.byref(al), buf, 16,
              FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW) == 0:
            n, v = struct.unpack("<Iq", buf.raw[:12])
            if n >= 12 and v >= 0:
                return min(v, alloc_bytes(st)) if alloc_bytes(st) else v
    return alloc_bytes(st)


def _is_linked_worktree(d):
    try:
        return stat.S_ISREG(os.lstat(os.path.join(d, ".git")).st_mode)
    except OSError:
        return False


def tree(root, xdev=True, budget=None):
    """(du bytes, counted bytes) of everything under root — see the module doc.
    None when budget seconds pass first."""
    import time
    deadline = time.time() + budget if budget else None
    try:
        rst = os.lstat(root)
    except OSError:
        return 0, 0
    dev = rst.st_dev
    du = counted = alloc_bytes(rst)  # du counts the directory itself too
    seen = set()  # hard links count once, as du does
    stack = [(root, _is_linked_worktree(root))]
    while stack:
        if deadline and time.time() > deadline:
            return None
        d, in_wt = stack.pop()
        try:
            it = os.scandir(d)
        except OSError:
            continue
        with it:
            for e in it:
                try:
                    st = e.stat(follow_symlinks=False)
                except OSError:
                    continue
                if xdev and st.st_dev != dev:
                    continue
                if stat.S_ISDIR(st.st_mode):
                    a = alloc_bytes(st)
                    du += a
                    counted += a
                    stack.append((e.path, in_wt or _is_linked_worktree(e.path)))
                    continue
                if st.st_nlink > 1:
                    k = (st.st_dev, st.st_ino)
                    if k in seen:
                        continue
                    seen.add(k)
                a = alloc_bytes(st)
                du += a
                counted += private_bytes(e.path, st) if in_wt else a
    return du, counted


def main(argv):
    if len(argv) < 2 or argv[1] in ("-h", "--help"):
        sys.stdout.write(__doc__)
        return 0
    if argv[1] == "tree" and len(argv) >= 3:
        r = tree(argv[2])
        print(*(r or (0, 0)))
        return 0
    if argv[1] == "size" and len(argv) >= 3:
        for p in argv[2:]:
            if os.path.isdir(p) and not os.path.islink(p):
                du = pr = 0
                for r, _ds, fs in os.walk(p):
                    for f in fs:
                        fp = os.path.join(r, f)
                        try:
                            st = os.lstat(fp)
                        except OSError:
                            continue
                        du += alloc_bytes(st)
                        pr += private_bytes(fp, st)
            else:
                st = os.lstat(p)
                du, pr = alloc_bytes(st), private_bytes(p, st)
            print(du, pr, p)
        return 0
    sys.stderr.write("usage: fleet_disk_private.py tree <dir> | size <path>…\n")
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
