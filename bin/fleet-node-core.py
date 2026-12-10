#!/usr/bin/env python3
"""fleet-node-core.py — the machine's root core: the ONLY fleet program that needs
root, and all it does is a fixed table (issue #3555, EPIC #3500 C13).

`com.claude-fleet.node-core` (macOS LaunchDaemon) / `fleet-node-core.service`
(a Linux host's systemd unit) runs `serve` as root. It opens no network port and
reads nothing the hub sends: it listens on ONE local socket,
/var/run/fleet-node-core.sock (0660, the peer's group), and every connection is
checked first — the peer's uid (getpeereid: LOCAL_PEERCRED on macOS, SO_PEERCRED
on Linux) must be the node daemon's account (FLEET_NODE_CORE_PEER: `_fleetnode` /
`fleetnode` once C14 made it, else root — read again on every connection, so the
seat is the one peer the moment `install --seat` makes it, #3668); anyone else is
cut off and logged before a byte is read.

A request is one line {"op", "args"} — not one key more (bin/fleet_node_core.py
holds the wire half). The table, written here and nowhere else:

  run-as   {login, job}   start one of <login>'s jobs as <login>: a unit of the
                          account task table (the runtime's launchd templates,
                          fleet-node-supervisor.py's `account_units` — never an
                          argv) or `svc:<name>` of its service register. Answers
                          {"ok", "pid"} at the start and {"exit": rc} at the end,
                          on the same connection; one copy per (login, job) — a
                          resident one (service, KeepAlive unit) of the core's
                          still running is followed ({"ok", "pid", "following"},
                          then its exit), a periodic one answers {"error": "running"}.
                          A service it started is recorded in <state>/core/jobs.json
                          (pid + the kernel's start time): the next core takes that
                          one process back — never a second copy, never an argv match
  stop-as  {login, job}   stop that job (its process group: TERM, 5 s, KILL)
  exec-as  {login, argv}  run argv as <login> and answer its rc + output; argv[0]
                          must be a file under <current>/bin/ (runas.go's
                          prepCmd rule, moved here), root-owned, nobody else may write.
                          With the caller's stdin / stdout / stderr on the request
                          (SCM_RIGHTS, exactly 3 — #3669: the seated node program's
                          `ccquota core-exec`) it runs on them instead: {"ok","pid"}
                          then {"exit": rc}, stopped when the caller's connection goes
  kill     {pid}          TERM, 5 s, KILL — only a process of a managed login or a
                          job this core started
  machine  {job, action}  a machine job (#3668) by its NAME in the core's own table
                          (fleet-node-supervisor.py machine_table: the table's
                          children and tasks, the entry's listener + revocation
                          follower, the test runner) — never an argv; a "seat_agent" job
                          (the node program, #3669) while <state>/seat-agent is on is the
                          seat's own to start: stop / held only, for its root copy. action start
                          (as root, one copy; {"ok","pid"} then {"exit"}) · stop
                          (its job, or the root process running exactly that job's
                          command — what the root daemon left at the handover) ·
                          held (what holds its reload, read-only) · hup (SIGHUP, only
                          a job whose table entry reloads on it)
  sweep    {}             the leftover sweep (plists to the attic, launchctl bootout)
  entry    {}             one entry-port pass: converge (host key, keys files, sshd -t,
                          com.apple.access_ssh) + the audit
  egress   {}             one pass of the trial logins' pf anchor `fleet-trial` (WACK C3,
                          fleet_trial_egress.py): the hub's mode + trial logins, the
                          anchor rebuilt whole, the pflog reader started / stopped
  report   {kind}         read-only: table · fda (Full Disk Access of the core's chain)
                          · tenants (sudo -l -U, the sudoers files) · lanes (the
                          refused lanes in the node program's books)
  memguard {level}        fleet-memguard.sh --once as root (once · report)
  power    {profile}      spotlight-off (macOS): fleet-spotlight.sh off --tick ·
                          wallpaper-off (macOS): fleet-wallpaper.sh off --tick
  switch   {sha}          the release in <state>/staging/<sha>/ (the seated
                          updater's, #3670) or <root>/<sha>/ (a root updater's):
                          staging is first COPIED to root's own <root>/.incoming-<sha>
                          (new inodes, modes reset), the pinned tools its staged.json
                          names put into <root>/tools/ from the release's verified
                          artifacts, ITS signature re-checked with the core's own key
                          (<state>/release.pub) and every file's digest, bin/ccquota
                          signed with the machine's identity (fleet_node_codesign.py),
                          moved in, the trust anchor kept (a re-pin, revoked ids —
                          the core is its only writer, #3835), then `.prev` = old,
                          `current` = new
  rollback {}             `current` ↔ `.prev`, the target re-checked the same way
  update   {step}         the seated updater's root half (#3670): <current>/bin/
                          fleet-node-update.py root <step> as root — outside (cache,
                          admin agents, account links) · credsep (its code copy) ·
                          prune (retired releases); a step name, never an argv
  trial    {login, action} a trial login's processes (claude-fleet WACK C4,
                          bin/fleet_trial.py): renice (nice 10) · pause (SIGSTOP) ·
                          resume (SIGCONT, nice 0) — every process of that managed
                          login's uid, found by the core itself; never a pid, never
                          root or an unmanaged login

A login must be a managed one (<state>/accounts.json); never uid 0. Anything else —
another op, an extra key, a wrong type, an argv outside bin/, an unsigned release —
is answered {"refused": op}, runs nothing, and is one line in the core log
(/var/log/fleet-node-core.log: time · peer uid · op · args digest · why); more than
FLEET_NODE_CORE_ALERT_N (10) refusals in a minute write ONE alert,
<state>/core/alert.json, which the node daemon carries on. `account adopt|release`
is not in the table: only a person with sudo does that.

No core installed = every caller's old road (fleet_node_core.available() false),
byte for byte (共同约定 11). A new privileged op is a BREAK-IT row first, then a
line here.

Usage:
  fleet-node-core.py serve                       the daemon (what launchd / systemd runs)
  fleet-node-core.py call <op> [<args JSON>] [--follow]
                                                 one request, the reply on stdout; exit 0 ok
                                                 · 2 refused · 1 error / no core. --follow
                                                 (run-as · machine start): wait for the job and exit
                                                 with its rc;
                                                 SIGTERM asks stop-as first (the node daemon's
                                                 child for a job the core runs)
  fleet-node-core.py status [--check]            installed · socket · refusals; --check: 0 serving
                                                 · 1 installed, not answering · 2 not installed
  fleet-node-core.py verify <dir>                the switch's check on a release dir, offline
  fleet-node-core.py install | uninstall | install --check

Seams: FLEET_NODE_CORE_SOCK · FLEET_NODE_CORE_LOG · FLEET_NODE_CORE_PEER ·
FLEET_NODE_CORE_PEER_UID (FLEET_NODE_TEST only) · FLEET_NODE_CORE_ALERT_N ·
FLEET_NODE_STATE · FLEET_NODE_ROOT · FLEET_NODE_RUNTIME · FLEET_NODE_LOG ·
FLEET_NODE_TABLE / FLEET_NODE_PASSWD (the supervisor's; under FLEET_NODE_TEST the
fake passwd also names the seat) · FLEET_NODE_TEST=1.
"""
from __future__ import print_function

import os
import sys

# The node daemon's stand-in (`call … --follow`, one per account job a minute):
# it needs the wire alone. Importing the rest below compiled the supervisor's 8k
# lines again in every stand-in — 0.25 s of CPU each, a few a second on a machine
# of nine logins (issue #4231).
if __name__ == "__main__" and sys.argv[1:2] == ["call"]:
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import fleet_node_core
    sys.exit(fleet_node_core.cli_call(sys.argv[2:]))

import base64
import collections
import grp
import hashlib
import importlib.util
import json
import os
import plistlib
import pwd
import re
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import fleet_ed25519  # noqa: E402
import fleet_node_core as wire  # noqa: E402

# the release trust (issue #3559): the pinned key, or a key it vouches for
# through the manifest's key_chain that no revocation names — the same rule as
# ccquota and fleet-release-fetch.py, one Python copy
_rv = importlib.util.spec_from_file_location("fleet_release_verify", os.path.join(HERE, "fleet-release-verify.py"))
relverify = importlib.util.module_from_spec(_rv)
_rv.loader.exec_module(relverify)

_spec = importlib.util.spec_from_file_location("fleet_node_supervisor", os.path.join(HERE, "fleet-node-supervisor.py"))
sup = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(sup)

# the machine's fixed signing identity (issue #3433): the core signs a staged
# ccquota with it (#3670); a tree without the sibling signs nothing
codesign = None
if os.path.exists(os.path.join(HERE, "fleet_node_codesign.py")):
    _cspec = importlib.util.spec_from_file_location("fleet_node_codesign", os.path.join(HERE, "fleet_node_codesign.py"))
    codesign = importlib.util.module_from_spec(_cspec)
    _cspec.loader.exec_module(codesign)

# a trial login's processes (claude-fleet WACK C4); a tree without it acts on none
fleet_trial = None
if os.path.exists(os.path.join(HERE, "fleet_trial.py")):
    _tspec = importlib.util.spec_from_file_location("fleet_trial", os.path.join(HERE, "fleet_trial.py"))
    fleet_trial = importlib.util.module_from_spec(_tspec)
    _tspec.loader.exec_module(fleet_trial)

# the admin seat's gate placement (issue #3696); a tree without it places nothing
admin_seat = None
if os.path.exists(os.path.join(HERE, "fleet_admin_seat.py")):
    _aspec = importlib.util.spec_from_file_location("fleet_admin_seat", os.path.join(HERE, "fleet_admin_seat.py"))
    admin_seat = importlib.util.module_from_spec(_aspec)
    _aspec.loader.exec_module(admin_seat)

