#!/usr/bin/env -S python3 -W ignore::ResourceWarning
# fleet-node-core-selftest.py — the machine's root core, sandboxed (issue #3555,
# EPIC #3500 C13): bin/fleet-node-core.py (the fixed table, the peer check, run-as /
# exec-as / kill / memguard / power, the signed switch + rollback, the alert),
# bin/fleet_node_core.py (the client) and bin/fleet_ed25519.py. Cases in
# bin/fleet-node-core-selftest.py.
# selftest-entry  (run-selftests.sh runs this file by its shebang; T525)
"""fleet-node-core-selftest.py — the root core in a sandbox (issue #3555, EPIC #3500 C13).

Run by bin/run-selftests.sh (by its shebang). A real `fleet-node-core.py serve` on a
socket in a temp dir (FLEET_NODE_TEST=1: the peer is this uid, a login is this uid
under a fake passwd); nothing touches /var, /Library or a real login.

  A  the wire: not JSON, an extra key, an op outside the table, a wrong arg type,
     an arg too many — each {"refused"}, nothing runs, one log line apiece
  B  the peer: a core that takes another uid cuts us off before reading (log line);
     the socket is 0660
  C  run-as starts a job of the account table as its login and answers its exit on
     the same connection; one copy per (login, job); stop-as stops it; a job name
     outside the table / an unmanaged login is refused; `call --follow` exits with
     the job's rc and a TERM to it stops the job; a resident job a killed core left
     running is stopped by the next core's run-as / stop-as — one copy, never two —
     and `call` loads the wire alone, never the supervisor (issue #4231); a
     resident job of the core's still running — its stand-in gone — is followed
     by the next run-as (the same pid, then its exit), never answered "running";
     a service outlives a core restart as ONE copy — the next core takes it back
     by its own record (pid + start time): followed, stopped by stop-as, and a
     record that matches no live process is dropped, its pid untouched
  D  exec-as runs a file under <current>/bin as the login (rc + output); an argv[0]
     elsewhere (/bin/sh, a link out of bin/) is refused
  E  kill: a job of the core's, or a managed login's process; pid ≤ 1 and an
     unmanaged uid's process are refused
  F  memguard / power run their one script; a level / profile outside the list is refused
  G  switch: a release signed with the machine's key, every file as listed → current
     moves, .prev = old; a tampered file, another key, an unlisted file → refused,
     current stays, the staged copy kept; rollback goes back to .prev
  H  more refusals in a minute than FLEET_NODE_CORE_ALERT_N → ONE alert file
  I  the clients: available() false with FLEET_NODE_CORE=0, false for a sandbox that
     named no socket; the updater's as_login goes through exec-as when a core answers
  J  verify_release on a staged tree: tools links into <root>/tools by artifact digest
     (a helper beside its tool), bin/ccquota = its artifact; root's bytecode of a
     listed module passes, one of an unlisted module or one others may write does
     not (#3318)
  K  the seat's ops (#3668): machine start / stop / held / hup by a NAME in the core's
     own table — a child and a task, one copy, the stand-in's TERM stops it, a root
     process the old daemon left is found by its command and stopped; a name outside
     the table, a job with its own op, an action outside the list, an extra key are
     refused; sweep / entry / report answer, a kind outside the list is refused
  L  the peer is re-read per connection: no seat ⇒ root only; the seat made ⇒ it is
     taken at once, with no restart of the core (its book kept)
  M  the seated daemon (FLEET_NODE_SEATED=1): its machine child runs as the core's
     job (op=machine in the core's log), state.json through <state>/state.json's
     link into node/; the handover — a root daemon told seat-handover.json exits
     leaving its child up, and the seat adopts it (nothing restarts); seat_layout's
     modes: the register shared 0750/0640, creds/ and a .env untouched
  N  the seated updater (#3670): `tick` as the seat stages into <state>/staging (no
     root cache, no signature), the core copies it, fills <root>/tools from the
     staged.json map, verifies, signs bin/ccquota with the machine identity (fake
     codesign / security / openssl), switches; `update outside` links the login,
     the next tick commits and `update prune` runs as root; a refused switch keeps
     current and the evidence; a step outside the list, a staged.json naming a
     non-artifact, a staged ccquota that is not the artifact — refused, nothing
     signed; install-state / sessions run as the login
  O  the node program on the seat (#3669): exec-as with the caller's three fds runs
     the job on them ({"ok","pid"}, then {"exit"}), the caller going away stops it;
     fds on another op, or not three, are refused; a "seat_agent" machine job is never
     started by the core while the switch is on (stop only; off = the core's, as before); `install --seat --agent`'s switch hands
     machine.env / logins/*.env / agent/ over and back, update-now moves into node/;
     the seated daemon runs that job ITSELF with --core <sock>, and a root copy it
     finds is stopped through the core before its own starts
"""
import base64
import hashlib
import importlib.util
import json
import os
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

BIN = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(BIN)
sys.path.insert(0, BIN)
import fleet_ed25519  # noqa: E402

CORE_FILES = ("fleet_ps.py", "fleet_tick_lock.py", "fleet-node-core.py", "fleet_node_core.py", "fleet_ed25519.py", "fleet-node-supervisor.py",
              "fleet-node-update.py", "fleet_node_codesign.py", "fleet_admin_seat.py", "fleet-release-verify.py")
SECRET = hashlib.sha256(b"fleet-node-core-selftest").digest()
OTHER = hashlib.sha256(b"someone else").digest()


# A stand-in job that only has to BE there. It waits on ONE sleep — never a loop
# of 0.2 s sleeps, which is five process creations a second for as long as it
# lives — and ends by itself: a copy that outlives its test (a run
# killed before teardown) is gone in ten minutes, not found twenty days later
# still forking (a managed Mac, 2026-11-29: `fnc.*/root/rt/bin/fleet-agentish.sh`,
# PPID 1). IDLE dies of the signal, as a bare loop did; IDLE_TERM exits 0 on TERM.
IDLE = "sleep 600 & wait $!\n"
IDLE_TERM = "sleep 600 & trap 'kill $! 2>/dev/null; exit 0' TERM; wait $!\n"


def sweep(*dirs):
    """Kill every process of ours whose argv names one of <dirs> — a job the core
    or a seated daemon started, a planted stray, a grandchild: whatever `procs`
    does not hold (the same rule as fleet-node-supervisor-selftest.py's sweep,
    issue #4360). A sandbox path is ours alone, so nothing else matches."""
    keys = set()
    for d in dirs:
        if d:
            keys.update({d.rstrip("/") + "/", os.path.realpath(d).rstrip("/") + "/"})
    if not keys:
        return
    try:
        out = subprocess.run(["ps", "-axo", "pid=,uid=,command="], capture_output=True, text=True, timeout=30).stdout
    except (OSError, subprocess.SubprocessError):
        return
    pids = []
    for line in out.splitlines():
        f = line.split(None, 2)
        if len(f) < 3 or not f[0].isdigit() or f[1] != str(os.getuid()):
            continue
        if int(f[0]) not in (os.getpid(), os.getppid()) and any(k in f[2] for k in keys):
            pids.append(int(f[0]))

    def alive(pid):
        try:
            os.kill(pid, 0)
            return True
        except OSError:
            return False
    for sig in (signal.SIGTERM, signal.SIGKILL):
        for pid in pids:
            try:
                os.kill(pid, sig)
            except OSError:
                pass
        if sig == signal.SIGTERM and pids:
            until(0.5, lambda: not any(alive(x) for x in pids), step=0.02)


def until(secs, fn, step=0.05):
    end = time.time() + secs
    while time.time() < end:
        v = fn()
        if v:
            return v
        time.sleep(step)
    return fn()


def wx(path, body):
    """An executable file."""
    with open(path, "w") as f:
        f.write(body)
    os.chmod(path, 0o755)


def make_release(root, sha, files, secret=SECRET, artifacts=None, extra=None):
    """<root>/<sha>/ — `files` {path: bytes} under the signed manifest (+ artifacts
    {name: bytes} in .release/artifacts/, + `extra` manifest keys), signed with `secret`."""
    d = os.path.join(root, sha)
    man = {"schema": 1, "sha": sha, "files": [], "artifacts": []}
    man.update(extra or {})
    for p, b in sorted(files.items()):
        full = os.path.join(d, p)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "wb") as f:
            f.write(b)
        man["files"].append({"path": p, "sha256": hashlib.sha256(b).hexdigest(), "size": len(b)})
    for n, b in sorted((artifacts or {}).items()):
        full = os.path.join(d, ".release", "artifacts", n)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "wb") as f:
            f.write(b)
        man["artifacts"].append({"name": n, "sha256": hashlib.sha256(b).hexdigest(), "size": len(b)})
    mb = json.dumps(man, indent=2).encode()
    os.makedirs(os.path.join(d, ".release"), exist_ok=True)
    with open(os.path.join(d, ".release", "manifest.json"), "wb") as f:
        f.write(mb)
    with open(os.path.join(d, ".release", "manifest.sig"), "w") as f:
        f.write(base64.b64encode(fleet_ed25519.sign(secret, mb)).decode() + "\n")
    return d


def write_pub(path, secret=SECRET):
    with open(path, "w") as f:
        f.write("ed25519 %s\n" % base64.b64encode(fleet_ed25519.public_key(secret)).decode())


def repin_extra(old=SECRET, new=OTHER, revoke=("0123456789abcdef",)):
    """Manifest keys for a release signed by <new>, a ROOT the pinned <old> vouches
    for directly (so a machine re-pins to it), carrying a revocation list <new>
    signed (#3835)."""
    rv = _rv()
    ok, nk = rv.pub_of(old), rv.pub_of(new)
    chain = [rv.make_doc(old, {"schema": 1, "kind": "release-key", "key": rv.key_line(nk), "role": "root",
                               "by": rv.key_id(ok)})]
    rev = rv.make_doc(new, {"schema": 1, "kind": "release-revoked", "version": 2, "keys": list(revoke),
                            "by": rv.key_id(nk)})
    return {"key": rv.key_id(nk), "key_chain": chain, "revoked": rev}


def _rv():
    spec = importlib.util.spec_from_file_location("rv_repin", os.path.join(BIN, "fleet-release-verify.py"))
    rv = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(rv)
    return rv


