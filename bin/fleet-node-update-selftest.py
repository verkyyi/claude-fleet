#!/usr/bin/env -S python3 -W ignore::ResourceWarning
# fleet-node-update-selftest.py — the machine's one updater, sandboxed (issue #2334):
# bin/fleet-node-update.py (every part to the release or none, the doctor's
# rollback gate, a tick killed half way, the EPIC hold) and the restart request
# bin/fleet-node-supervisor.py honours. Cases in bin/fleet-node-update-selftest.py.
# part 1 of 2 here, the rest in its part files (bin/selftest_part.py, issue #2694)
# selftest-parts: 2
# selftest-entry  (run-selftests.sh runs this file by its shebang; T525)
"""fleet-node-update-selftest.py — the machine's one updater in a sandbox (issue #2334).

Run by bin/run-selftests.sh (by its shebang). Every path goes through the
FLEET_NODE_* seams; a fake ccquota "fetches" a release from a fixture directory
the way `ccquota release fetch --artifacts` lays one out (C7). Nothing touches
/Library, /var or a real login.

  A  a fresh machine: every part lands on the release (runtime, ccquota, claude,
     codex, tmux, the bootstrap cache, a managed account's links, the daemon) and
     `versions` says 各部件 = 发布版声明, and `versions --json` (issue #2798) the same
  B  an upgrade whose new Claude Code fails the doctor: the whole machine goes
     back — current, ccquota, every tool, the cache, the account links — and the
     version is skipped until the target moves
  C  an upgrade the daemon never restarted on is rolled back too; a good one commits
  D  killed half way: a stage without its mark is fetched again, a switch and a
     rollback cut short are finished — never half old, half new
  E  a release missing an artifact fails BEFORE anything switches, then backs off
  F  a running EPIC batch with work defers the switch, until the hold cap —
     one clock for the machine, whatever the target (issue #2843)
  G  the daemon: a restart request after `current` moved stops it (launchd brings
     the new code); on the new code, or with nothing moved, the request is removed
  H  release.json: the repo's own passes the one validator; broken ones do not
  I  credsep's root-owned code copy and the shared credential proxy follow `current`
     (issue #2435): after a switch the copy's sha is the release's and the proxy
     (the daemon's child, played by a fake that reports the copy it loaded) runs
     it; a rollback puts both back; a launchd-owned proxy (legacy) is restarted
     by `machine refresh`; a tick on the current release heals a drifted copy; a
     switch made by an updater that did not know (the first version carrying
     this) is not rolled back by its own new doctor row; the doctor's `credsep`
     row FAILs on a stale copy and on a proxy still on the old code
  N  the release key (issue #2843): status prints the pinned and the signer's
     fingerprints; a fetch that failed its signature check is a doctor FAIL
  P  a tool's helpers (issue #3017): staged beside it, linked beside every
     account's link (a hand-placed copy replaced), a release staged without
     them completed on the next tick — from its artifacts, else fetched again
  Q  an admin login's own ccquota agent (issue #3034): credsep's meta.json points
     it at <current>/bin/ccquota, it is kickstarted on the switch and the
     rollback (once a release), a tenant's record is untouched; the doctor's
     `admin-agent` row WARNs on an own older binary, never FAILs
  T2 signing from the launchd daemon on macOS 26 (codesign finds the identity
     only through the SYSTEM keychain search list there): a first «no identity
     found» as root is tried once more with the keychain on that list, and the
     list is put back byte for byte — on success, on any other failure, with
     two signers at once; an entry that was there before stays, an unreadable
     or empty list is never written, and not root never touches it
  O  a stale fail (issue #2906): a torn read a later signed fetch outlived is
     no FAIL and rolls nothing back; a current one is a WARN; a rolled-back
     release is retried once its cause is gone, else after a doubling wait
"""
import atexit
import base64
import filecmp
import hashlib
import json
import os
import pwd
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

BIN = os.path.dirname(os.path.abspath(__file__))
UPD = os.path.join(BIN, "fleet-node-update.py")
SUP = os.path.join(BIN, "fleet-node-supervisor.py")
REPO = os.path.dirname(BIN)
V1 = "1" * 40
V2 = "2" * 40
V3 = "3" * 40
V9 = "9" * 40
CREDSEP_CODE = ("fleet-cred-proxy.py", "fleet-credsep-launch.py", "fleet-credsep.py")

FAKE_CCQUOTA = r"""#!/bin/bash
# fake `ccquota release fetch --hub H --pubkey P --artifacts <sha> <dest>`
[ "$1" = release ] && [ "$2" = fetch ] || { echo "fake ccquota: $*" >&2; exit 2; }
shift 2
while [ "$#" -gt 2 ]; do shift; done
sha=$1 dest=$2
echo "$sha" >> "$FAKE_REL/.fetched"
[ -d "$FAKE_REL/$sha" ] || { echo "HTTP 404 no release $sha" >&2; exit 1; }
[ -e "$dest" ] && { echo "$dest already exists" >&2; exit 1; }
cp -Rp "$FAKE_REL/$sha" "$dest.partial" || exit 1
[ -z "${FAKE_SLOW:-}" ] || sleep "$FAKE_SLOW"   # a fetch the drill kills half way
mv "$dest.partial" "$dest"
echo '{"sha":"'"$sha"'"}'
"""


# a ccquota that resumes (issue #2701): `-h` names --pinned/--cache; the flags
# land in $FAKE_REL/.argv, the cache's entries at start in .seeded; with
# $FAKE_REL/.cut present the fetch is cut half way (a .part left in the cache)
FAKE_CCQUOTA_RESUME = r"""#!/bin/bash
[ "$1" = release ] && [ "$2" = fetch ] || { echo "fake ccquota: $*" >&2; exit 2; }
shift 2
[ "$1" = -h ] && { echo "  -cache string" >&2; echo "  -pinned" >&2; exit 0; }
echo "$*" >> "$FAKE_REL/.argv"
cache="" prog=""
while [ "$#" -gt 2 ]; do
  case "$1" in --cache) cache=$2; shift ;; --progress) prog=$2; shift ;; esac
  shift
done
sha=$1 dest=$2
ls "$cache" > "$FAKE_REL/.seeded"
echo "release ${sha:0:12}: 4 artifacts" >> "$prog"
if [ -e "$FAKE_REL/.cut" ]; then
  rm -f "$FAKE_REL/.cut"
  head -c 1000 /dev/zero > "$cache/$(printf %064d 7).part"
  echo "  claude: 0.0 MB / 0.2 MB · 0.01 MB/s · eta 20s" >> "$prog"
  echo "artifact claude: no bytes for 30s" >&2
  exit 1
fi
[ -d "$FAKE_REL/$sha" ] || { echo "HTTP 404 no release $sha" >&2; exit 1; }
cp -Rp "$FAKE_REL/$sha" "$dest" || exit 1
echo '{"sha":"'"$sha"'"}'
"""


def sh256(b):
    return hashlib.sha256(b).hexdigest()


def wj(path, obj):
    with open(path, "w") as f:
        json.dump(obj, f)


def rj(path):
    with open(path) as f:
        return json.load(f)


def module(name, path):
    import importlib.util
    sp = importlib.util.spec_from_file_location(name, path)
    m = importlib.util.module_from_spec(sp)
    sp.loader.exec_module(m)
    return m


def until(fn, secs, step=0.1):
    """fn()'s first truthy answer within <secs>, else its last."""
    end = time.time() + secs
    while True:
        v = fn()
        if v or time.time() >= end:
            return v
        time.sleep(step)


def wx(path, body):
    """An executable file."""
    with open(path, "w") as f:
        f.write(body)
    os.chmod(path, 0o755)


# The updater's ~3k lines (and the daemon's ~9k) run as a script, which Python
# never loads from bytecode: every tick compiled them again. UPD_RUN = the same argv through a loader that
# keeps the bytecode in a per-run cache (still `__main__`, its argv, path and
# file as a script's; nothing set for the processes it starts).
_UPD_PYC = tempfile.mkdtemp(prefix="fnu-upd-pyc.")
atexit.register(shutil.rmtree, _UPD_PYC, True)
_LOADER = ("import os, sys, importlib.util as u\n"
           "sys.pycache_prefix = sys.argv[1]; p = sys.argv[2]; sys.argv = sys.argv[2:]\n"
           "sys.path[0] = os.path.dirname(p)\n"
           "s = u.spec_from_file_location('__main__', p); m = u.module_from_spec(s)\n"
           "sys.modules['__main__'] = m; s.loader.exec_module(m)\n")
UPD_RUN = [sys.executable, "-c", _LOADER, _UPD_PYC, UPD]


# A release's bytecode (#3318) is the updater's to make at every stage — the same
# ~19k lines of bin/*.py each time. A fixture release carries it made already
# (fixed mtimes, compiled once per sha per run, `cp -Rp` in the fake fetch keeps
# them), so the stage's compileall finds it current instead of compiling again.
PYC_MTIME = 1700000000
_PYC = {}


def warm_bytecode(d, sha):
    b = os.path.join(d, "bin")
    for n in os.listdir(b):
        if n.endswith(".py"):
            os.utime(os.path.join(b, n), (PYC_MTIME, PYC_MTIME))
    if sha not in _PYC:
        module("fnu_core", os.path.join(BIN, "fleet_node_core.py")).compile_release(d)
        if not _PYC:
            atexit.register(lambda: [shutil.rmtree(x, ignore_errors=True) for x in _PYC.values()])
        _PYC[sha] = tempfile.mkdtemp(prefix="fnu-pyc.")
        shutil.rmtree(_PYC[sha])
        shutil.copytree(os.path.join(b, "__pycache__"), _PYC[sha])
        return
    shutil.copytree(_PYC[sha], os.path.join(b, "__pycache__"))


def make_release(rel, sha, claude="2.1.1", codex="0.162.1", tmux="3.7c", broken=(), drop=(), drill_fail=False,
                 sessions_log=None, apply_log=None, ccquota_src=None, ccquota_says=None,
                 seq=0, mark=None, home_list=False):
    """A release dir as `ccquota release fetch --artifacts` leaves it, under <rel>/<sha>."""
    d = os.path.join(rel, sha)
    os.makedirs(os.path.join(d, ".release", "artifacts"))
    os.makedirs(os.path.join(d, "bin"))
    with open(os.path.join(REPO, "release.json")) as f:
        spec = json.load(f)
    c = spec["components"]
    c["claude"]["version"], c["codex"]["version"], c["tmux"]["version"] = claude, codex, tmux
    wj(os.path.join(d, "release.json"), spec)
    shutil.copy(UPD, os.path.join(d, "bin"))
    shutil.copy(SUP, os.path.join(d, "bin"))
    for helper in ("fleet_ps.py", "fleet_tick_lock.py"):
        shutil.copy(os.path.join(BIN, helper), os.path.join(d, "bin"))
    # the credential proxy's code, different bytes per release (issue #2435)
    for f in CREDSEP_CODE:
        with open(os.path.join(BIN, f), "rb") as src:
            b = src.read()
        if f != "fleet-credsep.py":
            b += ("\n# release %s\n" % sha).encode()
        with open(os.path.join(d, "bin", f), "wb") as dst:
            dst.write(b)
    if sessions_log:
        # issue #2484: a fleet-sessions-snapshot.sh that records who ran it, from which release
        sc = os.path.join(d, "bin", "fleet-sessions-snapshot.sh")
        wx(sc, '#!/bin/bash\necho "$1|$HOME|${TMPDIR:+tmp}|%s" >> %s\n'
               '[ "$1" = restore ] && printf "back\\toc\\tissue-1\\t/w\\n"\nexit 0\n' % (sha, sessions_log))
    # the version's own code beyond bin/ (issue #2774: a login's tree links each file)
    os.makedirs(os.path.join(d, "conf", "agent-defaults"))
    with open(os.path.join(d, "conf", "agent-defaults", "MARK"), "w") as f:
        f.write((mark or sha) + "\n")
    if home_list:
        # issue #4670: the release says which of its files a login's apply reads
        shutil.copy(os.path.join(REPO, "conf", "home-inputs.list"), os.path.join(d, "conf", "home-inputs.list"))
    # the mod (issue #2964): a login tree must hold its own bytes, never links out
    os.makedirs(os.path.join(d, "mod", "fleet", ".claude-plugin"))
    os.makedirs(os.path.join(d, "mod", "fleet", "hooks"))
    with open(os.path.join(d, "mod", "fleet", ".claude-plugin", "plugin.json"), "w") as f:
        f.write('{"name": "fleet"}\n')
    with open(os.path.join(d, "mod", "fleet", "hooks", "register.ts"), "w") as f:
        f.write("// %s\n" % sha)
    if apply_log:
        # issue #2774: the version's fleet-install-apply.sh, recording how it was run
        ap = os.path.join(d, "bin", "fleet-install-apply.sh")
        wx(ap, '#!/bin/bash\necho "$*|$HOME|%s" >> %s\necho "apply: ok — fixture %s"\n' % (mark or sha, apply_log, (mark or sha)[:7]))
    warm_bytecode(d, sha)
    if drill_fail:
        open(os.path.join(d, "conf", "drill-fail"), "w").close()
    arts = {
        "ccquota-darwin-arm64": ccquota_says or 'echo "ccquota prod-%s"' % sha[:7],
        "claude-%s-darwin-arm64" % claude: 'echo "%s (Claude Code)"' % claude,
        "codex-%s-darwin-arm64" % codex: 'echo "codex-cli %s"' % codex,
        "tmux-%s-darwin-arm64" % tmux: 'echo "tmux %s"' % tmux,
    }
    # each tool's helpers (issue #3017), named the way release.json pins them
    for t, ver in (("claude", claude), ("codex", codex), ("tmux", tmux)):
        for h, a in sorted((c[t].get("helpers") or {}).items()):
            arts[a.replace("{version}", ver).replace("{os}", "darwin").replace("{arch}", "arm64")] = \
                'echo "%s %s"' % (h, ver)
    man = []
    for n, body in sorted(arts.items()):
        if any(n.startswith(x) for x in drop):
            continue
        if any(n.startswith(x) for x in broken):
            body = "echo broken >&2; exit 3"
        b = ("#!/bin/sh\n%s\n" % body).encode()
        with open(os.path.join(d, ".release", "artifacts", n), "wb") as f:
            f.write(b)
        os.chmod(os.path.join(d, ".release", "artifacts", n), 0o755)
        man.append({"name": n, "sha256": sh256(b), "size": len(b)})
    m = {"schema": 1, "sha": sha, "artifacts": man}
    if seq:
        m["seq"] = seq  # its place on stable's chain (issue #4671: a machine only moves forward)
    if ccquota_src:
        m["ccquota_src"] = ccquota_src  # the commit's Go source, checked by the hub (issue #2930)
    wj(os.path.join(d, ".release", "manifest.json"), m)
    return d