# the supervisor's word, so a Linux sandbox with a fake launchctl is a Mac to both
MAC = sup.MAC
DARWIN = sys.platform == "darwin"   # the kernel's: which peer-credential call answers
LABEL = "com.claude-fleet.node-core"
SYSTEMD_UNIT = "fleet-node-core.service"
SHA_RE = re.compile(r"^[0-9a-f]{40}$")
LEVELS = ("once", "report")
MACHINE_ACTIONS = ("start", "stop", "held", "hup")
REPORTS = ("table", "fda", "tenants", "lanes")
MACHINE = "@machine"     # the book's login for a machine job: no login is spelled so
# profile -> the root script that does it (macOS)
PROFILES = {"spotlight-off": ("fleet-spotlight.sh", ["off", "--tick"]),
            "wallpaper-off": ("fleet-wallpaper.sh", ["off", "--tick"])}
# the seated updater's root half (#3670): `fleet-node-update.py root <step>`,
# step -> its time limit
UPDATE_STEPS = {"outside": 900, "credsep": 400, "prune": 600}
TOOLS = ("claude", "codex", "tmux")
TOOL_FILE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
EXEC_TIMEOUT = 1800
OUT_MAX = 65536
CORE_SH = ('TMPDIR="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null)"; [ -n "$TMPDIR" ] || '
           '{ TMPDIR="/tmp/claude-fleet-$(id -u)"; mkdir -p -m 700 "$TMPDIR" 2>/dev/null; }; export TMPDIR; exec "$@"')
# what a staged release may carry beside its signed files: the updater's own
# products, each checked another way below
STAGE_EXTRAS = (".release/staged.json", ".release/manifest.json", ".release/manifest.sig", "bin/ccquota")


def env(name, default):
    v = os.environ.get(name)
    return default if v is None or v == "" else v


def testing():
    return env("FLEET_NODE_TEST", "") == "1"


def now():
    return time.time()


def iso(t=None):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now() if t is None else t))


class Paths(object):
    def __init__(self):
        self.state = env("FLEET_NODE_STATE", "/var/db/fleet-node")
        self.root = env("FLEET_NODE_ROOT", sup.DEFAULT_ROOT)
        self.runtime = env("FLEET_NODE_RUNTIME", os.path.join(self.root, "current"))
        self.log = env("FLEET_NODE_LOG", "/var/log/fleet-node")
        self.core_log = env("FLEET_NODE_CORE_LOG", "/var/log/fleet-node-core.log")
        self.sock = wire.sock_path()
        self.current = os.path.join(self.root, "current")
        self.prev = os.path.join(self.root, ".prev")
        self.pubkey = os.path.join(self.state, "release.pub")
        self.staging = os.path.join(self.state, "staging")
        self.core = os.path.join(self.state, "core")
        self.alert = os.path.join(self.core, "alert.json")
        self.daemon_dir = env("FLEET_NODE_DAEMON_DIR", "/Library/LaunchDaemons" if MAC else "/etc/systemd/system")
        self.unit = os.path.join(self.daemon_dir, LABEL + ".plist" if MAC else SYSTEMD_UNIT)

    def rel(self, sha):
        return os.path.join(self.root, sha)


class Refused(Exception):
    pass


# ------------------------------------------------------------- the peer --------
def peer_uid(conn):
    """The connecting process's uid, from the kernel — never from the request."""
    if DARWIN:
        b = conn.getsockopt(0, 1, 76)          # SOL_LOCAL, LOCAL_PEERCRED: struct xucred
        return struct.unpack_from("<II", b)[1]
    b = conn.getsockopt(socket.SOL_SOCKET, getattr(socket, "SO_PEERCRED", 17), struct.calcsize("3i"))
    return struct.unpack("3i", b)[1]


def allowed_peer():
    """(uid, gid) the core takes requests from: the node daemon's account."""
    if testing() and env("FLEET_NODE_CORE_PEER_UID", ""):
        u = int(env("FLEET_NODE_CORE_PEER_UID", "0"))
        return u, os.getegid()
    names = [env("FLEET_NODE_CORE_PEER", "")] if env("FLEET_NODE_CORE_PEER", "") else ["_fleetnode", "fleetnode"]
    if testing() and env("FLEET_NODE_PASSWD", ""):
        # a sandbox's seat (#3668): the fake passwd names it, or the peer is root
        fake = sup.read_json(env("FLEET_NODE_PASSWD", ""), {}) or {}
        for n in names:
            if isinstance(fake.get(n), dict):
                return int(fake[n]["uid"]), int(fake[n]["gid"])
        return 0, 0
    for n in names:
        try:
            pw = pwd.getpwnam(n)
            return pw.pw_uid, pw.pw_gid
        except KeyError:
            continue
    return 0, 0


# ------------------------------------------------------------- the table -------
def check_request(line):
    """(op, args) of a well-formed request inside the table, else Refused(op, why)."""
    try:
        req = json.loads(line.decode("utf-8"))
    except (ValueError, UnicodeDecodeError):
        raise Refused("?", "not one line of JSON")
    if not isinstance(req, dict):
        raise Refused("?", "not a JSON object")
    op = req.get("op")
    op_s = op if isinstance(op, str) and len(op) <= 32 else "?"
    if set(req) != {"op", "args"}:
        raise Refused(op_s, "keys %s — only op and args" % sorted(req))
    if op not in wire.OPS:
        raise Refused(op_s, "not in the table")
    args = req["args"]
    want = wire.OPS[op]
    if not isinstance(args, dict) or set(args) != set(want):
        raise Refused(op, "args %s — %s takes %s" % (sorted(args) if isinstance(args, dict) else type(args).__name__,
                                                      op, sorted(want)))
    for k, t in want.items():
        v = args[k]
        if t is int and (isinstance(v, bool) or not isinstance(v, int)):
            raise Refused(op, "%s is not an integer" % k)
        if not isinstance(v, t):
            raise Refused(op, "%s is not a %s" % (k, t.__name__))
    return op, args


def managed_login(paths, login):
    """(uid, gid, home) of a login the daemon manages, else Refused."""
    if not sup.LOGIN_RE.match(login):
        raise Refused(None, "login %r is not a login name" % login)
    acc = sup.read_json(os.path.join(paths.state, "accounts.json"), {}) or {}
    if not isinstance(acc, dict) or not (acc.get(login) or {}).get("managed"):
        raise Refused(None, "login %s is not managed here (accounts.json)" % login)
    ident = sup.account_ident(login)
    if ident is None or ident[0] == 0:
        raise Refused(None, "login %s has no account (or is root)" % login)
    return ident


def resolve_job(paths, login, job, ident):
    """The entry for (login, job) the supervisor would build — from the table, never
    from the request — else Refused."""
    sp = sup.Paths()
    m = sup.TASK_JOB_RE.match(job)
    if job.startswith("task:"):
        # an agent task's attempt (#3668): the entry from the register, the slot,
        # attempt and manual time only fill its window and prompt
        if not m:
            raise Refused(None, "job %r is not task:<name>@<day>#<attempt>[~<manual>][+<slot>]" % job)
        name, day, attempt, manual = m.group(1), m.group(2), int(m.group(3)), m.group(4)
        slot_t = int(m.group(5)) if m.group(5) else None
        for lg, nm, path, svc, why in sup.service_files(sp):
            if lg == login and nm == name:
                if svc is None or svc.get("kind") != "task":
                    raise Refused(None, "%s/%s is not a runnable task: %s" % (login, name, why or "a service"))
                ms = svc.get("managed_schedule")
                if (manual or slot_t) and not ms and (slot_t or not re.match(r"^[0-9]{4}$", manual or "")):
                    raise Refused(None, "task %s/%s is not a managed schedule — no run id or slot" % (login, name))
                if ms and not manual and not slot_t:
                    # a managed attempt with no slot would admit as slot "0" (task S9F7)
                    raise Refused(None, "managed schedule %s/%s: the job names no slot" % (login, name))
                # a paused managed schedule still runs a run-now (the supervisor's rule)
                if svc.get("state", "enabled") != "enabled" and not (
                        ms and not ms.get("deleted") and (manual or "").startswith("manual-")):
                    raise Refused(None, "task %s/%s is stopped" % (login, name))
                return sup.task_entry(sp, svc, ident, day, attempt, manual, slot_t)
        raise Refused(None, "no task %s/%s in the register" % (login, name))
    if job.startswith("svc:"):
        name = job[4:]
        if not sup.SVC_NAME_RE.match(name):
            raise Refused(None, "job %r is not a service name" % job)
        for lg, nm, path, svc, why in sup.service_files(sp):
            if lg == login and nm == name:
                if svc is None or svc.get("kind", "service") != "service":
                    raise Refused(None, "service %s/%s is not runnable: %s" % (login, name, why or "a task"))
                return sup.service_entry(sp, svc, path, ident)
        raise Refused(None, "no service %s/%s in the register" % (login, name))
    for u in sup.account_units(sp, sup.load_table(sp)):
        u = sup.account_unit_for(u, ident[2])
        if u is not None and u["name"] == job:
            return sup.account_entry(u, login, ident, sup.brew_prefix())
    raise Refused(None, "job %r is not in the account task table" % job)


def bin_file(paths, argv0):
    """argv[0] resolved, if it is a file under <current>/bin/ root may run."""
    rt_bin = os.path.realpath(os.path.join(paths.runtime, "bin"))
    real = os.path.realpath(argv0)
    if not real.startswith(rt_bin + os.sep) or not os.path.isfile(real):
        raise Refused(None, "argv[0] %s is not a file under %s/" % (argv0, rt_bin))
    if not sup.trusted(real):
        raise Refused(None, "argv[0] %s is not root-owned, or someone else may write it" % argv0)
    return real


