#!/usr/bin/env python3
"""fleet-pod-update.py — a person's pod moves its runtime in place, from a
container of its own (the updater sidecar, docs/dev/MANAGED-LINUX.md «User pods»).

A person's pod runs as its login (#3757), so an updater inside the `fleet`
container would be the login, and the login would own its runtime. Here the
runtime belongs to a third uid: the `pod-update` container (uid 497, no
capability, read-only root, no token, no home) owns the runtime volume and is
the only writer; `fleet` and `sshd` mount it READ-ONLY. It runs the IMAGE's code
(this file under /opt/claude-fleet/seed/…) and the image's ccquota — never
anything from the volume it writes.

  runtime   <root>/<sha>/, <root>/current, <root>/.prev, the content-addressed
            <root>/tools/<tool>/<sha256>/ — Mac's <root> shape (fleet-node-update.py),
            every link RELATIVE so the volume reads the same wherever it is mounted
  state     <state>/update.json · verified.json · revoked.json · update.log · .pin/ · .fetch/

One tick, in order (each a `result` in update.json, one log line):

  resume    switched → verify; switching / rolling-back → finish the rename
  seed      no `current`: the image's seed, verified like any release (never
            trusted because it is local); a seed newer than the disk (its signed
            seq) is taken too while nothing is under way; a seed cut short
            resumes from what it copied (#5813)
  target    FLEET_POD_UPDATE_TARGET, else the hub's /version?machine=<host> stable
            (the hub: FLEET_POD_UPDATE_HUB — render.py --pod-update-hub, a release
            mirror such as the Shenzhen edge's cache; else FLEET_HUB_INTERNAL_URL,
            else FLEET_HUB_URL. The fetch asks the same one; a mirror's bytes are
            checked against the pinned key like the hub's)
  refused   a release whose signed seq is missing, or below the highest this pod
            ever switched to (`high`): a pod only moves forward. The one way back
            is the doctor's rollback to `.prev`
  failed    fetch / signature / digest / release.json — nothing switched
  switched  verified, staged, `.prev` = old, `current` = new (one rename each). The
            `fleet` container sees `current` move, follows its login and restarts its
            supervisor on it; its sessions stay
  committed the pod's health report (<report>/health.json, written by `fleet`) names
            the new release with no FAIL row its old one lacked
  rolled-back a new FAIL row, or no report on the new release within
            FLEET_POD_UPDATE_VERIFY_WAIT: `current` = old, `.prev` = the rejected one,
            `skip` (retried after FLEET_POD_UPDATE_SKIP_RETRY, doubling per rollback)

Trust: every manifest is checked against the IMAGE's anchor
(FLEET_POD_UPDATE_ANCHOR, /etc/fleet-release.pub) through the manifest's own key
chain (bin/fleet-release-verify.py, the one Python copy of the rule); the updater
never persists a re-pin, so a compromised updater cannot carry one across its own
restart. Revoked key ids it saw only ever grow (<state>/revoked.json).

Integrity: `run` checks `current` against its signed manifest at start and every
FLEET_POD_UPDATE_CHECK_EVERY seconds — every tree file and artifact by digest, the
staged ccquota and tool links by their artifact's digest, nothing extra — and on a
mismatch fetches the same release again and puts each file back (`repaired`).
A full check (or a seed / switch / repair, which digest every byte) leaves
<state>/verified.json: the release and a stat-only print of its tree (size, mtime,
ctime, inode of every entry — tree_print). While `current` is that release and
its print holds, the check reads no file (#5813: a node's cold boot re-hashed every
pod's runtime at once); a full re-read still comes every FLEET_POD_UPDATE_FULL_EVERY
(7 days, +0–25% per pod), and at once on any changed entry.

What it reads from the `fleet` container (<report>, a directory the login
writes): `update-now` (only its mtime: a wake-up, the target still comes from the
hub), `health.json` and `in-use.json`. Every one is opened O_NOFOLLOW|O_NONBLOCK,
regular files only, size-capped — never followed, never blocking.

Usage:
  fleet-pod-update.py run          the container's loop (poll + wake + integrity)
  fleet-pod-update.py tick         one pass
  fleet-pod-update.py check        the integrity check of `current` (exit 1: not whole)
  fleet-pod-update.py status [--json]

Seams (selftests): FLEET_POD_UPDATE_{ROOT,STATE,REPORT,SEED,ANCHOR,CCQUOTA,HUB (also
render.py's handoff, above),TARGET,SETTLE,VERIFY_WAIT,POLL,MIN_GAP,KEEP_SECS,SKIP_RETRY,CHECK_EVERY,FULL_EVERY,FETCH_TIMEOUT}
and FLEET_NODE_UPDATE_PLATFORM.
"""
import errno
import hashlib
import importlib.util
import json
import os
import random
import re
import shutil
import socket
import stat
import subprocess
import sys
import time
from urllib.parse import quote
from urllib.request import urlopen

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)


def _load(name, file):
    spec = importlib.util.spec_from_file_location(name, os.path.join(HERE, file))
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


rv = _load("fleet_release_verify", "fleet-release-verify.py")
try:
    er = _load("fleet_exec_region", "fleet_exec_region.py")
except OSError:  # this file without its sibling (an older image's tree): nothing refused, as before
    er = None

SHA_RE = re.compile(r"^[0-9a-f]{40}$")
PARTIAL_RE = re.compile(r"^[0-9a-f]{40}(\.(seed-)?partial)+$")
HEX64 = re.compile(r"^[0-9a-f]{64}$")
ART_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._+-]{0,127}$")
TMPL_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._+{}-]{0,127}$")   # release.json's artifact templates
VER_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9.+_-]{0,63}$")
TOOLS = ("claude", "codex", "tmux")
# a tool this pod never runs (fleet_exec_region.refused_tools: a Codex-only pod
# starts no Claude, #5944) is never fetched; its tools/bin name links to the
# signed tree's refusal instead, so `claude` there says why — a release without
# that file leaves the name absent
REFUSED_STUB = {"claude": os.path.join("bin", "fleet-claude-refused.sh")}
STAGED = os.path.join(".release", "staged.json")
REPORT_MAX = 64 * 1024
SAY_EVERY = 10      # s: a verify wait's unchanged line is logged at most this often (the loop ticks each second)


def env(k, d=""):
    v = os.environ.get(k)
    return d if v is None or v == "" else v


def env_num(k, d):
    try:
        return float(os.environ.get(k) or d)
    except ValueError:
        return float(d)


def now():
    return time.time()


def iso(t):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t or 0))