class Sandbox(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp(prefix="fnu.")
        self.root = os.path.join(self.d, "root")
        self.rel = os.path.join(self.d, "rel")
        self.home = os.path.join(self.d, "Users", "alice")
        for x in (self.root, self.rel, self.home, os.path.join(self.d, "db")):
            os.makedirs(x)
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("FLEET_")}
        cq = os.path.join(self.d, "ccquota")
        wx(cq, FAKE_CCQUOTA)
        self.env.update({
            "FLEET_NODE_STATE": os.path.join(self.d, "db"),
            "FLEET_NODE_LOG": os.path.join(self.d, "log"),
            "FLEET_NODE_RUNTIME": os.path.join(self.root, "current"),
            "FLEET_NODE_DAEMON_DIR": os.path.join(self.d, "LaunchDaemons"),
            "FLEET_NODE_USERS": os.path.join(self.d, "Users"),
            "FLEET_NODE_TABLE": os.path.join(self.d, "table.json"),
            "FLEET_NODE_PASSWD": os.path.join(self.d, "passwd.json"),
            "FLEET_NODE_TEST": "1",
            "FLEET_NODE_LAUNCHCTL": "",
            "FLEET_NODE_CODESIGN": "0",   # a real keychain only in T_Codesign (issue #3433)
            "FLEET_NODE_CCQUOTA": cq,
            "FLEET_NODE_UPDATE_PLATFORM": "darwin-arm64",
            "FLEET_NODE_UPDATE_SETTLE": "0",
            "FLEET_NODE_UPDATE_LIB": os.path.join(self.d, "no-lib.sh"),
            "FAKE_REL": self.rel,
            # credsep's root paths (issue #2435): no shared proxy unless a case writes its record
            "FLEET_CREDSEP_ROOT_BASE": os.path.join(self.d, "cred", "db"),
            "FLEET_CREDSEP_RUN_BASE": os.path.join(self.d, "cred", "run"),
            "FLEET_CREDSEP_LOG_BASE": os.path.join(self.d, "cred", "log"),
            "FLEET_CREDSEP_LIB": os.path.join(self.d, "cred", "lib"),
            "FLEET_CREDSEP_DAEMON_DIR": os.path.join(self.d, "LaunchDaemons"),
            "FLEET_CREDSEP_ROLE": pwd.getpwuid(os.geteuid()).pw_name,
            "FLEET_CREDSEP_SVC": "0",
            "FLEET_CREDSEP_TEST": "1",
            "FLEET_NODE_CREDSEP_WAIT": "0",
        })
        os.makedirs(self.env["FLEET_NODE_DAEMON_DIR"])
        self.wj(self.env["FLEET_NODE_TABLE"], {"children": [], "tasks": []})
        self.wj(self.env["FLEET_NODE_PASSWD"], {"alice": {"uid": os.geteuid(), "gid": os.getegid(), "home": self.home}})
        self.wj(os.path.join(self.d, "db", "accounts.json"), {"alice": {"managed": True, "since": 1}})
        with open(os.path.join(self.d, "db", "machine.env"), "w") as f:
            f.write("CCQUOTA_HUB_URL=https://hub.invalid\n")
        with open(os.path.join(self.d, "db", "release.pub"), "w") as f:
            f.write("ed25519 %s\n" % base64.b64encode(b"\x01" * 32).decode())
        self.procs = []

    def tearDown(self):
        for p in self.procs:
            if p.poll() is None:
                p.kill()
                p.wait()
        shutil.rmtree(self.d, ignore_errors=True)

    # -- helpers
    wj, rj = staticmethod(wj), staticmethod(rj)

    def release(self, sha, **kw):
        return make_release(self.rel, sha, **kw)

    def tick(self, target=None, **extra):
        """One `tick` (<target> pinned, else the hub's stable)."""
        e = dict(self.env, **extra)
        if target:
            e["FLEET_NODE_UPDATE_TARGET"] = target
        r = subprocess.run(UPD_RUN + ["tick"], env=e, capture_output=True, text=True, timeout=60)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        return self.state()

    def cmd(self, *args, input=None, timeout=60, **extra):
        return subprocess.run(UPD_RUN + list(args), env=dict(self.env, **extra), input=input, capture_output=True,
                              text=True, timeout=timeout)

    def epic_lib(self, body):
        """FLEET_NODE_UPDATE_LIB's stand-in: fleet_epic_holding() { <body> }."""
        lib = os.path.join(self.d, "lib.sh")
        with open(lib, "w") as f:
            f.write("fleet_epic_holding() { %s; }\n" % body)
        return lib

    def state(self):
        return self.rj(os.path.join(self.d, "db", "update.json"))

    def daemon_on(self, sha):
        """The daemon came back (launchd) on <sha>: its heartbeat, its runtime."""
        self.wj(os.path.join(self.d, "db", "state.json"),
                {"supervisor": {"pid": os.getpid(), "heartbeat": time.time(), "runtime": sha}})

    def current(self):
        return os.path.basename(os.readlink(os.path.join(self.root, "current")))

    def out(self, tool):
        p = os.path.join(self.root, "current", "tools", "bin", tool)
        return subprocess.run([p], capture_output=True, text=True).stdout.strip()

    def hub(self, data):
        """A hub on 127.0.0.1 answering every GET with <data>, named in machine.env."""
        import http.server
        import threading
        paths = self.paths = []

        class H(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                paths.append(self.path)
                self.send_response(200)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def log_message(self, *a):
                pass
        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        self.addCleanup(srv.shutdown)
        with open(os.path.join(self.d, "db", "machine.env"), "w") as f:
            f.write("CCQUOTA_HUB_URL=http://127.0.0.1:%d\n" % srv.server_address[1])

    def sup(self, wait_up=False):
        """The daemon (`run`, a 0.1 s tick) as a child; <wait_up>: until its heartbeat names it."""
        e = dict(self.env, FLEET_NODE_TICK="0.1")
        p = subprocess.Popen([sys.executable, "-c", _LOADER, _UPD_PYC, SUP, "run"], env=e,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.procs.append(p)
        st = os.path.join(self.d, "db", "state.json")

        def up():
            try:
                return (rj(st).get("supervisor") or {}).get("pid") == p.pid
            except (IOError, OSError, ValueError):
                return False
        if wait_up:
            until(up, 15)
        return p

    def log(self):
        try:
            with open(os.path.join(self.d, "log", "update.log")) as f:
                return f.read()
        except OSError:
            return ""

    def verify(self, sha, result="committed", **extra):
        """Switch to a staged <sha>, the daemon back on it, the verify tick's <result>."""
        st = self.tick(sha)
        self.assertEqual(st["phase"], "switched", st)
        self.assertEqual(self.current(), sha)
        self.daemon_on(sha)
        st = self.tick(sha, **extra)
        self.assertEqual(st["result"], result, st)
        return st

    def install(self, sha, **kw):
        """Bring the sandbox to <sha>, committed."""
        self.release(sha, **kw)
        self.verify(sha)

    def assert_all_on(self, sha, claude):
        self.assertEqual(self.current(), sha)
        ccq = os.path.join(self.root, "current", "bin", "ccquota")
        self.assertEqual(subprocess.run([ccq], capture_output=True, text=True).stdout.strip(), "ccquota prod-" + sha[:7])
        self.assertEqual(self.out("claude"), claude + " (Claude Code)")
        self.assertEqual(open(os.path.join(self.root, "cache", "claude", "current")).read().strip(), claude)
        self.assertTrue(os.path.exists(os.path.join(self.root, "cache", "claude", claude, "claude")))
        link = os.path.join(self.home, ".local", "bin", "claude")
        self.assertEqual(os.readlink(link), os.path.join(self.root, "current", "tools", "bin", "claude"))
        self.assertEqual(subprocess.run([link], capture_output=True, text=True).stdout.strip(), claude + " (Claude Code)")
        tm = os.path.join(self.home, ".local", "share", "claude-fleet-vendor", "bin", "tmux")
        self.assertTrue(os.path.islink(tm))


class A_Fresh(Sandbox):
    def test_every_part_lands(self):
        self.install(V1, claude="2.1.1")
        self.assert_all_on(V1, "2.1.1")
        self.assertTrue(os.path.exists(os.path.join(self.root, V1, ".release", "staged.json")))
        r = self.cmd("doctor")
        self.assertEqual(r.returncode, 0, r.stdout)
        for row in ("runtime", "ccquota", "claude", "codex", "tmux", "daemon", "cache", "account"):
            self.assertRegex(r.stdout, r"PASS\s+%s\b" % row)
        r = subprocess.run(["sh", os.path.join(BIN, "fleet-doctor.sh"), "--machine"], env=self.env,
                           capture_output=True, text=True, timeout=60)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("各部件 = 发布版声明", r.stdout)
        if sys.platform == "darwin":
            self.assertRegex(r.stdout, r"INFO\s+machine\s+fseventsd RSS .*; system swap ")
        v = self.cmd("versions").stdout
        self.assertIn("各部件 = 发布版声明", v)
        self.assertIn("claude 2.1.1", v)
        self.assertIn("codex codex-cli 0.162.1", v)
        # --json: the machine link's 版本与更新 (issue #2798) — the release,
        # what each part answers, what release.json pins, the updater's record
        j = json.loads(self.cmd("versions", "--json").stdout)
        self.assertEqual(j["runtime"], V1)
        self.assertEqual(j["actual"]["claude"], "2.1.1")
        self.assertEqual(j["actual"]["codex"], "0.162.1")
        self.assertEqual(j["want"]["claude"], "2.1.1")
        self.assertTrue(j["update"].get("result"), j)
        self.assertRegex(j["update"].get("at", ""), r"^\d{4}-\d\d-\d\dT")
        # the daemon is asked to restart onto it
        self.assertEqual(self.rj(os.path.join(self.d, "db", "update-restart.json"))["to"], V1)
        # again: nothing to do, still current
        self.assertEqual(self.tick(V1)["result"], "current")
        # a Claude Code that updated itself (its own link) is put back on the next tick
        link = os.path.join(self.home, ".local", "bin", "claude")
        os.remove(link)
        os.symlink("/nowhere/claude", link)
        self.assertRegex(self.cmd("doctor").stdout, r"WARN\s+account")
        self.tick(V1)
        self.assertEqual(os.readlink(link), os.path.join(self.root, "current", "tools", "bin", "claude"))
        # never over the account's own regular file
        os.remove(link)
        open(link, "w").write("mine")
        self.tick(V1)
        self.assertEqual(open(link).read(), "mine")


class U_CodexSelfUpdate(Sandbox):
    """Codex's own updater re-points ~/.local/bin/codex (and codex-code-mode-host) around
    release.json's pin: a link into ~/.codex/packages/standalone (rust-v0.177.4's
    install.sh) or ~/.local/share/codex/versions, or a small `exec … "$@"` wrapper.
    That is the updater's output, not the account's own install: the tick puts the
    release's link back (logged) and the doctor says which. Anything else stays."""
    WRAP = 'exec ~/.local/share/codex/versions/0.199.0/bin/codex "$@"\n'

    def test_detector_shapes(self):
        upd = module("fnu_selfupd", UPD)
        b = os.path.join(self.home, ".local", "bin")
        os.makedirs(b)
        cx = os.path.join(b, "codex")
        ok = [self.WRAP,
              '#!/bin/sh\n# Codex\nexec "$HOME/.local/share/codex/versions/0.199.0/bin/codex" "$@"\n',
              "exec %s/.local/share/codex/versions/0.199.0/codex \"$@\"\n" % self.home,
              'exec ${HOME}/.codex/packages/standalone/current/bin/codex "$@"\n']
        no = ['exec /opt/homebrew/bin/codex "$@"\n',                                   # elsewhere
              'exec ~/.local/share/codex/versions/0.199.0/bin/claude "$@"\n',          # another tool
              'export X=1\n' + self.WRAP,                                               # more than one command
              'exec ~/.local/share/codex/versions/../../../../bin/codex "$@"\n',      # walks out
              "\x7fELF" + "x" * 64,                                                     # a binary
              "#" * 5000 + "\n" + self.WRAP]                                           # too big for a wrapper
        for body in ok + no:
            with open(cx, "w") as f:
                f.write(body)
            self.assertEqual(upd.codex_self_update(cx, self.home), body in ok, body[:80])
        os.remove(cx)
        for target, want in ((os.path.join(self.home, ".codex/packages/standalone/current/bin/codex"), True),
                             (os.path.join(self.home, ".local/share/codex/versions/0.199.0/bin/codex"), True),
                             ("/opt/homebrew/bin/codex", False)):
            os.symlink(target, cx)
            self.assertEqual(upd.codex_self_update(cx, self.home), want, target)
            os.remove(cx)
        # only codex's own two names, never claude / tmux
        cl = os.path.join(b, "claude")
        os.symlink(os.path.join(self.home, ".local/share/codex/versions/0.199.0/bin/claude"), cl)
        self.assertFalse(upd.codex_self_update(cl, self.home))

    def test_tick_restores_the_link(self):
        self.install(V1)
        want = os.path.join(self.root, "current", "tools", "bin", "codex")
        b = os.path.join(self.home, ".local", "bin")
        cx, host = os.path.join(b, "codex"), os.path.join(b, "codex-code-mode-host")
        self.assertEqual(os.readlink(cx), want)
        # the updater's wrapper (an 81-byte shell file) at codex's place, a link beside it
        os.remove(cx)
        wx(cx, self.WRAP)
        os.remove(host)
        os.symlink(os.path.join(self.home, ".local/share/codex/versions/0.199.0/bin/codex-code-mode-host"), host)
        r = self.cmd("doctor").stdout
        # (a helper is counted once its tool is the release's — issue #3017)
        self.assertRegex(r, r"WARN\s+account\s+alice: codex not the release's "
                            r"\(codex: Codex's self-update, restored on the next tick\)")
        r = subprocess.run(UPD_RUN + ["tick"], env=dict(self.env, FLEET_NODE_UPDATE_TARGET=V1),
                           capture_output=True, text=True, timeout=60)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("alice: .local/bin/codex was Codex's self-update (a wrapper)", r.stdout)
        self.assertEqual(os.readlink(cx), want)
        self.assertEqual(os.readlink(host), os.path.join(self.root, "current", "tools", "bin", "codex-code-mode-host"))
        self.assertRegex(self.cmd("doctor").stdout, r"PASS\s+account")
        # a link into its own install: put back too
        os.remove(cx)
        os.symlink(os.path.join(self.home, ".codex/packages/standalone/current/bin/codex"), cx)
        self.tick(V1)
        self.assertEqual(os.readlink(cx), want)
        # the account's own regular file is never touched — said as such
        os.remove(cx)
        wx(cx, '#!/bin/sh\nexec /opt/own/codex "$@"\n')
        self.assertRegex(self.cmd("doctor").stdout, r"WARN\s+account\s+alice: codex not the release's "
                                                    r"\(codex: a file of its own, left\)")
        self.tick(V1)
        self.assertFalse(os.path.islink(cx))
        with open(cx) as f:
            self.assertIn("/opt/own/codex", f.read())


class P_Helpers(Sandbox):
    """issue #3017: codex runs every shell command through codex-code-mode-host,
    which it looks for beside the path it was started from (~/.local/bin)."""
    H = "codex-code-mode-host"

    def hbin(self):
        return os.path.join(self.root, "current", "tools", "bin", self.H)

    def test_stage_and_account_link(self):
        self.install(V1)
        self.assertEqual(self.out(self.H), self.H + " 0.162.1")
        # in the tools cache beside codex, and the release links it
        self.assertEqual(os.path.dirname(os.path.realpath(self.hbin())),
                         os.path.dirname(os.path.realpath(os.path.join(self.root, "current", "tools", "bin", "codex"))))
        acct = os.path.join(self.home, ".local", "bin", self.H)
        self.assertEqual(os.readlink(acct), self.hbin())
        self.assertEqual(subprocess.run([acct], capture_output=True, text=True).stdout.strip(), self.H + " 0.162.1")
        r = self.cmd("doctor").stdout
        self.assertRegex(r, r"PASS\s+account")
        self.assertNotRegex(r, r"WARN\s+helper")
        # the repo's own release.json, at whatever codex it pins (#3157)
        with open(os.path.join(REPO, "release.json")) as fh:
            pinned_cx = json.load(fh)["components"]["codex"]["version"]
        self.assertIn(self.H + "-" + pinned_cx + "-darwin-arm64",
                      self.cmd("pinned-artifacts", os.path.join(REPO, "release.json")).stdout.split())
        # a copy put there by hand is drift, and becomes the release's link
        os.remove(acct)
        with open(acct, "w") as f:
            f.write("#!/bin/sh\necho by-hand\n")
        self.assertRegex(self.cmd("doctor").stdout, r"WARN\s+account.*%s" % self.H)
        self.tick(V1)
        self.assertEqual(os.readlink(acct), self.hbin())
        # the account's own codex (a regular file): its helper is its own too
        cx = os.path.join(self.home, ".local", "bin", "codex")
        os.remove(cx)
        os.remove(acct)
        open(cx, "w").write("mine")
        open(acct, "w").write("mine too")
        self.tick(V1)
        self.assertEqual(open(acct).read(), "mine too")

    def test_release_staged_without_it_is_completed(self):
        # what an updater from before helpers left: the release, no helper beside codex
        self.install(V1)
        os.remove(self.hbin())
        r = self.cmd("doctor")
        self.assertRegex(r.stdout, r"WARN\s+helper\s+codex without its helper " + self.H)
        self.assertNotRegex(r.stdout, r"FAIL")
        fetches = lambda: open(os.path.join(self.rel, ".fetched")).read().split().count(V1)
        fetched = fetches()
        self.tick(V1)
        self.assertEqual(self.out(self.H), self.H + " 0.162.1")
        self.assertEqual(fetches(), fetched, "fetched with the artifact here")
        # its fetch never brought the helper either (a --pinned fetch of the old
        # list): fetched again, the release left as it was
        os.remove(self.hbin())
        os.remove(os.path.join(self.root, V1, ".release", "artifacts", self.H + "-0.162.1-darwin-arm64"))
        self.tick(V1)
        self.assertEqual(self.out(self.H), self.H + " 0.162.1")
        self.assertEqual(fetches(), fetched + 1)
        self.assertEqual([e for e in os.listdir(self.root) if e.startswith(".helpers")], [])
        self.assertNotRegex(self.cmd("doctor").stdout, r"WARN\s+(helper|account)")
        # the hub cannot serve it: noted, tried again only after the retry wait
        os.remove(self.hbin())
        os.rename(os.path.join(self.rel, V1), os.path.join(self.rel, "gone"))
        self.tick(V1)
        self.tick(V1)
        self.assertEqual(fetches(), fetched + 2)
        self.assertEqual(self.current(), V1)


class C_DaemonAndCommit(Sandbox):
    def test_drill_fail_marker_rolls_back(self):
        # issue #2336: the drill's rollback release fails its own doctor
        self.install(V1)
        self.release(V2, drill_fail=True)
        st = self.verify(V2, "rolled-back")
        self.assertIn("drill", st["reason"])
        self.assertEqual(self.current(), V1)
        self.assertNotIn("drill", self.cmd("doctor").stdout)

    def test_ccquota_not_the_releases_is_rolled_back(self):
        # issue #2930: a release whose ccquota was built from other Go source
        # than its commit's (the hub image's of the day) fails its own doctor
        src = "a" * 64
        self.release(V1, ccquota_src=src, ccquota_says='echo "ccquota prod-%s"; echo "src %s"' % (V1[:7], src))
        self.verify(V1)
        self.assertRegex(self.cmd("doctor").stdout, r"PASS\s+ccquota\b.*Go source aaaaaaaaaaaa")
        self.release(V2, ccquota_src="b" * 64, ccquota_says='echo "ccquota prod-old1234"; echo "src %s"' % src)
        st = self.verify(V2, "rolled-back")
        self.assertIn("ccquota", st["reason"])
        self.assertEqual(self.current(), V1)

    def test_ccquota_of_another_commit_warns_on_an_old_release(self):
        # a release from before #2930 names no source: another commit's build is
        # a WARN (its Go may be the same), never a rollback
        self.release(V1, ccquota_says='echo "ccquota prod-343c92b"')
        self.verify(V1)
        out = self.cmd("doctor").stdout
        self.assertRegex(out, r"WARN\s+ccquota\b.*prod-343c92b.*%s" % V1[:12])

    def test_daemon_not_restarted_is_rolled_back(self):
        self.install(V1)
        self.release(V2, claude="2.1.2")
        self.tick(V2)
        # launchd never brought the daemon back on V2: still the V1 process
        self.daemon_on(V1)
        st = self.tick(V2)
        self.assertEqual(st["result"], "rolled-back", st)
        self.assertIn("daemon", st["reason"])
        self.assertEqual(self.current(), V1)

    def test_good_upgrade_commits(self):
        self.install(V1, claude="2.1.1")
        self.release(V2, claude="2.1.2", codex="0.155.0")
        st = self.verify(V2)
        self.assert_all_on(V2, "2.1.2")
        self.assertEqual(self.out("codex"), "codex-cli 0.155.0")
        self.assertEqual(os.path.basename(os.readlink(os.path.join(self.root, ".prev"))), V1)
        self.assertEqual(self.cmd("status", "--check").returncode, 0)
        # the old cache version went; the old release is kept (prev) until it retires
        self.assertFalse(os.path.exists(os.path.join(self.root, "cache", "claude", "2.1.1")))
        self.assertTrue(os.path.isdir(os.path.join(self.root, V1)))
        # a third release retires V1 (KEEP 0): V1 goes, V2 (prev) stays
        self.release(V3, claude="2.1.3")
        st = self.verify(V3, FLEET_NODE_UPDATE_KEEP_SECS="0")
        self.assertFalse(os.path.exists(os.path.join(self.root, V1)))
        self.assertTrue(os.path.isdir(os.path.join(self.root, V2)))
        tools = os.listdir(os.path.join(self.root, "tools", "claude"))
        self.assertEqual(len(tools), 2, tools)   # V2's and V3's, not V1's


class R_Prune(Sandbox):
    """issue #3100: the root keeps current, .prev and what is in use — every
    tick, after an hour, never a week (mac-d held 56 releases, 18 GB)."""

    def test_prune_rule(self):
        V4, V5 = "4" * 40, "5" * 40
        for sha in (V1, V2, V3):
            self.install(sha)
        # a dir the record never named (an older updater, a skipped stage) and one
        # a running session still names by path
        for sha in (V4, V5):
            os.makedirs(os.path.join(self.root, sha, "bin"))
        ps = os.path.join(self.d, "ps.txt")
        with open(ps, "w") as f:
            f.write("/bin/bash %s/%s/bin/fleet-session-wrap.sh\n" % (self.root, V5))
        # default grace: V1 (retired by the V3 switch) and V4 start their clock, nothing goes
        st = self.tick(V3, FLEET_NODE_PS_CMD=ps)
        self.assertIn(V4, st["retired"])
        for sha in (V1, V2, V3, V4, V5):
            self.assertTrue(os.path.isdir(os.path.join(self.root, sha)), sha[:4])
        # past the grace: V1 and V4 go; current (V3), .prev (V2) and V5 (in use) stay
        st = self.tick(V3, FLEET_NODE_PS_CMD=ps, FLEET_NODE_UPDATE_KEEP_SECS="0")
        self.assertEqual(st["result"], "current", st)
        self.assertFalse(os.path.exists(os.path.join(self.root, V1)))
        self.assertFalse(os.path.exists(os.path.join(self.root, V4)))
        for sha in (V2, V3, V5):
            self.assertTrue(os.path.isdir(os.path.join(self.root, sha)), sha[:4])
        self.assertNotIn(V1, st["retired"])
        # the process snapshot cannot be read: nothing goes, V5 least of all
        st = self.tick(V3, FLEET_NODE_PS_CMD=os.path.join(self.d, "no-such-ps.txt"),
                       FLEET_NODE_UPDATE_KEEP_SECS="0")
        self.assertTrue(os.path.isdir(os.path.join(self.root, V5)), "pruned on an unreadable snapshot")
        # the session ended: V5 goes too; the daemon's own runtime is never taken
        self.daemon_on(V2)
        os.remove(os.path.join(self.root, ".prev"))
        st = self.tick(V3, FLEET_NODE_UPDATE_KEEP_SECS="0", FLEET_NODE_PS_CMD=os.devnull)
        self.assertFalse(os.path.exists(os.path.join(self.root, V5)))
        self.assertTrue(os.path.isdir(os.path.join(self.root, V2)), "the daemon's runtime was pruned")
        self.assertEqual(sorted(e for e in os.listdir(self.root) if len(e) == 40), [V2, V3])
        # the doctor counts them
        r = self.cmd("doctor", FLEET_NODE_VERSIONS_WARN="1")
        self.assertRegex(r.stdout, r"WARN\s+versions\s+2 release\(s\) under .* GB")


class D_KilledHalfWay(Sandbox):
    def test_stage_cut_short_is_fetched_again(self):
        self.install(V1)
        self.release(V2, claude="2.1.2")
        # a stage cut short: the dir is there, its staged.json is not
        shutil.copytree(os.path.join(self.rel, V2), os.path.join(self.root, V2))
        os.remove(os.path.join(self.root, V2, "release.json"))
        st = self.tick(V2)
        self.assertEqual(st["phase"], "switched", st)
        self.assertTrue(os.path.exists(os.path.join(self.root, V2, "release.json")))
        self.daemon_on(V2)
        self.assertEqual(self.tick(V2)["result"], "committed")
        self.assert_all_on(V2, "2.1.2")

    def test_switch_cut_short_is_finished(self):
        self.install(V1, claude="2.1.1")
        self.release(V2, claude="2.1.2")
        # staged, phase saved as switching, then killed before the link moved
        self.tick(V2)   # a whole switch, to get a real staged V2 …
        # … then wind it back to "killed after `switching` was saved"
        os.remove(os.path.join(self.root, "current"))
        os.symlink(os.path.join(self.root, V1), os.path.join(self.root, "current"))
        st = self.state()
        st["phase"] = "switching"
        self.wj(os.path.join(self.d, "db", "update.json"), st)
        self.assertEqual(self.current(), V1)
        st = self.tick(V2)
        self.assertEqual(st["phase"], "switched")
        self.assertEqual(self.current(), V2)
        self.assertEqual(open(os.path.join(self.root, "cache", "claude", "current")).read().strip(), "2.1.2")
        self.daemon_on(V2)
        self.assertEqual(self.tick(V2)["result"], "committed")
        self.assert_all_on(V2, "2.1.2")

    def test_rollback_cut_short_is_finished(self):
        self.install(V1, claude="2.1.1")
        self.release(V2, claude="2.1.2", broken=("claude-",))
        self.tick(V2)
        # killed right after `rolling-back` was saved: current still the bad one
        st = self.state()
        st.update(phase="rolling-back", rollback_reason="new FAIL: claude")
        self.wj(os.path.join(self.d, "db", "update.json"), st)
        self.assertEqual(self.current(), V2)
        st = self.tick(V2)
        self.assertEqual(st["result"], "rolled-back", st)
        self.assert_all_on(V1, "2.1.1")


class E_MissingArtifact(Sandbox):
    def test_nothing_switches(self):
        self.install(V1)
        self.release(V2, drop=("codex-",))
        st = self.tick(V2)
        self.assertEqual(st["result"], "failed", st)
        self.assertIn("codex-0.162.1-darwin-arm64", st["reason"])
        self.assertEqual(self.current(), V1)
        self.assertFalse(os.path.exists(os.path.join(self.root, V2)))
        n = len(open(os.path.join(self.rel, ".fetched")).read().split())
        self.assertEqual(self.tick(V2)["result"], "backoff")
        self.assertEqual(len(open(os.path.join(self.rel, ".fetched")).read().split()), n, "a backoff fetched again")
        # no pinned key: refused before any fetch
        os.remove(os.path.join(self.d, "db", "release.pub"))
        st = self.tick(V3, FLEET_NODE_UPDATE_RETRY="0")
        self.assertEqual(st["result"], "failed")
        self.assertIn("pinned release key", st["reason"])


class F_EpicHold(Sandbox):
    def test_no_hold_by_default(self):
        """issue #2934: a batch with work does not hold the machine unless the
        person turned the hold on — a new stable switches at once, and status
        says the hold is off."""
        self.install(V1)
        lib = self.epic_lib('echo "active epic=2329 live=1"; return 0')
        self.release(V2)
        st = self.tick(V2, FLEET_NODE_UPDATE_LIB=lib)
        self.assertEqual(st["phase"], "switched", st)
        self.assertNotIn("hold", st)
        self.assertNotIn("hold released", self.log())
        self.assertIn("hold    off", self.cmd("status").stdout)

    def test_batch_with_work_defers_until_the_cap(self):
        self.install(V1)
        lib = self.epic_lib('echo "active epic=2329 conf=$FLEET_CONF_DIR"; return 0')
        self.release(V2)
        st = self.tick(V2, FLEET_NODE_UPDATE_LIB=lib, FLEET_EPIC_HOLD_CAP_SECS="7200")
        self.assertEqual(st["result"], "deferred", st)
        self.assertIn("alice", st["reason"])
        self.assertIn(os.path.join(self.home, ".config", "claude-fleet"), st["reason"])
        self.assertEqual(self.current(), V1)
        # past the cap the tick goes on
        st["hold"]["since"] -= 7300
        self.wj(os.path.join(self.d, "db", "update.json"), st)
        st = self.tick(V2, FLEET_NODE_UPDATE_LIB=lib, FLEET_EPIC_HOLD_CAP_SECS="7200")
        self.assertEqual(st["phase"], "switched", st)
        self.assertIn("hold released", self.log())
        # an idle batch (fleet_epic_holding rc 1) never holds
        self.epic_lib('echo idle; return 1')
        self.daemon_on(V2)
        self.tick(V2, FLEET_NODE_UPDATE_LIB=lib, FLEET_EPIC_HOLD_CAP_SECS="7200")
        self.release(V3)
        self.assertEqual(self.tick(V3, FLEET_NODE_UPDATE_LIB=lib, FLEET_EPIC_HOLD_CAP_SECS="7200")["phase"],
                         "switched")


    def test_one_clock_for_the_machine(self):
        """issue #2843: a new stable, or another batch taking over the hold, does
        not restart the clock — past the cap the machine moves, and each holding
        batch's EPIC gets one note as its login."""
        self.install(V1)
        mark = os.path.join(self.d, "mark-2770")
        with open(mark, "w") as f:
            f.write("epic: 2770\nrepo: o/r\n")
        lib = self.epic_lib('printf "active\\t%s\\tepic=2770 live=1\\n" "%s"; return 0' % (mark, mark))
        notes = os.path.join(self.d, "notes.log")
        note = os.path.join(self.d, "note.sh")
        with open(note, "w") as f:
            f.write('echo "note $*" >> %s; while [ $# -gt 0 ]; do [ "$1" = --body-file ] && cat "$2" >> %s; shift; done\n'
                    % (notes, notes))
        self.release(V2)
        self.env["FLEET_EPIC_HOLD_CAP_SECS"] = "7200"   # the hold is opt-in (#2934)
        st = self.tick(V2, FLEET_NODE_UPDATE_LIB=lib)
        self.assertEqual(st["result"], "deferred", st)
        since = st["hold"]["since"]
        self.assertIn("held 0m of 120m", st["reason"])
        # stable moves on while the batches hold: the clock does not start over
        self.release(V3)
        st = self.tick(V3, FLEET_NODE_UPDATE_LIB=lib)
        self.assertEqual(st["result"], "deferred", st)
        self.assertEqual(st["hold"]["since"], since, "a new target restarted the machine's hold clock")
        # the doctor's install row says what the hold is for
        r = self.cmd("doctor")
        self.assertIn("one clock for the machine", r.stdout)
        self.assertIn("keeps the release it started on", r.stdout)
        r = self.cmd("status")
        self.assertIn("hold    EPIC batches since", r.stdout)
        # two hours on (the state's clock moved back), the machine moves
        st["hold"]["since"] = since - 7300
        self.wj(os.path.join(self.d, "db", "update.json"), st)
        st = self.tick(V3, FLEET_NODE_UPDATE_LIB=lib, FLEET_EPIC_HOLD_NOTE_CMD="sh " + note)
        self.assertEqual(st["phase"], "switched", st)
        self.assertNotIn("hold", st)
        log = self.log()
        self.assertIn("hold released", log)
        self.assertIn("one clock for the machine", log)
        said = open(notes).read()
        self.assertEqual(len([l for l in said.splitlines() if l.startswith("note ")]), 1, said)
        self.assertIn("note 2770 --repo o/r --note --from fleet --body-file", said)
        self.assertIn("各自留在起步时的版本上", said)
        self.assertIn("hold note on o/r#2770 as alice: posted", log)


class N_ReleaseKey(Sandbox):
    def test_key_fingerprints_and_a_signature_failure(self):
        """issue #2843: status prints the pinned key's and the current release's
        signer's fingerprints; a fetch that failed its signature check is a doctor
        FAIL, not only a backoff in update.log."""
        self.install(V1)
        r = self.cmd("status")
        self.assertRegex(r.stdout, r"key     pinned [0-9a-f]{16} · current release signed by ")
        r = self.cmd("doctor")
        self.assertRegex(r.stdout, r"PASS  key +pinned [0-9a-f]{16}")
        st = self.state()
        st.update(result="backoff", failed={V2: {"at": int(time.time()) + 5,
                                                 "reason": "fetch: ccquota: signature does not match the pinned key"}})
        self.wj(os.path.join(self.d, "db", "update.json"), st)
        r = self.cmd("doctor")
        self.assertIn("FAIL  key", r.stdout)
        self.assertIn("failed its signature check", r.stdout)
        r = self.cmd("status", "--check")
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("failed its signature check", r.stdout)


    def test_a_signer_the_pin_vouches_for_is_a_pass(self):
        """issue #4152: the machine pins the offline root (#3559) and the release
        is signed by the train's key, vouched for through the manifest's
        key_chain — the stage accepts it, so the doctor's key row must too; a
        signer the pin does not vouch for stays FAIL."""
        rv = module("rv", os.path.join(BIN, "fleet-release-verify.py"))
        self.install(V1)
        root, signer = b"\x02" * 32, b"\x03" * 32
        rpub, spub = rv.pub_of(root), rv.pub_of(signer)
        with open(os.path.join(self.d, "db", "release.pub"), "w") as f:
            f.write(rv.key_line(rpub) + "\n")
        mpath = os.path.join(self.root, V1, ".release", "manifest.json")
        m = json.load(open(mpath))
        m["key"] = rv.key_id(spub)
        m["key_chain"] = [rv.make_doc(root, {"schema": 1, "kind": "release-key", "key": rv.key_line(spub),
                                             "role": "sign", "by": rv.key_id(rpub), "created": "2026-10-13T00:00:00Z"})]
        self.wj(mpath, m)
        r = self.cmd("doctor")
        self.assertRegex(r.stdout, r"PASS  key +pinned %s · current release signed by %s, which it vouches for"
                         % (rv.key_id(rpub), rv.key_id(spub)))
        m["key_chain"] = []
        self.wj(mpath, m)
        r = self.cmd("doctor")
        self.assertIn("FAIL  key", r.stdout)
        self.assertIn("but the current release is signed by %s" % rv.key_id(spub), r.stdout)


TORN = ("fetch: ccquota: signature does not match the pinned key")


class O_TornReadPast(Sandbox):
    """issue #2906: mac-c's updater from before #2843 left one torn read in
    `failed` after the stages that followed it landed; every new release's
    doctor read it as a new key FAIL, rolled back, and skipped the sha forever."""

    def stale_failure(self, at):
        st = self.state()
        st["failed"] = {V9: {"at": at, "reason": TORN}}
        self.wj(os.path.join(self.d, "db", "update.json"), st)

    def test_outlived_torn_read_does_not_roll_back(self):
        self.install(V1)
        self.stale_failure(int(time.time()) - 3600)          # before V1's stage landed
        self.assertRegex(self.cmd("doctor").stdout, r"PASS  key")
        self.assertEqual(self.cmd("status", "--check").returncode, 0)
        self.release(V2, claude="2.1.2")
        st = self.tick(V2)
        self.assertEqual(st["phase"], "switched", st)
        st["baseline"] = []                                  # the old version's doctor had no key row
        self.wj(os.path.join(self.d, "db", "update.json"), st)
        self.daemon_on(V2)
        st = self.tick(V2)
        self.assertEqual(st["result"], "committed", st)
        self.assertEqual(self.current(), V2)

    def test_fresh_torn_read_is_a_warn(self):
        self.install(V1)
        self.hub(("ed25519 %s\n" % base64.b64encode(b"\x01" * 32).decode()).encode())
        self.stale_failure(int(time.time()) + 5)             # after every landed stage: still current
        r = self.cmd("doctor")
        self.assertIn("WARN  key", r.stdout)
        self.assertIn("a torn read", r.stdout)
        self.assertEqual(r.returncode, 0, r.stdout)

    def test_skip_is_retried(self):
        """A new FAIL rolls every part back (was B_RollbackWhole); the skip is retried."""
        self.install(V1, claude="2.1.1")
        self.release(V2, claude="2.1.9", codex="0.155.0", broken=("claude-",))
        st = self.verify(V2, "rolled-back")
        self.assertIn("claude", st["reason"])
        self.assertEqual(st["skip"][V2]["tries"], 1)
        self.assertEqual(st["skip"][V2]["rows"], ["claude"])
        # every part is the old release's again
        self.assert_all_on(V1, "2.1.1")
        self.assertEqual(self.out("codex"), "codex-cli 0.162.1")
        self.assertEqual(os.path.basename(os.readlink(os.path.join(self.root, ".prev"))), V2)
        self.assertEqual(self.rj(os.path.join(self.d, "db", "update-restart.json"))["to"], V1)
        self.daemon_on(V1)
        st = self.tick(V2)
        self.assertEqual(st["result"], "skipped", st)
        self.assertIn("retried at", st["reason"])
        self.assertEqual(self.current(), V1)
        self.assertNotEqual(self.cmd("status", "--check").returncode, 0)
        # the skip ran out: tried again, rolled back again, the wait doubles
        st["skip"][V2]["at"] -= 21601
        self.wj(os.path.join(self.d, "db", "update.json"), st)
        st = self.verify(V2, "rolled-back")
        self.assertEqual(st["skip"][V2]["tries"], 2)
        st["skip"][V2]["at"] -= 21601                        # 6h is not 12h
        self.wj(os.path.join(self.d, "db", "update.json"), st)
        self.daemon_on(V1)
        self.assertEqual(self.tick(V2)["result"], "skipped")
        # 0 = the pre-#2906 rule: until the target moves
        st = self.state()
        st["skip"][V2]["at"] -= 10 ** 7
        self.wj(os.path.join(self.d, "db", "update.json"), st)
        self.assertEqual(self.tick(V2, FLEET_NODE_UPDATE_SKIP_RETRY="0")["result"], "skipped")

    def test_skip_retried_once_the_torn_read_is_past(self):
        """mac-c's 336f12c5: skipped for a key FAIL whose cause is gone."""
        self.install(V1)
        self.release(V2, claude="2.1.2")
        st = self.state()
        st["skip"] = {V2: {"at": int(time.time()), "reason": "new FAIL: key %s failed its signature check "
                                                           "2026-10-10T00:17:46Z against pinned f82f: a torn read" % V9[:12]}}
        st["failed"] = {V9: {"at": int(time.time()) - 3600, "reason": TORN}}
        self.wj(os.path.join(self.d, "db", "update.json"), st)
        self.verify(V2)
        self.assertIn("its cause is gone", self.log())


class G_DaemonRestart(Sandbox):
    def test_restart_request(self):
        for s in (V1, V2):
            os.makedirs(os.path.join(self.root, s))
        cur = os.path.join(self.root, "current")
        os.symlink(os.path.join(self.root, V1), cur)
        req = os.path.join(self.d, "db", "update-restart.json")
        # a stale request (current did not move) is removed, the daemon stays
        p = self.sup(wait_up=True)
        self.wj(req, {"to": V2})
        self.assertTrue(until(lambda: not os.path.exists(req), 10))
        self.assertFalse(os.path.exists(req))
        self.assertIsNone(p.poll())
        # current moved: the daemon stops (launchd starts the new code)
        os.remove(cur)
        os.symlink(os.path.join(self.root, V2), cur)
        self.wj(req, {"to": V2})
        self.assertEqual(p.wait(timeout=15), 0)
        self.assertTrue(os.path.exists(req))
        # the new one runs V2 and clears the request
        p2 = self.sup(wait_up=True)
        self.assertTrue(until(lambda: not os.path.exists(req), 10))
        self.assertFalse(os.path.exists(req))
        self.assertIsNone(p2.poll())
        self.assertEqual(self.rj(os.path.join(self.d, "db", "state.json"))["supervisor"]["runtime"], V2)
        p2.send_signal(signal.SIGTERM)
        p2.wait(timeout=15)


class V_PodSidecar(Sandbox):
    """A person's pod whose runtime is its updater sidecar's
    (FLEET_NODE_UPDATE_OWNER=sidecar, bin/fleet-pod-update.py in its own
    container): this container never moves `current`, its daemon comes back on
    whatever the sidecar moved it to (no request file: the sidecar cannot write
    here), pod-follow moves the login's install with it, pod-report tells the
    sidecar the release the daemon RUNS and what is in use; image-owned stays as it
    was (the daemon ignores a moved `current`)."""

    def setUp(self):
        Sandbox.setUp(self)
        self.rep = os.path.join(self.d, "report")
        os.makedirs(self.rep)
        self.A = os.path.join(self.d, "apply.log")
        self.wj(os.path.join(self.d, "db", "accounts.json"), {})
        self.env.update(FLEET_NODE_UPDATE_OWNER="sidecar", FLEET_NODE_ROOT=self.root, FLEET_POD_REPORT_DIR=self.rep,
                        FLEET_POD_UPDATE_STATE=os.path.join(self.d, "pod-update"),
                        FLEET_POD_OLD_ROOT=os.path.join(self.d, "old-root"))

    def staged(self, sha):
        """<sha> as the sidecar leaves it under <root> (staged, its tools beside)."""
        d = make_release(self.rel, sha, apply_log=self.A, home_list=True)
        dst = os.path.join(self.root, sha)
        shutil.copytree(d, dst, symlinks=True)
        os.makedirs(os.path.join(dst, "tools", "bin"), exist_ok=True)
        self.wj(os.path.join(dst, ".release", "staged.json"), {"release": sha})

    def move(self, sha):
        cur = os.path.join(self.root, "current")
        if os.path.lexists(cur):
            os.remove(cur)
        os.symlink(sha, cur)

    def test_daemon_follows_a_moved_current(self):
        self.staged(V1)
        self.staged(V2)
        self.move(V1)
        # a session: its own process tree, nothing of the daemon's
        sess = subprocess.Popen(["sleep", "60"], start_new_session=True)
        self.procs.append(sess)
        p = self.sup(wait_up=True)
        time.sleep(0.5)
        self.assertIsNone(p.poll(), "the daemon left with nothing moved")
        self.move(V2)                      # the sidecar's one rename; no request file
        self.assertEqual(p.wait(timeout=15), 0)
        self.assertIsNone(sess.poll(), "the switch took a session with it")
        self.assertFalse(os.path.exists(os.path.join(self.d, "db", "update-restart.json")))
        p2 = self.sup(wait_up=True)
        self.assertTrue(until(lambda: (self.rj(os.path.join(self.d, "db", "state.json")).get("supervisor") or {})
                              .get("runtime") == V2, 10))
        time.sleep(0.5)
        self.assertIsNone(p2.poll(), "the daemon on the new release left again")
        p2.send_signal(signal.SIGTERM)
        p2.wait(timeout=15)

    def test_image_owned_daemon_stays(self):
        self.staged(V1)
        self.staged(V2)
        self.move(V1)
        self.env["FLEET_NODE_UPDATE_OWNER"] = "image"
        p = self.sup(wait_up=True)
        self.move(V2)
        time.sleep(1.5)
        self.assertIsNone(p.poll(), "an image-owned daemon restarted on a moved current")
        p.send_signal(signal.SIGTERM)
        p.wait(timeout=15)

    def test_tick_moves_nothing(self):
        self.staged(V1)
        self.staged(V2)
        self.move(V1)
        r = self.cmd("tick", FLEET_NODE_UPDATE_TARGET=V2)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("sidecar-managed", r.stdout)
        self.assertEqual(self.current(), V1)
        self.assertFalse(os.path.exists(os.path.join(self.d, "db", "update.json")))

    def test_report_and_follow(self):
        self.staged(V1)
        self.staged(V2)
        self.move(V1)
        self.daemon_on(V1)
        sc = dict(FLEET_NODE_UPDATE_OWNER="sidecar", HOME=self.home)
        r = self.cmd("pod-report", **sc)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        h = self.rj(os.path.join(self.rep, "health.json"))
        self.assertEqual((h["runtime"], h["current"]), (V1, V1))
        self.assertIsInstance(h["fail"], list)
        self.assertIn(V1, self.rj(os.path.join(self.rep, "in-use.json"))["releases"])
        # the first follow points the login, a second with nothing moved does nothing
        r = self.cmd("pod-follow", **sc)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        live = os.path.join(self.home, ".claude", "fleet")
        self.assertEqual(os.readlink(live), os.path.join(self.root, "current"))
        # the sidecar moves current: the next follow applies V1 → V2 once
        self.move(V2)
        r = self.cmd("pod-follow", **sc)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        with open(self.A) as f:
            applies = f.read().splitlines()
        self.assertEqual(len(applies), 1, applies)
        self.assertIn("--tree-from %s" % os.path.join(self.root, V1), applies[0])
        self.assertIn("--tree-to %s" % os.path.join(self.root, V2), applies[0])
        self.cmd("pod-follow", **sc)
        with open(self.A) as f:
            self.assertEqual(len(f.read().splitlines()), 1, "a follow with nothing moved applied again")
        # not for an image-owned pod (or a machine): refused, nothing written
        r = self.cmd("pod-report", FLEET_NODE_UPDATE_OWNER="image")
        self.assertEqual(r.returncode, 2)

    def test_follow_relinks_account(self):
        """The container linked ~/.local/bin/codex once, at its start, against the
        release it started on (activate). A release the sidecar moves in place
        whose account target differs — a bare-agent pod's codex → bin/pod-agent/codex
        (#5959) — reaches the link at the next follow, not the next restart."""
        self.staged(V1)
        self.staged(V2)
        shim = os.path.join(self.root, V2, "bin", "pod-agent", "codex")
        os.makedirs(os.path.dirname(shim))
        wx(shim, "#!/bin/sh\nexit 0\n")
        self.move(V1)
        self.daemon_on(V1)
        link = os.path.join(self.home, ".local", "bin", "codex")
        os.makedirs(os.path.dirname(link))
        os.symlink(os.path.join(self.root, "current", "tools", "bin", "codex"), link)   # activate's, on V1
        nodev = os.path.join(self.d, "no-devnet.env")
        sc = dict(FLEET_NODE_UPDATE_OWNER="sidecar", HOME=self.home, FLEET_EXEC_REGION="cn-codex",
                  FLEET_DEVNET_ENV=nodev)
        r = self.cmd("pod-follow", **sc)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(os.readlink(link), os.path.join(self.root, "current", "tools", "bin", "codex"),
                         "no shim in V1: the release's binary")
        self.move(V2)                       # the sidecar's switch; the container keeps running
        r = self.cmd("pod-follow", **sc)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(os.readlink(link), os.path.join(self.root, "current", "bin", "pod-agent", "codex"),
                         "the switch left ~/.local/bin/codex on the raw binary until a restart")
        # an own install at the link's place: left, said, never the follow's failure
        os.remove(link)
        wx(link, "#!/bin/sh\nexit 0\n")
        r = self.cmd("pod-follow", **sc)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertFalse(os.path.islink(link))
        self.assertIn("its own install", r.stderr)

    def test_image_behind(self):
        """versions --json (the beat): the sidecar's record as `update`, and
        `image` — the image's seed and whether it disagrees with the runtime on
        what the pod takes from its image (conf/pod-image-inputs.list)."""
        seed = os.path.join(self.d, "seed")
        self.staged(V1)
        self.staged(V2)
        for sha in (V1, V2):
            os.makedirs(os.path.join(self.root, sha, "extras", "managed-node"))
            shutil.copy(os.path.join(REPO, "conf", "pod-image-inputs.list"), os.path.join(self.root, sha, "conf"))
            with open(os.path.join(self.root, sha, "extras", "managed-node", "Dockerfile"), "w") as f:
                f.write("FROM base\n")
        os.makedirs(seed)
        shutil.copytree(os.path.join(self.root, V1), os.path.join(seed, V1), symlinks=True)
        os.symlink(V1, os.path.join(seed, "current"))
        st = os.path.join(self.d, "pod-update")
        os.makedirs(st)
        self.wj(os.path.join(st, "update.json"), {"result": "committed", "phase": "idle", "at": 1})
        self.move(V2)
        ver = lambda: json.loads(self.cmd("versions", "--json", FLEET_NODE_SEED=seed).stdout)  # noqa: E731
        v = ver()
        self.assertEqual(v["image"], {"owner": "sidecar", "seed": V1, "behind": False})
        self.assertEqual(v["update"]["result"], "committed")
        # a release that changes the recipe: this pod's image is behind
        with open(os.path.join(self.root, V2, "extras", "managed-node", "Dockerfile"), "a") as f:
            f.write("RUN true\n")
        self.assertTrue(ver()["image"]["behind"])
        # a selftest is never an input; and no list on either side says nothing
        with open(os.path.join(self.root, V2, "extras", "managed-node", "Dockerfile"), "w") as f:
            f.write("FROM base\n")
        with open(os.path.join(self.root, V2, "extras", "managed-node", "x-selftest.py"), "w") as f:
            f.write("pass\n")
        self.assertFalse(ver()["image"]["behind"])
        os.remove(os.path.join(seed, V1, "conf", "pod-image-inputs.list"))
        self.assertNotIn("behind", ver()["image"])
        # an image-owned pod's beat carries no image reading
        self.assertNotIn("image", json.loads(self.cmd("versions", "--json", FLEET_NODE_UPDATE_OWNER="image").stdout))

    def test_image_soft_pins(self):
        """A `-<path> <ERE>` line of conf/pod-image-inputs.list: the repo's own
        list keys the Dockerfile without its MCP pin ARGs, so a pin bump alone
        leaves the image not behind (no roll) — any other line still is."""
        seed = os.path.join(self.d, "seed")
        self.staged(V1)
        self.staged(V2)
        df = lambda sha: os.path.join(self.root, sha, "extras", "managed-node", "Dockerfile")  # noqa: E731
        pins = ('ARG MCP_NPM="@upstash/context7-mcp@4.3.0 @playwright/mcp@0.0.83"\n'
                "ARG MCP_FETCH_VERSION=2026.10.10\n")
        for sha in (V1, V2):
            os.makedirs(os.path.dirname(df(sha)))
            shutil.copy(os.path.join(REPO, "conf", "pod-image-inputs.list"), os.path.join(self.root, sha, "conf"))
            with open(df(sha), "w") as f:
                f.write("FROM base\n" + pins + "RUN npm i -g $MCP_NPM\n")
        os.makedirs(seed)
        shutil.copytree(os.path.join(self.root, V1), os.path.join(seed, V1), symlinks=True)
        os.symlink(V1, os.path.join(seed, "current"))
        self.move(V2)
        behind = lambda: json.loads(self.cmd("versions", "--json", FLEET_NODE_SEED=seed).stdout)["image"]["behind"]  # noqa: E731
        self.assertFalse(behind())
        with open(df(V2), "w") as f:
            f.write("FROM base\n" + pins.replace("0.0.83", "0.0.90").replace("2026.10.10", "2027.1.2")
                    + "RUN npm i -g $MCP_NPM\n")
        self.assertFalse(behind(), "an MCP pin bump alone must not make the image behind")
        with open(df(V2), "a") as f:
            f.write("RUN true\n")
        self.assertTrue(behind(), "a recipe change beside the pins still rolls")

    def test_doctor_reads_the_sidecar(self):
        self.staged(V1)
        self.move(V1)
        self.daemon_on(V1)
        st = os.path.join(self.d, "pod-update")
        os.makedirs(st)
        self.wj(os.path.join(st, "update.json"), {"result": "refused", "reason": "older than #9", "phase": "idle"})
        r = self.cmd("doctor", FLEET_NODE_UPDATE_OWNER="sidecar")
        self.assertRegex(r.stdout, r"WARN\s+pod-update .*refused")
        self.assertNotRegex(r.stdout, r"FAIL\s+pod-update")
        self.assertNotRegex(r.stdout, r"\bimage\b.*roll-user-pod")
        self.wj(os.path.join(st, "update.json"), {"result": "committed", "phase": "idle",
                                                  "target_seen": {"sha": V1}})
        r = self.cmd("doctor", FLEET_NODE_UPDATE_OWNER="sidecar")
        self.assertRegex(r.stdout, r"PASS\s+pod-update")
        r = self.cmd("doctor", FLEET_NODE_UPDATE_OWNER="node")
        self.assertNotIn("pod-update", r.stdout)


    def test_codex_only_pod_no_claude_is_not_broken(self):
        """A Codex-only pod (FLEET_EXEC_REGION=cn-codex) fetched no Claude Code
        (fleet-pod-update.py skipped_tools): its health report — this doctor, the
        sidecar's rollback gate — does not call that a FAIL, and the beat neither
        pins nor reads a claude version. No region: a missing claude still FAILs."""
        self.staged(V1)
        self.move(V1)
        self.daemon_on(V1)            # staged with an empty tools/bin: no claude there
        nodev = os.path.join(self.d, "no-devnet.env")
        r = self.cmd("doctor", FLEET_EXEC_REGION="cn-codex", FLEET_DEVNET_ENV=nodev)
        self.assertRegex(r.stdout, r"PASS\s+claude .*not on this machine .*runs Codex only")
        self.assertNotRegex(r.stdout, r"FAIL\s+claude")
        v = json.loads(self.cmd("versions", "--json", FLEET_EXEC_REGION="cn-codex", FLEET_DEVNET_ENV=nodev).stdout)
        self.assertNotIn("claude", v.get("want", {}))
        self.assertNotIn("claude", v.get("actual", {}))
        self.assertIn("codex", v.get("actual", {}))
        for region in ("", "cn"):
            r = self.cmd("doctor", FLEET_EXEC_REGION=region, FLEET_DEVNET_ENV=nodev)
            self.assertRegex(r.stdout, r"FAIL\s+claude", region)

class H_ReleaseJson(Sandbox):
    def test_validator(self):
        r = self.cmd("check-release", os.path.join(REPO, "release.json"))
        self.assertEqual(r.returncode, 0, r.stderr)
        good = json.load(open(os.path.join(REPO, "release.json")))
        bad = [
            {},
            dict(good, schema=2),
            dict(good, extra=1),
            dict(good, components={k: v for k, v in good["components"].items() if k != "codex"}),
            dict(good, components=dict(good["components"], claude={"artifact": "claude-{version}"})),
            dict(good, components=dict(good["components"], claude={"version": "1 2", "artifact": "x"})),
            dict(good, components=dict(good["components"], node={"version": "1"})),
            dict(good, components=dict(good["components"], supervisor={"script": "bin/other.py"})),
            dict(good, client_reload="later"),
            # a tool's helpers (issue #3017): {file name: artifact}, never a path or a tool's name
            dict(good, components=dict(good["components"], codex=dict(good["components"]["codex"], helpers=["x"]))),
            dict(good, components=dict(good["components"], codex=dict(good["components"]["codex"],
                                                                      helpers={"../x": "x-{version}"}))),
            dict(good, components=dict(good["components"], codex=dict(good["components"]["codex"],
                                                                      helpers={"claude": "x-{version}"}))),
            dict(good, components=dict(good["components"], codex=dict(good["components"]["codex"],
                                                                      helpers={"h": "a/b"}))),
        ]
        # how a running client takes it (issue #2737): hot or restart pass
        for ok in (dict(good, client_reload="hot"), dict(good, client_reload="restart")):
            r = self.cmd("check-release", "-", input=json.dumps(ok), timeout=30)
            self.assertEqual(r.returncode, 0, r.stderr)
        for b in bad:
            r = self.cmd("check-release", "-", input=json.dumps(b), timeout=30)
            self.assertEqual(r.returncode, 1, b)
        # status before any tick: not set up
        self.assertEqual(self.cmd("status", "--check").returncode, 2)


FAKE_PROXY = r"""import hashlib, os, sys, time
# the shared credential proxy, played: it reports the copy it loaded, as the real
# one writes <run>/version from the launcher's hash of <LIB>/fleet-cred-proxy.py
lib, run = sys.argv[1], sys.argv[2]
os.makedirs(run, exist_ok=True)
v = hashlib.sha256(open(os.path.join(lib, "fleet-cred-proxy.py"), "rb").read()).hexdigest()[:12]
for n, x in (("pid", os.getpid()), ("version", v)):
    with open(os.path.join(run, n + ".tmp"), "w") as f:
        f.write("%s\n" % x)
    os.replace(os.path.join(run, n + ".tmp"), os.path.join(run, n))
time.sleep(3600)
"""


class I_Credsep(Sandbox):
    """credsep's code copy + the shared proxy follow `current` (issue #2435)."""

    def setUp(self):
        Sandbox.setUp(self)
        self.lib = self.env["FLEET_CREDSEP_LIB"]
        self.run = os.path.join(self.env["FLEET_CREDSEP_RUN_BASE"], ".shared")
        self.svc = os.path.join(self.env["FLEET_CREDSEP_DAEMON_DIR"], "com.claude-fleet.cred-proxy-shared.plist"
                                if sys.platform == "darwin" else "claude-fleet-cred-proxy-shared.service")
        os.makedirs(self.lib)
        os.makedirs(self.env["FLEET_CREDSEP_ROOT_BASE"])
        self.wj(os.path.join(self.env["FLEET_CREDSEP_ROOT_BASE"], ".shared.json"),
                {"shared": True, "user": self.env["FLEET_CREDSEP_ROLE"], "port": 18923, "run": self.run,
                 "lib": self.lib, "version": "", "logins": [], "since": "2026-10-08T00:00:00Z"})

    def code(self, path):
        with open(path, "rb") as f:
            return sh256(f.read())

    def copies_on(self, sha):
        for f in CREDSEP_CODE[:2]:
            self.assertEqual(self.code(os.path.join(self.lib, f)), self.code(os.path.join(self.rel, sha, "bin", f)),
                             "%s in LIB is not %s's" % (f, sha[:4]))

    def want(self, sha):
        return self.code(os.path.join(self.rel, sha, "bin", "fleet-cred-proxy.py"))[:12]

    def live(self):
        try:
            with open(os.path.join(self.run, "version")) as f:
                v = f.read().strip()
            with open(os.path.join(self.run, "pid")) as f:
                pid = int(f.read().strip())
            os.kill(pid, 0)
            return v, pid
        except (OSError, ValueError):
            return None, None

    def wait_live(self, want, timeout=15):
        got = until(lambda: [vp for vp in [self.live()] if vp[0] == want], timeout)
        if got:
            return got[0][1]
        self.fail("the proxy never ran %s (it runs %s)" % (want, self.live()[0]))

    def doctor(self, **extra):
        r = self.cmd("doctor", **extra)
        rows = [l.split(None, 2) for l in r.stdout.splitlines() if l.split()[1:2] == ["credsep"]]
        return rows[0][0] + " " + rows[0][2] if rows else None

    def test_supervised_proxy_follows_switch_and_rollback(self):
        """The daemon's child: the copy follows, the proxy runs it — no service definition of our own."""
        fake = os.path.join(self.d, "fake-proxy.py")
        with open(fake, "w") as f:
            f.write(FAKE_PROXY)
        for x in CREDSEP_CODE[:2]:      # what machine install left (an older checkout's copy)
            shutil.copy(os.path.join(BIN, x), os.path.join(self.lib, x))
        self.wj(self.env["FLEET_NODE_TABLE"], {"children": [
            {"name": "cred-proxy-shared", "cmd": [sys.executable, fake, self.lib, self.run], "reload": self.lib}],
            "tasks": []})
        self.env["FLEET_NODE_CREDSEP_WAIT"] = "10"
        for s, kw in ((V1, {}), (V2, {"claude": "2.1.2"}), (V3, {"claude": "2.1.3", "drill_fail": True})):
            self.release(s, **kw)
        p = self.sup()
        old = self.wait_live(self.code(os.path.join(BIN, "fleet-cred-proxy.py"))[:12])
        pid = old
        for s in (V1, V2):
            self.assertEqual(self.tick(s)["phase"], "switched")
            self.copies_on(s)
            self.assertEqual(p.wait(timeout=15), 0)     # current moved: the daemon goes, launchd brings it back
            p = self.sup()
            new = self.wait_live(self.want(s))
            self.assertNotEqual(new, pid, "the proxy was not restarted")
            pid = new
            st = self.tick(s)
            self.assertEqual(st["result"], "committed", st)
            self.assertTrue(self.doctor().startswith("PASS"), self.doctor())
        # V3 fails its doctor: the copy and the proxy go back to V2 with every other part
        self.assertEqual(self.tick(V3)["phase"], "switched")
        self.copies_on(V3)
        self.assertEqual(p.wait(timeout=15), 0)
        p = self.sup()
        self.wait_live(self.want(V3))
        st = self.tick(V3)
        self.assertEqual(st["result"], "rolled-back", st)
        self.copies_on(V2)
        self.assertEqual(p.wait(timeout=15), 0)
        p = self.sup()
        self.assertNotEqual(self.wait_live(self.want(V2)), pid, "the rolled-back proxy is the old process")
        self.assertFalse(os.path.exists(self.svc), "refresh wrote a service definition beside the daemon's child")
        p.send_signal(signal.SIGTERM)
        p.wait(timeout=15)

    def test_every_round_syncs_the_pool(self):
        """issue #2850: each round also runs `machine pool-sync` — the hub's manifest
        is asked (here a hub that does not answer: noted, the pool left alone)."""
        with open(os.path.join(self.d, "db", "machine.env"), "w") as f:
            f.write("CCQUOTA_HUB_URL=http://127.0.0.1:9\nCCQUOTA_TOKEN=mtok\n")
        self.install(V1)
        rec = os.path.join(self.env["FLEET_CREDSEP_ROOT_BASE"], ".pool-sync.json")
        with open(rec) as f:
            st = json.load(f)
        self.assertTrue(st.get("tried") and "manifest" in st.get("error", ""), st)
        self.assertNotIn("mtok", open(rec).read())

    def test_legacy_proxy_is_restarted_and_drift_healed(self):
        """launchd still runs the proxy (its plist is there): machine refresh restarts it."""
        with open(self.svc, "w") as f:
            f.write("legacy\n")
        self.install(V1)
        self.copies_on(V1)
        self.install(V2, claude="2.1.2")
        self.copies_on(V2)
        self.assertIn("credsep: shared: refreshed, restarted", self.log())
        # a copy changed by hand (or an admin's own checkout) is put back on the next tick
        with open(os.path.join(self.lib, "fleet-cred-proxy.py"), "w") as f:
            f.write("# someone else's\n")
        self.assertEqual(self.tick(V2)["result"], "current")
        self.copies_on(V2)
        # switched by an updater that did not refresh the copy (the version before this
        # one): the new verify refreshes before it judges — no rollback on its own row
        self.release(V3, claude="2.1.3")
        self.assertEqual(self.tick(V3)["phase"], "switched")
        for x in CREDSEP_CODE[:2]:
            shutil.copy(os.path.join(self.rel, V2, "bin", x), os.path.join(self.lib, x))
        self.daemon_on(V3)
        st = self.tick(V3)
        self.assertEqual(st["result"], "committed", st)
        self.copies_on(V3)

    def test_doctor_row(self):
        with open(self.svc, "w") as f:
            f.write("legacy\n")
        self.install(V1)
        self.assertTrue(self.doctor().startswith("WARN"), self.doctor())     # no version file to read
        with open(os.path.join(self.run if os.path.isdir(self.run) else (os.makedirs(self.run) or self.run),
                               "pid"), "w") as f:
            f.write("%d\n" % os.getpid())
        with open(os.path.join(self.run, "version"), "w") as f:
            f.write(self.want(V1) + "\n")
        self.assertTrue(self.doctor().startswith("PASS"), self.doctor())
        with open(os.path.join(self.run, "version"), "w") as f:
            f.write("0123456789ab\n")
        self.assertTrue(self.doctor().startswith("FAIL"), self.doctor())
        self.assertIn("0123456789ab", self.doctor())
        with open(os.path.join(self.lib, "fleet-credsep-launch.py"), "a") as f:
            f.write("# edited\n")
        d = self.doctor()
        self.assertTrue(d.startswith("FAIL") and "fleet-credsep-launch.py" in d, d)
        # no shared proxy on the machine: no row at all
        os.remove(os.path.join(self.env["FLEET_CREDSEP_ROOT_BASE"], ".shared.json"))
        self.assertIsNone(self.doctor())

    def test_supervised_restart_writes_no_definition(self):
        """issue #2981: once the daemon's sweep retired launchd's definition and
        the daemon runs the proxy, a credsep restart (install / join / leave /
        purge) is a stamp in LIB — which the child's `reload` watches — never a
        definition beside it; while launchd still runs it, the definition stays
        credsep's."""
        snip = ("import importlib.util, os, sys\n"
                "s = importlib.util.spec_from_file_location('c', sys.argv[1]); m = importlib.util.module_from_spec(s)\n"
                "s.loader.exec_module(m)\n"
                "print(m.shared_supervised(), m.shared_service())\n"
                "m.shared_restart()\n")
        run = lambda: subprocess.run([sys.executable, "-c", snip, os.path.join(BIN, "fleet-credsep.py")],
                                     env=self.env, capture_output=True, text=True, timeout=30)
        os.makedirs(os.path.join(self.d, "db"), exist_ok=True)
        self.wj(os.path.join(self.d, "db", "state.json"), {"children": {"cred-proxy-shared": {"status": "supervised"}}})
        r = run()
        self.assertEqual(r.stdout.split(), ["True", "False"], r.stderr)
        self.assertFalse(os.path.exists(self.svc), "a definition beside the daemon's child")
        self.assertTrue(os.path.exists(os.path.join(self.lib, ".restart")), r.stderr)
        first = open(os.path.join(self.lib, ".restart")).read()
        time.sleep(0.01)
        run()
        self.assertNotEqual(open(os.path.join(self.lib, ".restart")).read(), first, "a second restart wrote nothing new")
        # launchd's definition still installed: credsep's own road, as before
        with open(self.svc, "w") as f:
            f.write("legacy\n")
        r = run()
        self.assertEqual(r.stdout.split()[0], "False", r.stderr)

    def test_default_table_reloads_on_lib(self):
        e = dict(os.environ, FLEET_CREDSEP_LIB=self.lib)
        out = subprocess.run([sys.executable, "-c", "import importlib.util, json, sys\n"
                              "s = importlib.util.spec_from_file_location('s', sys.argv[1]); m = importlib.util.module_from_spec(s)\n"
                              "s.loader.exec_module(m); p = m.Paths()\n"
                              "print(json.dumps([c for c in m.default_table(p)['children'] if c['name'] == 'cred-proxy-shared'][0]))",
                              SUP], env=e, capture_output=True, text=True, timeout=30)
        c = json.loads(out.stdout)
        self.assertEqual(c.get("reload"), self.lib, out.stderr)


class K_LoginInstall(Sandbox):
    """issues #2688, #4669: a managed login's ~/.claude/fleet is on the doctor —
    PASS only when it is a link straight to <root>/current; an own copy (even of
    the same sha), one behind, or an unreadable one WARNs (never FAIL: no
    rollback); no row without one."""
    def test_login_install_row(self):
        self.install(V1, claude="2.1.1")
        self.assertNotRegex(self.cmd("doctor").stdout, r"\binstall\b")
        vers = os.path.join(self.home, ".claude", "fleet.versions")
        for sha in (V1, V2):
            os.makedirs(os.path.join(vers, sha))
        live = os.path.join(self.home, ".claude", "fleet")
        os.symlink(os.path.join(vers, V1), live)
        r = self.cmd("doctor")
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertRegex(r.stdout, r"WARN\s+install\s+alice: ~/.claude/fleet at %s but its own copy \(link\), "
                                   r"not a link to " % V1[:12])
        os.remove(live)
        os.symlink(os.path.join(self.root, "current"), live)
        r = self.cmd("doctor")
        self.assertRegex(r.stdout, r"PASS\s+install\s+alice: ~/.claude/fleet → %s, the release %s"
                         % (re.escape(os.path.join(self.root, "current")), V1[:12]))
        # a link to ANOTHER root's current: not the machine's
        os.remove(live)
        os.symlink("/elsewhere/current", live)
        self.assertRegex(self.cmd("doctor").stdout, r"WARN\s+install\s+alice")
        os.remove(live)
        os.symlink(os.path.join(vers, V2), live)
        r = self.cmd("doctor")
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertRegex(r.stdout, r"WARN\s+install\s+alice: ~/.claude/fleet at %s \(link\), the release is %s"
                         % (V2[:12], V1[:12]))
        self.assertIn("fleet-node-update.py' follow alice", r.stdout)
        # the plain directory a bootstrap left behind, no git: unreadable, still a WARN
        os.remove(live)
        os.makedirs(live)
        r = self.cmd("doctor")
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertRegex(r.stdout, r"WARN\s+install\s+alice: ~/.claude/fleet \(plain directory\) — its version is unreadable")


class L_ClientShell(Sandbox):
    """issue #2702: ONE `shell` row over the taken-over logins only — PASS when none
    carries the person's client here, WARN (never FAIL: no rollback) naming the login + the retire command. A
    home the doctor can read is read NOW (issue #2991: the last sweep's word goes stale once a retire ran); one
    it cannot read keeps the last sweep's record, marked with its time."""
    def test_shell_row(self):
        self.install(V1, claude="2.1.1")
        r = self.cmd("doctor")
        self.assertRegex(r.stdout, r"PASS\s+shell\s+no taken-over login carries the client shell or a login hook · "
                                   r"托管登录 0 个，其余账号不在清单内不扫")
        os.makedirs(os.path.join(self.d, "db", "logins"), exist_ok=True)
        open(os.path.join(self.d, "db", "logins", "alice.env"), "w").close()
        sp = os.path.join(self.d, "db", "state.json")
        with open(sp) as f:
            st = json.load(f)
        st["sweep"] = {"clientshell": [{"login": "alice", "cache": True, "zshrc": 3}], "last": 1791663924}
        with open(sp, "w") as f:
            json.dump(st, f)
        # alice's home readable and clean: the record is stale, the row reads her home now
        home = os.path.join(self.d, "Users", "alice")
        os.makedirs(home, exist_ok=True)
        with open(os.path.join(home, ".zshrc"), "w") as f:
            f.write("export PATH=x\n")
        self.assertRegex(self.cmd("doctor").stdout, r"PASS\s+shell\s")
        # a home it cannot read: the record stands, with its time
        os.chmod(home, 0)
        try:
            r = self.cmd("doctor")
        finally:
            os.chmod(home, 0o755)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertRegex(r.stdout, r"WARN\s+shell\s+alice: ~/.cache/claude-fleet/shell · ~/.zshrc 3 hook line\(s\)")
        self.assertIn("fleet-node-shell-retire.sh' --login alice", r.stdout)
        self.assertIn("(read at 2026-10-10T20:25:24Z — this login cannot read that home now)", r.stdout)
        self.assertIn("托管登录 1 个，其余账号不在清单内不扫", r.stdout)
        # read now: one fleet header comment left behind by an older retire counts
        with open(os.path.join(home, ".zshrc"), "w") as f:
            f.write("export PATH=x\n\n# cfguest:shell — claude-fleet helpers: cf, cw\n")
        self.assertRegex(self.cmd("doctor").stdout, r"WARN\s+shell\s+alice: ~/.zshrc 1 hook line\(s\)")
        # a login the record names that is not taken over (an admin) is not the fleet's
        os.remove(os.path.join(self.d, "db", "logins", "alice.env"))
        self.assertRegex(self.cmd("doctor").stdout, r"PASS\s+shell\s")


class M_FollowInstall(Sandbox):
    """issue #4669 (EPIC #4667 C2; #2774, #2714 before it): every managed login's
    ~/.claude/fleet IS the release — ONE link to <root>/current, nothing built
    per login — so it moves WITH the machine: the switch and the rollback move
    `current` and every login's apply runs --tree-from <root>/<old> --tree-to
    <root>/<new>; a tick reclaims one pointed at an own copy by hand (BREAK-IT
    managed-login-own-copy) unless an EPIC batch with work holds it. Version
    dirs under ~/.claude/fleet.versions are retired and gone after their keep,
    then ~/.claude/fleet.versions itself. `release-install` makes it an own copy again (a checkout of one
    `fleet-release:` commit). A client-shell mirror pinned to a version dir
    follows the link."""
    V0 = "a" * 40

    def setUp(self):
        Sandbox.setUp(self)
        self.A = os.path.join(self.d, "apply.log")
        self.bob = os.path.join(self.d, "Users", "bob")
        os.makedirs(self.bob)
        self.wj(self.env["FLEET_NODE_PASSWD"], {
            "alice": {"uid": os.geteuid(), "gid": os.getegid(), "home": self.home},
            "bob": {"uid": os.geteuid(), "gid": os.getegid(), "home": self.bob}})
        self.wj(os.path.join(self.d, "db", "accounts.json"),
                {"alice": {"managed": True, "since": 1}, "bob": {"managed": True, "since": 1}})
        # alice: a link to a version dir (a copy moved aside); bob: a plain bootstrap copy
        vers = os.path.join(self.home, ".claude", "fleet.versions")
        os.makedirs(os.path.join(vers, self.V0, "bin"))
        os.symlink(os.path.join(vers, self.V0), self.live("alice"))
        os.makedirs(os.path.join(self.bob, ".claude", "fleet", "bin"))
        os.makedirs(os.path.join(self.bob, ".claude", "fleet", "epic-pages"))

    def homeof(self, who):
        return self.home if who == "alice" else self.bob

    def live(self, who):
        return os.path.join(self.homeof(who), ".claude", "fleet")

    def at(self, who):
        """The release <who>'s install points at through <root>/current, or None."""
        live = self.live(who)
        if not os.path.islink(live) or os.readlink(live) != os.path.join(self.root, "current"):
            return None
        return os.path.basename(os.path.realpath(live))

    def applies(self):
        if not os.path.exists(self.A):
            return []
        with open(self.A) as f:
            return f.read().splitlines()

    def assert_pointed(self, who, sha):
        live = self.live(who)
        self.assertEqual(self.at(who), sha)
        self.assertEqual(os.path.realpath(live), os.path.realpath(os.path.join(self.root, sha)))
        with open(os.path.join(live, "conf", "agent-defaults", "MARK")) as fh:
            self.assertEqual(fh.read().strip(), sha)
        # the mod is the release's own directory: nothing under it resolves outside (#2964)
        mod = os.path.realpath(os.path.join(live, "mod", "fleet"))
        for d, _, fs in os.walk(mod):
            for n in fs:
                self.assertTrue(os.path.realpath(os.path.join(d, n)).startswith(mod + os.sep))

    def test_switch_points_every_login(self):
        self.release(V1, apply_log=self.A)
        st = self.tick(V1)
        self.assertEqual(st["phase"], "switched", st)
        for who in ("alice", "bob"):
            self.assert_pointed(who, V1)
        # bob's plain copy is kept aside (retired, not deleted at once)
        bv = self.live("bob") + ".versions"
        kept = [n for n in os.listdir(bv) if not n.startswith(".")]
        self.assertEqual(len(kept), 1, kept)
        self.assertTrue(os.path.isdir(os.path.join(bv, kept[0], "epic-pages")))
        # the version's apply ran in tree mode, once per login, from what each stood on
        runs = self.applies()
        self.assertEqual(len(runs), 2, runs)
        a = [r for r in runs if r.split("|")[1] == self.home][0]
        self.assertIn("--tree-from %s --tree-to %s --root %s --from %s --to %s" % (
            os.path.realpath(os.path.join(self.live("alice") + ".versions", self.V0)),
            os.path.join(self.root, V1), self.live("alice"), self.V0, V1), a)
        self.assertRegex(self.log(),
                         r"install alice: %s → %s · rc 0 · pointed %s → %s" % (self.V0[:12], V1[:12], self.V0[:12], V1[:12]))
        self.daemon_on(V1)
        self.assertEqual(self.tick(V1)["result"], "committed")
        self.assertRegex(self.cmd("doctor").stdout, r"PASS\s+install\s+alice: ~/.claude/fleet → ")
        # at the release: a tick costs one read, nothing runs
        self.assertEqual(self.tick(V1)["result"], "current")
        self.assertEqual(len(self.applies()), 2)
        # the next switch: the links stay, only `current` moves; each login's apply from <root>/V1
        self.release(V2, apply_log=self.A)
        self.assertEqual(self.tick(V2)["phase"], "switched")
        for who in ("alice", "bob"):
            self.assert_pointed(who, V2)
        new = self.applies()[2:]
        self.assertEqual(len(new), 2, new)
        for r in new:
            self.assertIn("--tree-from %s --tree-to %s " % (os.path.join(self.root, V1), os.path.join(self.root, V2)), r)

    def test_old_versions_go_after_their_keep(self):
        """issue #4669: once pointed, the login's old version dirs (install-sync's
        checkouts, a copy moved aside) go after their keep, and
        ~/.claude/fleet.versions with them."""
        vers = self.live("alice") + ".versions"
        os.makedirs(os.path.join(vers, "b" * 40, ".git"))      # an install-sync checkout
        self.install(V1)
        self.assertTrue(os.path.isdir(vers))
        self.release(V2)
        self.assertEqual(self.tick(V2, FLEET_INSTALL_VERSIONS_KEEP_SECS="0")["phase"], "switched")
        self.assertFalse(os.path.lexists(vers), os.listdir(vers) if os.path.isdir(vers) else "")
        self.assert_pointed("alice", V2)

    def test_rollback_moves_logins_back(self):
        self.install(V1, apply_log=self.A)
        self.release(V2, claude="2.1.9", broken=("claude-",), apply_log=self.A)
        self.tick(V2)
        for who in ("alice", "bob"):
            self.assertEqual(self.at(who), V2)
        self.daemon_on(V2)
        self.assertEqual(self.tick(V2)["result"], "rolled-back")
        for who in ("alice", "bob"):
            self.assert_pointed(who, V1)
        self.assertIn("--tree-from %s --tree-to %s " % (os.path.join(self.root, V2), os.path.join(self.root, V1)),
                      "".join(r for r in self.applies() if V1 + "|" in r and "--to " + V1 in r))

    def test_own_copy_is_reclaimed(self):
        """BREAK-IT managed-login-own-copy: pointed back at an own old copy by hand,
        WARN on the doctor, pointed at current again on the next tick — unless a
        batch holds it (only with the hold turned on, #2934)."""
        self.install(V1)
        own = os.path.join(self.d, "own-old")
        os.makedirs(os.path.join(own, "bin"))
        os.remove(self.live("alice"))
        os.symlink(own, self.live("alice"))
        r = self.cmd("doctor")
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertRegex(r.stdout, r"WARN\s+install\s+alice: .*the updater points it at .* every tick")
        lib = self.epic_lib('echo "active epic=2770"; return 0')
        st = self.tick(V1, FLEET_NODE_UPDATE_LIB=lib, FLEET_EPIC_HOLD_CAP_SECS="7200")
        self.assertIn("install alice: not pointed at %s yet — an EPIC batch with work" % V1[:12], st["reason"])
        self.assertEqual(os.path.realpath(self.live("alice")), os.path.realpath(own))
        self.tick(V1)
        self.assert_pointed("alice", V1)
        self.assertTrue(os.path.isdir(own), "an own copy outside the versions dir is never removed")
        self.assertRegex(self.cmd("doctor").stdout, r"PASS\s+install\s+alice")

    def test_dev_consent_is_left_alone(self):
        """issue #2779: root consented to alice's developer mode (`account dev`):
        her link on her own checkout is left there tick after tick, the doctor
        says INFO; consent taken back ⇒ the next tick points her at current."""
        self.install(V1)
        co = os.path.join(self.d, "checkout")
        os.makedirs(os.path.join(co, "bin"))
        os.remove(self.live("alice"))
        os.symlink(co, self.live("alice"))
        acc = os.path.join(self.d, "db", "accounts.json")
        with open(acc) as f:
            a = json.load(f)
        a["alice"]["dev"] = 1
        self.wj(acc, a)
        self.tick(V1)
        self.assertEqual(os.path.realpath(self.live("alice")), os.path.realpath(co))
        self.assertRegex(self.cmd("doctor").stdout, r"INFO\s+install\s+alice: developer mode")
        del a["alice"]["dev"]
        self.wj(acc, a)
        self.tick(V1)
        self.assert_pointed("alice", V1)
        self.assertTrue(os.path.isdir(co), "the checkout is never removed")

    def test_follow_now_and_off(self):
        self.release(V1)
        self.tick(V1, FLEET_NODE_UPDATE_FOLLOW="0")
        self.assertIsNone(self.at("alice"), "moved with FLEET_NODE_UPDATE_FOLLOW=0")
        # `account adopt`'s kick: at once
        r = self.cmd("follow", "alice")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assert_pointed("alice", V1)
        self.assertIsNone(self.at("bob"))
        # no install at all: nothing to follow
        shutil.rmtree(os.path.join(self.bob, ".claude"))
        self.daemon_on(V1)
        self.tick(V1)
        self.assertFalse(os.path.lexists(self.live("bob")))

    def test_release_install_is_an_own_copy(self):
        self.install(V1)
        r = self.cmd("release-install", "alice")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        live = self.live("alice")
        real = os.path.realpath(live)
        self.assertEqual(os.path.basename(real), V1 + "-own")
        f = os.path.join(live, "bin", "fleet-node-update.py")
        self.assertFalse(os.path.islink(f))
        self.assertTrue(filecmp.cmp(f, os.path.join(self.root, V1, "bin", "fleet-node-update.py"), shallow=False))
        self.assertTrue(os.path.isdir(os.path.join(real, ".git")))
        self.assertFalse(os.path.lexists(os.path.join(real, ".release")))
        sub = subprocess.run(["git", "-C", live, "log", "-1", "--format=%s"], capture_output=True, text=True)
        self.assertEqual(sub.stdout.strip(), "fleet-release: %s seq=0" % V1)
        self.assertEqual(self.cmd("release-install", "alice").stdout.strip(),
                         "own copy already — ~/.claude/fleet is not linked to a runtime")

    def test_pinned_shell_mirror_follows_the_link(self):
        sb = os.path.join(self.home, ".cache", "claude-fleet", "shell", "bin")
        sc = os.path.join(self.home, ".cache", "claude-fleet", "shell", "conf")
        os.makedirs(sb)
        os.makedirs(sc)
        vers = os.path.join(self.home, ".claude", "fleet.versions")
        os.symlink(os.path.join(vers, self.V0, "bin", "fleet-shell.sh"), os.path.join(sb, "fleet-shell.sh"))
        os.symlink(os.path.join(vers, self.V0, "conf", "fleet-palette.conf"), os.path.join(sc, "fleet-palette.conf"))
        os.symlink("/elsewhere/x.sh", os.path.join(sb, "x.sh"))
        self.install(V1)
        live = self.live("alice")
        self.assertEqual(os.readlink(os.path.join(sb, "fleet-shell.sh")), os.path.join(live, "bin", "fleet-shell.sh"))
        self.assertEqual(os.readlink(os.path.join(sc, "fleet-palette.conf")),
                         os.path.join(live, "conf", "fleet-palette.conf"))
        self.assertEqual(os.readlink(os.path.join(sb, "x.sh")), "/elsewhere/x.sh")


class J_OneSwitch(Sandbox):
    """issue #4670 (EPIC #4667 C3): a switch is `current` moved once. No login's
    sessions are saved or restored (they read ~/.claude/fleet — the new release —
    on their next hook, as they always did; one that vanished is fleet-restore.sh
    --auto's), and a login is entered only when the files its apply reads
    (the release's conf/home-inputs.list) hash differently from what it was last
    applied with — once, its seconds in update.log. Rollback the same."""
    def setUp(self):
        Sandbox.setUp(self)
        self.S = os.path.join(self.d, "sessions.log")
        self.A = os.path.join(self.d, "apply.log")
        # alice's own bootstrap copy: the first switch points it at current
        os.makedirs(os.path.join(self.home, ".claude", "fleet", "bin"))

    def lines(self, path):
        return open(path).read().splitlines() if os.path.exists(path) else []

    def ulog(self):
        return self.lines(os.path.join(self.env["FLEET_NODE_LOG"], "update.log"))

    def rel_(self, sha, mark, **kw):
        self.release(sha, sessions_log=self.S, apply_log=self.A, mark=mark, home_list=True, **kw)

    def test_switch_no_session_save(self):
        """BREAK-IT switch-no-session-save: a login with sessions running; a
        version that changes only bin/ — nothing saved, nothing reopened, the
        login not entered, its ~/.claude/fleet (what every hook runs) the new one."""
        self.rel_(V1, "m1")
        self.verify(V1)
        self.assertEqual(len(self.lines(self.A)), 1, self.lines(self.A))   # pointed + applied once
        n = len(self.ulog())
        self.rel_(V2, "m1")
        self.verify(V2)
        self.assertEqual(self.lines(self.S), [], "sessions saved / restored on a switch")
        self.assertEqual(len(self.lines(self.A)), 1, "a login entered with nothing of its own changed")
        new = self.ulog()[n:]
        self.assertEqual([l for l in new if " alice" in l], [], new)
        self.assertTrue(any("switched %s → %s" % (V1[:12], V2[:12]) in l for l in new), new)
        live = os.path.join(self.home, ".claude", "fleet")
        self.assertEqual(os.path.realpath(live), os.path.realpath(os.path.join(self.root, V2)))

    def test_changed_inputs_enter_once_and_rollback(self):
        self.rel_(V1, "m1")
        self.verify(V1)
        self.rel_(V2, "m2")
        self.assertEqual(self.tick(V2)["phase"], "switched")
        runs = self.lines(self.A)
        self.assertEqual(len(runs), 2, runs)
        self.assertIn("--tree-from %s --tree-to %s " % (os.path.join(self.root, V1), os.path.join(self.root, V2)),
                      runs[1])
        self.assertTrue(any(re.search(r"install alice: .* · rc 0 · .*\(\d+s\)$", l) for l in self.ulog()),
                        self.ulog())
        self.daemon_on(V2)
        self.assertEqual(self.tick(V2)["result"], "committed")
        self.assertEqual(len(self.lines(self.A)), 2)     # the verify enters nobody again
        # a version that fails its doctor: the login goes back with the machine, entered once
        self.rel_(V3, "m3", claude="2.1.9", broken=("claude-",))
        self.verify(V3, "rolled-back")
        runs = self.lines(self.A)
        self.assertEqual(len(runs), 4, runs)
        self.assertIn("--tree-from %s --tree-to %s " % (os.path.join(self.root, V3), os.path.join(self.root, V2)),
                      runs[3])
        self.assertEqual(self.lines(self.S), [])

    def test_resumed_switch_enters_no_login_twice(self):
        self.rel_(V1, "m1")
        self.verify(V1)
        self.rel_(V2, "m2")
        self.tick(V2)
        self.assertEqual(len(self.lines(self.A)), 2)
        # killed after the login was applied, before `switched` was saved
        st = self.state()
        st["phase"] = "switching"
        self.wj(os.path.join(self.d, "db", "update.json"), st)
        self.assertEqual(self.tick(V2)["phase"], "switched")
        self.assertEqual(len(self.lines(self.A)), 2, self.lines(self.A))

    def test_release_without_a_list_enters(self):
        """An older release (no conf/home-inputs.list) says nothing: enter, as before."""
        self.rel_(V1, "m1")
        self.verify(V1)
        self.release(V2, apply_log=self.A, mark="m1")
        self.tick(V2)
        self.assertEqual(len(self.lines(self.A)), 2)

    def test_list_names_every_path_apply_reads(self):
        """conf/home-inputs.list covers each file install-apply's passes test by name."""
        with open(os.path.join(BIN, "fleet-install-apply.sh")) as f:
            src = f.read()
        named = set(re.findall(r"touched ((?:bin|conf|hooks)/[A-Za-z0-9_./-]+)", src))
        named |= {"bin/" + n for n in re.search(r"for file in (.*?); do", src, re.S).group(1).replace("\\", " ").split()}
        sys.path.insert(0, BIN)
        upd = module("fnu", UPD)
        pats = upd.home_patterns(REPO)
        self.assertTrue(pats)
        for n in sorted(named):
            self.assertTrue(upd.home_input(n, pats), "%s is read by an apply pass but not in conf/home-inputs.list" % n)
        self.assertFalse(upd.home_input("bin/fleet-lib.sh", pats))


class L_ResumableFetch(Sandbox):
    """issue #2701: a ccquota that resumes is asked for the pinned artifacts only,
    into <root>/.fetch seeded with what the machine has; a cut fetch keeps its
    bytes and is not backed off — the next tick finishes it."""

    def setUp(self):
        Sandbox.setUp(self)
        cq = os.path.join(self.d, "ccquota-resume")
        wx(cq, FAKE_CCQUOTA_RESUME)
        self.env["FLEET_NODE_CCQUOTA"] = cq

    def test_pinned_cached_and_resumed(self):
        cache = os.path.join(self.root, ".fetch")
        self.release(V1)
        self.assertEqual(self.tick(V1)["phase"], "switched")
        with open(os.path.join(self.rel, ".argv")) as f:
            argv = f.read().split()
        for flag in ("--artifacts", "--pinned", "--cache", "--progress"):
            self.assertIn(flag, argv)
        self.assertEqual(argv[argv.index("--platform") + 1], "darwin-arm64")
        self.assertEqual(argv[argv.index("--cache") + 1], cache)
        self.assertFalse(os.path.exists(cache), "the fetch cache outlived a whole stage")
        self.daemon_on(V1)
        self.assertEqual(self.tick(V1)["result"], "committed")

        # V2 pins the same claude / codex / tmux: the cache starts with them
        self.release(V2)
        open(os.path.join(self.rel, ".cut"), "w").close()
        st = self.tick(V2)
        self.assertEqual(st["result"], "failed")
        self.assertNotIn(V2, st.get("failed") or {}, "a fetch that moved was backed off")
        with open(os.path.join(self.rel, ".seeded")) as f:
            seeded = f.read().split()
        man = self.rj(os.path.join(self.root, "current", ".release", "manifest.json"))
        for a in man["artifacts"]:
            self.assertIn(a["sha256"], seeded, "%s was not seeded into the fetch cache" % a["name"])
        self.assertTrue(any(n.endswith(".part") for n in os.listdir(cache)), "the cut fetch's bytes are gone")
        out = self.cmd("status").stdout
        self.assertIn("fetch   claude: 0.0 MB / 0.2 MB", out)

        st = self.tick(V2)   # no FLEET_NODE_UPDATE_RETRY: a backoff would say `backoff`
        self.assertEqual(st["phase"], "switched", st)
        self.assertEqual(os.path.basename(os.readlink(os.path.join(self.root, "current"))), V2)

    def test_old_ccquota_keeps_the_old_argv(self):
        self.env["FLEET_NODE_CCQUOTA"] = os.path.join(self.d, "ccquota")
        self.release(V1)
        self.assertEqual(self.tick(V1)["phase"], "switched")
        self.assertFalse(os.path.exists(os.path.join(self.root, ".fetch")))


class Q_AdminAgent(Sandbox):
    """issue #3034: a login NOT taken over (an admin — its agent is the machine's
    admin node, the one that opens new logins) whose ccquota agent the credential
    launcher starts runs the RELEASE's ccquota: its credsep meta.json's
    agent_argv[0] → <root>/agent/ccquota (the copy of <current>/bin/ccquota at a
    path no release changes, issue #3433) and the agent kickstarted on every
    switch and rollback (once per release, never per tick); a taken-over login's
    record is left alone; the doctor's `admin-agent` row WARNs while it runs an
    own older binary or was not restarted, PASSes after, and is never a FAIL."""

    def setUp(self):
        Sandbox.setUp(self)
        self.lc = os.path.join(self.d, "launchctl.log")
        fake = os.path.join(self.d, "launchctl")
        wx(fake, '#!/bin/sh\necho "$*" >> %s\n' % self.lc)
        self.env["FLEET_NODE_LAUNCHCTL"] = fake
        self.own = os.path.join(self.d, "Users", "frank", ".local", "bin", "ccquota")
        os.makedirs(os.path.dirname(self.own))
        wx(self.own, "#!/bin/sh\necho ccquota prod-e715029\n")
        self.meta("frank", self.own)
        self.meta("alice", self.own)     # taken over: the machine program's tenant

    def meta(self, login, prog, agent=None):
        d = os.path.join(self.env["FLEET_CREDSEP_ROOT_BASE"], login)
        if not os.path.isdir(d):
            os.makedirs(d)
        mp = os.path.join(d, "meta.json")
        self.wj(mp, {"login": login, "agent": agent or {"kind": "launchd-system", "path": "/x.plist",
                                                        "label": "com.ccquota.agent.%s" % login},
                     "agent_argv": [prog, "agent", "--state", "/s"], "path": "/usr/bin:/bin"})
        os.chmod(mp, 0o600)

    def argv0(self, login):
        return self.rj(os.path.join(self.env["FLEET_CREDSEP_ROOT_BASE"], login, "meta.json"))["agent_argv"][0]

    def kicks(self):
        try:
            return [l.strip() for l in open(self.lc) if "kickstart" in l]
        except IOError:
            return []

    def rows(self):
        r = self.cmd("doctor")
        return [l for l in r.stdout.splitlines() if "admin-agent" in l]

    def agent_bytes(self):
        with open(os.path.join(self.root, "agent", "ccquota"), "rb") as f:
            return f.read()

    def test_follows_switch_and_rollback(self):
        cq = os.path.join(self.root, "agent", "ccquota")
        self.install(V1)
        self.assertEqual(self.argv0("frank"), cq)
        self.assertIn(V1[:7].encode(), self.agent_bytes())          # the release's bytes at one path
        self.assertEqual(self.argv0("alice"), self.own)            # a tenant is never touched
        self.assertEqual(self.kicks(), ["kickstart -k system/com.ccquota.agent.frank"])
        self.assertEqual(oct(os.stat(os.path.join(self.env["FLEET_CREDSEP_ROOT_BASE"], "frank", "meta.json")).st_mode
                             & 0o777), "0o600")
        rows = self.rows()
        self.assertEqual(len(rows), 1, rows)
        self.assertIn("PASS", rows[0])
        self.assertIn(V1[:12], rows[0])
        self.tick(V1)                                              # at the release: no second restart
        self.assertEqual(len(self.kicks()), 1)
        # a new release: the agent restarts onto it with the switch
        self.release(V2)
        self.assertEqual(self.tick(V2)["phase"], "switched")
        self.assertEqual(len(self.kicks()), 2)
        self.assertEqual(self.state()["admin_agents"]["frank"]["sha"], V2)
        self.assertEqual(self.argv0("frank"), cq)                  # the path stays
        self.assertIn(V2[:7].encode(), self.agent_bytes())
        # a release whose claude fails the doctor rolls back — the agent with it
        V3 = "3" * 40
        self.daemon_on(V2)
        self.assertEqual(self.tick(V2)["result"], "committed")
        self.release(V3, claude="2.1.9", broken=("claude-",))
        self.verify(V3, "rolled-back")
        self.assertEqual(self.current(), V2)
        self.assertEqual(len(self.kicks()), 4)                     # onto V3, back onto V2
        self.assertEqual(self.state()["admin_agents"]["frank"]["sha"], V2)
        self.assertIn(V2[:7].encode(), self.agent_bytes())          # the copy went back too

    def test_handed_over_agent_is_not_followed(self):
        """issue #3725: an old admin agent handed over to the seat (in the attic,
        named in <state>/admin-handover.json) is never kickstarted again."""
        st = self.env["FLEET_NODE_STATE"]
        if not os.path.isdir(st):
            os.makedirs(st)
        self.wj(os.path.join(st, "admin-handover.json"),
                {"frank": {"label": "com.ccquota.agent.frank", "attic": "x-1", "at": 1}})
        self.install(V1)
        self.assertEqual(self.kicks(), [], "a handed-over agent was restarted")
        self.assertEqual(self.argv0("frank"), self.own)
        self.assertEqual([r for r in self.rows() if "frank" in r], [], "a handed-over agent still has a doctor row")

    def test_seat_agent_follows_once_per_release(self):
        """issue #3724: the admin seat's own unit (com.claude-fleet.admin-agent /
        fleet-admin-agent.service) runs <root>/agent/ccquota, so a release moves
        it by one restart — the switch, never every tick; no unit ⇒ none."""
        import platform
        mac = platform.system() == "Darwin"
        units = os.path.join(self.d, "units")
        os.makedirs(units)
        self.env["FLEET_ADMIN_UNIT_DIR"] = units
        sc = os.path.join(self.d, "systemctl")
        wx(sc, '#!/bin/sh\necho "$*" >> %s\n' % self.lc)
        self.env["FLEET_NODE_SYSTEMCTL"] = sc
        key = "com.claude-fleet.admin-agent" if mac else "fleet-admin-agent.service"
        want = "kickstart -k system/%s" % key if mac else "restart %s" % key
        seat = lambda: [l.strip() for l in open(self.lc) if key in l] if os.path.exists(self.lc) else []
        self.install(V1)
        self.assertEqual(seat(), [])                               # no unit: nothing
        with open(os.path.join(units, key + (".plist" if mac else "")), "w") as f:
            f.write("unit\n")
        self.tick(V1)
        self.assertEqual(seat(), [want])
        self.tick(V1)                                              # at the release: no second restart
        self.assertEqual(len(seat()), 1)
        self.release(V2)
        self.assertEqual(self.tick(V2)["phase"], "switched")
        self.assertEqual(seat(), [want, want])
        self.assertEqual(self.state()["admin_agents"][key]["sha"], V2)

    def test_own_old_binary_is_warned_then_repointed(self):
        self.install(V1)
        self.meta("frank", self.own)                               # credsep install / a hand put it back
        rows = self.rows()
        self.assertTrue(rows and "WARN" in rows[0] and "prod-e715029" in rows[0], rows)
        self.assertFalse(any("FAIL" in l and "admin-agent" in l for l in self.cmd("doctor").stdout.splitlines()))
        self.tick(V1)
        self.assertEqual(self.argv0("frank"), os.path.join(self.root, "agent", "ccquota"))
        self.assertEqual(len(self.kicks()), 2)
        self.assertIn("PASS", self.rows()[0])

    def gui_meta(self, login, prog):
        """A Mac admin whose agent was a LaunchAgent: credsep keeps that in
        meta.json for `release` and runs it as LaunchDaemon com.ccquota.agent.<login>."""
        self.meta(login, prog, {"kind": "launchd-gui", "label": "com.ccquota.agent",
                                "path": "/Users/%s/Library/LaunchAgents/com.ccquota.agent.plist" % login})

    def test_converted_gui_agent_is_followed(self):
        # issue #3508: a Mac's admin stayed on its own ccquota (no login_join) because
        # its meta.json said launchd-gui — the LaunchDaemon credsep made in its place runs it
        dd = self.env["FLEET_CREDSEP_DAEMON_DIR"]
        if not os.path.isdir(dd):
            os.makedirs(dd)
        shutil.rmtree(os.path.join(self.env["FLEET_CREDSEP_ROOT_BASE"], "frank"))   # oss-ok: the class fixture's login (setUp)
        self.gui_meta("carol", self.own)
        self.install(V1)
        self.assertEqual(self.argv0("carol"), self.own)            # no daemon there: not ours to restart
        self.assertEqual(self.kicks(), [])
        self.assertEqual(self.rows(), [])
        open(os.path.join(dd, "com.ccquota.agent.carol.plist"), "w").close()
        self.assertTrue(self.rows() and "WARN" in self.rows()[0], self.rows())
        self.tick(V1)
        self.assertEqual(self.argv0("carol"), os.path.join(self.root, "agent", "ccquota"))
        self.assertEqual(self.kicks(), ["kickstart -k system/com.ccquota.agent.carol"])
        meta = self.rj(os.path.join(self.env["FLEET_CREDSEP_ROOT_BASE"], "carol", "meta.json"))
        self.assertEqual(meta["agent"]["kind"], "launchd-gui")     # release still puts the original back
        self.assertIn("PASS", self.rows()[0])

    def test_no_admin_agent_no_row(self):
        shutil.rmtree(os.path.join(self.env["FLEET_CREDSEP_ROOT_BASE"], "frank"))
        self.install(V1)
        self.assertEqual(self.kicks(), [])
        self.assertEqual(self.rows(), [])


class S_AdminTree(Sandbox):
    """issue #3248: a login NOT taken over (mac-d's admin heidi, its node agent
    exec'ing ~/.claude/fleet/bin/fleet-login-new.sh) whose ~/.claude/fleet stands
    on the runtime: a link to <root>/current (issue #4669) moves with the machine
    by itself, and the machine doctor's `login-tree` row FAILs when its link
    names something that is gone. A login's own copy (carol's checkout) is never
    touched."""

    def setUp(self):
        Sandbox.setUp(self)
        self.vh = os.path.join(self.d, "Users", "frank")
        self.ch = os.path.join(self.d, "Users", "carol")
        os.makedirs(os.path.join(self.vh, ".claude"))
        os.makedirs(os.path.join(self.ch, ".claude", "fleet", "bin"))
        me = {"uid": os.geteuid(), "gid": os.getegid()}
        self.wj(self.env["FLEET_NODE_PASSWD"], {"alice": dict(me, home=self.home), "frank": dict(me, home=self.vh),
                                                "carol": dict(me, home=self.ch)})

    def live(self, home):
        return os.path.join(home, ".claude", "fleet")

    def at(self, home):
        live = self.live(home)
        if os.path.islink(live) and os.readlink(live) == os.path.join(self.root, "current"):
            return os.path.basename(os.path.realpath(live))
        return None

    def point(self, sha):
        """frank bootstrapped from the runtime (fleet-login-install.sh's runtime road)."""
        r = subprocess.run([sys.executable, UPD, "point", sha, "--no-apply"],
                           env=dict(self.env, HOME=self.vh, FLEET_NODE_ROOT=self.root),
                           capture_output=True, text=True, timeout=60)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.at(self.vh), sha)

    def to(self, sha, **extra):
        self.release(sha)
        self.assertEqual(self.tick(sha, **extra)["phase"], "switched")
        self.daemon_on(sha)
        self.assertEqual(self.tick(sha, **extra)["result"], "committed")

    def rows(self):
        return [l for l in self.cmd("doctor").stdout.splitlines() if "login-tree" in l]

    def test_admin_link_moves_with_the_machine(self):
        self.install(V1)
        self.point(V1)
        self.assertTrue(any("PASS" in l for l in self.rows()), self.rows())
        # nothing to follow: the link is `current`'s, even with the logins' follow off
        self.to(V2, FLEET_NODE_UPDATE_FOLLOW="0")
        self.assertEqual(self.at(self.vh), V2)
        self.assertTrue(os.path.exists(os.path.join(self.live(self.vh), "bin", "fleet-node-update.py")))
        self.assertFalse(os.path.islink(self.live(self.ch)))
        self.assertFalse(os.path.lexists(self.live(self.vh) + ".versions"))

    def test_gone_link_fails_doctor(self):
        """BREAK-IT runtime-gc-admin-tree: a link whose target is gone outright —
        the doctor FAILs; carol's own copy says nothing."""
        self.install(V1)
        self.point(V1)
        os.remove(self.live(self.vh))
        os.symlink(os.path.join(self.d, "gone"), self.live(self.vh))
        rows = self.rows()
        self.assertTrue(any(re.search(r"FAIL\s+login-tree\s+frank: .*which is gone", l) for l in rows), rows)
        self.assertFalse(any("carol" in l for l in rows), rows)


def _codesign_ready():
    return (sys.platform == "darwin" and
            all(os.access(t, os.X_OK) for t in ("/usr/bin/codesign", "/usr/bin/security", "/usr/bin/openssl")))


@unittest.skipUnless(_codesign_ready(), "macOS codesign · security · openssl (issue #3433 signs only there)")
class T_Codesign(Sandbox):
    """issue #3433: the admin agent's ccquota has ONE signing identity for every
    release. The first stage makes the machine's self-signed identity (its key in
    a root-only keychain under <state>/codesign/), every staged ccquota is signed
    with it and the stage is refused when the signature does not check, and the
    admin agent runs its copy at <root>/agent/ccquota — after a switch the path
    is the same and the requirement a TCC grant recorded before still holds. A
    current staged before #3433 (ad-hoc) is signed on the next tick."""

    def setUp(self):
        Sandbox.setUp(self)
        self.env["FLEET_NODE_CODESIGN"] = "1"
        lc = os.path.join(self.d, "launchctl")
        wx(lc, "#!/bin/sh\nexit 0\n")
        self.env["FLEET_NODE_LAUNCHCTL"] = lc
        d = os.path.join(self.env["FLEET_CREDSEP_ROOT_BASE"], "frank")
        os.makedirs(d)
        self.wj(os.path.join(d, "meta.json"), {
            "login": "frank", "agent": {"kind": "launchd-system", "path": "/x.plist", "label": "com.ccquota.agent.frank"},
            "agent_argv": ["/Users/frank/.local/bin/ccquota", "agent", "--state", "/s"], "path": "/usr/bin:/bin"})
        self.agent = os.path.join(self.root, "agent", "ccquota")

    def release_macho(self, sha, prog):
        """A release whose ccquota is a real Mach-O (a signature is embedded in
        one; a script's lives in xattrs a copy drops)."""
        d = self.release(sha)
        art = os.path.join(d, ".release", "artifacts", "ccquota-darwin-arm64")
        shutil.copyfile(prog, art)
        os.chmod(art, 0o755)
        mp = os.path.join(d, ".release", "manifest.json")
        m = self.rj(mp)
        with open(art, "rb") as f:
            b = f.read()
        for a in m["artifacts"]:
            if a["name"] == "ccquota-darwin-arm64":
                a["sha256"], a["size"] = sh256(b), len(b)
        self.wj(mp, m)

    def cs(self, *args):
        return subprocess.run(["/usr/bin/codesign"] + list(args), capture_output=True, text=True, timeout=60)

    def requirement(self):
        r = self.cmd("codesign", "status", "--json")
        self.assertEqual(r.returncode, 0, r.stderr)
        return json.loads(r.stdout)["requirement"]

    def test_identity_survives_the_switch(self):
        self.release_macho(V1, "/usr/bin/true")
        self.verify(V1)
        req = self.requirement()
        self.assertTrue(req and "com.claude-fleet.ccquota" in req, req)
        kc = os.path.join(self.d, "db", "codesign")
        self.assertEqual(oct(os.stat(kc).st_mode & 0o777), "0o700")
        self.assertEqual(oct(os.stat(os.path.join(kc, "keychain.pass")).st_mode & 0o777), "0o600")
        # the grant a person gives now: path + requirement, as TCC records it
        self.assertEqual(self.rj(os.path.join(self.env["FLEET_CREDSEP_ROOT_BASE"], "frank", "meta.json"))
                         ["agent_argv"][0], self.agent)
        self.assertEqual(self.cs("--verify", "--strict", "-R=" + req, self.agent).returncode, 0)
        before = sh256(open(self.agent, "rb").read())
        # a new release, different bytes: same path, same identity, the old grant still holds
        self.release_macho(V2, "/bin/echo")
        self.verify(V2)
        self.assertNotEqual(sh256(open(self.agent, "rb").read()), before)
        self.assertEqual(self.requirement(), req)
        self.assertEqual(self.cs("--verify", "--strict", "-R=" + req, self.agent).returncode, 0)
        self.assertEqual(self.cs("--verify", "--strict", "-R=" + req,
                                 os.path.join(self.root, "current", "bin", "ccquota")).returncode, 0)
        self.assertTrue(any("PASS" in l and "codesign" in l for l in self.cmd("doctor").stdout.splitlines()))

    def test_bad_signature_refuses_the_stage(self):
        self.release_macho(V1, "/usr/bin/true")
        self.verify(V1)
        # a codesign that claims success and signs nothing: the check refuses the stage
        fake = os.path.join(self.d, "codesign")
        wx(fake, '#!/bin/sh\ncase "$1" in --force) exit 0 ;; esac\nexec /usr/bin/codesign "$@"\n')
        self.release_macho(V2, "/bin/echo")
        st = self.tick(V2, FLEET_NODE_CODESIGN_CODESIGN=fake)
        self.assertEqual(st["result"], "failed", st)
        self.assertIn("codesign", st["reason"])
        self.assertEqual(self.current(), V1)

    def test_unsigned_current_is_signed_next_tick(self):
        self.release_macho(V1, "/usr/bin/true")
        self.env["FLEET_NODE_CODESIGN"] = "0"
        self.verify(V1)                       # staged ad-hoc, as before #3433
        self.env["FLEET_NODE_CODESIGN"] = "1"
        self.cmd("codesign", "ensure")
        req = self.requirement()
        self.assertNotEqual(self.cs("--verify", "-R=" + req, self.agent).returncode, 0)
        self.tick(V1)
        self.assertEqual(self.cs("--verify", "--strict", "-R=" + req, self.agent).returncode, 0)
        self.assertEqual(self.cs("--verify", "--strict", "-R=" + req,
                                 os.path.join(self.root, "current", "bin", "ccquota")).returncode, 0)


# `security` as the module calls it: `-i` (a command on stdin — the unlock) and
# list-keychains, one file a domain. Every list-keychains call is logged; a write
# is a line starting W.
FAKE_SECURITY = r"""#!/bin/sh
[ "$1" = -i ] && { cat >/dev/null; exit 0; }
[ "$1" = list-keychains ] && [ "$2" = -d ] || exit 0
f="$FAKE_KC/$3.list"
if [ "${4:-}" = -s ]; then
  echo "W $*" >> "$FAKE_KC/calls"
  [ "$3" = system ] && [ -e "$FAKE_KC/system.readonly" ] && { echo "security: write permissions error" >&2; exit 1; }
  d=$3
  shift 4
  : > "$f.new"
  for k; do
    # system.respell: the list reads back with our entry spelled another way
    case "$d:$k" in system:*/identity.keychain-db) [ -e "$FAKE_KC/system.respell" ] && k="/private$k" ;; esac
    printf '    "%s"\n' "$k" >> "$f.new"
  done
  mv "$f.new" "$f"
else
  echo "R $*" >> "$FAKE_KC/calls"
  [ "$3" = system ] && [ -e "$FAKE_KC/system.unreadable" ] && { echo "security: unreadable" >&2; exit 1; }
  cat "$f" 2>/dev/null
fi
exit 0
"""

# codesign in a launchd system daemon on macOS 26: it finds the identity only in
# a keychain on the SYSTEM search list (FAKE_CS_FINDS=user: an interactive root
# shell, the user list is enough), and needs it there for the whole call.
# FAKE_CS_BROKEN=first|found: fail for another reason — at once / once found.
FAKE_CODESIGN_DAEMON = r"""#!/bin/sh
for a; do :; done
kc=; prev=
for x; do [ "$prev" = --keychain ] && kc=$x; prev=$x; done
listed() { grep -q "^    \"\(/private\)\{0,1\}$kc\"\$" "$FAKE_KC/${FAKE_CS_FINDS:-system}.list" 2>/dev/null; }
case "$*" in
  *--force*)
    echo sign >> "$FAKE_KC/signs"
    [ "${FAKE_CS_BROKEN:-}" = first ] && { echo "$a: errSecInternalComponent" >&2; exit 1; }
    listed || { echo "ffff: no identity found" >&2; exit 1; }
    [ "${FAKE_CS_BROKEN:-}" = found ] && { echo "$a: errSecInternalComponent" >&2; exit 1; }
    sleep "${FAKE_CS_SLOW:-0}"
    listed || { echo "ffff: no identity found" >&2; exit 1; }
    printf 'SIGNED\n' >> "$a" ;;
  *--verify*) tail -1 "$a" | grep -q '^SIGNED$' ;;
esac
"""


class T2_CodesignDaemon(Sandbox):
    """The updater is a launchd SYSTEM daemon (root, no HOME, no user session).
    On macOS 26 codesign there consults the system-domain keychain search list
    only: the user-domain entry sign() adds (#3703) is not seen, every stage
    ended `codesign: <sha1>: no identity found` and the machine never left the
    release it was installed with. sign() tries as before and, on that answer
    as root, once more with the keychain on the system list — which it puts
    back exactly. Stub security / codesign through the module's seams, so the
    case runs on every platform."""

    SYSTEM = ["/Library/Keychains/System.keychain", "/Library/Keychains/Other One.keychain"]
    USER = ["/Users/alice/Library/Keychains/login.keychain-db"]

    def setUp(self):
        Sandbox.setUp(self)
        tools = os.path.join(self.d, "cs")
        self.kcd = os.path.join(self.d, "kc")
        idd = os.path.join(self.d, "db", "codesign")
        for x in (tools, self.kcd, idd):
            os.makedirs(x)
        for n, body in (("codesign", FAKE_CODESIGN_DAEMON), ("security", FAKE_SECURITY),
                        ("openssl", "#!/bin/sh\nexit 0\n")):
            wx(os.path.join(tools, n), body)
        for n, b in (("identity.json", json.dumps({"sha1": "f" * 40, "cn": "fleet test"})),
                     ("identity.keychain-db", "k"), ("keychain.pass", "p")):
            with open(os.path.join(idd, n), "w") as f:
                f.write(b)
        self.kc = os.path.join(idd, "identity.keychain-db")
        self.lists(self.SYSTEM, self.USER)
        self.env.update({
            "FLEET_NODE_CODESIGN": "1", "FLEET_NODE_CODESIGN_FORCE": "1", "FLEET_NODE_CODESIGN_ROOT": "1",
            "FLEET_NODE_CODESIGN_CODESIGN": os.path.join(tools, "codesign"),
            "FLEET_NODE_CODESIGN_SECURITY": os.path.join(tools, "security"),
            "FLEET_NODE_CODESIGN_OPENSSL": os.path.join(tools, "openssl"),
            "FAKE_KC": self.kcd,
        })
        self.n = 0

    def lists(self, system, user):
        for dom, ks in (("system", system), ("user", user)):
            with open(os.path.join(self.kcd, dom + ".list"), "w") as f:
                f.write("".join('    "%s"\n' % k for k in ks))
        self.was = {dom: self.raw(dom) for dom in ("system", "user")}

    def raw(self, dom):
        with open(os.path.join(self.kcd, dom + ".list"), "rb") as f:
            return f.read()

    def calls(self, kind, dom):
        try:
            with open(os.path.join(self.kcd, "calls")) as f:
                return [l for l in f.read().splitlines() if l.startswith("%s list-keychains -d %s" % (kind, dom))]
        except IOError:
            return []

    def signs(self):
        try:
            with open(os.path.join(self.kcd, "signs")) as f:
                return len(f.read().split())
        except IOError:
            return 0

    def target(self):
        self.n += 1
        t = os.path.join(self.d, "ccquota-%d" % self.n)
        with open(t, "w") as f:
            f.write("bytes %d\n" % self.n)
        return t

    def argv(self, t):
        return [sys.executable, os.path.join(BIN, "fleet_node_codesign.py"), "sign", t]

    def sign(self, **extra):
        t = self.target()
        r = subprocess.run(self.argv(t), env=dict(self.env, **extra), capture_output=True, text=True, timeout=60)
        with open(t) as f:
            return r, f.read().endswith("SIGNED\n")

    def unchanged(self, *doms):
        for dom in doms or ("system", "user"):
            self.assertEqual(self.raw(dom), self.was[dom], "the %s search list is not as it was" % dom)

    def test_daemon_signs_and_puts_the_system_list_back(self):
        r, signed = self.sign()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertTrue(signed)
        self.unchanged()
        w = self.calls("W", "system")
        self.assertEqual(len(w), 2, w)                      # ours added behind the others, then taken off
        self.assertTrue(w[0].endswith(" ".join(self.SYSTEM + [self.kc])), w)
        self.assertEqual(self.signs(), 2)                   # as before first, the system list second
        self.assertFalse([e for e in os.listdir(self.d) if ".sign-" in e], "a signing copy left")

    def test_root_shell_never_reads_the_system_list(self):
        # where the user list is enough (an interactive root shell, macOS 27): one try, as before
        r, signed = self.sign(FAKE_CS_FINDS="user")
        self.assertEqual((r.returncode, signed), (0, True), r.stdout + r.stderr)
        self.assertEqual(self.calls("R", "system") + self.calls("W", "system"), [])
        self.assertEqual(self.signs(), 1)
        self.unchanged()

    def test_other_failure_still_puts_the_system_list_back(self):
        r, signed = self.sign(FAKE_CS_BROKEN="found")
        self.assertEqual((r.returncode, signed), (1, False), r.stdout + r.stderr)
        self.assertIn("errSecInternalComponent", r.stderr)
        self.assertEqual(len(self.calls("W", "system")), 2)
        self.unchanged()
        # a failure that is not «no identity found» is not a reason to touch it at all
        os.remove(os.path.join(self.kcd, "calls"))
        r, signed = self.sign(FAKE_CS_BROKEN="first")
        self.assertEqual((r.returncode, signed), (1, False), r.stdout + r.stderr)
        self.assertEqual(self.calls("R", "system") + self.calls("W", "system"), [])
        self.unchanged()

    def test_entry_there_before_is_left(self):
        # an operator's own entry (the workaround by hand): found at the first try, never rewritten
        self.lists(self.SYSTEM[:1] + [self.kc] + self.SYSTEM[1:], self.USER)
        r, signed = self.sign()
        self.assertEqual((r.returncode, signed), (0, True), r.stdout + r.stderr)
        self.assertEqual(self.calls("W", "system"), [])
        self.unchanged()
        # there, and codesign still finds nothing: said so, nothing written, the entry stays
        self.lists([self.kc], self.USER)
        r, signed = self.sign(FAKE_CS_FINDS="nowhere")
        self.assertEqual((r.returncode, signed), (1, False), r.stdout + r.stderr)
        self.assertIn("no identity found", r.stderr)
        self.assertIn("on the system search list already", r.stderr)
        self.assertEqual(self.calls("W", "system"), [])
        self.unchanged()

    def test_entry_spelled_another_way_still_comes_off(self):
        # the list reads our entry back under another spelling (a /var/… that comes back as /private/var/…)
        open(os.path.join(self.kcd, "system.respell"), "w").close()
        r, signed = self.sign()
        self.assertEqual((r.returncode, signed), (0, True), r.stdout + r.stderr)
        self.assertEqual(len(self.calls("W", "system")), 2)
        self.unchanged()
        # and one there before under another path to the same file is known for ours: not added again
        self.lists(self.SYSTEM + [os.path.join(os.path.dirname(self.kc), ".", "identity.keychain-db")], self.USER)
        r, signed = self.sign(FAKE_CS_FINDS="nowhere")
        self.assertEqual((r.returncode, signed), (1, False), r.stdout + r.stderr)
        self.assertIn("on the system search list already", r.stderr)
        self.assertEqual(len(self.calls("W", "system")), 2)
        self.unchanged()

    def test_unreadable_or_empty_system_list_is_not_written(self):
        open(os.path.join(self.kcd, "system.unreadable"), "w").close()
        r, signed = self.sign()
        self.assertEqual((r.returncode, signed), (1, False), r.stdout + r.stderr)
        self.assertIn("no identity found", r.stderr)
        self.assertIn("not readable", r.stderr)
        self.assertEqual(self.calls("W", "system"), [])
        self.unchanged()
        # empty: `-s` with no keychain changes nothing, so it could not be put back
        os.remove(os.path.join(self.kcd, "system.unreadable"))
        self.lists([], self.USER)
        r, signed = self.sign()
        self.assertEqual((r.returncode, signed), (1, False), r.stdout + r.stderr)
        self.assertEqual(self.calls("W", "system"), [])
        self.unchanged()

    def test_unwritable_system_list_says_so(self):
        open(os.path.join(self.kcd, "system.readonly"), "w").close()
        r, signed = self.sign()
        self.assertEqual((r.returncode, signed), (1, False), r.stdout + r.stderr)
        self.assertIn("no identity found", r.stderr)
        self.assertIn("write permissions error", r.stderr)
        self.assertEqual(self.signs(), 1)                   # no second try without the entry
        self.unchanged()

    def test_not_root_never_touches_the_system_list(self):
        r, signed = self.sign(FLEET_NODE_CODESIGN_ROOT="0")
        self.assertEqual((r.returncode, signed), (1, False), r.stdout + r.stderr)
        self.assertIn("no identity found", r.stderr)
        self.assertEqual(self.calls("R", "system") + self.calls("W", "system"), [])
        self.assertEqual(self.signs(), 1)
        self.unchanged()

    def test_someone_elses_change_meanwhile_is_kept(self):
        # another program adds its keychain while ours is on the list: only ours comes off
        slow = os.path.join(self.d, "cs", "codesign-slow")
        other = "/Library/Keychains/Added Meanwhile.keychain"
        wx(slow, '#!/bin/sh\ncase "$*" in *--force*) grep -q codesign/identity "$FAKE_KC/system.list" && '
                 'printf \'    "%s"\\n\' "$FAKE_OTHER" >> "$FAKE_KC/system.list" ;; esac\n'
                 'exec "$FAKE_REAL" "$@"\n')
        r, signed = self.sign(FLEET_NODE_CODESIGN_CODESIGN=slow, FAKE_OTHER=other,
                              FAKE_REAL=self.env["FLEET_NODE_CODESIGN_CODESIGN"])
        self.assertEqual((r.returncode, signed), (0, True), r.stdout + r.stderr)
        self.assertEqual(self.raw("system").decode(), "".join('    "%s"\n' % k for k in self.SYSTEM + [other]))
        self.unchanged("user")

    def test_two_signers_take_turns(self):
        # the second waits for the first's list to be put back: it neither takes the first's
        # entry for one that was there before, nor loses it under a codesign still running
        a, b = self.target(), self.target()
        ps = [subprocess.Popen(self.argv(t), env=dict(self.env, FAKE_CS_SLOW=slow), stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, universal_newlines=True)
              for t, slow in ((a, "0.4"), (b, "1.2"))]
        self.procs += ps
        outs = [p.communicate(timeout=60) for p in ps]
        self.assertEqual([p.returncode for p in ps], [0, 0], outs)
        for t in (a, b):
            with open(t) as f:
                self.assertTrue(f.read().endswith("SIGNED\n"), t)
        self.assertEqual(len(self.calls("W", "system")), 4)  # each added its own and took it off
        self.unchanged("system")


class U_OneLine(Sandbox):
    """issue #4671: one release line — with no target pinned every platform
    follows the hub's /version `stable`; an older hub's client_version_macos is
    not read. And a machine only moves forward: a target older than what runs
    (a lower seq on stable's chain) is refused, never switched to."""

    def hub(self, body):
        Sandbox.hub(self, json.dumps(body).encode())

    def test_mac_follows_stable(self):
        self.install(V1)
        self.release(V2)
        self.hub({"stable": V2, "client_version_macos": V1})   # an older hub's Mac lane
        st = self.tick(FLEET_PLATFORM="darwin")
        self.assertEqual(st["target_seen"]["sha"], V2, st)
        self.assertEqual(st["phase"], "switched", st)

    def test_names_its_machine(self):
        # issue #4915: the hub hands a new stable to fleet.release_canary first —
        # the updater says which machine asks
        import socket
        self.install(V1)
        self.release(V2)
        self.hub({"stable": V2})
        self.tick(FLEET_PLATFORM="darwin")
        asked = [p for p in self.paths if p.startswith("/version")]
        self.assertTrue(asked, self.paths)
        self.assertIn("machine=" + socket.gethostname(), asked[0])

    def test_older_target_refused(self):
        self.install(V2, seq=5)
        self.release(V1, seq=4)
        self.hub({"stable": V1})   # stable rolled back on the hub
        st = self.tick(FLEET_PLATFORM="darwin")
        self.assertEqual(st["result"], "refused", st)
        self.assertIn("only moves forward", st["reason"])
        self.assertEqual(self.current(), V2)
        self.assertEqual(st["phase"], "idle", st)
        rows = [h for h in st["history"] if h["result"] == "refused"]
        st = self.tick(FLEET_PLATFORM="darwin")   # again: still refused, one history row per target
        self.assertEqual(st["result"], "refused", st)
        self.assertEqual(len([h for h in st["history"] if h["result"] == "refused"]), len(rows))
        self.assertEqual(self.cmd("status", "--check").returncode, 1)
        # a pin too, unless the operator's hatch says so
        st = self.tick(V1)
        self.assertEqual(st["result"], "refused", st)
        st = self.tick(V1, FLEET_NODE_UPDATE_BACKWARD="1")
        self.assertEqual(st["phase"], "switched", st)

    def test_newer_target_taken(self):
        self.install(V1, seq=4)
        self.release(V2, seq=5)
        self.hub({"stable": V2})
        st = self.tick(FLEET_PLATFORM="linux")
        self.assertEqual(st["phase"], "switched", st)
        self.assertNotIn("behind", st)


# Each BREAK-IT drill runs its cases here (flag → cases).
DRILLS = {
    # switch-no-session-save (issue #4670): nothing saved, no login entered
    "--drill-one-switch": ["J_OneSwitch.test_switch_no_session_save"],
    # admin-agent-gui-converted (issue #3508)
    "--drill-admin-agent-gui": ["Q_AdminAgent.test_converted_gui_agent_is_followed"],
    # codesign-identity-switch (issue #3433): the identity survives a version switch
    "--drill-codesign": ["T_Codesign"],
    # codesign-daemon-no-identity: signing from the launchd daemon on macOS 26
    "--drill-codesign-daemon": ["T2_CodesignDaemon"],
    # runtime-gc-admin-tree (issue #3248): moves with the machine, FAILs when gone
    "--drill-admin-tree": ["S_AdminTree"],
    # release-fetch-slow: the updater half
    "--drill-fetch": ["L_ResumableFetch"],
    # managed-login-install-stale: the doctor half
    "--drill-login-install": ["K_LoginInstall"],
    # pod-switch-keeps-sessions: a pod whose runtime is its updater sidecar's
    "--drill-pod-sidecar": ["V_PodSidecar"],
    # pod-image-stale-sidecar: the beat's image reading
    "--drill-pod-image": ["V_PodSidecar.test_image_behind"],
    "--drill-pod-relink": ["V_PodSidecar.test_follow_relinks_account"],
    "--drill-pod-mcp-pin": ["V_PodSidecar.test_image_soft_pins"],
}


if __name__ == "__main__":
    # the BREAK-IT drill (node-update-half) builds its fixtures with the same code
    if len(sys.argv) > 1 and sys.argv[1] == "--fake-ccquota":
        wx(sys.argv[2], FAKE_CCQUOTA)
        sys.exit(0)
    if len(sys.argv) > 1 and sys.argv[1] == "--make-release":
        kw = json.loads(sys.argv[4]) if len(sys.argv) > 4 else {}
        make_release(sys.argv[2], sys.argv[3], **kw)
        sys.exit(0)
    if len(sys.argv) > 1 and sys.argv[1] in DRILLS:
        unittest.main(argv=[sys.argv[0]] + DRILLS[sys.argv[1]], verbosity=1)
    import selftest_part  # SELFTEST_PART=K/N runs one slice of the cases (issue #2694)
    # each part's cases as two processes at once, a class's cases together (every
    # case its own sandbox; T_Codesign shares a keychain across its cases)
    selftest_part.fan_out(2, by_class=True)
    selftest_part.main()