def close_fds(fds):
    for fd in fds or ():
        try:
            os.close(fd)
        except OSError:
            pass


def interp(path):
    if path.endswith(".py"):
        return ["/usr/bin/python3", "-I", path]
    if path.endswith(".sh"):
        return ["/bin/bash", path]
    return [path]


def proc_uid(pid):
    try:
        if os.path.isdir("/proc/%d" % pid):
            return os.stat("/proc/%d" % pid).st_uid
        out = subprocess.run(["/bin/ps", "-o", "uid=", "-p", str(pid)], capture_output=True, text=True,
                             timeout=10).stdout.strip()
        return int(out) if out else None
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def stop_group(pid, grace=5.0, group=True):
    """TERM the process group (a job of ours: its own session) or, group=False,
    the one process; KILL what is left after grace."""
    sup.stop_processes([(pid, group and (sup.child_group(pid) or not sup.pid_alive(pid)))], grace)
    return not sup.pid_alive(pid)


def job_born(pid):
    """When the kernel says <pid> started (ps lstart, C locale), or "" — with the
    pid, which process it is: a pid given to another process later reads otherwise."""
    try:
        out = subprocess.run(["/bin/ps", "-o", "lstart=", "-p", str(int(pid))], capture_output=True, text=True,
                             timeout=10, env={"LC_ALL": "C", "PATH": "/usr/bin:/bin"}).stdout
    except (OSError, ValueError, subprocess.SubprocessError):
        return ""
    return " ".join(out.split())


class KeptJob(object):
    """A service an earlier core started and this one took back by its own record
    (BREAK-IT core-restart-doubles-service): not our child, so its end is polled
    and its rc is not known (0, as a stand-in that outlived its core answers)."""

    def __init__(self, pid, born):
        self.pid, self.born, self.returncode = int(pid), born, None

    def poll(self):
        if self.returncode is None and not (sup.pid_alive(self.pid) and job_born(self.pid) == self.born):
            self.returncode = 0
        return self.returncode

    def wait(self):
        while self.poll() is None:
            time.sleep(0.5)
        return self.returncode


def stray_copies(ent, held=()):
    """The live copies of an account unit no book of this core holds (issue #4231):
    an orphan (PPID 1) running as the unit's login that reads as the unit
    (sup.account_proc_is). A core restart — every release switch — forgot the jobs
    it ran, and they ran on: the new core started another copy at the next run-as,
    and stop-as could not stop the old one. A 15-core machine was found with eight
    fleet-webhook.sh of one login and four of a login with no session. Only a unit
    of the account table, never a service or an agent task."""
    if not ent.get("unit") or not ent.get("uid"):
        return []
    try:
        out = subprocess.check_output(["ps", "-axo", "pid=,ppid=,uid=,command="], stderr=subprocess.DEVNULL,
                                      timeout=20).decode("utf-8", "replace")
    except Exception:
        return []
    found = []
    for line in out.splitlines():
        w = line.split(None, 3)
        if len(w) < 4 or not (w[0].isdigit() and w[1] == "1" and w[2].isdigit()):
            continue
        pid = int(w[0])
        if pid in held or int(w[2]) != ent["uid"] or not sup.account_proc_is(ent, w[3]):
            continue
        found.append(pid)
    return found


def stop_strays(ent, held=()):
    """Stop every stray copy of <ent> (stray_copies) -> how many went. A copy that
    leads its own group (a job of ours: start_new_session) goes with its group —
    the webhook's handler with it."""
    n = 0
    for pid in stray_copies(ent, held):
        try:
            group = os.getpgid(pid) == pid
        except OSError:
            continue
        if stop_group(pid, group=group):
            n += 1
    return n


# ------------------------------------------------------------- releases --------
def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def code_files():
    """Every file of bin/ this process runs: itself, the siblings it imported
    (fleet_node_core, fleet_ed25519, …) and the ones it exec'd as modules
    (fleet-node-supervisor.py, fleet-release-verify.py, …). A switch that changed
    only a sibling still brings new core code — the sweep that booted the core
    out lives in the supervisor's file, and a core that hashed only itself kept
    the old one in memory after the release that fixed it (issue #3959)."""
    names = {os.path.basename(os.path.abspath(__file__))}
    for m in list(sys.modules.values()) + [relverify, sup, codesign, admin_seat]:
        f = getattr(m, "__file__", None) if m is not None else None
        if f and os.path.dirname(os.path.abspath(f)) == HERE:
            names.add(os.path.basename(f))
    return sorted(names)


def code_digest(bindir, names):
    """One digest over <bindir>/<name> for each name; a missing file counts."""
    h = hashlib.sha256()
    for n in names:
        try:
            d = sha256_file(os.path.join(bindir, n))
        except OSError:
            d = "-"
        h.update(("%s %s\n" % (n, d)).encode())
    return h.hexdigest()


def read_pub(path):
    try:
        with open(path) as f:
            kind, b64 = f.read().split()[:2]
        raw = base64.b64decode(b64)
    except (OSError, ValueError, TypeError):
        return None
    return raw if kind == "ed25519" and len(raw) == 32 else None


def signed_manifest(paths, d, sha):
    """(manifest, None) when <d>/.release/manifest.json is release <sha>'s, signed
    by the core's own key; else (None, why)."""
    pub = read_pub(paths.pubkey)
    if pub is None:
        return None, "no release key at %s" % paths.pubkey
    try:
        with open(os.path.join(d, ".release", "manifest.json"), "rb") as f:
            mb = f.read()
        with open(os.path.join(d, ".release", "manifest.sig")) as f:
            sig = base64.b64decode(f.read().strip())
    except (OSError, ValueError, TypeError) as e:
        return None, "no signed manifest: %s" % e
    try:
        m = json.loads(mb.decode("utf-8"))
    except ValueError:
        return None, "manifest is not JSON"
    if not isinstance(m, dict):
        return None, "manifest is not JSON"
    # the pinned key, or one it vouches for through the key_chain that no
    # revocation names (issue #3559)
    signer, why = relverify.signer_of(pub, m, known=relverify.load_revoked(paths.pubkey + ".revoked")[0])
    if signer is None:
        return None, why
    if not fleet_ed25519.verify(signer, mb, sig):
        return None, "the signature is not the machine's release key's"
    if m.get("schema") != 1 or m.get("sha") != sha:
        return None, "manifest names %s, not %s" % (m.get("sha") if isinstance(m, dict) else None, sha)
    return m, None


def keep_trust(paths, d, sha):
    """What a release that just verified taught the machine's trust anchor
    (issue #3835): every revoked id its chain's roots signed (<pin>.revoked only
    ever grows) and a root the pin vouched for directly becoming the pin (the old
    kept as <pin>.prev) — fleet-release-verify.py's one rule, the same ccquota's
    Trust.Keep follows. The core is the ONLY writer of the anchor on a seated
    machine: `_fleetnode` reads it and never writes it. Lines to log ([] = nothing
    learned); an OSError is the caller's to log, never the switch's."""
    m, why = signed_manifest(paths, d, sha)
    if why:
        return []
    pub = read_pub(paths.pubkey)
    revp = paths.pubkey + ".revoked"
    _, t = relverify.signer_of(pub, m, known=relverify.load_revoked(revp)[0])
    if not isinstance(t, tuple):
        return []
    _, rev, ver, repin = t
    said = []
    have, hver = relverify.load_revoked(revp)
    if (rev - have) or ver > hver:
        relverify.save_revoked(revp, rev, ver)
        said.append("revoked %s (v%d)" % (" ".join(sorted(rev - have)) or "-", max(ver, hver)))
    if repin is not None and repin != pub:
        with open(paths.pubkey) as f:
            cur = f.read()
        for path, body in ((paths.pubkey + ".prev", cur), (paths.pubkey, relverify.key_line(repin) + "\n")):
            tmp = "%s.tmp.%d" % (path, os.getpid())
            with open(tmp, "w") as f:
                f.write(body)
            os.chmod(tmp, 0o644)
            os.replace(tmp, path)
        said.append("re-pinned to the root %s (vouched for by %s; the old kept as %s.prev)"
                    % (relverify.key_id(repin), relverify.key_id(pub), paths.pubkey))
    return said


def identity(paths):
    """The machine's fixed signing identity (issue #3433), or None: signing off."""
    return codesign.Identity(paths.state) if codesign and codesign.enabled() else None