class P(object):
    def __init__(self):
        self.root = env("FLEET_POD_UPDATE_ROOT", "/var/lib/fleet-runtime")
        self.state = env("FLEET_POD_UPDATE_STATE", "/var/lib/fleet-pod-update")
        self.report = env("FLEET_POD_UPDATE_REPORT", "/run/fleet-pod-report")
        self.seed = env("FLEET_POD_UPDATE_SEED", "/opt/claude-fleet/seed")
        self.anchor = env("FLEET_POD_UPDATE_ANCHOR", "/etc/fleet-release.pub")
        self.ccquota = env("FLEET_POD_UPDATE_CCQUOTA", "/opt/claude-fleet/seed/current/bin/ccquota")
        self.current = os.path.join(self.root, "current")
        self.prev = os.path.join(self.root, ".prev")
        self.tools = os.path.join(self.root, "tools")
        self.file = os.path.join(self.state, "update.json")
        self.revoked = os.path.join(self.state, "revoked.json")
        self.log = os.path.join(self.state, "update.log")
        self.fetch_cache = os.path.join(self.state, ".fetch")
        self.progress = os.path.join(self.state, "fetch.progress")
        self.verified = os.path.join(self.state, "verified.json")

    def rel(self, sha):
        return os.path.join(self.root, sha)


# ------------------------------------------------------------------ small io --
def read_json(path, default=None):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def write_json(path, obj):
    tmp = "%s.tmp-%d" % (path, os.getpid())
    with open(tmp, "w") as f:
        json.dump(obj, f, indent=1, sort_keys=True)
        f.write("\n")
    os.replace(tmp, path)


def read_untrusted(path, limit=REPORT_MAX):
    """bytes of a file the login may have planted, or None: never a link, never a
    FIFO or device (O_NONBLOCK, then a regular-file check), never past <limit>."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_size > limit:
            return None
        return os.read(fd, limit + 1)[:limit]
    except OSError:
        return None
    finally:
        os.close(fd)


def untrusted_json(path):
    b = read_untrusted(path)
    if b is None:
        return None
    try:
        v = json.loads(b.decode("utf-8", "replace"))
    except ValueError:
        return None
    return v if isinstance(v, dict) else None


def wake_mtime(path):
    """mtime of the wake file — lstat only, a regular file only; never opened."""
    try:
        st = os.lstat(path)
    except OSError:
        return None
    return st.st_mtime if stat.S_ISREG(st.st_mode) else None


def link_sha(path):
    try:
        b = os.path.basename(os.readlink(path).rstrip("/"))
    except OSError:
        return None
    return b if SHA_RE.match(b) else None


def swap_link(path, target):
    """<path> → <target> (relative) with one rename(2)."""
    tmp = "%s.tmp-%d" % (path, os.getpid())
    try:
        os.remove(tmp)
    except OSError:
        pass
    os.symlink(target, tmp)
    os.rename(tmp, path)


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def copy_file(src, dst):
    """<src> -> <dst> through <dst>.tmp, flushed to disk before the rename: a
    container killed half way leaves no torn file under the real name, and the
    dirty pages one copy holds are written out before the next copy adds more
    (a 512Mi sidecar copying a 1 GB seed onto a saturated disk was OOM-killed on
    its page cache, #5813)."""
    tmp = dst + ".tmp"
    shutil.copyfile(src, tmp)
    shutil.copystat(src, tmp)
    fd = os.open(tmp, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)
    os.replace(tmp, dst)


def mirror(src, dst, skip=()):
    """Make <dst> a copy of the tree <src> (links kept as links), keeping what an
    earlier, cut-short run already copied: a file of the same size and mtime is not
    copied again; anything <src> lacks is removed. -> bytes copied. The copy is
    still verified whole afterwards (install), so «same size and mtime» only
    decides what to skip, never what to trust. <skip>: relative paths not copied
    (and removed from <dst>) — a tool this pod never runs."""
    copied = 0
    want = set()
    os.makedirs(dst, exist_ok=True)
    for top, dirs, files in os.walk(src):
        r = os.path.relpath(top, src)
        want.add(os.path.normpath(r))
        for n in dirs + files:
            s_ = os.path.join(top, n)
            rel = os.path.normpath(os.path.join(r, n))
            if rel in skip:
                continue
            want.add(rel)
            d_ = os.path.join(dst, rel)
            if os.path.islink(s_):
                t = os.readlink(s_)
                if os.path.islink(d_) and os.readlink(d_) == t:
                    continue
                if os.path.isdir(d_) and not os.path.islink(d_):
                    shutil.rmtree(d_)
                elif os.path.lexists(d_):
                    os.remove(d_)
                os.symlink(t, d_)
            elif os.path.isdir(s_):
                if os.path.lexists(d_) and (os.path.islink(d_) or not os.path.isdir(d_)):
                    os.remove(d_)
                os.makedirs(d_, exist_ok=True)
            else:
                ss = os.stat(s_)
                try:
                    ds = os.lstat(d_)
                    if stat.S_ISREG(ds.st_mode) and ds.st_size == ss.st_size and ds.st_mtime_ns == ss.st_mtime_ns:
                        continue
                    if stat.S_ISDIR(ds.st_mode):
                        shutil.rmtree(d_)
                except OSError:
                    pass
                copy_file(s_, d_)
                copied += ss.st_size
    for top, dirs, files in os.walk(dst, topdown=False):
        r = os.path.relpath(top, dst)
        for n in files + dirs:
            rel = os.path.normpath(os.path.join(r, n))
            if rel not in want:
                full = os.path.join(top, n)
                if os.path.isdir(full) and not os.path.islink(full):
                    shutil.rmtree(full)
                else:
                    os.remove(full)
    return copied


def tree_print(d):
    """A stat-only fingerprint of release dir <d> and of every tool binary its
    tools/bin links name: each entry's (path, mode, size, mtime, ctime, inode, link
    target) — no file is opened (#5813: a cold boot of ~30 pods re-hashed every
    pod's whole runtime and pinned the node's disk). ctime moves on every write,
    rename, chmod or link and cannot be set back from user space, so an entry that
    prints the same was not touched since the print was taken. None when <d> is
    not there."""
    if not os.path.isdir(d) or os.path.islink(d):
        return None
    h = hashlib.sha256()

    def add(rel, full):
        try:
            st = os.lstat(full)
            link = os.readlink(full) if stat.S_ISLNK(st.st_mode) else ""
        except OSError:
            link, st = "?", None
        row = "%s\0%s\n" % (rel, "-" if st is None else "%o\0%d\0%d\0%d\0%d\0%s" % (
            st.st_mode, st.st_size, st.st_mtime_ns, st.st_ctime_ns, st.st_ino, link))
        h.update(row.encode("utf-8", "surrogateescape"))

    for top, dirs, files in os.walk(d):
        dirs.sort()
        r = os.path.relpath(top, d)
        add(r, top)
        for n in sorted(files + [x for x in dirs if os.path.islink(os.path.join(top, x))]):
            add(os.path.join(r, n), os.path.join(top, n))
    bd = os.path.join(d, "tools", "bin")
    for n in sorted(os.listdir(bd)) if os.path.isdir(bd) else []:
        real = os.path.realpath(os.path.join(bd, n))
        add("=>" + real, real)
    return h.hexdigest()


def run(cmd, timeout=600, **kw):
    try:
        r = subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout, **kw)
        return r.returncode, r.stdout, r.stderr
    except subprocess.TimeoutExpired:
        return 124, "", "timed out after %ss" % timeout
    except OSError as e:
        return 127, "", str(e)