class Sandbox(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp(prefix="fnc.")
        self.root = os.path.join(self.d, "root")
        self.state = os.path.join(self.d, "db")
        self.rt = os.path.join(self.root, "rt")
        self.bin = os.path.join(self.rt, "bin")
        os.makedirs(self.bin)
        os.makedirs(self.state)
        for n in CORE_FILES:
            shutil.copy(os.path.join(BIN, n), self.bin)   # copies: exec-as resolves argv[0] for real
        self.home = os.path.join(self.d, "Users", "alice")
        os.makedirs(self.home)
        with open(os.path.join(self.d, "passwd.json"), "w") as f:
            json.dump({"alice": {"uid": os.getuid(), "gid": os.getgid(), "home": self.home}}, f)
        self.accounts({"alice": {"managed": True}})
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("FLEET_")}
        self.env.update({
            "FLEET_NODE_TEST": "1", "FLEET_NODE_STATE": self.state, "FLEET_NODE_ROOT": self.root,
            "FLEET_NODE_RUNTIME": self.rt, "FLEET_NODE_LOG": os.path.join(self.d, "log"),
            "FLEET_NODE_CORE_SOCK": os.path.join(self.d, "core.sock"),
            "FLEET_NODE_CORE_LOG": os.path.join(self.d, "core.log"),
            "FLEET_NODE_CORE_PEER_UID": str(os.getuid()),
            "FLEET_NODE_PASSWD": os.path.join(self.d, "passwd.json"),
            "FLEET_NODE_TABLE": os.path.join(self.d, "table.json"),
            "FLEET_NODE_USERS": os.path.join(self.d, "Users"),
            "FLEET_NODE_DAEMON_DIR": os.path.join(self.d, "LaunchDaemons"),
        })
        with open(os.path.join(self.home, "probe.sh"), "w") as f:
            f.write("#!/bin/bash\necho uid=$(id -u) user=$USER home=$HOME\n"
                    "[ -f %s/probe.long ] && exec sleep 60\nexit $(cat %s/probe.rc 2>/dev/null || echo 0)\n"
                    % (self.d, self.d))
        self.table([{"name": "probe", "every": 60, "out": "__HOME__/probe.out", "err": "__HOME__/probe.err",
                     "argv": ["/bin/bash", "__HOME__/probe.sh"], "env": {}}])
        self.procs = []

    def tearDown(self):
        for p in self.procs:
            if p.poll() is None:
                p.kill()
                p.wait()
        sweep(self.d)
        shutil.rmtree(self.d, ignore_errors=True)

    def accounts(self, a):
        with open(os.path.join(self.state, "accounts.json"), "w") as f:
            json.dump(a, f)

    def table(self, units):
        with open(os.path.join(self.d, "table.json"), "w") as f:
            json.dump({"children": [], "tasks": [], "account": units}, f)

    def serve(self, drop=(), **extra):
        e = {k: v for k, v in dict(self.env, **extra).items() if k not in drop}
        p = subprocess.Popen([sys.executable, os.path.join(self.bin, "fleet-node-core.py"), "serve"], env=e,
                             stdout=subprocess.DEVNULL, stderr=open(os.path.join(self.d, "core.err"), "a"))
        self.procs.append(p)
        self.assertTrue(until(10, lambda: os.path.exists(self.env["FLEET_NODE_CORE_SOCK"])), "the core never listened")
        return p

    def raw(self, line):
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(30)
        s.connect(self.env["FLEET_NODE_CORE_SOCK"])
        s.sendall(line)
        buf = b""
        while b"\n" not in buf:
            try:
                got = s.recv(4096)
            except ConnectionResetError:   # Linux: closed with our request unread = cut off
                got = b""
            if not got:
                break
            buf += got
        s.close()
        return json.loads(buf.decode()) if buf.strip() else None

    def req(self, op, args):
        return self.raw((json.dumps({"op": op, "args": args}) + "\n").encode())

    def call(self, *args, **kw):
        return subprocess.run([sys.executable, os.path.join(self.bin, "fleet-node-core.py"), "call"] + list(args),
                              env=dict(self.env, **kw.get("env", {})), capture_output=True, text=True, timeout=60)

    def cur(self):
        return os.path.basename(os.readlink(os.path.join(self.root, "current")))

    def verify(self, path):
        """`fleet-node-core.py verify <path>` (the core's own check of a release)."""
        return subprocess.run([sys.executable, os.path.join(self.bin, "fleet-node-core.py"), "verify", path],
                              env=self.env, capture_output=True, text=True)

    def seat_passwd(self):
        """The seat's account (_fleetnode, alias fleetnode) in the sandbox passwd."""
        pw = json.load(open(self.env["FLEET_NODE_PASSWD"]))
        pw["_fleetnode"] = pw["fleetnode"] = {"uid": os.getuid(), "gid": os.getgid(), "home": "/var/empty"}
        with open(self.env["FLEET_NODE_PASSWD"], "w") as f:
            json.dump(pw, f)

    def sup_py(self, code):
        """<code> run with the daemon loaded as m and p = m.Paths(); its stdout."""
        r = subprocess.run([sys.executable, "-c", "import importlib.util, json, os, sys; "
                            "sp = importlib.util.spec_from_file_location('s', sys.argv[1]); "
                            "m = importlib.util.module_from_spec(sp); sp.loader.exec_module(m); p = m.Paths(); " + code,
                            os.path.join(self.bin, "fleet-node-supervisor.py")],
                           env=self.env, capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout.strip()

    def follow(self, op, args):
        """`call <op> <args> --follow` (the stand-in) -> (it, its first answer: ok with the job's pid)."""
        p = subprocess.Popen([sys.executable, os.path.join(self.bin, "fleet-node-core.py"), "call", op, args, "--follow"],
                             env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.procs.append(p)
        first = json.loads(p.stdout.readline().decode())
        self.assertTrue(first.get("ok") and first.get("pid"), first)
        return p, first

    def log(self):
        try:
            return open(self.env["FLEET_NODE_CORE_LOG"]).read()
        except IOError:
            return ""


class A_Wire(Sandbox):
    def test_outside_the_table_is_refused(self):
        self.serve()
        marker = os.path.join(self.d, "ran")
        cases = [b"not json\n",
                 b'["exec-as"]\n',
                 json.dumps({"op": "exec", "args": {"argv": ["/bin/sh", "-c", "touch " + marker]}}).encode() + b"\n",
                 json.dumps({"op": "kill", "args": {"pid": 2}, "as": "root"}).encode() + b"\n",
                 json.dumps({"op": "kill", "args": {"pid": "2"}}).encode() + b"\n",
                 json.dumps({"op": "kill", "args": {"pid": True}}).encode() + b"\n",
                 json.dumps({"op": "power", "args": {"profile": "spotlight-off", "argv": ["x"]}}).encode() + b"\n",
                 json.dumps({"op": "read-file", "args": {"path": "/etc/sudoers"}}).encode() + b"\n",
                 json.dumps({"op": "rollback"}).encode() + b"\n"]
        for c in cases:
            r = self.raw(c)
            self.assertIn("refused", r, c)
        self.assertFalse(os.path.exists(marker), "a refused request ran something")
        self.assertEqual(self.log().count("refused:"), len(cases), self.log())
        self.assertIn("op=read-file", self.log())


class B_Peer(Sandbox):
    def test_another_uid_is_cut_off(self):
        self.serve(FLEET_NODE_CORE_PEER_UID=str(os.getuid() + 4242))
        mode = stat.S_IMODE(os.stat(self.env["FLEET_NODE_CORE_SOCK"]).st_mode)
        self.assertEqual(mode, 0o660)
        r = self.req("rollback", {})
        self.assertIsNone(r, "a stranger got an answer")
        self.assertTrue(until(5, lambda: "is not the node daemon's" in self.log()), self.log())


class C_RunAs(Sandbox):
    def test_run_as_stop_as(self):
        self.serve()
        with open(os.path.join(self.d, "probe.rc"), "w") as f:
            f.write("3\n")
        r = self.call("run-as", json.dumps({"login": "alice", "job": "probe"}), "--follow")
        self.assertEqual(r.returncode, 3, r.stdout + r.stderr)
        out = open(os.path.join(self.home, "probe.out")).read()
        self.assertIn("uid=%d user=alice home=%s" % (os.getuid(), self.home), out)
        self.assertIn("op=run-as", self.log())
        # one copy: a long one running, a second start answers running
        open(os.path.join(self.d, "probe.long"), "w").close()
        p, first = self.follow("run-as", json.dumps({"login": "alice", "job": "probe"}))
        self.assertEqual(self.req("run-as", {"login": "alice", "job": "probe"}).get("error"), "running")
        # TERM to the stand-in stops the job, and the stand-in ends
        p.send_signal(signal.SIGTERM)
        p.wait(timeout=20)
        self.assertTrue(until(10, lambda: not os.path.exists("/proc/%d" % first["pid"]) and
                              subprocess.call(["kill", "-0", str(first["pid"])], stderr=subprocess.DEVNULL) != 0))
        self.assertEqual(self.req("stop-as", {"login": "alice", "job": "probe"}), {"ok": True, "stopped": False})

    def test_a_core_restart_leaves_no_second_copy(self):
        # issue #4231: a core restart (every release switch) forgot its resident
        # jobs; they ran on beside the next run-as's copy, and stop-as could not
        # stop them — eight webhooks of one login on a 15-core machine
        with open(os.path.join(self.home, "loop.sh"), "w") as f:
            f.write("#!/bin/bash\n" + IDLE)
        self.table([{"name": "loop", "keepalive": True, "argv": ["/bin/bash", "__HOME__/loop.sh"], "env": {}}])
        script = os.path.join(self.home, "loop.sh")

        def copies():
            out = subprocess.check_output(["ps", "-axo", "pid=,ppid=,command="]).decode()
            return [l.split()[:2] for l in out.splitlines() if script in l and "/bin/bash" in l]

        def start_one():
            p, first = self.follow("run-as", json.dumps({"login": "alice", "job": "loop"}))
            return p, first["pid"]

        core = self.serve()
        stand, pid = start_one()
        core.kill()
        core.wait()
        os.remove(self.env["FLEET_NODE_CORE_SOCK"])
        self.assertTrue(until(10, lambda: [str(pid), "1"] in copies()), copies())
        if [str(pid), "1"] not in copies():
            self.skipTest("orphans are not reparented to pid 1 here (a subreaper)")
        self.serve()
        # the new core's run-as stops the old copy first: one copy, never two
        stand2, pid2 = start_one()
        self.assertTrue(until(10, lambda: [c[0] for c in copies()] == [str(pid2)]), copies())
        self.assertIn("stopped 1 stray copy", self.log())
        stand.wait(timeout=20)   # the old stand-in ends with the copy it stood in for
        # and stop-as reaches a copy no book holds: the core goes once more
        self.procs[-2].kill()
        self.procs[-2].wait()
        os.remove(self.env["FLEET_NODE_CORE_SOCK"])
        self.assertTrue(until(10, lambda: [str(pid2), "1"] in copies()), copies())
        self.serve()
        self.assertEqual(self.req("stop-as", {"login": "alice", "job": "loop"}), {"ok": True, "stopped": True})
        self.assertEqual(copies(), [], "stop-as left a copy no book held running")
        stand2.wait(timeout=20)
        # the stand-in is the wire alone: it never loads the supervisor (0.25 s each)
        r = subprocess.run([sys.executable, "-X", "importtime", os.path.join(self.bin, "fleet-node-core.py"),
                            "call", "rollback"], env=self.env, capture_output=True, text=True, timeout=60)
        self.assertNotIn("fleet_node_supervisor", r.stderr)

    def test_a_core_restart_leaves_no_second_spinner(self):
        # BREAK-IT spinner-orphan-beside-new: the spinner's entry is a launcher
        # that execs a Python (tmux-spinner.sh → python3 tmux-spinner.py, #4455),
        # so the live process read as nobody's unit — the new core's run-as found
        # no stray and started a second spinner beside the first at every restart
        # (four of one login on a managed Mac, three of them PPID 1)
        launcher, script = os.path.join(self.home, "tmux-spinner.sh"), os.path.join(self.home, "tmux-spinner.py")
        wx(launcher, "#!/bin/sh\nexec '%s' \"${0%%.sh}.py\" \"$@\"\n" % sys.executable)
        with open(script, "w") as f:
            f.write("import signal, time\nsignal.alarm(600)\ntime.sleep(600)\n")
        self.table([{"name": "spinner", "keepalive": True, "argv": ["/bin/sh", "__HOME__/tmux-spinner.sh"], "env": {}}])
        args = json.dumps({"login": "alice", "job": "spinner"})

        def copies():
            out = subprocess.check_output(["ps", "-axo", "pid=,ppid=,command="]).decode()
            return [l.split()[:2] for l in out.splitlines() if l.rstrip().endswith(" " + script)]

        core = self.serve()
        stand, first = self.follow("run-as", args)
        pid = first["pid"]
        self.assertTrue(until(10, lambda: [c[0] for c in copies()] == [str(pid)]), "the launcher never exec'd its Python: %s" % copies())
        core.kill()
        core.wait()
        os.remove(self.env["FLEET_NODE_CORE_SOCK"])
        if not until(10, lambda: [str(pid), "1"] in copies()):
            self.skipTest("orphans are not reparented to pid 1 here (a subreaper)")
        self.serve()
        stand2, second = self.follow("run-as", args)
        self.assertTrue(until(10, lambda: [c[0] for c in copies()] == [str(second["pid"])]),
                        "the earlier core's spinner runs on beside the new one: %s" % copies())
        self.assertIn("stopped 1 stray copy", self.log())
        stand.wait(timeout=20)
        self.assertEqual(self.req("stop-as", {"login": "alice", "job": "spinner"}), {"ok": True, "stopped": True})
        self.assertTrue(until(10, lambda: copies() == []), copies())
        stand2.wait(timeout=20)

    def test_a_resident_job_still_running_is_followed(self):
        # BREAK-IT service-running-reads-as-crashloop: the daemon's stand-in gone,
        # the job alive in the core's book — the next start answered "running",
        # the stand-in exited rc 1, and the daemon started it again every minute
        with open(os.path.join(self.home, "loop.sh"), "w") as f:
            f.write("#!/bin/bash\n" + IDLE)
        self.table([{"name": "loop", "keepalive": True, "argv": ["/bin/bash", "__HOME__/loop.sh"], "env": {}}])
        self.serve()
        args = json.dumps({"login": "alice", "job": "loop"})
        stand, first = self.follow("run-as", args)
        stand.kill()
        stand.wait()
        self.assertEqual(subprocess.call(["kill", "-0", str(first["pid"])]), 0, "the job went with its stand-in")
        again, second = self.follow("run-as", args)
        self.assertEqual((second.get("pid"), second.get("following")), (first["pid"], True), second)
        time.sleep(0.5)
        self.assertIsNone(again.poll(), "the stand-in of a running job exited")
        self.assertEqual(self.log().count("following pid %d" % first["pid"]), 1, self.log())
        # the job's real exit is the stand-in's; the start after it is a new copy
        os.killpg(first["pid"], signal.SIGKILL)
        self.assertEqual(again.wait(timeout=20), 128 + signal.SIGKILL)
        third_stand, third = self.follow("run-as", args)
        self.assertNotEqual(third["pid"], first["pid"])
        self.assertNotIn("following", third)
        # a TERM to a following stand-in stops the job, as the first one's does
        third_stand.send_signal(signal.SIGTERM)
        third_stand.wait(timeout=20)
        self.assertTrue(until(10, lambda: subprocess.call(["kill", "-0", str(third["pid"])],
                                                          stderr=subprocess.DEVNULL) != 0))

    def test_a_core_restart_keeps_one_copy_of_a_service(self):
        # BREAK-IT core-restart-doubles-service: a service outlives its core (its
        # own session); the next core's book was empty — stop-as stopped nothing,
        # run-as started a second copy, one leaked generation per restart
        script = os.path.join(self.d, "report.sh")
        wx(script, "#!/bin/bash\n" + IDLE)
        svc_dir = os.path.join(self.state, "logins", "alice", "services")
        os.makedirs(svc_dir, exist_ok=True)
        with open(os.path.join(svc_dir, "nightly-report.json"), "w") as f:
            json.dump({"name": "nightly-report", "login": "alice", "kind": "service", "state": "enabled",
                       "exec": ["/bin/bash", script]}, f)
        os.chmod(os.path.join(svc_dir, "nightly-report.json"), 0o600)
        args = json.dumps({"login": "alice", "job": "svc:nightly-report"})
        book = os.path.join(self.state, "core", "jobs.json")

        def copies():
            out = subprocess.check_output(["ps", "-axo", "pid=,command="]).decode()
            return [int(l.split()[0]) for l in out.splitlines() if script in l]

        def restart(core):
            core.kill()
            core.wait()
            os.remove(self.env["FLEET_NODE_CORE_SOCK"])
            return self.serve()

        self.addCleanup(lambda: [os.kill(p, signal.SIGKILL) for p in copies()])
        core = self.serve()
        stand, first = self.follow("run-as", args)
        rec = json.load(open(book))["alice\tsvc:nightly-report"]
        self.assertEqual(rec["pid"], first["pid"])
        self.assertTrue(rec["born"], rec)
        self.assertEqual(stat.S_IMODE(os.stat(book).st_mode), 0o600)
        core = restart(core)
        self.assertIn("kept alice svc:nightly-report pid %d" % first["pid"], self.log())
        # mid-run it was never touched: the same process, and the next start follows it
        again, second = self.follow("run-as", args)
        self.assertEqual((second.get("pid"), second.get("following")), (first["pid"], True), second)
        self.assertEqual(copies(), [first["pid"]], "a second copy beside the one the earlier core started")
        # its end reads rc 0 (not our child: the status is not ours to wait for) —
        # the daemon restarts on any exit, by uptime, never by this rc
        # stop-as stops it (its group), the follower ends, the record empties
        self.assertEqual(self.req("stop-as", {"login": "alice", "job": "svc:nightly-report"}), {"ok": True, "stopped": True})
        self.assertEqual(copies(), [])
        self.assertEqual(again.wait(timeout=20), 0)
        stand.wait(timeout=20)
        self.assertTrue(until(5, lambda: json.load(open(book)) == {}), open(book).read())
        # a record naming a live pid of another birth is not the job: dropped, the pid untouched
        other = subprocess.Popen(["/bin/sleep", "60"])
        self.procs.append(other)
        with open(book, "w") as f:
            json.dump({"alice\tsvc:nightly-report": {"pid": other.pid, "born": "Thu Jan  1 00:00:00 1970"}}, f)
        core = restart(core)
        self.assertIn("dropped alice svc:nightly-report pid %d" % other.pid, self.log())
        third_stand, third = self.follow("run-as", args)
        self.assertNotIn("following", third)
        self.assertNotEqual(third["pid"], other.pid)
        self.assertEqual(self.req("stop-as", {"login": "alice", "job": "svc:nightly-report"}).get("stopped"), True)
        third_stand.wait(timeout=20)
        self.assertIsNone(other.poll(), "a pid named by number alone was stopped")

    def test_outside_the_account_table(self):
        self.serve()
        self.assertIn("refused", self.req("run-as", {"login": "alice", "job": "/bin/sh"}))
        self.assertIn("refused", self.req("run-as", {"login": "alice", "job": "svc:nope"}))
        self.accounts({"alice": {"managed": False}})
        self.assertIn("refused", self.req("run-as", {"login": "alice", "job": "probe"}))
        self.assertIn("refused", self.req("run-as", {"login": "root", "job": "probe"}))


class D_ExecAs(Sandbox):
    def test_exec_as_bin_only(self):
        self.serve()
        tool = os.path.join(self.bin, "fleet-probe.sh")
        wx(tool, '#!/bin/bash\necho "as $USER $HOME $1"; exit 5\n')
        r = self.req("exec-as", {"login": "alice", "argv": [tool, "hi"]})
        self.assertEqual((r.get("ok"), r.get("rc")), (True, 5), r)
        self.assertIn("as alice %s hi" % self.home, r["out"])
        self.assertIn("refused", self.req("exec-as", {"login": "alice", "argv": ["/bin/sh", "-c", "id"]}))
        out = os.path.join(self.d, "outside.sh")
        with open(out, "w") as f:
            f.write("#!/bin/sh\nid\n")
        os.symlink(out, os.path.join(self.bin, "escape.sh"))
        self.assertIn("refused", self.req("exec-as", {"login": "alice", "argv": [os.path.join(self.bin, "escape.sh")]}))
        self.assertIn("refused", self.req("exec-as", {"login": "alice", "argv": []}))


class E_Kill(Sandbox):
    def test_kill_scope(self):
        self.serve()
        p = subprocess.Popen(["sleep", "60"])
        self.procs.append(p)
        self.assertIn("refused", self.req("kill", {"pid": 1}))
        self.accounts({})
        self.assertIn("refused", self.req("kill", {"pid": p.pid}), "an unmanaged uid's process was killed")
        self.assertIsNone(p.poll())
        self.accounts({"alice": {"managed": True}})
        r = self.req("kill", {"pid": p.pid})
        self.assertEqual(r.get("ok"), True, r)
        self.assertIsNotNone(p.wait(timeout=10))


class F_Fixed(Sandbox):
    def test_memguard_power(self):
        for n in ("fleet-memguard.sh", "fleet-spotlight.sh", "fleet-wallpaper.sh"):
            wx(os.path.join(self.bin, n), '#!/bin/bash\necho "%s $* ${FLEET_MEM_SPIKE_ACTION:-kill}" >> %s/fixed.log\n'
                                          % (n, self.d))
        self.serve()
        self.assertEqual(self.req("memguard", {"level": "once"}).get("rc"), 0)
        self.assertEqual(self.req("memguard", {"level": "report"}).get("rc"), 0)
        self.assertEqual(self.req("power", {"profile": "spotlight-off"}).get("rc"), 0)
        self.assertEqual(self.req("power", {"profile": "wallpaper-off"}).get("rc"), 0)
        self.assertIn("refused", self.req("memguard", {"level": "kill-all"}))
        self.assertIn("refused", self.req("power", {"profile": "shutdown"}))
        got = open(os.path.join(self.d, "fixed.log")).read().splitlines()
        self.assertEqual(got, ["fleet-memguard.sh --once kill", "fleet-memguard.sh --once report",
                               "fleet-spotlight.sh off --tick kill", "fleet-wallpaper.sh off --tick kill"])

    def test_no_home(self):
        # launchd starts the core with no HOME: a `set -u` script must still get one (#3556)
        n = "fleet-memguard.sh"
        wx(os.path.join(self.bin, n), '#!/bin/bash\nset -u\necho "home=$HOME" >> %s/home.log\n' % self.d)
        self.serve(drop=("HOME", "TMPDIR"))
        r = self.req("memguard", {"level": "once"})
        self.assertEqual(r.get("rc"), 0, r)
        got = open(os.path.join(self.d, "home.log")).read().strip()
        self.assertEqual(got, "home=" + os.path.join(self.env["FLEET_NODE_STATE"], "home"))


class G_Switch(Sandbox):
    A = "a" * 40
    B = "b" * 40

    def setUp(self):
        Sandbox.setUp(self)
        write_pub(os.path.join(self.state, "release.pub"))
        make_release(self.root, self.A, {"bin/x": b"old\n"})
        os.symlink(os.path.join(self.root, self.A), os.path.join(self.root, "current"))

    def stage(self, files=None, **kw):
        """Release B in the seat's staging (bin/x "new" unless <files>)."""
        return make_release(os.path.join(self.state, "staging"), self.B, files or {"bin/x": b"new\n"}, **kw)

    def test_signed_switch_and_rollback(self):
        p = self.serve()
        # B carries an admin gate; with no seat (<state>/admin) nothing is placed
        self.stage({"bin/x": b"new\n", "bin/fleet-admin-gate.sh": b"#!/bin/bash\n"})
        r = self.req("switch", {"sha": self.B})
        self.assertEqual(r, {"ok": True, "from": self.A, "to": self.B})
        self.assertEqual(self.cur(), self.B)
        self.assertEqual(os.path.basename(os.readlink(os.path.join(self.root, ".prev"))), self.A)
        self.assertFalse(os.path.exists(os.path.join(self.state, "staging", self.B)), "staging moved in")
        self.assertFalse(os.path.exists(os.path.join(self.state, "admin")))
        # no code the core runs changed: the core stays up
        time.sleep(2)
        self.assertIsNone(p.poll(), "the core restarted though no code it runs changed")
        self.assertEqual(self.req("rollback", {}), {"ok": True, "from": self.B, "to": self.A})
        self.assertEqual(self.cur(), self.A)

    def test_switch_with_a_changed_sibling_restarts_the_core(self):
        # issue #3959: bf32f003 → 58c7df7 changed only fleet-node-supervisor.py
        # (the sweep the core runs as `sup`); a core that hashed only its own file
        # stayed up on the old sweep, which then booted the core out of launchd
        p = self.serve()
        self.stage()
        with open(os.path.join(self.bin, "fleet-node-supervisor.py"), "a") as f:
            f.write("\n# the release that fixed the sweep\n")
        self.assertEqual(self.req("switch", {"sha": self.B}), {"ok": True, "from": self.A, "to": self.B})
        self.assertTrue(until(10, lambda: p.poll() is not None), "the core kept the old sibling code running")
        self.assertEqual(p.returncode, 0)

    def test_switch_and_rollback_place_the_admin_gate(self):
        # the admin seat (#3696): each release's bin/fleet-admin-gate.sh becomes
        # the two sudo-able names in <state>/admin/, admin.conf follows current
        self.serve()
        adir = os.path.join(self.state, "admin")
        os.mkdir(adir)
        self.stage({"bin/x": b"new\n", "bin/fleet-admin-gate.sh": b"#!/bin/bash\n# gate B\n"})
        self.assertTrue(self.req("switch", {"sha": self.B}).get("ok"))
        for n in ("fleet-login-new.sh", "fleet-login-remove.sh"):
            p = os.path.join(adir, n)
            self.assertFalse(os.path.islink(p))
            self.assertEqual(open(p, "rb").read(), b"#!/bin/bash\n# gate B\n")
            self.assertEqual(stat.S_IMODE(os.lstat(p).st_mode), 0o755)
        self.assertEqual(open(os.path.join(adir, "admin.conf")).read(),
                         "bin=%s\n" % os.path.join(self.root, "current", "bin"))
        # A has no gate: the rollback keeps B's copies (they refuse without its checker)
        self.assertTrue(self.req("rollback", {}).get("ok"))
        self.assertEqual(open(os.path.join(adir, "fleet-login-new.sh"), "rb").read(), b"#!/bin/bash\n# gate B\n")

    def refused_switch(self, why):
        r = self.req("switch", {"sha": self.B})
        self.assertIn("refused", r, why)
        self.assertEqual(self.cur(), self.A, "current moved on " + why)
        self.assertTrue(os.path.isdir(os.path.join(self.state, "staging", self.B)), "evidence gone: " + why)
        return r

    def test_tampered_other_key_unlisted(self):
        self.serve()

        def tamper(d):
            with open(os.path.join(d, "bin", "x"), "wb") as f:
                f.write(b"evil\n")

        def plant(d):
            with open(os.path.join(d, "bin", "planted.sh"), "w") as f:
                f.write("#!/bin/sh\n")
        for why, word, kw, after in (("a tampered file", "digest", {}, tamper),
                                     ("another key", "signature", {"secret": OTHER}, None),
                                     ("an unlisted file", "not in the signed manifest", {}, plant)):
            shutil.rmtree(os.path.join(self.state, "staging", self.B), ignore_errors=True)
            d = self.stage(**kw)
            if after:
                after(d)
            self.assertIn(word, self.refused_switch(why)["why"])

    def test_root_chain_and_revoked(self):
        # issue #3559: the pin is the root; the train's key, vouched for in the
        # manifest's key_chain, switches — until the root revokes it
        rv = _rv()
        rk = rv.pub_of(SECRET)
        k1 = rv.pub_of(OTHER)
        chain = [rv.make_doc(SECRET, {"schema": 1, "kind": "release-key", "key": rv.key_line(k1), "role": "sign", "by": rv.key_id(rk)})]
        self.serve()
        self.stage(secret=OTHER, extra={"key": rv.key_id(k1), "key_chain": chain})
        self.assertEqual(self.req("switch", {"sha": self.B}), {"ok": True, "from": self.A, "to": self.B})
        self.assertEqual(self.req("rollback", {}), {"ok": True, "from": self.B, "to": self.A})
        self.B = "c" * 40  # B stays on disk after the rollback; the revoked cases stage another
        rev = rv.make_doc(SECRET, {"schema": 1, "kind": "release-revoked", "version": 1, "keys": [rv.key_id(k1)], "by": rv.key_id(rk)})
        self.stage(secret=OTHER, extra={"key": rv.key_id(k1), "key_chain": chain, "revoked": rev})
        self.assertIn("revoked", self.refused_switch("a revoked key (the manifest's list)")["why"])
        shutil.rmtree(os.path.join(self.state, "staging", self.B), ignore_errors=True)
        self.stage(secret=OTHER, extra={"key": rv.key_id(k1), "key_chain": chain})
        with open(os.path.join(self.state, "release.pub.revoked"), "w") as f:
            json.dump({"version": 1, "keys": [rv.key_id(k1)]}, f)
        self.assertIn("revoked", self.refused_switch("a revoked key (the machine's memory)")["why"])

    def test_the_seat_cannot_move_the_anchor(self):
        # issue #3835: a chain the pin does not vouch for (a key naming itself a
        # root), an op or a key that would steer the pin — refused, the pin as it was
        rv = _rv()
        pin = os.path.join(self.state, "release.pub")
        old = open(pin).read()
        self.serve()
        nk = rv.pub_of(OTHER)
        self_made = [rv.make_doc(OTHER, {"schema": 1, "kind": "release-key", "key": rv.key_line(nk), "role": "root",
                                         "by": rv.key_id(nk)})]
        self.stage(secret=OTHER, extra={"key": rv.key_id(nk), "key_chain": self_made})
        self.refused_switch("a self-made root")
        for line in ('{"op": "repin", "args": {"key": "%s"}}' % rv.key_line(nk),
                     '{"op": "switch", "args": {"sha": "%s", "pubkey": "/tmp/mine.pub"}}' % self.B,
                     '{"op": "trust", "args": {}}'):
            self.assertIn("refused", self.raw((line + "\n").encode()), line)
        self.assertEqual(open(pin).read(), old)
        self.assertFalse(os.path.exists(pin + ".prev") or os.path.exists(pin + ".revoked"))

    def test_wrong_sha_and_missing(self):
        self.serve()
        self.stage()
        os.rename(os.path.join(self.state, "staging", self.B), os.path.join(self.state, "staging", "c" * 40))
        self.assertIn("refused", self.req("switch", {"sha": "c" * 40}))
        self.assertIn("refused", self.req("switch", {"sha": "../../etc"}))
        self.assertEqual(self.cur(), self.A)


class H_Alert(Sandbox):
    def test_one_alert(self):
        self.serve(FLEET_NODE_CORE_ALERT_N="3")
        for _ in range(8):
            self.req("nope", {})
        alert = os.path.join(self.state, "core", "alert.json")
        self.assertTrue(os.path.exists(alert))
        self.assertEqual(self.log().count("ALERT"), 1, self.log())
        self.assertEqual(json.load(open(alert))["last"], "nope")


class I_Clients(Sandbox):
    def test_available_and_as_login(self):
        self.serve()
        spec = importlib.util.spec_from_file_location("fnu_core", os.path.join(self.bin, "fleet-node-update.py"))
        with mock.patch.dict(os.environ, self.env, clear=True):
            fnu = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(fnu)
            self.assertTrue(fnu.fns.core.available())
            os.environ["FLEET_NODE_CORE"] = "0"
            self.assertFalse(fnu.fns.core.available())
            del os.environ["FLEET_NODE_CORE"]
            sock = os.environ.pop("FLEET_NODE_CORE_SOCK")
            self.assertFalse(fnu.fns.core.available(), "a sandbox reached the machine's socket")
            os.environ["FLEET_NODE_CORE_SOCK"] = sock
            rc, out, err = fnu.as_login("alice", ["no-such-command"])
            self.assertNotEqual(rc, 0)
            self.assertIn("exec-as", self.log(), "as_login did not go through the core")


class J_Staged(Sandbox):
    def test_staged_products(self):
        sha = "d" * 40
        tool = b"tool-bytes"
        helper = b"helper-bytes"
        cq = b"ccquota-bytes"
        d = make_release(self.root, sha, {"bin/x": b"x"},
                         artifacts={"claude-1-darwin-arm64": tool, "claude-helper-1-darwin-arm64": helper,
                                    "ccquota-darwin-arm64": cq})
        h = hashlib.sha256(tool).hexdigest()
        td = os.path.join(self.root, "tools", "claude", h)
        os.makedirs(td)
        for n, b in (("claude", tool), ("claude-helper", helper)):
            with open(os.path.join(td, n), "wb") as f:
                f.write(b)
        os.makedirs(os.path.join(d, "tools", "bin"))
        for n in ("claude", "claude-helper"):
            os.symlink(os.path.join(td, n), os.path.join(d, "tools", "bin", n))
        with open(os.path.join(d, "bin", "ccquota"), "wb") as f:
            f.write(cq)
        with open(os.path.join(d, ".release", "staged.json"), "w") as f:
            f.write("{}")
        write_pub(os.path.join(self.state, "release.pub"))
        r = self.verify(d)
        self.assertEqual((r.returncode, r.stdout.strip()), (0, "ok"), r.stderr)
        with open(os.path.join(td, "claude-helper"), "wb") as f:
            f.write(b"swapped")
        r = self.verify(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("tools/bin/claude-helper", r.stdout)

    def test_bytecode(self):
        # #3318: root's bytecode of a listed module passes; one of a module the
        # manifest does not list, or one others may write, does not; compile_release
        # makes it for a release's bin/
        sha = "e" * 40
        d = make_release(self.root, sha, {"bin/mod.py": b"X = 1\n"})
        write_pub(os.path.join(self.state, "release.pub"))
        sys.path.insert(0, self.bin)
        import fleet_node_core
        self.assertIsNone(fleet_node_core.compile_release(d))
        pyc = [n for n in os.listdir(os.path.join(d, "bin", "__pycache__")) if n.startswith("mod.")]
        self.assertTrue(pyc)
        self.assertEqual(fleet_node_core.pyc_source("bin/__pycache__/" + pyc[0]), "bin/mod.py")
        r = self.verify(d)
        self.assertEqual((r.returncode, r.stdout.strip()), (0, "ok"), r.stdout + r.stderr)
        full = os.path.join(d, "bin", "__pycache__", pyc[0])
        os.chmod(full, 0o666)
        r = self.verify(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("bytecode not the release owner's own", r.stdout)
        os.chmod(full, 0o644)
        with open(os.path.join(d, "bin", "__pycache__", "other.cpython-39.pyc"), "wb") as f:
            f.write(b"x")
        r = self.verify(d)
        self.assertEqual(r.returncode, 1)
        self.assertIn("not in the signed manifest", r.stdout)


class K_Machine(Sandbox):
    def machine_table(self):
        for n, body in (("fleet-loop.sh", "echo up; " + IDLE_TERM),
                        ("fleet-once.sh", "echo once $(id -u) HOME=$HOME; exit 4\n")):
            wx(os.path.join(self.bin, n), "#!/bin/bash\n" + body)
        self.loop = ["/bin/bash", os.path.join(self.bin, "fleet-loop.sh")]
        with open(os.path.join(self.d, "table.json"), "w") as f:
            json.dump({"children": [{"name": "looper", "cmd": self.loop}],
                       "tasks": [{"name": "once", "every": 60, "cmd": ["/bin/bash", os.path.join(self.bin, "fleet-once.sh")]},
                                 {"name": "memguard", "every": 10, "cmd": ["/bin/true"],
                                  "core": {"op": "memguard", "args": {"level": "once"}}}],
                       "account": []}, f)

    def test_machine_ops(self):
        self.machine_table()
        self.serve()
        r = self.call("machine", json.dumps({"job": "once", "action": "start"}), "--follow")
        self.assertEqual(r.returncode, 4, r.stdout + r.stderr)
        self.assertIn("once %d HOME=%s" % (os.getuid(), os.path.join(self.state, "home")),
                      open(os.path.join(self.d, "log", "tasks", "once.log")).read())
        p, first = self.follow("machine", json.dumps({"job": "looper", "action": "start"}))
        # a second start of a job of mine follows it (task APVZ), never a second copy
        again = self.req("machine", {"job": "looper", "action": "start"})
        self.assertEqual((again.get("ok"), again.get("pid"), again.get("following")), (True, first["pid"], True), again)
        self.assertEqual(self.req("machine", {"job": "looper", "action": "held"}), {"ok": True, "held": ""})
        self.assertIn("refused", self.req("machine", {"job": "looper", "action": "hup"}))
        p.send_signal(signal.SIGTERM)
        p.wait(timeout=20)
        self.assertTrue(until(10, lambda: subprocess.call(["kill", "-0", str(first["pid"])],
                                                          stderr=subprocess.DEVNULL) != 0), "the job outlived its stand-in")
        # what the root daemon left: found by its command, never by a pid it is handed
        left = subprocess.Popen(self.loop, stdout=subprocess.DEVNULL, start_new_session=True)
        self.procs.append(left)
        time.sleep(0.3)
        r = self.req("machine", {"job": "looper", "action": "start"})
        self.assertEqual((r.get("error"), r.get("pid")), ("running (left by the root daemon)", left.pid), r)
        r = self.req("machine", {"job": "looper", "action": "stop"})
        self.assertEqual((r.get("ok"), r.get("strays")), (True, 1), r)
        self.assertIsNotNone(left.wait(timeout=10))
        marker = os.path.join(self.d, "ran")
        for args in ({"job": "/bin/sh", "action": "start"}, {"job": "nope", "action": "start"},
                     {"job": "memguard", "action": "start"}, {"job": "looper", "action": "exec"},
                     {"job": "looper", "action": "start", "argv": ["touch", marker]}, {"job": "looper"}):
            self.assertIn("refused", self.req("machine", args), args)
        self.assertFalse(os.path.exists(marker))

    def test_orphan_of_an_earlier_core(self):
        """#4603: a release switch restarts the core, which forgets the machine jobs
        it ran — they run on as orphans (PPID 1) on the old code. macOS's
        /usr/bin/python3 execs the framework's .../MacOS/Python, so the live argv[0]
        is not the table's: the core saw no stray, answered every start with a new
        copy that lost the job's own lock (the test runner) or ran beside it (the
        revocation follower). Now it is found, and a start replaces it."""
        script = os.path.join(self.bin, "fleet-pyloop.py")
        with open(script, "w") as f:
            f.write("import signal, sys, time\nsignal.signal(signal.SIGTERM, lambda *_: sys.exit(0))\n"
                    "end = time.time() + 600\nwhile time.time() < end:\n    time.sleep(0.2)\n")
        with open(os.path.join(self.d, "table.json"), "w") as f:
            json.dump({"children": [{"name": "pyloop", "cmd": [sys.executable, "-I", script, "loop"]}],
                       "tasks": [], "account": []}, f)
        fw = os.path.join(self.d, "fw")
        os.makedirs(fw)
        os.symlink(sys.executable, os.path.join(fw, "Python"))
        # an earlier core's job: its own session, its parent gone
        out = subprocess.check_output([sys.executable, "-c",
                                       "import subprocess, sys; p = subprocess.Popen([sys.argv[1], '-I', sys.argv[2], 'loop'],"
                                       " start_new_session=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,"
                                       " stderr=subprocess.DEVNULL); print(p.pid)", os.path.join(fw, "Python"), script])
        orphan = int(out.decode().strip())
        alive = lambda pid: subprocess.call(["kill", "-0", str(pid)], stderr=subprocess.DEVNULL) == 0
        try:
            ppid = subprocess.check_output(["ps", "-o", "ppid=", "-p", str(orphan)]).decode().strip()
            if ppid != "1":
                self.skipTest("an orphan here is reparented to %s, not 1 (a subreaper)" % ppid)
            self.serve()
            r = self.req("machine", {"job": "pyloop", "action": "start"})
            self.assertTrue(r.get("ok") and r.get("pid") and r["pid"] != orphan, r)
            self.assertTrue(until(10, lambda: not alive(orphan)), "the earlier core's copy outlived the start")
            self.assertIn("stopped orphan pid %d" % orphan, self.log())
            self.assertTrue(alive(r["pid"]), "no fresh copy")
            # a second start finds the fresh one, which is this core's: no new copy
            again = self.req("machine", {"job": "pyloop", "action": "start"})
            self.assertTrue(again.get("following") and again.get("pid"), again)
            r2 = self.req("machine", {"job": "pyloop", "action": "stop"})
            self.assertTrue(r2.get("ok"), r2)
            self.assertTrue(until(10, lambda: not alive(r["pid"])))
        finally:
            if alive(orphan):
                os.kill(orphan, signal.SIGKILL)

    def test_sweep_entry_report(self):
        self.machine_table()
        self.serve()
        r = self.req("sweep", {})
        self.assertTrue(r.get("ok") and isinstance(r.get("result"), dict), r)
        self.assertEqual(self.req("entry", {}), {"ok": True, "result": None, "audit": None})
        t = self.req("report", {"kind": "table"})
        self.assertEqual([c["name"] for c in t["table"]["children"]], ["looper"], t)
        self.assertIn("ok", self.req("report", {"kind": "fda"}).get("reading", {}))
        self.assertIn("bad", self.req("report", {"kind": "tenants"}).get("reading", {}))
        self.assertIsInstance(self.req("report", {"kind": "lanes"}).get("reading"), dict)
        for line in ({"op": "report", "args": {"kind": "file:/etc/sudoers"}}, {"op": "sweep", "args": {"dry": True}},
                     {"op": "entry", "args": {"keys": "ssh-ed25519 AAAA"}}):
            self.assertIn("refused", self.raw((json.dumps(line) + "\n").encode()), line)


class L_PeerPerConnection(Sandbox):
    def test_seat_taken_at_once(self):
        env = {k: v for k, v in self.env.items() if k != "FLEET_NODE_CORE_PEER_UID"}
        self.env = env
        self.serve()
        self.assertIsNone(self.req("report", {"kind": "lanes"}), "no seat: anyone but root was answered")
        self.seat_passwd()
        self.assertEqual(self.req("report", {"kind": "lanes"}).get("ok"), True, self.log())
        self.assertEqual(len(self.procs), 1)
        self.assertIsNone(self.procs[0].poll(), "the core restarted")


class M_Seated(Sandbox):
    def sup(self, args, extra=None, **kw):
        e = dict(self.env, FLEET_NODE_TICK="0.2", FLEET_NODE_LAUNCHCTL="", FLEET_NODE_WATCHDOG_SECS="0",
                 FLEET_NODE_TENANT_EVERY="100000", FLEET_NODE_SWEEP_EVERY="100000", **(extra or {}))
        return subprocess.Popen([sys.executable, os.path.join(self.bin, "fleet-node-supervisor.py")] + args, env=e,
                                stdout=subprocess.DEVNULL, stderr=open(os.path.join(self.d, "sup.err"), "a"), **kw)

    def st(self):
        try:
            return json.load(open(os.path.join(self.state, "state.json")))
        except (IOError, ValueError):
            return {}

    def test_seated_daemon_and_handover(self):
        K_Machine.machine_table(self)
        t = json.load(open(os.path.join(self.d, "table.json")))
        with open(os.path.join(self.d, "table.json"), "w") as f:
            json.dump(dict(t, tasks=[]), f)
        # a root daemon (no seat) runs the child itself
        root = self.sup(["run"])
        self.procs.append(root)
        pid = until(15, lambda: (self.st().get("children", {}).get("looper") or {}).get("pid"))
        self.assertTrue(pid, open(os.path.join(self.d, "sup.err")).read())
        # the handover: the root daemon goes, its child stays
        with open(os.path.join(self.state, "seat-handover.json"), "w") as f:
            json.dump({"at": time.time()}, f)
        root.send_signal(signal.SIGTERM)
        root.wait(timeout=20)
        self.assertEqual(subprocess.call(["kill", "-0", str(pid)], stderr=subprocess.DEVNULL), 0,
                         "the handover stopped the child")
        os.remove(os.path.join(self.state, "seat-handover.json"))
        # the layout, then the seat comes up and adopts it — no restart
        self.seat_passwd()
        sd = os.path.join(self.state, "logins", "alice", "services")
        os.makedirs(os.path.join(self.state, "logins", "alice", "creds"))
        os.makedirs(sd)
        with open(os.path.join(sd, "web.json"), "w") as f:
            f.write("{}\n")
        with open(os.path.join(self.state, "logins", "alice.env"), "w") as f:
            f.write("CCQUOTA_NODE_TOKEN=x\n")
        for d, m in ((os.path.join(self.state, "logins"), 0o700), (os.path.join(self.state, "logins", "alice"), 0o700),
                     (os.path.join(self.state, "logins", "alice", "creds"), 0o700), (sd, 0o700)):
            os.chmod(d, m)
        os.chmod(os.path.join(sd, "web.json"), 0o600)
        os.chmod(os.path.join(self.state, "logins", "alice.env"), 0o600)
        with open(os.path.join(self.state, "machine.env"), "w") as f:
            f.write("CCQUOTA_HUB_URL=https://hub.example\nCCQUOTA_NODE_TOKEN=secret\n")
        with open(os.path.join(self.state, "update.json"), "w") as f:
            f.write('{"phase": "idle"}\n')
        self.serve()
        self.sup_py("m.seat_layout(p, m.seat_ident())")
        mode = lambda *p: stat.S_IMODE(os.stat(os.path.join(self.state, *p)).st_mode)
        self.assertTrue(os.path.islink(os.path.join(self.state, "state.json")))
        # the updater's files go with it (#3670): links into node/, its staging, the hub's address
        for n in ("update.json", "update-restart.json", "fetch.progress"):
            self.assertEqual(os.readlink(os.path.join(self.state, n)), os.path.join("node", n))
        self.assertEqual(json.load(open(os.path.join(self.state, "node", "update.json"))), {"phase": "idle"})
        self.assertEqual(mode("staging"), 0o770)
        self.assertEqual(open(os.path.join(self.state, "hub-url")).read(), "https://hub.example\n")
        self.assertEqual(mode("hub-url"), 0o644)
        self.assertEqual((mode("logins"), mode("logins", "alice"), mode("logins", "alice", "services"),
                          mode("logins", "alice", "services", "web.json"), mode("logins", "alice", "creds"),
                          mode("logins", "alice.env"), mode("logins", "alice", "runs")),
                         (0o750, 0o750, 0o750, 0o640, 0o700, 0o600, 0o770))
        seat = self.sup(["run"], {"FLEET_NODE_SEATED": "1"})
        self.procs.append(seat)
        self.assertTrue(until(15, lambda: "adopted child looper pid %d" % pid in open(os.path.join(self.d, "sup.err")).read()),
                        open(os.path.join(self.d, "sup.err")).read())
        # it dies: the seat starts it again — through the core, as a machine job
        os.kill(pid, signal.SIGTERM)
        self.assertTrue(until(20, lambda: "op=machine" in self.log() and "ok pid" in self.log()), self.log())
        self.assertTrue(os.path.isfile(os.path.join(self.state, "node", "state.json")))
        self.assertTrue(until(10, lambda: (self.st().get("children", {}).get("looper") or {}).get("status") == "supervised"))
        # the seat asks the core for a login's job: it needs no root to name one
        spec = importlib.util.spec_from_file_location("fns_seat", os.path.join(self.bin, "fleet-node-supervisor.py"))
        fns = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(fns)
        other = {"uid": os.getuid() + 7, "script": None}
        self.assertIsNone(fns.account_runnable(other, True))
        if os.getuid() != 0:
            self.assertIn("needs root", fns.account_runnable(other))
        # nor to look inside the login's home: a script it cannot see is the core's to judge (#3556)
        hidden = {"uid": os.getuid() + 7, "script": os.path.join(self.d, "no-such-home", "bin", "x.sh")}
        self.assertIsNone(fns.account_runnable(hidden, True))
        self.assertIn("missing", fns.account_runnable(dict(hidden, uid=os.getuid())))
        seat.send_signal(signal.SIGTERM)
        seat.wait(timeout=30)
        # the seat's stop took the core's job with it (a TERM to its stand-in)
        self.assertTrue(until(10, lambda: "op=machine args=" in self.log() and
                              subprocess.run(["pgrep", "-f", "fleet-loop.sh"], capture_output=True).returncode != 0),
                        "the core's job outlived the seat's stop")


FAKE_FETCH = """#!/bin/sh
# ccquota release fetch … <sha> <dest> — a copy of $FAKE_REL/<sha>
[ "$1 $2" = "release fetch" ] || exit 2
for a; do :; done
dest=$a
sha=$(eval echo \\${$(($#-1))})
[ -d "$FAKE_REL/$sha" ] || { echo "no release $sha" >&2; exit 1; }
cp -R "$FAKE_REL/$sha" "$dest"
# what ccquota's Trust.Keep does with a chain that re-pins: writes beside --pubkey
pub=; prev=
for a; do [ "$prev" = --pubkey ] && pub=$a; prev=$a; done
[ -n "${FAKE_PUB_LOG:-}" ] && echo "$pub" >> "$FAKE_PUB_LOG"
if [ -n "${FAKE_KEEP:-}" ]; then
  cp "$pub" "$pub.prev.tmp.$$" && mv "$pub.prev.tmp.$$" "$pub.prev" && echo "$FAKE_KEEP" > "$pub" \
    || { echo "release verified, but $pub: permission denied" >&2; exit 1; }
fi
"""

FAKE_CODESIGN = """#!/bin/sh
# --force --sign … <file>: marks it; --verify … <file>: the mark is there
for a; do :; done
echo "$*" >> "$FAKE_SIGN_LOG"
case "$*" in
  *--force*) [ -e "$FAKE_SIGN_FAIL" ] && exit 1; printf 'SIGNED\\n' >> "$a" ;;
  *--verify*) tail -1 "$a" | grep -q '^SIGNED$' ;;
esac
"""


class N_SeatedUpdate(Sandbox):
    A = "a" * 40
    B = "b" * 40

    def setUp(self):
        Sandbox.setUp(self)
        write_pub(os.path.join(self.state, "release.pub"))
        self.rel = os.path.join(self.d, "rel")
        spec = importlib.util.spec_from_file_location("fnu_n", os.path.join(self.bin, "fleet-node-update.py"))
        with mock.patch.dict(os.environ, self.env, clear=True):
            self.fnu = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(self.fnu)
        with open(os.path.join(REPO, "release.json"), "rb") as f:
            self.spec_bytes = f.read()
        self.names = self.fnu.pinned_artifacts(json.loads(self.spec_bytes.decode()), ["darwin-arm64"])
        self.signed_release(self.root, self.A)
        os.symlink(os.path.join(self.root, self.A), os.path.join(self.root, "current"))
        self.signed_release(self.rel, self.B)
        fake = os.path.join(self.d, "ccquota")
        wx(fake, FAKE_FETCH)
        # the seat reads the hub's address root copied out of machine.env
        with open(os.path.join(self.state, "hub-url"), "w") as f:
            f.write("https://hub.invalid\n")
        tools = os.path.join(self.d, "cs")
        os.makedirs(tools)
        for n, body in (("codesign", FAKE_CODESIGN), ("security", "#!/bin/sh\nexit 0\n"), ("openssl", "#!/bin/sh\nexit 0\n")):
            wx(os.path.join(tools, n), body)
        idd = os.path.join(self.state, "codesign")
        os.makedirs(idd)
        for n, b in (("identity.json", json.dumps({"sha1": "f" * 40, "cn": "fleet test"})),
                     ("identity.keychain-db", "k"), ("keychain.pass", "p")):
            with open(os.path.join(idd, n), "w") as f:
                f.write(b)
        self.signlog = os.path.join(self.d, "sign.log")
        self.env.update({
            "FLEET_NODE_CODESIGN_FORCE": "1",
            "FLEET_NODE_CODESIGN_CODESIGN": os.path.join(tools, "codesign"),
            "FLEET_NODE_CODESIGN_SECURITY": os.path.join(tools, "security"),
            "FLEET_NODE_CODESIGN_OPENSSL": os.path.join(tools, "openssl"),
            "FAKE_SIGN_LOG": self.signlog, "FAKE_SIGN_FAIL": os.path.join(self.d, "sign.fail"),
            "FAKE_REL": self.rel,
            "FLEET_NODE_CREDSEP_WAIT": "0",
            "FLEET_CREDSEP_ROOT_BASE": os.path.join(self.d, "cred"),
            "FLEET_BOOTSTRAP_CACHE": "off",
        })

    def signed_release(self, where, sha, **kw):
        files = {"release.json": self.spec_bytes}
        for n in CORE_FILES:
            with open(os.path.join(BIN, n), "rb") as f:
                files["bin/" + n] = f.read()
        arts = {n: ("#!/bin/sh\necho %s %s\n" % (n, sha[:7])).encode() for n in self.names}
        return make_release(where, sha, files, artifacts=arts, **kw)

    def tick(self, **extra):
        e = dict(self.env, FLEET_NODE_SEATED="1", FLEET_NODE_CCQUOTA=os.path.join(self.d, "ccquota"),
                 FLEET_NODE_UPDATE_TARGET=self.B, FLEET_NODE_UPDATE_PLATFORM="darwin-arm64",
                 FLEET_NODE_UPDATE_SETTLE="0", FLEET_NODE_UPDATE_LIB=os.path.join(self.d, "no-lib.sh"), **extra)
        r = subprocess.run([sys.executable, os.path.join(self.bin, "fleet-node-update.py"), "tick"], env=e,
                           capture_output=True, text=True, timeout=120)
        try:
            with open(os.path.join(self.state, "update.json")) as f:
                return r, json.load(f)
        except IOError:
            return r, {}

    def test_seated_tick_switches_through_the_core(self):
        self.serve()
        r, st = self.tick()
        self.assertEqual((r.returncode, st.get("phase")), (0, "switched"), r.stdout + r.stderr + self.log())
        self.assertEqual(self.cur(), self.B)
        rel = os.path.join(self.root, self.B)
        self.assertFalse(os.path.exists(os.path.join(self.state, "staging", self.B)), "staging left behind")
        self.assertFalse([e for e in os.listdir(self.root) if e.startswith(".incoming")], "the core's copy left")
        # the tools the seat could not write: the core filled the cache from the staged map
        claude = [n for n in self.names if n.startswith("claude-")][0]
        out = subprocess.run([os.path.join(rel, "tools", "bin", "claude")], capture_output=True, text=True).stdout
        self.assertEqual(out.strip(), "%s %s" % (claude, self.B[:7]))
        helper = os.path.join(rel, "tools", "bin", "codex-code-mode-host")
        self.assertTrue(os.path.isfile(os.path.realpath(helper)), "the helper did not land in the cache")
        self.assertTrue(os.path.realpath(helper).startswith(os.path.realpath(os.path.join(self.root, "tools")) + os.sep))
        # ccquota: the artifact, signed by the core (the seat signs nothing)
        cq = open(os.path.join(rel, "bin", "ccquota")).read()
        self.assertTrue(cq.endswith("SIGNED\n"), cq)
        self.assertEqual(open(self.signlog).read().count("--force"), 1, open(self.signlog).read())
        # the root half: update outside linked the login's tools
        self.assertIn("op=update", self.log())
        link = os.path.join(self.home, ".local", "bin", "claude")
        self.assertEqual(os.readlink(link), os.path.join(self.root, "current", "tools", "bin", "claude"))
        # a re-check of the signed release (the rollback's) takes the identity's signature
        r2 = self.verify(rel)
        self.assertEqual(r2.stdout.strip(), "ok", r2.stdout + r2.stderr)
        # the verify: committed, and prune ran as root through the core
        with open(os.path.join(self.state, "state.json"), "w") as f:
            json.dump({"supervisor": {"pid": os.getpid(), "heartbeat": time.time(), "runtime": self.B}}, f)
        r, st = self.tick()
        self.assertEqual(st.get("result"), "committed", r.stdout + r.stderr)
        self.assertTrue(os.path.exists(os.path.join(self.state, "update-root.json")))
        self.assertGreaterEqual(self.log().count("op=update"), 3, self.log())

    def test_seated_repin_kept_by_the_core(self):
        # issue #3835: B's chain moves the pin to a new root. The seat's fetch
        # checks against its own copy (ccquota writes there, never the anchor) and
        # does not fail; the core re-pins the anchor at the switch, as root
        rv = _rv()
        shutil.rmtree(os.path.join(self.rel, self.B))
        self.signed_release(self.rel, self.B, secret=OTHER, extra=repin_extra())
        pin = os.path.join(self.state, "release.pub")
        old = open(pin).read()
        new = rv.key_line(rv.pub_of(OTHER))
        os.chmod(pin, 0o444)  # the seat reads it; were it to write, the fetch would fail
        plog = os.path.join(self.d, "pub.log")
        self.serve()
        r, st = self.tick(FAKE_KEEP=new, FAKE_PUB_LOG=plog)
        self.assertEqual((r.returncode, st.get("phase")), (0, "switched"), r.stdout + r.stderr + self.log())
        used = open(plog).read().split()
        self.assertTrue(used and all(u.startswith(os.path.join(self.state, "staging") + os.sep) for u in used), used)
        self.assertEqual(open(pin).read(), new + "\n")
        self.assertEqual(open(pin + ".prev").read(), old)
        self.assertEqual(json.load(open(pin + ".revoked")), {"version": 2, "keys": ["0123456789abcdef"]})
        self.assertIn("trust: re-pinned to the root", self.log())
        # the re-pinned machine still re-checks B with the new pin (was G_Switch's own leg)
        r2 = self.verify(os.path.join(self.root, self.B))
        self.assertEqual(r2.stdout.strip(), "ok", r2.stdout + r2.stderr)
        os.chmod(pin, 0o644)

    def test_sign_failure_refuses_the_switch(self):
        self.serve()
        open(os.path.join(self.d, "sign.fail"), "w").close()
        r, st = self.tick()
        self.assertEqual(st.get("result"), "failed", r.stdout + r.stderr)
        self.assertIn("codesign", st.get("reason", ""))
        self.assertEqual(self.cur(), self.A)
        self.assertTrue(os.path.isdir(os.path.join(self.state, "staging", self.B)), "evidence gone")
        self.assertFalse(os.path.exists(os.path.join(self.root, self.B)))

    def test_seated_no_core_switches_nothing(self):
        r, _ = self.tick()
        self.assertEqual(r.returncode, 1)
        self.assertIn("root core does not answer", r.stderr)
        self.assertEqual(self.cur(), self.A)

    def stage_by_hand(self):
        """What a fooled seat could put in staging: B fetched, its map written."""
        d = os.path.join(self.state, "staging", self.B)
        shutil.copytree(os.path.join(self.rel, self.B), d)
        return d

    def test_seat_cannot_steer_the_root_half(self):
        self.serve()
        for args in ({"step": "rm -rf /"}, {"step": "outside", "argv": ["sh"]}, {"step": "../x"}):
            self.assertIn("refused", self.req("update", args), args)
        # a staged.json naming a file that is no artifact of the release
        d = self.stage_by_hand()
        h = hashlib.sha256(open(os.path.join(d, ".release", "artifacts", self.names[1]), "rb").read()).hexdigest()
        with open(os.path.join(d, ".release", "staged.json"), "w") as f:
            json.dump({"tools": {"claude/%s/claude" % h: "../../../etc/passwd"}}, f)
        r = self.req("switch", {"sha": self.B})
        self.assertIn("not an artifact", r.get("why", ""), r)
        with open(os.path.join(d, ".release", "staged.json"), "w") as f:
            json.dump({"tools": {"claude/../../x/claude": self.names[1]}}, f)
        self.assertIn("refused", self.req("switch", {"sha": self.B}))
        self.assertFalse(os.path.exists(os.path.join(self.root, "tools")), "a refused stage wrote the root cache")
        # a ccquota of the seat's own making: refused, and never signed
        with open(os.path.join(d, ".release", "staged.json"), "w") as f:
            f.write("{}")
        os.makedirs(os.path.join(d, "bin"), exist_ok=True)
        with open(os.path.join(d, "bin", "ccquota"), "w") as f:
            f.write("#!/bin/sh\necho mine\n")
        r = self.req("switch", {"sha": self.B})
        self.assertIn("bin/ccquota", r.get("why", ""), r)
        self.assertFalse(os.path.exists(self.signlog) and "--force" in open(self.signlog).read(), "the core signed it")
        self.assertEqual(self.cur(), self.A)

    def test_login_side_commands(self):
        e = dict(self.env, USER="alice")
        r = subprocess.run([sys.executable, os.path.join(self.bin, "fleet-node-update.py"), "install-state", self.root],
                           env=e, capture_output=True, text=True)
        self.assertEqual(json.loads(r.stdout), {"exists": False, "linked": None, "pointed": False, "at": None})
class O_SeatAgent(Sandbox):
    def tool(self, name, body):
        wx(os.path.join(self.bin, name), "#!/bin/bash\n" + body)
        return os.path.join(self.bin, name)

    def stream(self, op, args, fds):
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(30)
        s.connect(self.env["FLEET_NODE_CORE_SOCK"])
        line = (json.dumps({"op": op, "args": args}) + "\n").encode()
        s.sendmsg([line], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, b"".join(fd.to_bytes(4, sys.byteorder) for fd in fds))])
        return s

    @staticmethod
    def replies(s, n):
        buf, out = b"", []
        while len(out) < n:
            got = s.recv(4096)
            if not got:
                break
            buf += got
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                out.append(json.loads(line.decode()))
        return out

    def test_exec_as_on_the_callers_fds(self):
        self.serve()
        tool = self.tool("fleet-cat.sh", 'echo "as $USER $PWD"; cat; echo oops >&2; exit 4\n')
        i_r, i_w = os.pipe()
        o_r, o_w = os.pipe()
        e_r, e_w = os.pipe()
        s = self.stream("exec-as", {"login": "alice", "argv": [tool]}, [i_r, o_w, e_w])
        for fd in (i_r, o_w, e_w):
            os.close(fd)
        os.write(i_w, b"hello\n")
        os.close(i_w)
        r = self.replies(s, 2)
        s.close()
        self.assertTrue(r and r[0].get("ok") and r[0].get("pid"), r)
        self.assertEqual(r[1:], [{"exit": 4}], r)
        out = os.fdopen(o_r).read()
        self.assertEqual(out, "as alice %s\nhello\n" % os.path.realpath(self.home), out)
        self.assertEqual(os.fdopen(e_r).read(), "oops\n")
        self.assertIn("(stream)", self.log())
        # the same three on another op, or two on exec-as: refused, nothing ran
        nul = [os.open(os.devnull, os.O_RDWR) for _ in range(3)]
        for op, args, fds in (("kill", {"pid": 1}, nul), ("exec-as", {"login": "alice", "argv": [tool]}, nul[:2])):
            s = self.stream(op, args, fds)
            r = self.replies(s, 1)
            s.close()
            self.assertIn("refused", r[0], (op, r))
            self.assertIn("descriptor", r[0]["why"])
        # bin/ only, as without fds
        s = self.stream("exec-as", {"login": "alice", "argv": ["/bin/sh", "-c", "id"]}, nul)
        self.assertIn("refused", self.replies(s, 1)[0])
        s.close()
        for fd in nul:
            os.close(fd)

    def test_caller_gone_stops_the_job(self):
        self.serve()
        tool = self.tool("fleet-wait.sh", "exec sleep 60\n")
        nul = [os.open(os.devnull, os.O_RDWR) for _ in range(3)]
        s = self.stream("exec-as", {"login": "alice", "argv": [tool]}, nul)
        for fd in nul:
            os.close(fd)
        pid = self.replies(s, 1)[0]["pid"]
        alive = lambda: subprocess.call(["kill", "-0", str(pid)], stderr=subprocess.DEVNULL) == 0
        self.assertTrue(alive())
        s.close()
        self.assertTrue(until(15, lambda: not alive()), "the job outlived its caller")

    def seat_table(self):
        self.agent_args = os.path.join(self.d, "agent.args")
        agent = self.tool("fleet-agentish.sh", 'echo "$*" >> %s; ' % self.agent_args + IDLE_TERM)
        self.agent_cmd = ["/bin/bash", agent]
        with open(os.path.join(self.d, "table.json"), "w") as f:
            json.dump({"children": [{"name": "node-agent", "cmd": self.agent_cmd, "seat_agent": True}],
                       "tasks": [], "account": []}, f)

    def test_seat_job_is_never_the_cores(self):
        self.seat_table()
        self.seat_passwd()
        self.serve()
        # the switch off (#3668's seat): still the core's job, started as root
        r = self.req("machine", {"job": "node-agent", "action": "start"})
        self.assertTrue(r.get("ok"), r)
        self.assertEqual(self.req("machine", {"job": "node-agent", "action": "stop"}).get("ok"), True)
        with open(os.path.join(self.state, "seat-agent"), "w") as f:
            f.write("{}\n")
        r = self.req("machine", {"job": "node-agent", "action": "start"})
        self.assertIn("refused", r)
        self.assertIn("runs as the seat", r["why"])
        self.assertEqual(self.req("machine", {"job": "node-agent", "action": "stop"}).get("ok"), True)

    def test_switch_hands_the_token_files_over(self):
        self.seat_passwd()
        os.makedirs(os.path.join(self.state, "logins"))
        os.makedirs(os.path.join(self.state, "agent", "alice"))
        for f, m in (("machine.env", 0o644), (os.path.join("logins", "alice.env"), 0o640)):
            with open(os.path.join(self.state, f), "w") as fh:
                fh.write("CCQUOTA_TOKEN=x\n")
            os.chmod(os.path.join(self.state, f), m)
        os.chmod(os.path.join(self.state, "agent"), 0o755)
        self.assertEqual(self.sup_py("print(m.seat_agent_on(p), m.update_now_path(p))"),
                         "False %s" % os.path.join(self.state, "update-now"))
        self.assertEqual(self.sup_py("print(m.seat_agent_switch(p, True), m.seat_agent_on(p))"), "True True")
        mode = lambda *q: stat.S_IMODE(os.stat(os.path.join(self.state, *q)).st_mode)
        self.assertEqual((mode("machine.env"), mode("logins", "alice.env"), mode("agent")), (0o600, 0o600, 0o700))
        self.assertEqual(self.sup_py("print(m.update_now_path(p))"), os.path.join(self.state, "node", "update-now"))
        self.assertIn("--core %s" % self.env["FLEET_NODE_CORE_SOCK"],
                      self.sup_py("print(' '.join(m.seat_agent_cmd(['ccquota', 'agent', '--machine'])))"))
        self.assertEqual(self.sup_py("print(m.seat_agent_switch(p, False), m.seat_agent_on(p), m.update_now_path(p))"),
                         "True False %s" % os.path.join(self.state, "update-now"))
        self.assertFalse(os.path.exists(os.path.join(self.state, "seat-agent")))
        # no seat account: never on, whatever the marker says
        with open(os.path.join(self.state, "seat-agent"), "w") as f:
            f.write("{}\n")
        pw = json.load(open(self.env["FLEET_NODE_PASSWD"]))
        del pw["_fleetnode"], pw["fleetnode"]
        with open(self.env["FLEET_NODE_PASSWD"], "w") as f:
            json.dump(pw, f)
        self.assertEqual(self.sup_py("print(m.seat_agent_on(p))"), "False")

    def test_seated_daemon_runs_the_node_program_itself(self):
        self.seat_table()
        self.seat_passwd()
        self.serve()
        # the root copy an older daemon left (the core finds it by its command)
        stray = subprocess.Popen(self.agent_cmd, start_new_session=True)
        self.procs.append(stray)
        self.assertTrue(until(10, lambda: os.path.exists(self.agent_args)))
        cmd = subprocess.run(["ps", "-o", "command=", "-p", str(stray.pid)], capture_output=True, text=True).stdout.strip()
        with open(os.path.join(self.state, "state.json"), "w") as f:
            json.dump({"children": {"node-agent": {"pid": stray.pid, "cmd": cmd}}}, f)
        self.sup_py("m.seat_layout(p, m.seat_ident()); m.seat_agent_switch(p, True)")
        seat = M_Seated.sup(self, ["run"], {"FLEET_NODE_SEATED": "1"})
        self.procs.append(seat)
        err = lambda: open(os.path.join(self.d, "sup.err")).read()
        self.assertTrue(until(20, lambda: stray.poll() is not None), "the root copy was not stopped: " + err())
        self.assertTrue(until(20, lambda: "the seat runs it now" in err()), err())
        self.assertTrue(until(20, lambda: "--core %s" % self.env["FLEET_NODE_CORE_SOCK"]
                              in open(self.agent_args).read()), err())
        self.assertNotIn('"action": "start"', self.log())   # never asked of the core
        seat.send_signal(signal.SIGTERM)
        seat.wait(timeout=30)


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--make-release":
        # the BREAK-IT drill's seam: <root> <sha> [other] — a release under the
        # selftest key (or another key) + the key's release.pub beside it
        root, sha = sys.argv[2], sys.argv[3]
        make_release(root, sha, {"bin/x": sha.encode() + b"\n"},
                     secret=OTHER if sys.argv[4:5] == ["other"] else SECRET)
        sys.exit(0)
    if len(sys.argv) > 1 and sys.argv[1] == "--make-staged":
        # the seat-stage drill's seam (#3670): <dir> <sha> — a release with a claude
        # and a ccquota artifact under the selftest key; prints the claude digest
        d = make_release(sys.argv[2], sys.argv[3], {"bin/x": b"x\n"},
                         artifacts={"claude-1-darwin-arm64": b"#!/bin/sh\necho claude\n",
                                    "ccquota-darwin-arm64": b"#!/bin/sh\necho ccquota\n"})
        print(hashlib.sha256(b"#!/bin/sh\necho claude\n").hexdigest())
        sys.exit(0)
    if len(sys.argv) > 1 and sys.argv[1] == "--make-repin":
        # the seat-repin drill's seam (#3835): <dir> <sha> — a release signed by a
        # new root the selftest key vouches for (+ a revocation); prints its key line
        make_release(sys.argv[2], sys.argv[3], {"bin/x": b"x\n"}, secret=OTHER, extra=repin_extra())
        print(_rv().key_line(_rv().pub_of(OTHER)))
        sys.exit(0)
    if len(sys.argv) > 1 and sys.argv[1] == "--write-pub":
        write_pub(sys.argv[2])
        sys.exit(0)
    unittest.main(verbosity=1)