def verify_release(paths, d, sha):
    """None when <d> is release <sha> exactly as its signed manifest says, by the
    core's own key; else why not. Every listed file present with its size and
    digest, every artifact present likewise, nothing unlisted but the updater's
    own products: bin/ccquota (the release's ccquota artifact, or that artifact
    re-signed with the machine's identity — the signature must satisfy the
    identity's requirement, #3670: the identity's key is root's, so only the core
    or a root updater made it) and tools/ links into <root>/tools/<tool>/<sha256>/
    (an artifact's digest) whose bytes are an artifact of the release."""
    m, why = signed_manifest(paths, d, sha)
    if why:
        return why
    listed = set()
    for fl in m.get("files") or []:
        p = str(fl.get("path", ""))
        if not p or p.startswith("/") or ".." in p.split("/"):
            return "manifest path %r" % p
        full = os.path.join(d, p)
        try:
            st = os.lstat(full)
        except OSError:
            return "%s: missing" % p
        if not stat.S_ISREG(st.st_mode):
            return "%s: not a regular file" % p
        if st.st_size != fl.get("size") or sha256_file(full) != fl.get("sha256"):
            return "%s: digest does not match the manifest" % p
        listed.add(p)
    arts = {}
    for a in m.get("artifacts") or []:
        name = str(a.get("name", ""))
        if not name or "/" in name or name.startswith("."):
            return "artifact name %r" % name
        arts[name] = a
        full = os.path.join(d, ".release", "artifacts", name)
        if not os.path.lexists(full):
            continue
        if not os.path.isfile(full) or os.path.islink(full):
            return "artifact %s: not a regular file" % name
        if os.path.getsize(full) != a.get("size") or sha256_file(full) != a.get("sha256"):
            return "artifact %s: digest does not match the manifest" % name
        listed.add(".release/artifacts/" + name)
    digests = set(a.get("sha256") for a in arts.values())
    owner = os.lstat(d).st_uid
    tools = os.path.realpath(os.path.join(paths.root, "tools"))
    for top, dirs, files in os.walk(d):
        for n in files + [x for x in dirs if os.path.islink(os.path.join(top, x))]:
            full = os.path.join(top, n)
            rel = os.path.relpath(full, d)
            if rel in listed:
                continue
            if rel.startswith("tools/bin/"):
                real = os.path.realpath(full)
                h = os.path.basename(os.path.dirname(real))
                # <tools>/<tool>/<the tool's digest>/<file>: a helper sits beside its
                # tool, so its own bytes are another artifact of the release
                if not (os.path.islink(full) and real.startswith(tools + os.sep) and h in digests
                        and os.path.isfile(real) and sha256_file(real) in digests):
                    return "%s: not a link to a release artifact in %s" % (rel, tools)
                continue
            if rel == "bin/ccquota":
                if os.path.islink(full) or not os.path.isfile(full):
                    return "bin/ccquota: not a regular file"
                if ccquota_artifact(arts, sha256_file(full)):
                    continue
                ident = identity(paths)
                if ident and ident.info() and ident.satisfies(full)[0]:
                    continue
                return "bin/ccquota: not the release's ccquota artifact, nor signed with the machine's identity"
            if rel in STAGE_EXTRAS:
                if os.path.islink(full) or not os.path.isfile(full):
                    return "%s: not a regular file" % rel
                continue
            if wire.pyc_source(rel) in listed:
                # root's bytecode of a listed module (#3318): the release's owner's
                # own regular file, nobody else may write it
                st = os.lstat(full)
                if stat.S_ISREG(st.st_mode) and st.st_uid == owner and not st.st_mode & 0o022:
                    continue
                return "%s: bytecode not the release owner's own" % rel
            return "%s: not in the signed manifest" % rel
    return None


def ccquota_artifact(arts, h):
    """The name of the release's ccquota artifact with digest <h>, or None."""
    for k, a in sorted(arts.items()):
        if k.startswith("ccquota-") and a.get("sha256") == h:
            return k
    return None


def private_copy(src, dst):
    """<src> (the seat's staging, #3670) copied to <dst> as root's own: new inodes
    — no file the seat still holds open is ever the one checked — links kept as
    links (verify judges them), a FIFO / device refused, every mode reset (no
    setuid, no group or other write)."""
    shutil.rmtree(dst, ignore_errors=True)
    # a seat's bytecode never crosses: root compiles its own after the check (#3318)
    shutil.copytree(src, dst, symlinks=True, ignore=shutil.ignore_patterns("__pycache__"))
    for top, dirs, files in os.walk(dst):
        for n in [top] + [os.path.join(top, x) for x in dirs + files]:
            st = os.lstat(n)
            if stat.S_ISLNK(st.st_mode):
                if os.geteuid() == 0:
                    os.lchown(n, 0, 0)
                continue
            if os.geteuid() == 0:
                os.chown(n, 0, 0)
            if stat.S_ISDIR(st.st_mode):
                os.chmod(n, 0o755)
            else:
                os.chmod(n, 0o755 if st.st_mode & 0o111 else 0o644)


def install_tools(paths, d, sha):
    """The pinned tools a seated updater staged (#3670): it cannot write the root
    cache, so its .release/staged.json names each `tools/bin` link's target
    `<tool>/<digest>/<file>` and the artifact that fills it. Each is checked
    against the signed manifest — <digest> an artifact's, the tool's own file
    exactly that artifact, a helper any artifact of the release — and copied into
    <root>/tools/ from <d>'s verified artifacts. None, or why not."""
    m, why = signed_manifest(paths, d, sha)
    if why:
        return why
    sj = os.path.join(d, ".release", "staged.json")
    if not os.path.lexists(sj):
        return None
    if os.path.islink(sj) or not os.path.isfile(sj):
        return ".release/staged.json: not a regular file"
    try:
        with open(sj) as f:
            want = (json.load(f) or {}).get("tools") or {}
    except (OSError, ValueError, AttributeError):
        return ".release/staged.json: not JSON"
    if not isinstance(want, dict):
        return ".release/staged.json: tools is not a map"
    arts = {str(a.get("name")): a for a in m.get("artifacts") or [] if isinstance(a, dict)}
    digests = set(a.get("sha256") for a in arts.values())
    for key, name in sorted(want.items()):
        parts = str(key).split("/")
        if len(parts) != 3 or parts[0] not in TOOLS or not SHA256_RE.match(parts[1]) \
                or not TOOL_FILE_RE.match(parts[2]):
            return "staged tool %r" % key
        tool, h, fname = parts
        a = arts.get(str(name))
        if a is None or h not in digests:
            return "staged tool %s: %r is not an artifact of the release" % (key, name)
        if fname == tool and a.get("sha256") != h:
            return "staged tool %s: %s is not that digest" % (key, name)
        src = os.path.join(d, ".release", "artifacts", str(name))
        if os.path.islink(src) or not os.path.isfile(src) or sha256_file(src) != a.get("sha256"):
            return "staged tool %s: artifact %s does not match the manifest" % (key, name)
        tdir = os.path.join(paths.root, "tools", tool, h)
        dst = os.path.join(tdir, fname)
        if os.path.isfile(dst) and not os.path.islink(dst) and sha256_file(dst) == a.get("sha256"):
            continue
        os.makedirs(tdir, 0o755, exist_ok=True)
        tmp = "%s.tmp-core-%d" % (dst, os.getpid())
        shutil.copyfile(src, tmp)
        os.chmod(tmp, 0o755)
        os.rename(tmp, dst)
    return None


def sign_ccquota(paths, d, sha, log):
    """The staged ccquota signed with the machine's ONE identity (issue #3433), as
    the stage did before the updater left root (#3670) — only the artifact's own
    bytes are signed. None, or why the switch is refused (a signature that does not
    satisfy the identity); no identity can be made ⇒ ad-hoc, as before."""
    ident = identity(paths)
    cq = os.path.join(d, "bin", "ccquota")
    if not ident or not os.path.isfile(cq):
        return None
    m, why = signed_manifest(paths, d, sha)
    if why:
        return why
    arts = {str(a.get("name")): a for a in m.get("artifacts") or [] if isinstance(a, dict)}
    if not ccquota_artifact(arts, sha256_file(cq)):
        return None     # signed already (a root updater's stage)
    try:
        info = ident.ensure()
    except (codesign.CodesignError, OSError) as e:
        log("codesign: no identity — %s; ccquota switched ad-hoc (its TCC grant will not survive)" % e)
        return None
    try:
        ident.sign(cq, info)
    except (codesign.CodesignError, OSError) as e:
        return "codesign: %s" % e
    return None


def swap_link(path, target):
    tmp = "%s.tmp-core-%d" % (path, os.getpid())
    try:
        os.remove(tmp)
    except OSError:
        pass
    os.symlink(target, tmp)
    os.rename(tmp, path)


def link_target(path):
    try:
        return os.path.basename(os.readlink(path).rstrip("/"))
    except OSError:
        return None


def chown_root(top):
    if os.geteuid() != 0:
        return
    for d, dirs, files in os.walk(top):
        for n in [d] + [os.path.join(d, x) for x in dirs + files]:
            os.lchown(n, 0, 0)