def platform_id():
    p = env("FLEET_NODE_UPDATE_PLATFORM", "")
    if p:
        return p.split("-", 1)
    import platform
    m = platform.machine().lower()
    return [platform.system().lower(), {"x86_64": "amd64", "aarch64": "arm64"}.get(m, m)]


def artifact_name(tmpl, version="", plat=None):
    osn, arch = plat or platform_id()
    return tmpl.replace("{version}", version).replace("{os}", osn).replace("{arch}", arch)


class Refused(Exception):
    pass


class StageError(Exception):
    pass


# ------------------------------------------------------------- verification --
def anchor_key(p):
    with open(p.anchor) as f:
        return rv.parse_key(f.readline())


def safe_rel(path):
    return (isinstance(path, str) and path and not path.startswith("/") and os.path.normpath(path) == path
            and path not in (".", "..") and not path.startswith("../") and "\x00" not in path and "\\" not in path)


def _known(trusted, full, want):
    """<full> is a hard link of a file whose digest is already known to be <want>
    (<trusted>: (dev, inode) -> sha256, Updater.trusted_digests)."""
    if not trusted:
        return False
    try:
        st = os.stat(full)
    except OSError:
        return False
    return trusted.get((st.st_dev, st.st_ino)) == want


def verify_dir(p, d, want_sha=None, collect=None, trusted=None):
    """The signed manifest of the release in <d> checked against the IMAGE's
    anchor (+ its chain, minus every revoked id) and every tree file / artifact
    present against it. -> (manifest dict, revoked ids seen) or StageError.
    <collect> (a list): a file or artifact that is not the signed one is appended
    there instead of raised — the integrity check names every one.
    <trusted> ((dev, inode) -> sha256): an artifact that is a hard link of a file
    already known to hold that digest is not read again (#5813)."""
    def bad(why):
        if collect is None:
            raise StageError(why)
        collect.append(why)
    try:
        with open(os.path.join(d, ".release", "manifest.json"), "rb") as f:
            mb = f.read()
        with open(os.path.join(d, ".release", "manifest.sig")) as f:
            sig = rv.base64.b64decode(f.read().strip())
    except (OSError, ValueError) as e:
        raise StageError("no signed manifest in %s (%s)" % (os.path.basename(d), e))
    try:
        m = json.loads(mb)
        if not isinstance(m, dict):
            raise ValueError
    except ValueError:
        raise StageError("the manifest is not JSON")
    try:
        anchor = anchor_key(p)
    except (OSError, ValueError) as e:
        raise StageError("no anchor %s (%s)" % (p.anchor, e))
    known = rv.load_revoked(p.revoked)[0]
    signer, t = rv.signer_of(anchor, m, known=known)
    if signer is None:
        raise StageError("signature: %s" % t)
    if not rv.verify(signer, mb, sig):
        raise StageError("signature: the manifest is not signed by the key the anchor vouches for")
    sha = str(m.get("sha") or "")
    if not SHA_RE.match(sha) or (want_sha and sha != want_sha):
        raise StageError("the signed manifest is %s, not %s" % (sha[:12] or "nothing", (want_sha or "?")[:12]))
    for fl in m.get("files") or []:
        path = fl.get("path") if isinstance(fl, dict) else None
        if not safe_rel(path) or path.startswith(".release/"):
            raise StageError("manifest file %r is not a path inside the tree" % (path,))
        full = os.path.join(d, path)
        if os.path.islink(full) or not os.path.isfile(full):
            bad("%s: missing or not a regular file" % path)
        elif os.path.getsize(full) != fl.get("size") or sha256_file(full) != fl.get("sha256"):
            bad("%s: digest does not match the signed manifest" % path)
    for a in m.get("artifacts") or []:
        if not isinstance(a, dict) or not ART_RE.match(str(a.get("name") or "")) or not HEX64.match(str(a.get("sha256") or "")):
            raise StageError("a malformed artifact entry in the manifest")
        full = os.path.join(d, ".release", "artifacts", a["name"])
        if not os.path.lexists(full):
            continue
        if os.path.islink(full) or (not _known(trusted, full, a["sha256"]) and sha256_file(full) != a["sha256"]):
            bad("artifact %s: digest does not match the signed manifest" % a["name"])
    return m, set(t[1])