# ------------------------------------------------------------- the daemon ------
class Core(object):
    def __init__(self, paths):
        self.p = paths
        self.peer = allowed_peer()      # at start, for the socket's group; re-read per connection
        self.jobs = {}                 # (login, job) -> Popen
        self.lock = threading.Lock()
        self.refusals = collections.deque()
        self.alerted = 0
        self.stop = False
        self.tl = threading.local()     # the peer uid of the connection this thread serves
        self.code = code_files()        # what this process runs, hashed at start (#3959)
        self.me = code_digest(HERE, self.code)

    # -- the log: one line a request (the refused ones are the evidence)
    def log(self, uid, op, args, verdict):
        digest = hashlib.sha256(json.dumps(args, sort_keys=True).encode()).hexdigest()[:12] if args is not None else "-"
        line = "%s peer=%s op=%s args=%s %s\n" % (iso(), uid, op, digest, verdict)
        try:
            fd = os.open(self.p.core_log, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o640)
            with os.fdopen(fd, "a") as f:
                f.write(line)
        except OSError:
            sys.stderr.write(line)

    def refused(self, uid, op, args, why):
        self.log(uid, op, args, "refused: %s" % why)
        t = now()
        with self.lock:
            self.refusals.append(t)
            while self.refusals and self.refusals[0] < t - 60:
                self.refusals.popleft()
            n = len(self.refusals)
            if n > int(env("FLEET_NODE_CORE_ALERT_N", "10")) and t - self.alerted >= 60:
                self.alerted = t
                try:
                    os.makedirs(self.p.core, 0o755, exist_ok=True)
                    sup.write_json(self.p.alert, {"at": t, "count": n, "last": op, "peer": uid, "why": why[:200]})
                except OSError:
                    pass
                self.log(uid, op, args, "ALERT: %d refusals in a minute — one alert written to %s" % (n, self.p.alert))

    # -- one connection
    def handle(self, conn):
        try:
            uid = peer_uid(conn)
        except (OSError, struct.error):
            uid = None
        # per connection (#3668): the moment `install --seat` makes _fleetnode it
        # is the one peer — the root daemon it replaces is cut off in the same step
        peer = allowed_peer()
        if uid != peer[0]:
            self.log(uid, "-", None, "refused: peer uid %s is not the node daemon's (%d) — cut off" % (uid, peer[0]))
            conn.close()
            return
        conn.settimeout(10)
        try:
            line, fds = wire.read_request(conn)
        except (OSError, ValueError, socket.timeout):
            self.refused(uid, "?", None, "no request line")
            conn.close()
            return
        # the caller's stdio for exec-as (#3669): handed on to the job, else closed
        self.tl.fds = fds
        if not line.strip():
            close_fds(fds)
            conn.close()     # the client's `available()` knock: nothing asked, nothing logged
            return
        op, args = "?", None
        try:
            op, args = check_request(line)
            if fds and (op != "exec-as" or len(fds) != wire.FDS_EXEC):
                raise Refused(op, "%d descriptor(s) with %s — only exec-as takes them, exactly %d"
                              % (len(fds), op, wire.FDS_EXEC))
            conn.settimeout(None)
            self.dispatch(conn, uid, op, args)
        except Refused as e:
            op = e.args[0] or op
            # refused before its args were read: the digest is the raw line's
            self.refused(uid, op, args if args is not None else line.decode("utf-8", "replace"), e.args[1])
            self.send(conn, {"refused": op, "why": e.args[1]})
        except Exception as e:     # inside the table, but it failed
            self.log(uid, op, args, "error: %s" % e)
            self.send(conn, {"error": str(e)[:300]})
        finally:
            close_fds(self.tl.fds)
            self.tl.fds = []
            conn.close()

    @staticmethod
    def send(conn, obj):
        try:
            conn.sendall((json.dumps(obj, sort_keys=True) + "\n").encode())
            return True
        except OSError:
            return False

    def dispatch(self, conn, uid, op, args):
        fn = getattr(self, "op_" + op.replace("-", "_"))
        self.tl.uid = uid
        try:
            r = fn(conn, args)
        except Refused as e:
            raise Refused(op, e.args[1])
        if r is not None:
            self.log(uid, op, args, "ok %s" % json.dumps(r, sort_keys=True)[:160])
            self.send(conn, r)

    # -- the ops
    def op_run_as(self, conn, a):
        ident = managed_login(self.p, a["login"])
        ent = resolve_job(self.p, a["login"], a["job"], ident)
        why = sup.account_runnable(ent)
        if why:
            raise Refused(None, why)
        if ent.get("creds"):
            missing = sup.service_creds(sup.Paths(), ent)[1]
            if missing:
                return {"error": "missing credential %s" % ", ".join(missing)}
        key = (a["login"], a["job"])
        with self.lock:
            old = self.jobs.get(key)
        if old is not None and old.poll() is None:
            return self.run_as_again(conn, a, ent, old)
        if ent.get("keepalive"):
            # one copy of a resident unit (#4231): what an earlier core left running goes first
            n = stop_strays(ent, self.held())
            if n:
                self.log(self.tl.uid, "run-as", a, "stopped %d stray cop%s" % (n, "y" if n == 1 else "ies"))
        with self.lock:
            old = self.jobs.get(key)
            if old is not None and old.poll() is None:
                p = None
            else:
                p = self.run_as_start(a, ent, key)
        if p is None:
            return self.run_as_again(conn, a, ent, old)
        self.log(self.tl.uid, "run-as", a, "ok pid %d" % p.pid)
        self.send(conn, {"ok": True, "pid": p.pid})
        rc = p.wait()
        self.jobs_drop(key, p)
        self.send(conn, {"exit": rc})
        return None

    def run_as_again(self, conn, a, ent, old):
        """A start of a job of mine that still runs. A resident one (a service, a
        KeepAlive unit) is FOLLOWED — its pid, then its exit — as op_machine's is
        (task APVZ): the daemon's stand-in for it went (KILLed; a stop-as that
        never arrived at a daemon restart) and this is the daemon starting its
        child again. Answered "running", the new stand-in exited rc 1 and the
        daemon read a healthy service as one that would not start: a start a
        minute for 11 days on a managed Mac (BREAK-IT
        service-running-reads-as-crashloop). A periodic job stays one run."""
        if not ent.get("keepalive"):
            return {"error": "running", "pid": old.pid}
        self.log(self.tl.uid, "run-as", a, "following pid %d" % old.pid)
        self.send(conn, {"ok": True, "pid": old.pid, "following": True})
        rc = old.wait()
        self.jobs_drop((a["login"], a["job"]), old)
        self.send(conn, {"exit": rc})
        return None

    # -- the services this core runs, on disk (BREAK-IT core-restart-doubles-service):
    # a service has its own session and outlives the core — a restart of the core
    # (every release that brings new core code) forgot it, the daemon's stop-as
    # then stopped nothing and its next run-as started a second copy: one leaked
    # generation per restart. <state>/core/jobs.json holds {login, job, pid, the
    # kernel's start time} of each, written by the core alone; the next core takes
    # back the one whose pid AND start time still match — never a process found by
    # its argv. Only services: an account unit runs the release's own code and is
    # replaced by the next start (stop_strays, #4231).
    def jobs_file(self):
        return os.path.join(self.p.core, "jobs.json")

    def jobs_write(self):
        """The record = every live service of the book. The caller holds self.lock."""
        rec = {}
        for (login, job), p in self.jobs.items():
            born = getattr(p, "born", "")
            if login != MACHINE and job.startswith("svc:") and born and p.poll() is None:
                rec["%s\t%s" % (login, job)] = {"pid": p.pid, "born": born}
        try:
            os.makedirs(self.p.core, 0o700, exist_ok=True)
            tmp = "%s.%d" % (self.jobs_file(), os.getpid())
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
            with os.fdopen(fd, "w") as f:
                json.dump(rec, f, sort_keys=True)
            os.rename(tmp, self.jobs_file())
        except OSError as e:
            self.log(os.geteuid(), "jobs", None, "record not written: %s" % e)

    def jobs_drop(self, key, p):
        with self.lock:
            if self.jobs.get(key) is p:
                del self.jobs[key]
                if key[1].startswith("svc:"):
                    self.jobs_write()

    def jobs_load(self):
        """At start: the services an earlier core left running, taken back."""
        path = self.jobs_file()
        if not os.path.exists(path):
            return
        rec = sup.read_json(path, None) if sup.trusted(path) else None
        if not isinstance(rec, dict):
            self.log(os.geteuid(), "jobs", None, "record %s not read (not root's own, or not JSON) — nothing taken back" % path)
            return
        with self.lock:
            for k, v in sorted(rec.items()):
                login, _, job = k.partition("\t")
                pid, born = (v.get("pid"), v.get("born")) if isinstance(v, dict) else (None, None)
                if not (job.startswith("svc:") and isinstance(pid, int) and not isinstance(pid, bool) and pid > 1
                        and isinstance(born, str) and born):
                    continue
                if sup.pid_alive(pid) and job_born(pid) == born:
                    self.jobs[(login, job)] = KeptJob(pid, born)
                    self.log(os.geteuid(), "jobs", None, "kept %s %s pid %d (an earlier core's, born %s)" % (login, job, pid, born))
                else:
                    self.log(os.geteuid(), "jobs", None, "dropped %s %s pid %d (gone, or not the process recorded)" % (login, job, pid))
            self.jobs_write()

    def run_as_start(self, a, ent, key):
        """Popen <ent> as its login and book it — the caller holds self.lock."""
        e = ent["env"]
        if ent.get("service"):
            sup.service_logdir(ent)
            e = dict(e, **sup.service_creds(sup.Paths(), ent)[0])
        fh = self.logfile(a["login"])
        p = subprocess.Popen(sup.periodic_command(ent), stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=fh,
                             env=e, start_new_session=True, close_fds=True,
                             **sup.demote_kw(ent["account"], ent["uid"], ent["gid"], ent["home"]))
        fh.close()
        self.jobs[key] = p
        if ent.get("service"):
            p.born = job_born(p.pid)
            self.jobs_write()
        return p

    def op_stop_as(self, conn, a):
        # only a job of this core's own book: a login being released (no longer
        # managed) still has its running job stopped
        if not sup.LOGIN_RE.match(a["login"]):
            raise Refused(None, "login %r is not a login name" % a["login"])
        with self.lock:
            p = self.jobs.get((a["login"], a["job"]))
        stopped = stop_group(p.pid) if p is not None and p.poll() is None else False
        if isinstance(p, KeptJob) and p.poll() is not None:
            self.jobs_drop((a["login"], a["job"]), p)
        # and a copy an earlier core started (#4231): no book holds it, so before
        # this a login's session unit stopped for «no session» ran on for days
        strays = self.strays_of(a["login"], a["job"])
        if strays:
            self.log(self.tl.uid, "stop-as", a, "stopped %d stray cop%s" % (strays, "y" if strays == 1 else "ies"))
        return {"ok": True, "stopped": bool(stopped or strays)}

    def held(self):
        with self.lock:
            return set(p.pid for p in self.jobs.values() if p.poll() is None)

    def strays_of(self, login, job):
        """stop_strays for (login, job) of the account table — a released login's too."""
        ident = sup.account_ident(login)
        if ident is None or ident[0] == 0 or job.startswith(("svc:", "task:")):
            return 0
        try:
            ent = resolve_job(self.p, login, job, ident)
        except Refused:
            return 0
        return stop_strays(ent, self.held()) if ent.get("keepalive") else 0

    def op_exec_as(self, conn, a):
        uid, gid, home = managed_login(self.p, a["login"])
        argv = a["argv"]
        if not argv or len(argv) > 64 or not all(isinstance(x, str) and len(x) <= 4096 and "\0" not in x for x in argv):
            raise Refused(None, "argv must be 1-64 strings")
        real = bin_file(self.p, argv[0])
        tb = os.path.join(self.p.current, "tools", "bin")
        e = {"HOME": home, "USER": a["login"], "LOGNAME": a["login"], "LANG": sup.NODE_LANG,
             "PATH": "%s:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" % tb,
             "FLEET_CONF_DIR": os.path.join(home, ".config", "claude-fleet"),
             "FLEET_NODE_ROOT": self.p.root, "FLEET_NODE_STATE": self.p.state}
        e.update(sup.node_environment())
        fds, self.tl.fds = list(self.tl.fds or []), []
        if fds:
            return self.exec_stream(conn, a, real, e, uid, gid, home, fds)
        try:
            r = subprocess.run(["/bin/sh", "-c", CORE_SH, "fleet-core"] + interp(real) + argv[1:],
                               stdin=subprocess.DEVNULL, capture_output=True, env=e, timeout=EXEC_TIMEOUT,
                               close_fds=True, **sup.demote_kw(a["login"], uid, gid, home))
            rc, out, err = r.returncode, r.stdout, r.stderr
        except subprocess.TimeoutExpired as x:
            rc, out, err = 124, x.stdout or b"", (x.stderr or b"") + b"\n(timed out)"
        return {"ok": True, "rc": rc, "out": out[-OUT_MAX:].decode("utf-8", "replace"),
                "err": err[-OUT_MAX:].decode("utf-8", "replace")}

    def exec_stream(self, conn, a, real, e, uid, gid, home, fds):
        """exec-as on the caller's own stdin / stdout / stderr (#3669): the node
        program's tenant command, demoted the same way. {"ok","pid"} at the start,
        {"exit": rc} at the end; the caller's connection closing first (its helper
        killed, its deadline past) stops the job's process group. No deadline of
        the core's own: the caller's is the one."""
        try:
            p = subprocess.Popen(["/bin/sh", "-c", CORE_SH, "fleet-core"] + interp(real) + a["argv"][1:],
                                 stdin=fds[0], stdout=fds[1], stderr=fds[2], env=e, start_new_session=True,
                                 close_fds=True, **sup.demote_kw(a["login"], uid, gid, home))
        finally:
            close_fds(fds)
        self.log(self.tl.uid, "exec-as", a, "ok pid %d (stream)" % p.pid)
        self.send(conn, {"ok": True, "pid": p.pid})

        def caller_gone():
            try:
                while conn.recv(64):
                    pass
            except OSError:
                pass
            if p.poll() is None:
                stop_group(p.pid)
        threading.Thread(target=caller_gone, daemon=True).start()
        rc = p.wait()
        self.send(conn, {"exit": rc})
        return None

    # -- the seated daemon's root half (#3668)
    def machine_job(self, name):
        """(entry, is_task) of a machine job by name — from the core's own table,
        never from the request — else Refused."""
        t = sup.machine_table(sup.Paths())
        for kind in ("children", "tasks"):
            for ent in t[kind]:
                if ent.get("name") != name:
                    continue
                if ent.get("account") or ent.get("core") or not ent.get("cmd"):
                    raise Refused(None, "job %r is not a machine job of mine (its own op, or none)" % name)
                return ent, kind == "tasks"
        raise Refused(None, "job %r is not in the machine table" % name)

    def strays(self, ent):
        """Root processes running exactly <ent>'s command that are not in the book:
        what the root daemon left when the seat took over — including the shared
        proxy which exec'd into its role account (#3135)."""
        shared = sup.shared_proxy_pid(ent)
        if shared:
            return [shared]
        full = " ".join(ent["cmd"])
        tail = " ".join(ent["cmd"][1:])
        # macOS's /usr/bin/python3 execs the framework's .../MacOS/Python, so the
        # live argv[0] is not the table's (#4603): the script and its arguments,
        # run directly or by a plain interpreter, are the job too
        script = sup.script_of(ent["cmd"])
        args = ent["cmd"][ent["cmd"].index(script) + 1:] if script in ent["cmd"] else None
        out = []
        try:
            ps = subprocess.run(["/bin/ps", "-axo", "pid=,uid=,command="], capture_output=True, text=True,
                                timeout=20).stdout
        except (OSError, subprocess.SubprocessError):
            return out
        for line in ps.splitlines():
            parts = line.split(None, 2)
            # root's (the core's own uid: 0 on a machine, the sandbox's in a test)
            if len(parts) < 3 or not parts[0].isdigit() or parts[1] != str(os.geteuid()):
                continue
            pid, cmd = int(parts[0]), sup.proc_title_cmd(ent["cmd"][0], parts[2].strip())
            if pid == os.getpid():
                continue
            if cmd == full or (tail and cmd.endswith(" " + tail) and os.path.basename(ent["cmd"][0]) in cmd) \
                    or (args is not None and sup.script_process_is(script, args, cmd)):
                out.append(pid)
        return out

    def machine_log(self, name, task):
        d = os.path.join(self.p.log, "tasks") if task else self.p.log
        os.makedirs(d, 0o755, exist_ok=True)
        path = os.path.join(d, name + ".log")
        try:
            if os.path.getsize(path) > 1 << 20:
                os.rename(path, path + ".1")
        except OSError:
            pass
        fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o644)
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            os.close(fd)
            raise OSError("log %s is not a regular file" % path)
        return os.fdopen(fd, "ab")

    def op_machine(self, conn, a):
        if a["action"] not in MACHINE_ACTIONS:
            raise Refused(None, "action %r — one of %s" % (a["action"], ", ".join(MACHINE_ACTIONS)))
        ent, task = self.machine_job(a["job"])
        if ent.get("seat_agent") and a["action"] in ("start", "hup") and sup.seat_agent_on(sup.Paths()):
            # the node program once root switched it onto the seat (#3669): the seat
            # runs it as itself, root only ever stops the copy it ran before
            raise Refused(None, "job %s runs as the seat, never as root — only stop / held" % a["job"])
        key = (MACHINE, a["job"])
        with self.lock:
            p = self.jobs.get(key)
        mine = p if p is not None and p.poll() is None else None
        if a["action"] == "held":
            pid = mine.pid if mine else next(iter(self.strays(ent)), None)
            return {"ok": True, "held": sup.reload_held(ent, pid) if pid else ""}
        if a["action"] == "hup":
            if ent.get("reload_signal") != "HUP":
                raise Refused(None, "job %s does not reload on SIGHUP" % a["job"])
            pids = [mine.pid] if mine else self.strays(ent)
            for pid in pids:
                try:
                    os.kill(pid, signal.SIGHUP)
                except OSError:
                    pass
            return {"ok": True, "signalled": len(pids)}
        if a["action"] == "stop":
            if mine:
                return {"ok": True, "stopped": stop_group(mine.pid)}
            pids = self.strays(ent)
            stopped = [stop_group(x) for x in pids]  # never short-circuit a later stray
            return {"ok": True, "stopped": all(stopped) if pids else False, "strays": len(pids)}
        # start: one copy — a job of mine still running, or the root daemon's.
        # Mine: the seat's stand-in follows it (its pid, then its exit) instead of
        # being refused — refused, the stand-in exited rc 1 once a minute for days
        # and the seat had nothing to stop when the job's code changed (task APVZ).
        if mine and task:
            self.log(self.tl.uid, "machine", a, "skip: busy %s pid %d" % (a["job"], mine.pid))
            self.send(conn, {"ok": True, "pid": mine.pid, "skipped": True})
            self.send(conn, {"exit": 0})
            return None
        if mine:
            self.log(self.tl.uid, "machine", a, "following pid %d" % mine.pid)
            self.send(conn, {"ok": True, "pid": mine.pid, "following": True})
            rc = mine.wait()
            self.send(conn, {"exit": rc})
            return None
        # Periodic jobs serialize in their exec wrapper, including a previous
        # core's live run. Never scan/kill that run just to start the next tick.
        left = [] if task else self.strays(ent)
        if left:
            # An orphan (PPID 1) no book of this core holds is what an earlier core
            # ran: a core restart — every release switch — forgot it, its stand-in
            # is gone (this start is the daemon asking again), and it runs the old
            # code; answering "running" kept it forever (#4603, as #4231 for the
            # account units). It goes and a fresh copy starts on `current`. A live
            # root daemon's child (its parent alive) remains its own. The shared
            # proxy exec'd AND dropped uid: only the named, validated one.
            for pid in left:
                if sup.pid_parent(pid) != 1 or (ent["name"] == "cred-proxy-shared"
                                                and sup.shared_proxy_pid(ent) != pid):
                    return {"error": "running (left by the root daemon)", "pid": pid}
            for pid in left:
                stop_group(pid, group=sup.child_group(pid))
                self.log(self.tl.uid, "machine", a, "stopped orphan pid %d (an earlier core's copy)" % pid)
            left = self.strays(ent)
        if left:
            return {"error": "running (left by the root daemon)", "pid": left[0]}
        if not sup.trusted(sup.script_of(ent["cmd"])):
            raise Refused(None, "job %s: %s is not root-owned, or someone else may write it"
                          % (a["job"], sup.script_of(ent["cmd"])))
        with self.lock:
            old = self.jobs.get(key)
            if old is not None and old.poll() is None:
                return {"error": "running", "pid": old.pid}
            fh = self.machine_log(a["job"], task)
            p = subprocess.Popen(sup.periodic_command(dict(ent, periodic=task)), stdin=subprocess.DEVNULL, stdout=fh, stderr=fh,
                                 env=sup.machine_env(sup.Paths(), ent.get("env")), start_new_session=True,
                                 close_fds=True)
            fh.close()
            self.jobs[key] = p
        self.log(self.tl.uid, "machine", a, "ok pid %d" % p.pid)
        self.send(conn, {"ok": True, "pid": p.pid})
        rc = p.wait()
        with self.lock:
            if self.jobs.get(key) is p:
                del self.jobs[key]
        self.send(conn, {"exit": rc})
        return None

    def op_sweep(self, conn, a):
        res = sup.sweep(sup.Paths())
        return {"ok": True, "result": json.loads(json.dumps(res, default=str))}

    def op_entry(self, conn, a):
        sp = sup.Paths()
        sup.door_pull(sp)
        b = sup.entry_converge(sp)
        audit = None
        if b is not None:
            try:
                audit = sup.entry_audit(sp)
            except Exception as e:  # the record must never take the pass down
                audit = "audit: %s" % e
        return {"ok": True, "result": json.loads(json.dumps(b, default=str)), "audit": audit}

    def op_egress(self, conn, a):
        return {"ok": True, "result": json.loads(json.dumps(sup.egress_pass(sup.Paths()), default=str))}

    def op_report(self, conn, a):
        if a["kind"] not in REPORTS:
            raise Refused(None, "kind %r — one of %s" % (a["kind"], ", ".join(REPORTS)))
        if a["kind"] == "table":
            return {"ok": True, "table": json.loads(json.dumps(sup.machine_table(sup.Paths()), default=str))}
        if a["kind"] == "fda":
            return {"ok": True, "reading": sup.fda_reading()}
        if a["kind"] == "lanes":
            return {"ok": True, "reading": sup.lane_refusals(sup.Paths())}
        return {"ok": True, "reading": sup.tenants_reading(sup.Paths())}

    def op_kill(self, conn, a):
        pid = a["pid"]
        if pid <= 1:
            raise Refused(None, "pid %d" % pid)
        with self.lock:
            ours = any(p.pid == pid and p.poll() is None for p in self.jobs.values())
        if not ours:
            uid = proc_uid(pid)
            if uid is None:
                return {"ok": True, "gone": True}
            uids = set()
            for login, rec in (sup.read_json(os.path.join(self.p.state, "accounts.json"), {}) or {}).items():
                ident = sup.account_ident(login) if (rec or {}).get("managed") else None
                if ident and ident[0] != 0:
                    uids.add(ident[0])
            if uid not in uids:
                raise Refused(None, "pid %d belongs to uid %s — not a managed login's, not a job of mine" % (pid, uid))
        return {"ok": True, "gone": stop_group(pid, group=ours)}

    def root_script(self, name, args, extra_env, timeout):
        path = os.path.join(self.p.runtime, "bin", name)
        real = bin_file(self.p, path)
        # launchd / systemd hand the core no HOME / TMPDIR: fill a machine job's own
        # (root's home under the state dir), or `set -u` scripts die on $HOME (#3556)
        e = dict(os.environ)
        for k, v in sup.machine_env(sup.Paths(), None).items():
            e.setdefault(k, v)
        e.update(extra_env)
        try:
            r = subprocess.run(interp(real) + args, stdin=subprocess.DEVNULL, capture_output=True, env=e,
                               timeout=timeout, close_fds=True)
            rc, out = r.returncode, r.stdout + r.stderr
        except subprocess.TimeoutExpired as x:
            rc, out = 124, (x.stdout or b"") + b"\n(timed out)"
        return {"ok": True, "rc": rc, "out": out[-4096:].decode("utf-8", "replace")}

    def op_trial(self, conn, a):
        if fleet_trial is None:
            raise Refused(None, "no bin/fleet_trial.py in this release")
        if a["action"] not in fleet_trial.ACTIONS:
            raise Refused(None, "action %r — one of %s" % (a["action"], ", ".join(fleet_trial.ACTIONS)))
        ident = managed_login(self.p, a["login"])
        try:
            got = fleet_trial.act(ident[0], a["action"])
        except ValueError as e:
            raise Refused(None, str(e))
        return dict(ok=True, **got)

    def op_memguard(self, conn, a):
        if a["level"] not in LEVELS:
            raise Refused(None, "level %r — one of %s" % (a["level"], ", ".join(LEVELS)))
        extra = {} if a["level"] == "once" else {"FLEET_MEM_SPIKE_ACTION": "report", "FLEET_MEM_ORPHAN_ACTION": "report"}
        return self.root_script("fleet-memguard.sh", ["--once"], extra, 120)

    def op_power(self, conn, a):
        if a["profile"] not in PROFILES:
            raise Refused(None, "profile %r — one of %s" % (a["profile"], ", ".join(PROFILES)))
        if not MAC and not testing():
            raise Refused(None, "no %s on this system" % a["profile"])
        script, args = PROFILES[a["profile"]]
        return self.root_script(script, args, {}, 300)

    def op_switch(self, conn, a):
        sha = a["sha"]
        if not SHA_RE.match(sha):
            raise Refused(None, "sha %r is not a commit sha" % sha)
        staged = os.path.join(self.p.staging, sha)
        dest = self.p.rel(sha)
        if os.path.isdir(staged) and not os.path.islink(staged):
            if os.path.lexists(dest):
                raise Refused(None, "%s already exists beside the staged copy" % dest)
            # the seat's staging is never the copy checked: root's own, first (#3670)
            inc = os.path.join(self.p.root, ".incoming-%s" % sha)
            try:
                private_copy(staged, inc)
            except (OSError, shutil.Error) as e:
                shutil.rmtree(inc, ignore_errors=True)
                raise Refused(None, "%s: cannot copy the staged release: %s — current stays" % (sha[:12], e))
            why = install_tools(self.p, inc, sha) or verify_release(self.p, inc, sha) or \
                sign_ccquota(self.p, inc, sha, lambda m: self.log(self.tl.uid, "switch", a, m))
            if why:
                shutil.rmtree(inc, ignore_errors=True)
                raise Refused(None, "%s: %s — current stays; the staged copy is kept as evidence" % (sha[:12], why))
            self.compile(inc, a)
            os.rename(inc, dest)
            shutil.rmtree(staged, ignore_errors=True)
        else:
            if not os.path.isdir(dest) or os.path.islink(dest):
                raise Refused(None, "no staged release %s" % sha[:12])
            why = verify_release(self.p, dest, sha)
            if why:
                raise Refused(None, "%s: %s — current stays" % (sha[:12], why))
            self.compile(dest, a)
        # the trust anchor follows the release that just verified — here, as root,
        # never in the seat's fetch (#3835)
        try:
            for n in keep_trust(self.p, dest, sha):
                self.log(self.tl.uid, "switch", a, "trust: " + n)
        except OSError as e:
            self.log(self.tl.uid, "switch", a, "trust: not kept: %s" % e)
        old = link_target(self.p.current)
        if old and old != sha and os.path.isdir(self.p.rel(old)):
            swap_link(self.p.prev, self.p.rel(old))
        swap_link(self.p.current, dest)
        self.place_admin_gate(a, dest)
        self.maybe_restart()
        return {"ok": True, "from": old, "to": sha}

    def compile(self, d, a):
        """A verified release's bytecode, made by root before current points at it
        (#3318) — a release without it still switches, it is only slower; logged."""
        why = wire.compile_release(d)
        if why:
            self.log(self.tl.uid, "switch", a, "bytecode: %s" % why)

    def op_rollback(self, conn, a):
        prev, cur = link_target(self.p.prev), link_target(self.p.current)
        if not prev or not SHA_RE.match(prev) or not os.path.isdir(self.p.rel(prev)):
            raise Refused(None, "no previous release to go back to")
        why = verify_release(self.p, self.p.rel(prev), prev)
        if why:
            raise Refused(None, "%s: %s — current stays" % (prev[:12], why))
        swap_link(self.p.current, self.p.rel(prev))
        if cur and os.path.isdir(self.p.rel(cur)):
            swap_link(self.p.prev, self.p.rel(cur))
        self.place_admin_gate(a, self.p.rel(prev))
        self.maybe_restart()
        return {"ok": True, "from": cur, "to": prev}

    def place_admin_gate(self, a, rel):
        """The admin seat's two sudo-able scripts follow the release (#3696): root
        0755 copies of its verified bin/fleet-admin-gate.sh in <state>/admin/ and
        admin.conf bin=<root>/current/bin — only on a machine whose seat was set up.
        A failure is logged, never the switch's: the old copies refuse on their own."""
        if admin_seat is None:
            return
        try:
            for n in admin_seat.place(rel, self.p.state, self.p.root):
                self.log(self.tl.uid, "switch", a, n)
        except OSError as e:
            self.log(self.tl.uid, "switch", a, "admin gate: %s" % e)

    def op_update(self, conn, a):
        """The seated updater's root half (#3670): <current>/bin/fleet-node-update.py
        root <step> as root — the cache, the admin agents' ccquota, the account
        links (outside), credsep's code copy (credsep), the retired releases
        (prune). A step NAME, never an argv; the code is the release the core
        itself switched to."""
        step = a["step"]
        if step not in UPDATE_STEPS:
            raise Refused(None, "step %r — one of %s" % (step, ", ".join(sorted(UPDATE_STEPS))))
        return self.root_script("fleet-node-update.py", ["root", step], {}, UPDATE_STEPS[step])

    def maybe_restart(self):
        """A switch that brought new core code — this file or any sibling it
        loaded (#3959): exit once the reply is out, and launchd / systemd start
        the new one (the jobs keep running: own sessions)."""
        if code_digest(os.path.join(self.p.runtime, "bin"), self.code) != self.me:
            threading.Timer(1.0, self.quit).start()

    def hub_url_loop(self):
        """<state>/hub-url — the seated updater's copy of machine.env's address
        (#3670) — kept equal to it (task APVZ): it was written only by `install
        --seat`, so a hub move that rewrote machine.env left the seat fetching
        releases from the old hub (a machine fell a day behind, every fetch a
        timeout). Only where the seat layout put one; once a minute, cheap."""
        while not self.stop:
            try:
                dst = os.path.join(sup.Paths().state, "hub-url")
                if os.path.exists(dst):
                    want = sup.machine_hub_url(sup.Paths())
                    have = (sup.read_text(dst) or "").strip()
                    if want and want != have:
                        sup.seat_hub_url(sup.Paths())
                        self.log(os.geteuid(), "hub-url", None, "%s → %s (machine.env)" % (have or "-", want))
            except Exception as e:  # never takes the core down
                self.log(os.geteuid(), "hub-url", None, "not refreshed: %s" % e)
            for _ in range(60):
                if self.stop:
                    return
                time.sleep(1)

    def quit(self):
        self.stop = True
        try:
            os.unlink(self.p.sock)
        except OSError:
            pass
        os._exit(0)

    def logfile(self, login):
        d = os.path.join(self.p.log, "accounts")
        os.makedirs(d, 0o755, exist_ok=True)
        path = os.path.join(d, login + ".log")
        fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW, 0o644)
        return os.fdopen(fd, "ab")

    def serve(self):
        if os.geteuid() != 0 and not testing():
            print("fleet-node-core: serve runs as root (launchd / systemd)", file=sys.stderr)
            return 1
        d = os.path.dirname(self.p.sock)
        os.makedirs(d, exist_ok=True)
        try:
            os.unlink(self.p.sock)
        except OSError:
            pass
        # before the first request can arrive: what an earlier core left running
        self.jobs_load()
        # bound and listening under a private name first, then renamed in: the path
        # never exists while a connect would be refused (issue #3793)
        tmp = "%s.%d" % (self.p.sock, os.getpid())
        try:
            os.unlink(tmp)
        except OSError:
            pass
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        old = os.umask(0o177)
        try:
            s.bind(tmp)
        finally:
            os.umask(old)
        if os.geteuid() == 0:
            os.chown(tmp, 0, self.peer[1])
        os.chmod(tmp, 0o660)
        s.listen(16)
        os.rename(tmp, self.p.sock)
        signal.signal(signal.SIGTERM, lambda *_: self.quit())
        self.log(os.geteuid(), "serve", None, "listening on %s for uid %d" % (self.p.sock, self.peer[0]))
        threading.Thread(target=self.hub_url_loop, daemon=True).start()
        while not self.stop:
            try:
                conn, _ = s.accept()
            except OSError:
                # out of descriptors the listener stays readable: never a spin,
                # never the loop's end (the cred proxy's 2026-12-07 control socket)
                time.sleep(0.2)
                continue
            threading.Thread(target=self.handle, args=(conn,), daemon=True).start()
        return 0


# ------------------------------------------------------------- the client ------
cli_call = wire.cli_call


def status(paths, check=False):
    inst = os.path.exists(paths.unit)
    up = wire.available()
    alert = sup.read_json(paths.alert, None)
    if check:
        return 0 if up else 1 if inst else 2
    print("core     %s · socket %s%s" % ("serving" if up else "installed, not answering" if inst else "not installed",
                                         paths.sock, "" if up else " (absent)" if not os.path.exists(paths.sock) else ""))
    if isinstance(alert, dict):
        print("refused  alert %s: %s refusals in a minute (last %s, peer %s)" % (
            iso(alert.get("at", 0)), alert.get("count"), alert.get("last"), alert.get("peer")))
    return 0


def plist_body(paths):
    script = os.path.join(paths.runtime, "bin", "fleet-node-core.py")
    return {"Label": LABEL, "ProgramArguments": ["/usr/bin/python3", "-I", script, "serve"],
            "RunAtLoad": True, "KeepAlive": True, "ThrottleInterval": 5, "ProcessType": "Standard",
            "StandardOutPath": os.path.join(paths.log, "core.log"),
            "StandardErrorPath": os.path.join(paths.log, "core.log")}


def systemd_body(paths):
    values = sup.node_environment()
    values.update(FLEET_NODE_ROOT=paths.root, FLEET_NODE_RUNTIME=paths.runtime, FLEET_NODE_STATE=paths.state,
                  FLEET_NODE_LOG=paths.log)
    for v in values.values():
        if "\n" in v or "\r" in v or "%" in v:
            raise ValueError("invalid systemd setting")
    args = ["/usr/bin/python3", "-I", os.path.join(paths.runtime, "bin", "fleet-node-core.py"), "serve"]
    return ("[Unit]\nDescription=Fleet node root core\n\n[Service]\nType=simple\n" +
            "".join("Environment=%s\n" % json.dumps(k + "=" + v) for k, v in sorted(values.items())) +
            "ExecStart=%s\nRestart=always\nRestartSec=5\nKillMode=process\nUMask=0077\n\n"
            "[Install]\nWantedBy=multi-user.target\n" % " ".join(json.dumps(x) for x in args))