def check_spec(spec):
    """release.json, as far as this updater uses it (fleet-node-update.py
    check_release is the full validator — `fleet-stable.sh move` ran it)."""
    if not isinstance(spec, dict) or spec.get("schema") != 1 or not isinstance(spec.get("components"), dict):
        raise StageError("release.json: not schema 1")
    c = spec["components"]
    if not TMPL_RE.match(str((c.get("ccquota") or {}).get("artifact", ""))):
        raise StageError("release.json: components.ccquota.artifact")
    for t in TOOLS:
        x = c.get(t) or {}
        if not VER_RE.match(str(x.get("version", ""))) or not TMPL_RE.match(str(x.get("artifact", ""))):
            raise StageError("release.json: components.%s" % t)
        for h, a in (x.get("helpers") or {}).items():
            if not re.match(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$", str(h)) or not TMPL_RE.match(str(a)):
                raise StageError("release.json: components.%s.helpers" % t)
    return c


def skipped_tools():
    """the release's tools this pod never runs: what it does not fetch, stage or
    check (FLEET_EXEC_REGION, the sidecar's env — render.py). () = every tool."""
    return tuple(t for t in er.refused_tools() if t in TOOLS) if er else ()


def skipped_artifacts(comps, skip):
    """the artifact names of the skipped tools (and their helpers)"""
    out = set()
    for t in skip:
        x = comps.get(t) or {}
        v = str(x.get("version", ""))
        out.add(artifact_name(str(x.get("artifact", "")), v))
        out |= {artifact_name(str(a), v) for a in (x.get("helpers") or {}).values()}
    return out


def stub_links(d, skip):
    """[(tools/bin/<tool>, relative target)] of the skipped tools whose refusal
    the release at <d> carries"""
    out = []
    for t in skip:
        stub = REFUSED_STUB.get(t)
        if stub and os.path.isfile(os.path.join(d, stub)) and not os.path.islink(os.path.join(d, stub)):
            out.append((os.path.join("tools", "bin", t), os.path.join("..", "..", stub)))
    return out


def wanted_bins(comps, skip=()):
    """[(binary path under the release, artifact name, tool or '')] — without the
    skipped tools (skipped_tools)"""
    out = [(os.path.join("bin", "ccquota"), artifact_name(comps["ccquota"]["artifact"]), "")]
    for t in TOOLS:
        if t in skip:
            continue
        v = comps[t]["version"]
        out.append((os.path.join("tools", "bin", t), artifact_name(comps[t]["artifact"], v), t))
        for h, a in sorted((comps[t].get("helpers") or {}).items()):
            out.append((os.path.join("tools", "bin", h), artifact_name(a, v), t))
    return out


# ------------------------------------------------------------------ updater --
class Updater(object):
    def __init__(self, p):
        self.p = p
        os.makedirs(p.state, exist_ok=True)
        self.st = read_json(p.file, {}) or {}
        for k, v in (("phase", "idle"), ("skip", {}), ("failed", {}), ("retired", {}), ("history", [])):
            self.st.setdefault(k, v)
        self.skip = skipped_tools()

    def save(self):
        write_json(self.p.file, self.st)

    # -- the verified stamp (#5813): what a full digest check last found whole
    def stamp(self, sha):
        """`current` = <sha> was just checked whole by digest (a full check, a seed,
        a staged switch, a repair): remember its stat print, so a restart or the
        hourly check reads nothing while the print holds."""
        fp = tree_print(self.p.rel(sha))
        if not fp:
            return
        full = env_num("FLEET_POD_UPDATE_FULL_EVERY", 7 * 86400)
        t = now()
        # the next full re-read lands somewhere in [full, 1.25 × full): pods made
        # together do not all re-read on the same hour
        write_json(self.p.verified, {"sha": sha, "print": fp, "at": t,
                                     "next_full": t + full * (1 + 0.25 * random.random())})

    def unchanged(self):
        """the stamp names `current`, its print still holds and no full re-read is
        due -> the stamp; else None (then the full check runs)."""
        cur = link_sha(self.p.current)
        v = read_json(self.p.verified, None)
        if not cur or not isinstance(v, dict) or v.get("sha") != cur:
            return None
        try:
            if now() >= float(v.get("next_full") or 0):
                return None
        except (TypeError, ValueError):
            return None
        return v if v.get("print") and tree_print(self.p.rel(cur)) == v["print"] else None

    def trusted_digests(self):
        """(dev, inode) -> sha256 of every artifact and tool binary of `current`
        while its stamp holds (unchanged()), else {}. A fetch hard-links what the
        pod already holds into the new release (seed_cache, ccquota's cache), so a
        release that pins the same Claude Code / Codex / tmux is checked without
        reading them again (#5813: each switch re-read every big binary 2–3 times)."""
        if not self.unchanged():
            return {}
        d = self.p.rel(link_sha(self.p.current))
        m = read_json(os.path.join(d, ".release", "manifest.json"), {}) or {}
        arts = {str(a.get("name")): str(a.get("sha256")) for a in m.get("artifacts") or []
                if isinstance(a, dict) and ART_RE.match(str(a.get("name") or "")) and HEX64.match(str(a.get("sha256") or ""))}
        paths = [(os.path.join(d, ".release", "artifacts", n), h) for n, h in arts.items()]
        try:
            paths += [(os.path.join(d, rel), arts.get(name)) for rel, name, _ in
                      wanted_bins(check_spec(read_json(os.path.join(d, "release.json"), None)), self.skip)]
        except StageError:
            pass
        out = {}
        for full, h in paths:
            try:
                st = os.stat(full)
            except OSError:
                continue
            if h and stat.S_ISREG(st.st_mode):
                out[(st.st_dev, st.st_ino)] = h
        return out

    def restamp(self):
        """`current`'s print again, keeping its stamp's full-read date: only for a
        change this updater just made itself (a hard link of current's artifacts
        moves their ctime) while the stamp held."""
        v = read_json(self.p.verified, None)
        cur = link_sha(self.p.current)
        fp = tree_print(self.p.rel(cur)) if cur else None
        if isinstance(v, dict) and v.get("sha") == cur and fp:
            v["print"] = fp
            write_json(self.p.verified, v)

    def log(self, msg):
        line = "%s %s" % (iso(now()), msg)
        print(line, flush=True)
        try:
            with open(self.p.log, "a") as f:
                f.write(line + "\n")
        except OSError:
            pass

    def end(self, result, reason="", **kw):
        self.st.update(result=result, reason=reason, at=now(), **kw)
        self.save()
        self.log("%s%s" % (result, (" — " + reason) if reason else ""))
        return 0

    def record(self, result, frm, to, reason=""):
        self.st["history"] = (self.st["history"] + [{"at": now(), "result": result, "from": frm, "to": to,
                                                     "reason": reason}])[-20:]

    # -- what this pod is on, and the high-water mark
    def seq_of(self, sha):
        m = read_json(os.path.join(self.p.rel(sha), ".release", "manifest.json"), None) if sha else None
        try:
            return max(0, int((m or {}).get("seq") or 0)) if (m or {}).get("sha") == sha else 0
        except (TypeError, ValueError):
            return 0

    def high(self):
        h = self.st.get("high") or {}
        return int(h.get("seq") or 0), h.get("sha")

    def raise_high(self, sha, seq):
        if seq > self.high()[0]:
            self.st["high"] = {"seq": seq, "sha": sha, "at": now()}

    def forward_ok(self, sha, seq):
        """None, or why <sha> (signed seq <seq>) is refused: a pod only moves forward."""
        if seq < 1:
            return "%s carries no signed seq — a pod takes only releases on stable's chain" % sha[:12]
        hseq, hsha = self.high()
        if seq < hseq or (seq == hseq and hsha and hsha != sha):
            return "%s (#%d) is older than %s (#%d) this pod already ran — a pod only moves forward" % (
                sha[:12], seq, (hsha or "?")[:12], hseq)
        return None

    # -- the hub
    def target(self):
        t = env("FLEET_POD_UPDATE_TARGET")
        if t:
            return t, "FLEET_POD_UPDATE_TARGET"
        hub = env("FLEET_POD_UPDATE_HUB") or env("FLEET_HUB_INTERNAL_URL") or env("FLEET_HUB_URL")
        if not hub:
            return None, "no hub (FLEET_HUB_URL)"
        host = socket.gethostname() or ""
        url = hub.rstrip("/") + "/version" + (("?machine=" + quote(host, safe="")) if host else "")
        try:
            with urlopen(url, timeout=20) as r:
                v = json.loads(r.read(REPORT_MAX).decode("utf-8", "replace"))
        except Exception as e:  # noqa: BLE001 — any failure is «no target this tick»
            return None, "the hub said nothing (%s)" % str(e)[:120]
        s = v.get("stable") if isinstance(v, dict) else None
        if isinstance(s, str) and SHA_RE.match(s):
            return s, "hub stable"
        return None, "the hub named no stable"

    # -- staging: a verified release dir → <root>/<sha>, whole or not at all
    def install(self, d, sha, forward=True, trusted=None):
        """Verify <d> (a fetched or seeded release) and finish it in place: bin/ccquota
        and every tool linked into the content-addressed cache. -> staged record.
        forward=False only for putting `current` itself back whole (repair)."""
        m, revoked = verify_dir(self.p, d, sha, trusted=trusted)
        if revoked:
            rv.save_revoked(self.p.revoked, revoked, 0)
        seq = int(m.get("seq") or 0)
        why = self.forward_ok(sha, seq) if forward else (None if seq >= 1 else "no signed seq")
        if why:
            raise Refused(why)
        spec = read_json(os.path.join(d, "release.json"), None)
        comps = check_spec(spec)
        arts = {a["name"]: a for a in m.get("artifacts") or []}
        got = {"release": sha, "seq": seq, "by": "pod-update"}
        shutil.rmtree(os.path.join(d, "tools", "bin"), ignore_errors=True)
        os.makedirs(os.path.join(d, "tools", "bin"))
        tool_dirs = {}   # tool -> its binary's directory (wanted_bins lists a tool before its helpers)
        for rel, name, tool in wanted_bins(comps, self.skip):
            a = arts.get(name)
            src = os.path.join(d, ".release", "artifacts", name)
            if a is None or not os.path.isfile(src):
                raise StageError("the release carries no artifact %s" % name)
            h = a["sha256"]
            dst = os.path.join(d, rel)
            if not tool:
                copy_file(src, dst)
                os.chmod(dst, 0o755)
                got["ccquota"] = h
                continue
            if os.path.basename(rel) == tool:
                tdir = os.path.join(self.p.tools, tool, h)
                tool_dirs[tool] = tdir
            else:
                # a helper sits BESIDE its tool's binary, in the tool's own
                # content-addressed directory: codex finds codex-code-mode-host
                # next to its real path (#3017), never in a directory of its own
                # — fleet-node-update.py's install_bin / ensure_helpers rule
                tdir = tool_dirs[tool]
            tbin = os.path.join(tdir, os.path.basename(rel))
            if not (os.path.isfile(tbin) and (_known(trusted, tbin, h) or sha256_file(tbin) == h)):
                os.makedirs(tdir, exist_ok=True)
                copy_file(src, tbin)
                os.chmod(tbin, 0o755)
            swap_link(dst, os.path.relpath(tbin, os.path.dirname(dst)))
            if os.path.basename(rel) == tool:
                got[tool] = comps[tool]["version"]
        for rel, target in stub_links(d, self.skip):
            swap_link(os.path.join(d, rel), target)
        if self.skip:
            got["skipped"] = list(self.skip)
        # the bytecode, made here by the runtime's owner: the login cannot write it
        run([sys.executable, "-I", "-m", "compileall", "-q", os.path.join(d, "bin")], timeout=300)
        got["at"] = now()
        write_json(os.path.join(d, STAGED), got)
        return got

    def fetch(self, sha, dest):
        """the IMAGE's ccquota fetches <sha> into <dest> (absent); the pin it is
        handed is a fresh copy of the anchor every time."""
        hub = env("FLEET_POD_UPDATE_HUB") or env("FLEET_HUB_INTERNAL_URL") or env("FLEET_HUB_URL")
        if not hub:
            raise StageError("no hub URL")
        pin_dir = os.path.join(self.p.state, ".pin")
        shutil.rmtree(pin_dir, ignore_errors=True)
        os.makedirs(pin_dir)
        pin = os.path.join(pin_dir, "release.pub")
        shutil.copyfile(self.p.anchor, pin)
        if os.path.exists(self.p.revoked):
            shutil.copyfile(self.p.revoked, pin + ".revoked")
        os.makedirs(self.p.fetch_cache, exist_ok=True)
        self.seed_cache()
        cmd = [self.p.ccquota, "release", "fetch", "--hub", hub, "--pubkey", pin, "--artifacts", "--pinned",
               "--platform", "-".join(platform_id()), "--cache", self.p.fetch_cache, "--progress", self.p.progress]
        # a tool this pod never runs is never downloaded (300–430 MB of Claude
        # Code a release on a Codex-only pod); nothing skipped ⇒ the argv as before
        skip = ["--skip", ",".join(self.skip)] if self.skip else []
        rc, out, err = run(cmd + skip + [sha, dest], timeout=env_num("FLEET_POD_UPDATE_FETCH_TIMEOUT", 1500))
        if rc != 0 and skip and "flag provided but not defined" in (err or ""):
            # an image whose ccquota predates --skip: the whole pinned set, as before
            shutil.rmtree(dest, ignore_errors=True)
            self.log("fetch: this ccquota has no --skip — fetching every pinned artifact")
            rc, out, err = run(cmd + [sha, dest], timeout=env_num("FLEET_POD_UPDATE_FETCH_TIMEOUT", 1500))
        if rc != 0:
            shutil.rmtree(dest, ignore_errors=True)
            raise StageError("fetch: %s" % ((err or out or "rc %d" % rc).strip().splitlines() or ["?"])[-1][:200])
        shutil.rmtree(self.p.fetch_cache, ignore_errors=True)

    def seed_cache(self):
        """what this pod already holds, hard-linked into the fetch cache by digest,
        so an unchanged artifact is never downloaded again"""
        for sha in filter(None, (link_sha(self.p.current), link_sha(self.p.prev))):
            ad = os.path.join(self.p.rel(sha), ".release", "artifacts")
            m = read_json(os.path.join(self.p.rel(sha), ".release", "manifest.json"), {}) or {}
            for a in m.get("artifacts") or []:
                src = os.path.join(ad, str(a.get("name")))
                dst = os.path.join(self.p.fetch_cache, str(a.get("sha256")))
                if HEX64.match(str(a.get("sha256"))) and os.path.isfile(src) and not os.path.exists(dst):
                    try:
                        os.link(src, dst)
                    except OSError:
                        pass

    def stage(self, sha):
        d = self.p.rel(sha)
        if os.path.exists(os.path.join(d, STAGED)):
            m, _ = verify_dir(self.p, d, sha)   # already here (a .prev): still the signed bytes
            why = self.forward_ok(sha, int(m.get("seq") or 0))
            if why:
                raise Refused(why)
            return read_json(os.path.join(d, STAGED), {})
        part = d + ".partial"
        shutil.rmtree(part, ignore_errors=True)
        shutil.rmtree(d, ignore_errors=True)
        trusted = self.trusted_digests()
        try:
            self.fetch(sha, part)
        finally:
            if trusted:
                self.restamp()      # the fetch's hard links moved current's ctimes, nothing else
        try:
            got = self.install(part, sha, trusted=trusted)
        except BaseException:
            shutil.rmtree(part, ignore_errors=True)
            raise
        os.rename(part, d)
        return got

    # -- the image's seed
    def seed_skip(self, img):
        """the seed's files of the tools this pod never runs: not copied onto the disk"""
        if not self.skip:
            return set()
        try:
            comps = check_spec(read_json(os.path.join(self.p.seed, img, "release.json"), None))
        except StageError:
            return set()
        return {os.path.join(".release", "artifacts", n) for n in skipped_artifacts(comps, self.skip)}

    def seed(self):
        """-> a word, or None when the seed is not taken."""
        img = link_sha(os.path.join(self.p.seed, "current"))
        if not img:
            return None
        cur = link_sha(self.p.current)
        if cur == img:
            return None
        if cur:
            if self.st.get("phase") != "idle":
                return None
            iseq = 0
            m = read_json(os.path.join(self.p.seed, img, ".release", "manifest.json"), {}) or {}
            try:
                iseq = int(m.get("seq") or 0)
            except (TypeError, ValueError):
                pass
            if iseq <= max(self.seq_of(cur), self.high()[0]):
                return None
        d = self.p.rel(img)
        if not os.path.exists(os.path.join(d, STAGED)):
            part = d + ".seed-partial"
            shutil.rmtree(d, ignore_errors=True)
            os.makedirs(self.p.root, exist_ok=True)
            # a restarted container (OOM, a node's reboot) goes on from what the
            # last one copied, never from zero (#5813)
            resumed = os.path.isdir(part)
            n = mirror(os.path.join(self.p.seed, img), part, self.seed_skip(img))
            if resumed:
                self.log("seed: %s resumed, %d MB still to copy" % (img[:12], n >> 20))
            try:
                got = self.install(part, img)
            except (StageError, Refused) as e:
                shutil.rmtree(part, ignore_errors=True)
                self.record("failed", cur, img, "seed: %s" % e)
                self.end("failed", "the image's seed %s: %s" % (img[:12], e), current=cur)
                return "failed"
            os.rename(part, d)
            fresh = True
        else:
            got = read_json(os.path.join(d, STAGED), {})
            fresh = False
        if cur and os.path.isdir(self.p.rel(cur)):
            swap_link(self.p.prev, cur)
        swap_link(self.p.current, img)
        if fresh:
            self.stamp(img)     # every byte digested just now (install)
        self.raise_high(img, int(got.get("seq") or 0))
        self.st.update(phase="idle", current=img)
        self.record("seeded", cur, img, "the image's seed")
        self.end("seeded", "%s from the image%s" % (img[:12], (" (newer than %s)" % cur[:12]) if cur else ""),
                 current=img)
        return "seeded"

    # -- the pod's own word (the `fleet` container's report)
    def health(self):
        h = untrusted_json(os.path.join(self.p.report, "health.json"))
        if not h or not SHA_RE.match(str(h.get("runtime") or "")):
            return None
        fail = h.get("fail") if isinstance(h.get("fail"), list) else []
        try:
            at = float(h.get("at") or 0)
        except (TypeError, ValueError):
            at = 0
        return {"runtime": h["runtime"], "at": at, "fail": sorted({str(x)[:64] for x in fail})}

    def in_use(self):
        """releases a process in `fleet` stands on, or None when unknown (no report,
        an old one, unreadable) — then prune takes nothing."""
        u = untrusted_json(os.path.join(self.p.report, "in-use.json"))
        if not u:
            return None
        try:
            if now() - float(u.get("at") or 0) > 600:
                return None
        except (TypeError, ValueError):
            return None
        rel = u.get("releases")
        if not isinstance(rel, list):
            return None
        return {r for r in rel if isinstance(r, str) and SHA_RE.match(r)}

    # -- the switch, the verify, the rollback
    def switch(self):
        frm, to = self.st.get("from"), self.st["to"]
        if frm and os.path.isdir(self.p.rel(frm)):
            swap_link(self.p.prev, frm)
        swap_link(self.p.current, to)
        self.stamp(to)
        self.raise_high(to, self.seq_of(to))
        self.st.update(phase="switched", switched_at=now())
        if frm:
            self.st["retired"][frm] = now()
        self.st["retired"].pop(to, None)
        self.record("switched", frm, to)
        self.save()
        self.log("switched %s → %s" % ((frm or "none")[:12], to[:12]))

    def rollback(self, why):
        frm, to = self.st.get("from"), self.st["to"]
        swap_link(self.p.current, frm)
        swap_link(self.p.prev, to)
        try:
            os.remove(self.p.verified)      # back on <frm>: the loop's next pass reads it whole
        except OSError:
            pass
        prev = self.st["skip"].get(to) or {}
        self.st["skip"] = {to: {"at": now(), "reason": why, "tries": int(prev.get("tries") or 0) + 1}}
        self.st["retired"][to] = now()
        self.st["retired"].pop(frm, None)
        self.record("rolled-back", frm, to, why)
        self.st.update(phase="idle")
        return self.end("rolled-back", "%s → back to %s: %s" % (to[:12], frm[:12], why), current=frm)

    def waiting(self, reason):
        """a verify tick that is still waiting: the state is saved every tick, but the
        line is logged once when this wait starts (or changes), then at most every
        SAY_EVERY s — the loop ticks each second while a switch is unverified."""
        t = now()
        if (self.st.get("result") == "switched" and self.st.get("reason") == reason
                and t - float(self.st.get("said_at") or 0) < SAY_EVERY):
            self.st.update(at=t)
            self.save()
            return 0
        self.st["said_at"] = t
        return self.end("switched", reason)

    def verify(self):
        to, t0 = self.st["to"], float(self.st.get("switched_at") or 0)
        if now() - t0 < env_num("FLEET_POD_UPDATE_SETTLE", 30):
            return self.waiting("verifying %s" % to[:12])
        h = self.health()
        if not h or h["runtime"] != to or h["at"] < t0:
            if now() - t0 < env_num("FLEET_POD_UPDATE_VERIFY_WAIT", 180):
                return self.waiting("waiting for the pod's health report on %s" % to[:12])
            if self.st.get("from"):
                self.st["phase"] = "rolling-back"
                self.st["rollback_reason"] = "no health report from the pod on %s" % to[:12]
                self.save()
                return self.rollback(self.st["rollback_reason"])
        new = [f for f in (h or {}).get("fail", []) if f not in (self.st.get("baseline") or [])]
        if new and self.st.get("from"):
            self.st["phase"] = "rolling-back"
            self.st["rollback_reason"] = "new FAIL: %s" % ", ".join(new)
            self.save()
            return self.rollback(self.st["rollback_reason"])
        self.record("committed", self.st.get("from"), to, ", ".join(new))
        self.st.update(phase="idle", current=to)
        self.prune()
        return self.end("committed", to[:12])

    def skip_wait(self, sk):
        tries = max(1, int(sk.get("tries") or 1))
        base = env_num("FLEET_POD_UPDATE_SKIP_RETRY", 21600)
        return float(sk.get("at") or 0) + min(base * (2 ** (tries - 1)), 7 * 86400)

    # -- prune: never a release anything stands on
    def prune(self):
        use = self.in_use()
        if use is None:
            self.log("prune: the pod's in-use report is missing or old — nothing removed")
            return []
        keep = {link_sha(self.p.current), link_sha(self.p.prev)} | use
        if self.st.get("phase") != "idle":
            keep |= {self.st.get("to"), self.st.get("from")}
        # 600 s (was 3600): the in-use report already keeps every release a
        # process stands on; at a release every ~20 min the hour kept 4–5 copies
        # of ~840 MB in every pod (AWS k3s disk 70% → 87%, 2026-12-03)
        ttl = env_num("FLEET_POD_UPDATE_KEEP_SECS", 600)
        gone = []
        for e in sorted(os.listdir(self.p.root)) if os.path.isdir(self.p.root) else []:
            if SHA_RE.match(e) and os.path.isdir(self.p.rel(e)) and not os.path.islink(self.p.rel(e)) and e not in keep:
                self.st["retired"].setdefault(e, now())
        for sha, at in list(self.st["retired"].items()):
            if sha in keep:
                continue
            if not os.path.isdir(self.p.rel(sha)):
                del self.st["retired"][sha]
                continue
            if now() - at < ttl:
                continue
            shutil.rmtree(self.p.rel(sha), ignore_errors=True)
            del self.st["retired"][sha]
            gone.append(sha)
            self.log("removed retired version %s" % sha[:12])
        # a half-written stage (<sha>.partial…, <sha>.seed-partial…) left by a
        # killed install: stage() is synchronous in this one process, so none
        # is in flight while prune runs; one younger than 10 min is spared anyway
        for e in sorted(os.listdir(self.p.root)) if os.path.isdir(self.p.root) else []:
            d = os.path.join(self.p.root, e)
            if (PARTIAL_RE.match(e) and os.path.isdir(d) and not os.path.islink(d)
                    and now() - os.lstat(d).st_mtime >= 600):
                shutil.rmtree(d, ignore_errors=True)
                gone.append(e)
                self.log("removed an unfinished stage %s" % e[:40])
        used = set()
        for e in os.listdir(self.p.root) if os.path.isdir(self.p.root) else []:
            bd = os.path.join(self.p.root, e, "tools", "bin")
            if SHA_RE.match(e) and os.path.isdir(bd):
                used |= {os.path.realpath(os.path.join(bd, t)) for t in os.listdir(bd)}
        for tool in TOOLS:
            td = os.path.join(self.p.tools, tool)
            for h in os.listdir(td) if os.path.isdir(td) else []:
                files = {os.path.realpath(os.path.join(td, h, f)) for f in os.listdir(os.path.join(td, h))}
                if not files & used:
                    shutil.rmtree(os.path.join(td, h), ignore_errors=True)
        return gone

    # -- one tick
    def tick(self):
        ph = self.st["phase"]
        if ph == "switching":
            self.log("resuming a switch to %s cut short" % self.st["to"][:12])
            self.switch()
            return 0
        if ph == "switched":
            return self.verify()
        if ph == "rolling-back":
            return self.rollback(self.st.get("rollback_reason") or "resumed")
        if self.seed() is not None:
            return 0
        cur = link_sha(self.p.current)
        target, src = self.target()
        if not target or not SHA_RE.match(target):
            return self.end("unknown", src if not target else "%s is not a sha (%s)" % (target, src), current=cur)
        if (self.st.get("target_seen") or {}).get("sha") != target:
            self.st["target_seen"] = {"sha": target, "at": now()}
        # spread: every pod sees a new stable within a minute and staged it at
        # once — 36 pods on 4 CPUs went to load 300 (2026-12-03). Each pod
        # waits its own fixed share of FLEET_POD_UPDATE_SPREAD (default 900 s)
        # after first seeing the target; a pod with no current never waits.
        lag = spread_delay(env_num("FLEET_POD_UPDATE_SPREAD", 900))
        seen_at = float((self.st.get("target_seen") or {}).get("at") or 0)
        if cur and target != cur and now() - seen_at < lag:
            return self.end("waiting", "%s seen; this pod's turn at %s" % (target[:12], iso(seen_at + lag)),
                            current=cur)
        if target == cur:
            self.st["failed"] = {}
            self.prune()
            return self.end("current", "%s (%s)" % ((cur or "?")[:12], src), current=cur)
        sk = self.st["skip"].get(target)
        if sk and now() < self.skip_wait(sk):
            return self.end("skipped", "%s was rolled back: %s · retried at %s" % (
                target[:12], sk.get("reason", ""), iso(self.skip_wait(sk))), current=cur)
        f = self.st["failed"].get(target) or {}
        if f and now() - float(f.get("at") or 0) < env_num("FLEET_POD_UPDATE_RETRY", 3600):
            return self.end("backoff", "%s failed %s: %s" % (target[:12], iso(f["at"]), f.get("reason", "")),
                            current=cur)
        try:
            self.stage(target)
        except Refused as e:
            if self.st.get("refused") != target:
                self.st["refused"] = target
                self.record("refused", cur, target, str(e))
            return self.end("refused", str(e), current=cur)
        except (StageError, OSError) as e:
            self.st["failed"] = {target: {"at": now(), "reason": str(e)[:300]}}
            self.record("failed", cur, target, str(e)[:300])
            return self.end("failed", "%s: %s" % (target[:12], e), current=cur)
        self.st.pop("refused", None)
        self.st["failed"] = {}
        h = self.health()
        baseline = h["fail"] if h and cur and h["runtime"] == cur else []
        self.st.update(phase="switching", **{"from": cur, "to": target, "baseline": baseline})
        self.save()
        self.switch()
        return 0

    # -- integrity of what `current` names
    def check(self):
        """[] when `current` is whole, else what is not."""
        cur = link_sha(self.p.current)
        if not cur:
            return ["no current"]
        d = self.p.rel(cur)
        bad = []
        try:
            m, _ = verify_dir(self.p, d, cur, collect=bad)
        except StageError as e:
            return [str(e)]
        try:
            comps = check_spec(read_json(os.path.join(d, "release.json"), None))
        except StageError as e:
            return [str(e)]
        arts = {a["name"]: a["sha256"] for a in m.get("artifacts") or []}
        expect = {f["path"] for f in m.get("files") or []}
        for rel, target in stub_links(d, self.skip):
            if not os.path.islink(os.path.join(d, rel)) or os.readlink(os.path.join(d, rel)) != target:
                bad.append("%s: not the link to %s" % (rel, target))
            expect.add(rel)
        for rel, name, tool in wanted_bins(comps, self.skip):
            full = os.path.join(d, rel)
            if tool and not os.path.islink(full):
                bad.append("%s: not a link into the tools cache" % rel)
                continue
            try:
                h = sha256_file(full)
            except OSError:
                bad.append("%s: missing" % rel)
                continue
            if h != arts.get(name):
                bad.append("%s: not the artifact %s" % (rel, name))
            elif tool and os.path.basename(rel) != tool and os.path.dirname(os.path.realpath(full)) != \
                    os.path.dirname(os.path.realpath(os.path.join(d, "tools", "bin", tool))):
                # a release staged before helpers sat beside their tool (#3017):
                # repair() installs it again, the helper where codex looks
                bad.append("%s: not beside %s" % (rel, tool))
            expect.add(rel)
        for top, dirs, files in os.walk(d):
            r = os.path.relpath(top, d)
            if r == ".release" or r.startswith(".release" + os.sep):
                continue
            for n in files + [x for x in dirs if os.path.islink(os.path.join(top, x))]:
                rel = os.path.normpath(os.path.join(r, n))
                if rel in expect or "__pycache__" in rel.split(os.sep):
                    continue
                bad.append("%s: not in the signed release" % rel)
        return bad

    def repair(self, bad):
        """Fetch `current`'s release again and put every file back; the bytecode
        is made again from scratch. -> True when whole afterwards."""
        cur = link_sha(self.p.current)
        part = self.p.rel(cur) + ".repair"
        shutil.rmtree(part, ignore_errors=True)
        try:
            self.fetch(cur, part)
            verify_dir(self.p, part, cur)
        except (StageError, OSError) as e:
            shutil.rmtree(part, ignore_errors=True)
            self.log("integrity: %s is not whole (%s) and could not be fetched again: %s" % (
                cur[:12], "; ".join(bad[:3]), e))
            return False
        d = self.p.rel(cur)
        m = read_json(os.path.join(part, ".release", "manifest.json"), {})
        keep = {f["path"] for f in m.get("files") or []}
        for top, dirs, files in os.walk(d, topdown=False):
            r = os.path.relpath(top, d)
            if r == ".release" or r.startswith(".release" + os.sep):
                continue
            for n in files + dirs:
                full = os.path.join(top, n)
                rel = os.path.normpath(os.path.join(r, n))
                if "__pycache__" in rel.split(os.sep):
                    shutil.rmtree(full, ignore_errors=True) if os.path.isdir(full) and not os.path.islink(full) \
                        else os.remove(full)
                elif (os.path.isfile(full) or os.path.islink(full)) and rel not in keep \
                        and not rel.startswith(("bin" + os.sep + "ccquota", "tools" + os.sep)):
                    os.remove(full)
        for rel in keep:
            dst = os.path.join(d, rel)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            tmp = dst + ".repair-tmp"
            shutil.copy2(os.path.join(part, rel), tmp)
            os.replace(tmp, dst)
        for x in ("manifest.json", "manifest.sig"):
            shutil.copy2(os.path.join(part, ".release", x), os.path.join(d, ".release", x + ".repair-tmp"))
            os.replace(os.path.join(d, ".release", x + ".repair-tmp"), os.path.join(d, ".release", x))
        shutil.rmtree(os.path.join(d, ".release", "artifacts"), ignore_errors=True)
        shutil.copytree(os.path.join(part, ".release", "artifacts"), os.path.join(d, ".release", "artifacts"))
        shutil.rmtree(part, ignore_errors=True)
        try:
            self.install(d, cur, forward=False)
        except (StageError, Refused, OSError) as e:
            self.log("integrity: %s repaired but not whole: %s" % (cur[:12], e))
            return False
        left = self.check()
        if left:
            self.log("integrity: %s still not whole: %s" % (cur[:12], "; ".join(left[:3])))
            return False
        self.stamp(cur)
        self.record("repaired", cur, cur, "; ".join(bad[:5]))
        self.end("repaired", "%s was not the signed release (%s) — every file put back" % (
            cur[:12], "; ".join(bad[:3])), current=cur)
        return True

    def integrity(self, quick=False):
        """the integrity pass. quick (the loop's): `current` unchanged since its
        last full check (unchanged()) -> True at once, nothing read."""
        if quick and self.unchanged():
            return True
        bad = self.check()
        if not bad or bad == ["no current"]:
            self.st.pop("tampered", None)
            self.save()
            if not bad:
                self.stamp(link_sha(self.p.current))
            return True
        self.st["tampered"] = {"at": now(), "what": bad[:10]}
        self.save()
        self.log("integrity: %s is not the signed release: %s" % ((link_sha(self.p.current) or "?")[:12],
                                                                    "; ".join(bad[:5])))
        ok = self.repair(bad)
        if ok:
            self.st.pop("tampered", None)
            self.save()
        return ok


def spread_delay(spread):
    """this pod's fixed share of `spread` seconds: from its hostname, so it is
    the same every tick and different from pod to pod."""
    if spread <= 0:
        return 0
    h = hashlib.sha256(socket.gethostname().encode()).digest()
    return int.from_bytes(h[:4], "big") % int(spread)


# ---------------------------------------------------------------- commands --
def cmd_run():
    p = P()
    poll = env_num("FLEET_POD_UPDATE_POLL", 60)
    gap = env_num("FLEET_POD_UPDATE_MIN_GAP", 30)
    every = env_num("FLEET_POD_UPDATE_CHECK_EVERY", 3600)
    wake = os.path.join(p.report, "update-now")
    last_tick, last_check, seen = 0.0, 0.0, wake_mtime(wake)
    max_loops = int(env_num("FLEET_POD_UPDATE_MAX_LOOPS", 0))
    n = 0
    while True:
        n += 1
        t = now()
        u = Updater(p)
        if t - last_check >= every and link_sha(p.current):
            try:
                u.integrity(quick=True)
            except Exception as e:  # noqa: BLE001 — never the loop's end
                u.log("integrity: %s" % e)
            last_check = t
        w = wake_mtime(wake)
        woke = w is not None and w != seen
        due = t - last_tick >= poll or u.st.get("phase") != "idle" or not link_sha(p.current)
        if (woke and t - last_tick >= gap) or due:
            seen = w
            try:
                u.tick()
            except Exception as e:  # noqa: BLE001
                u.log("tick: %s" % e)
            last_tick = now()
        if max_loops and n >= max_loops:
            return 0
        time.sleep(min(1.0, poll))


def main(argv):
    verb = argv[0] if argv else ""
    # the container's root is read-only: its scratch (TMPDIR, set to a dir under
    # the state by render.py) must exist before Python or ccquota reaches for it
    tmp = os.environ.get("TMPDIR")
    if tmp:
        try:
            os.makedirs(tmp, exist_ok=True)
        except OSError:
            pass
    if verb == "run":
        return cmd_run()
    if verb == "tick":
        return Updater(P()).tick()
    if verb == "check":
        bad = Updater(P()).check()
        for b in bad:
            print(b)
        return 1 if bad else 0
    if verb == "status":
        p = P()
        st = read_json(p.file, {}) or {}
        if argv[1:2] == ["--json"]:
            print(json.dumps(dict(st, current=link_sha(p.current), prev=link_sha(p.prev)), sort_keys=True))
        else:
            print("current %s · prev %s · %s %s" % ((link_sha(p.current) or "none")[:12],
                                                   (link_sha(p.prev) or "none")[:12], st.get("result", "-"),
                                                   st.get("reason", "")))
        return 0
    sys.stderr.write(__doc__.split("Usage:")[1].split("Seams")[0])
    return 2


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except KeyboardInterrupt:
        sys.exit(130)
    except OSError as e:
        if e.errno == errno.ENOSPC:
            sys.stderr.write("fleet-pod-update: the pod's disk is full\n")
            sys.exit(1)
        raise