def serving_wait(paths):
    """'' once the core answers on its socket, else why not (#3810): a unit that
    launchd / systemd took but whose `serve` never listens is no core. A sandbox
    that names no socket of its own reaches no core by design — nothing to wait on."""
    if testing() and not os.environ.get("FLEET_NODE_CORE_SOCK"):
        return ""
    end = time.time() + sup.env_num("FLEET_NODE_CORE_WAIT", 15)
    while not wire.available():
        if time.time() >= end:
            return "its socket %s does not answer" % wire.sock_path()
        time.sleep(0.25)
    return ""


def install(paths):
    if os.geteuid() != 0 and not testing():
        print("fleet-node-core: install writes %s — run it as root (sudo)" % paths.unit, file=sys.stderr)
        return 1
    if not sup.trusted(os.path.join(paths.runtime, "bin", "fleet-node-core.py")):
        print("fleet-node-core: the runtime's fleet-node-core.py is missing or not root's", file=sys.stderr)
        return 1
    os.makedirs(paths.daemon_dir, exist_ok=True)
    # the unit it replaces, to put back when the new one does not come up (#3810:
    # a bootstrap answering EIO left no core at all under a seated daemon)
    try:
        with open(paths.unit, "rb") as f:
            old = f.read()
    except OSError:
        old = None
    tmp = paths.unit + ".tmp-core"
    target = "system/" + LABEL
    if not MAC:
        with open(tmp, "w") as f:
            f.write(systemd_body(paths))
        os.chmod(tmp, 0o644)
        os.replace(tmp, paths.unit)
        rc = sup.systemctl("daemon-reload") or sup.systemctl("enable", SYSTEMD_UNIT) \
            or sup.systemctl("restart", SYSTEMD_UNIT)
        why = "systemctl rc=%d" % rc if rc else serving_wait(paths)
    else:
        with open(tmp, "wb") as f:
            plistlib.dump(plist_body(paths), f)
        os.chmod(tmp, 0o644)
        sup.launchctl("bootout", target)
        # bootout returns while launchd still tears the old job down; a bootstrap
        # then answers EIO (rc 5) — wait it out, and retry the bootstrap
        sup.launchctl_gone(target)
        os.rename(tmp, paths.unit)
        rc = sup.launchctl_bootstrap("system", paths.unit)
        why = "launchctl bootstrap rc=%d" % rc if rc else serving_wait(paths)
    if not why:
        print("installed %s" % paths.unit)
        return 0
    # it did not come up: the one it replaced goes back, and the step fails
    if MAC:
        sup.launchctl("bootout", target)
        sup.launchctl_gone(target)
    if old is None:
        _unlink(paths.unit)
        if not MAC:
            sup.systemctl("disable", "--now", SYSTEMD_UNIT)
            sup.systemctl("daemon-reload")
        back = "removed it again"
    else:
        with open(tmp, "wb") as f:
            f.write(old)
        os.chmod(tmp, 0o644)
        os.replace(tmp, paths.unit)
        brc = sup.launchctl_bootstrap("system", paths.unit) if MAC else \
            (sup.systemctl("daemon-reload") or sup.systemctl("restart", SYSTEMD_UNIT))
        back = "put the one it replaced back%s" % ("" if brc == 0 else " (its start rc=%d)" % brc)
    print("fleet-node-core: %s did not come up (%s) — %s" % (paths.unit, why, back), file=sys.stderr)
    return 1


def _unlink(path):
    try:
        os.unlink(path)
    except OSError:
        pass


def install_check(paths):
    try:
        if MAC:
            with open(paths.unit, "rb") as f:
                same = plistlib.load(f) == plist_body(paths)
        else:
            with open(paths.unit) as f:
                same = f.read() == systemd_body(paths)
    except Exception:
        return 1
    return 0 if same and wire.available() else 1


def uninstall(paths):
    if MAC:
        sup.launchctl("bootout", "system/" + LABEL)
    else:
        sup.systemctl("disable", "--now", SYSTEMD_UNIT)
    try:
        os.remove(paths.unit)
    except OSError:
        pass
    print("removed %s — every caller takes its old road" % paths.unit)
    return 0


def main(argv):
    paths = Paths()
    cmd = argv[1] if len(argv) > 1 else ""
    rest = argv[2:]
    if cmd == "serve":
        return Core(paths).serve()
    if cmd == "call":
        return cli_call(rest)
    if cmd == "status":
        return status(paths, "--check" in rest)
    if cmd == "verify" and rest:
        d = os.path.abspath(rest[0])
        why = verify_release(paths, d, os.path.basename(d.rstrip("/")))
        print(why or "ok")
        return 1 if why else 0
    if cmd == "install":
        return install_check(paths) if "--check" in rest else install(paths)
    if cmd == "uninstall":
        return uninstall(paths)
    print(__doc__.split("Usage:")[1].split("Seams:")[0].rstrip(), file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
