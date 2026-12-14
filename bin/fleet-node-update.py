#!/usr/bin/env python3
"""fleet-node-update.py — the machine's ONE updater (issue #2334, EPIC #2329 C6).

The machine daemon (fleet-node-supervisor.py, C3) runs `tick` as its `update`
task. One tick brings EVERY part of a managed machine to the release the hub
names — or leaves every part where it was:

  runtime    /Library/Application Support/claude-fleet/<sha>/ — the release tree
             the hub signed (C7, `ccquota release fetch --artifacts`, the pinned
             key in <state>/release.pub, the hub only — never GitHub)
  ccquota    <sha>/bin/ccquota — the release's ccquota-<os>-<arch> artifact; the
             node program (C5) runs it from `current`. On macOS it is re-signed at
             stage with the machine's ONE fixed identity (fleet_node_codesign.py,
             issue #3433) and the stage refused unless the signature checks; the
             admin agent runs its copy at <root>/agent/ccquota — a path and an
             identity no release changes, so a TCC grant survives the switch
  claude · codex · tmux
             the versions release.json pins, each the release's artifact,
             installed once into the root cache <root>/tools/<name>/<sha256>/ and
             linked from <sha>/tools/bin/<name>; every managed account's
             ~/.local/bin/{claude,codex} (and the vendor tmux) point at
             <root>/current/tools/bin/<name> — linked by a process demoted to
             that account, re-linked every tick, never over a regular file
             (save what Codex's own updater left at codex's place:
             codex_self_update — put back, logged; the doctor's account row
             says which)
  cache      the bootstrap cache's Claude Code (<root>/cache/claude/<ver>, what a
             NEW account installs from — fleet-bootstrap-cache.sh)
  credsep    the shared credential proxy's root-owned code copy (LIB,
             /Library/Application Support/claude-fleet/credsep) is refreshed from
             <current>/bin by `fleet-credsep.py machine refresh`, and the proxy
             restarts on it — launchd's, or the daemon's child (its `reload`)
             (issue #2435)
  logins     every managed login's ~/.claude/fleet IS the release (issue #4669,
             EPIC #4667 C2): one link, straight to <root>/current — the machine's
             one copy, read-only (#4668: a login's records are its
             $FLEET_CONF_DIR/logs) — so the switch and the rollback move every
             login with `current`; each login then runs that version's
             fleet-install-apply.sh --tree-from <root>/<old> --tree-to
             <root>/<new>, demoted (`point`) — only when the files that apply
             reads (the release's conf/home-inputs.list) hash differently from
             what the login was last applied with (issue #4670): a version
             that changes only the rest of bin/ enters no login. No login's
             sessions are saved or restored — they read ~/.claude/fleet, the
             new release, on their next hook; one that vanished is
             fleet-restore.sh --auto's. A tick puts back
             one that drifted (an own copy pointed at by hand). `account
             release` turns it back into an own copy (`release-install`). A
             client-shell mirror pinned to one version dir is re-pointed through
             its link
  supervisor the daemon itself: it runs from `current`, so it is the LAST step —
             the tick asks it to restart (<state>/update-restart.json) and
             launchd's KeepAlive starts the new one

Seated (#3670, EPIC #3500 C14): on a machine whose daemon runs as _fleetnode the
tick runs as that seat (the task table's "seat"), never as root. It fetches and
checks into <state>/staging/<sha>/ — no root cache, no signature: staged.json
names each tools/bin link's artifact — and asks the root core for the rest:
`switch` / `rollback` (the core copies staging, fills <root>/tools, re-verifies,
signs bin/ccquota with the machine identity), `update {step}` for the root half
(`root outside|credsep|prune`, below), `exec-as` for what runs as a login
(point, link-account, install-state). The hub's address is
<state>/hub-url (machine.env is root's). Seated with no core: nothing runs.

All of them hang off ONE link: `current` → <sha> moves by one rename(2), and
`.prev` names the version before. So a machine is never half old, half new.

A tick, in order (each a `result` in <state>/update.json, one log line):

  resume      a tick killed half way picks up where the state says:
              switching → finish the switch; switched → verify; rolling-back →
              finish the rollback. A staged dir without its `staged.json` mark
              is deleted and fetched again.
  target      FLEET_NODE_UPDATE_TARGET, else expected.json's `release` (C2's
              desired state), else the hub's /version `stable`. None → `unknown`.
  current     target == current → nothing to switch (account links and the
              cache are still checked — a Claude Code that updated itself is
              put back).
  skipped     target is the version the doctor rejected (`skip`) — retried
              once the cause the rollback named is gone (a signature failure a
              later signed fetch outlived), else after FLEET_NODE_UPDATE_SKIP_RETRY
              (21600 s; 0 = until the target moves), doubling with each rollback
              of the same release up to a week. No flapping (issue #2906).
  backoff     the last stage of this target failed less than
              FLEET_NODE_UPDATE_RETRY (3600) seconds ago.
  deferred    only when the person turned the EPIC hold on (issue #2934: off by
              default — FLEET_EPIC_HOLD_CAP_SECS 0). A switch never stops a
              running session (it keeps the release it started on) — only
              current/ and the daemons move — so a batch's members may span
              versions; /fleet-epic-run records the stable each member started on.
              With a cap N > 0: a running EPIC batch WITH WORK holds the machine
              (issue #2247's rule: fleet_epic_holding over every managed
              account's marks) for at most N seconds in total: ONE clock for
              the machine from its first deferral, whichever batches hold and
              however often stable moves (issue #2843); reaching the target
              clears it. Past the cap the tick goes on (`hold released` in the
              log, and a note on each holding batch's EPIC as its login).
  failed      staging failed (fetch, signature, a missing artifact, release.json
              invalid) — nothing switched; the staged dir is removed.
              A fetch is resumable (issue #2701): only the artifacts release.json
              pins for this machine, into <root>/.fetch/<sha256> (seeded from the
              tools cache and the current / previous release), each resumed from
              its .part, cut only after 30 s without a byte; progress lines in
              <state>/fetch.progress (`status` prints the last). A failed fetch
              that moved is NOT backed off — the next tick goes on from there.
  switched    staged → the doctor's FAIL rows on the OLD version kept as the
              baseline → `.prev` = old, `current` = new, cache + account links,
              the restart request. The NEXT tick (the new code, after
              FLEET_NODE_UPDATE_SETTLE seconds) runs the machine doctor:
  committed   no FAIL row the baseline did not have.
  rolled-back a new FAIL row → `current` = old, `.prev` = the rejected one,
              cache + links back, the restart request, `skip: <sha>`.

Usage:
  fleet-node-update.py tick                 one pass (what the daemon runs)
  fleet-node-update.py status [--json] [--check] [--keys]
                                            where it is, the release key fingerprints
                                            (pinned · the current release's signer;
                                            --keys or a signature failure: the hub's
                                            too) and an EPIC hold; --check: 0 settled
                                            · 1 a failure / rollback / stuck / a
                                            signature failure · 2 not set up
  fleet-node-update.py doctor               the machine doctor: PASS/WARN/FAIL rows,
                                            exit = the FAIL count (`fleet doctor --machine`)
  fleet-node-update.py codesign [status [--json] | ensure | check <file>]
                                            the machine's fixed signing identity (issue #3433):
                                            the requirement a TCC grant to <root>/agent/ccquota records
  fleet-node-update.py versions [--json]    one line: every part's version vs release.json;
                                            --json: the machine link's 版本与更新 (issue #2798)
  fleet-node-update.py check-release <file|->  validate a release.json (fleet-stable.sh move)
  fleet-node-update.py pinned-artifacts <file|-> [<os>-<arch>…]
                                            the artifact names it pins, one a line
                                            (default darwin-arm64; fleet-stable.sh gate 7)
  fleet-node-update.py root outside|credsep|prune
                                            (internal: the root core's `update {step}`, #3670 —
                                            the seated updater's root half; state in update-root.json)
  fleet-node-update.py install-state <root> [--at]
                                            (internal, AS the login through exec-as, #3670)
  fleet-node-update.py link-account <login> (internal: run demoted to <login>)
  fleet-node-update.py point <sha> [--from <sha>] [--no-apply]
                                            (internal, run AS the login: ~/.claude/fleet →
                                            <root>/current + apply, issue #4669)
  fleet-node-update.py release-copy         (internal, AS the login: an own copy again)
  fleet-node-update.py follow <login>       links + install onto the release now
                                            (`account adopt` runs it, issue #2714)
  fleet-node-update.py release-install <login>
                                            the login's install an own copy again
                                            (`account release` runs it, issue #2774)

Seams (sandbox tests, docs/dev/BREAK-IT.md `node-update-half`): the supervisor's
FLEET_NODE_STATE / FLEET_NODE_RUNTIME / FLEET_NODE_TEST / FLEET_NODE_PASSWD /
FLEET_NODE_USERS, plus
  FLEET_NODE_ROOT            the runtime root (default: FLEET_NODE_RUNTIME's dir)
  FLEET_NODE_CCQUOTA         the ccquota that fetches (default <current>/bin/ccquota, else PATH)
  FLEET_NODE_UPDATE_TARGET   the release to go to, instead of asking
  FLEET_NODE_UPDATE_SETTLE   seconds between the switch and the verify (30)
  FLEET_NODE_UPDATE_PLATFORM `<os>-<arch>` of the artifacts (default this machine's)
  FLEET_NODE_UPDATE_KEEP_SECS how long a retired version stays (3600) — never one in use:
                             current, .prev, the target, the daemon's, a login's live
                             tree or .prev, or one a running process names (#3100)
  FLEET_NODE_VERSIONS_WARN   the doctor's `versions` row WARNs past this many (8)
  FLEET_NODE_FETCH_TIMEOUT   seconds one tick's fetch may run (1500; 0 = no limit — the
                             installer's tick), a resumable fetch goes on next tick
  FLEET_NODE_UPDATE_LIB      the fleet-lib.sh the EPIC gate sources (default <current>/bin)
  FLEET_NODE_UPDATE_FOLLOW   0 = never move a login's install (default 1)
  FLEET_INSTALL_VERSIONS_KEEP_SECS  how long a version dir under ~/.claude/fleet.versions (a
                             copy moved aside) stays once the login points at current (604800)
"""
from __future__ import print_function

import base64
import fcntl
import hashlib
import importlib.util
import json
import os
import platform
import pwd
import re
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import time
from urllib.parse import quote
from urllib.request import urlopen

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from fleet_ps import rows as process_rows
try:
    import fleet_exec_region as er  # noqa: E402 — after HERE is on sys.path
except ImportError:  # a copy of this file alone (a sandbox, an older tree): nothing refused, as before
    class er(object):  # noqa: N801
        @staticmethod
        def refused_tools():
            return ()

        @staticmethod
        def refused(agent):
            return None

        @staticmethod
        def bare_agent(agent):
            return False
_spec = importlib.util.spec_from_file_location("fleet_node_supervisor", os.path.join(HERE, "fleet-node-supervisor.py"))
fns = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(fns)

# the machine's fixed signing identity (issue #3433); a copy of this file staged
# without its sibling (an older tree, a selftest's bin) signs nothing
codesign = None
if os.path.exists(os.path.join(HERE, "fleet_node_codesign.py")):
    _cspec = importlib.util.spec_from_file_location("fleet_node_codesign", os.path.join(HERE, "fleet_node_codesign.py"))
    codesign = importlib.util.module_from_spec(_cspec)
    _cspec.loader.exec_module(codesign)

# the admin seat's gate copies follow a switch this updater makes itself (#3696)
admin_seat = None
if os.path.exists(os.path.join(HERE, "fleet_admin_seat.py")):
    _aspec = importlib.util.spec_from_file_location("fleet_admin_seat", os.path.join(HERE, "fleet_admin_seat.py"))
    admin_seat = importlib.util.module_from_spec(_aspec)
    _aspec.loader.exec_module(admin_seat)

# the ONE trust rule for a release key (issue #3559): the doctor's key row asks
# it whether the pin vouches for the signer, as the stage's verify does (#4152)
rverify = None
if os.path.exists(os.path.join(HERE, "fleet-release-verify.py")):
    _vspec = importlib.util.spec_from_file_location("fleet_release_verify", os.path.join(HERE, "fleet-release-verify.py"))
    rverify = importlib.util.module_from_spec(_vspec)
    _vspec.loader.exec_module(rverify)

env = fns.env
env_num = fns.env_num
read_json = fns.read_json
write_json = fns.write_json
now = fns.now
iso = fns.iso

SHA_RE = re.compile(r"^[0-9a-f]{40}$")
VER_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9.+_-]{0,63}$")
ART_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._+{}-]{0,127}$")
TOOLS = ("claude", "codex", "tmux")
# where a managed account finds each pinned tool (what fleet_find_tool tries first)
ACCOUNT_LINKS = {
    "claude": ".local/bin/claude",
    "codex": ".local/bin/codex",
    "tmux": ".local/share/claude-fleet-vendor/bin/tmux",
}
HELPER_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
# Codex's own updater writes the account's ~/.local/bin/codex (and its
# codex-code-mode-host) itself — around release.json's pin. What it leaves there is
# its output, not the account's own install, so the link is put back: a symlink into
# ~/.codex/packages/standalone/ (openai/codex rust-v0.177.4 scripts/install/install.sh
# update_visible_command) or into ~/.local/share/codex/versions/, or a small
# `exec <one of those>/…/codex "$@"` wrapper. Anything else stays, said. The
# launchers turn the updater off (fleet-codex-posture.py no-self-update); this is the
# repair for a login it already reached.
SELF_UPDATE_DIRS = (".local/share/codex/versions", ".codex/packages/standalone")
SELF_UPDATE_TOOLS = ("codex", "codex-code-mode-host")
SELF_UPDATE_MAX = 4096
_WRAP_RE = re.compile(r'^exec\s+(["\']?)([^"\'\s]+)\1\s+"\$@"$')
CREDSEP_CODE = ("fleet-cred-proxy.py", "fleet-credsep-launch.py")   # what machine refresh copies to LIB
RELEASE_FILE = "release.json"
STAGED = ".release/staged.json"


# --------------------------------------------------------------- release.json ---
def check_release(spec):
    """The ONE validator of release.json: returns the normalised spec or raises
    ValueError. fleet-stable.sh move refuses a target whose tree fails it."""
    if not isinstance(spec, dict):
        raise ValueError("not a JSON object")
    if spec.get("schema") != 1:
        raise ValueError("schema must be 1")
    comps = spec.get("components")
    if not isinstance(comps, dict):
        raise ValueError("components: missing")
    unknown = set(spec) - {"schema", "components", "note", "client_reload"}
    if unknown:
        raise ValueError("unknown field(s): %s" % ", ".join(sorted(unknown)))
    # how a running client shell takes this release (issue #2737): hot = reloaded
    # in place (the default), restart = the person reopens it
    if spec.get("client_reload", "hot") not in ("hot", "restart"):
        raise ValueError("client_reload: hot or restart")
    out = {}
    for name in ("ccquota", "claude", "codex", "tmux", "supervisor"):
        c = comps.get(name)
        if not isinstance(c, dict):
            raise ValueError("components.%s: missing" % name)
        out[name] = c
    for name in set(comps) - set(out):
        raise ValueError("components.%s: unknown component" % name)
    if not ART_RE.match(str(out["ccquota"].get("artifact", ""))):
        raise ValueError("components.ccquota.artifact: a name like ccquota-{os}-{arch}")
    for name in TOOLS:
        c = out[name]
        if not VER_RE.match(str(c.get("version", ""))):
            raise ValueError("components.%s.version: missing or not a version" % name)
        if not ART_RE.match(str(c.get("artifact", ""))):
            raise ValueError("components.%s.artifact: a name like %s-{version}-{os}-{arch}" % (name, name))
        hp = c.get("helpers", {})
        if not isinstance(hp, dict):
            raise ValueError("components.%s.helpers: {name: artifact}" % name)
        for h, a in hp.items():
            if not HELPER_RE.match(str(h)) or h in TOOLS or h == "ccquota":
                raise ValueError("components.%s.helpers: %r is not a helper's file name" % (name, h))
            if not ART_RE.match(str(a)):
                raise ValueError("components.%s.helpers.%s: a name like %s-{version}-{os}-{arch}" % (name, h, h))
    if out["tmux"].get("lock") is not None and not str(out["tmux"]["lock"]).startswith("conf/"):
        raise ValueError("components.tmux.lock: a conf/ path")
    if out["supervisor"].get("script") != "bin/fleet-node-supervisor.py":
        raise ValueError("components.supervisor.script: bin/fleet-node-supervisor.py")
    return spec


DRILL_FAIL = "conf/drill-fail"   # the rollback drill's release (issue #2336)


def platform_id():
    p = env("FLEET_NODE_UPDATE_PLATFORM", "")
    if p:
        return p.split("-", 1)
    osn = platform.system().lower()
    m = platform.machine().lower()
    arch = {"x86_64": "amd64", "aarch64": "arm64"}.get(m, m)
    return [osn, arch]


def helpers(comps, tool):
    """[(file name, artifact template)] of the files <tool> needs beside it (issue
    #3017: codex runs every shell command through codex-code-mode-host, found
    next to the path codex was started from, never next to its link's target)."""
    return sorted((comps[tool].get("helpers") or {}).items())


def account_target(root, tool):
    """Where <login>'s ~/.local/bin/<tool> points: the release's binary — or, on a
    person's own pod that hands this agent a pass outside any session
    (fleet_exec_region.bare_agent: FLEET_EXEC_REGION=cn-codex, FLEET_POD_BARE_AGENTS),
    the release's bin/pod-agent/<tool> (bin/fleet-codex-bare.sh), so a shell whose
    PATH puts ~/.local/bin first (fleet-login-bootstrap.sh's ~/.zshrc line, issue
    #1191) reaches the shim as /usr/local/bin/<tool> does. A fleet session still
    runs the binary: fleet-codex.sh puts the release's tools/bin first. A Mac has
    no devnet file and the login's run carries no such variable: never there (and
    the hub refuses a pass to any machine that is not a person's own pod)."""
    cur = os.path.join(root, "current")
    shim = os.path.join(cur, "bin", "pod-agent", tool)
    if er.bare_agent(tool) and os.path.isfile(shim):
        return shim
    return os.path.join(cur, "tools", "bin", tool)


def account_helper(tool, name):
    """Where a managed account finds <tool>'s helper <name>: beside its link."""
    return os.path.join(os.path.dirname(ACCOUNT_LINKS[tool]), name)


def artifact_name(tmpl, version="", plat=None):
    osn, arch = plat or platform_id()
    return tmpl.replace("{version}", version).replace("{os}", osn).replace("{arch}", arch)


def pinned_artifacts(spec, plats):
    """Every artifact name release.json pins, expanded for each "<os>-<arch>"
    in plats — what the hub's CCQUOTA_FLEET_RELEASE_ARTIFACTS (and dist dir)
    must hold before stable moves (fleet-stable.sh gate 7, issue #2631)."""
    c = check_release(spec)["components"]
    out = []
    for p in plats:
        plat = p.split("-", 1)
        out.append(artifact_name(c["ccquota"]["artifact"], "", plat))
        for t in TOOLS:
            out.append(artifact_name(c[t]["artifact"], c[t]["version"], plat))
            out += [artifact_name(a, c[t]["version"], plat) for _, a in helpers(c, t)]
    return sorted(set(out))


def wanted(spec):
    """{component: version-or-''} as release.json declares it."""
    c = spec["components"]
    return {"ccquota": "", "claude": c["claude"]["version"], "codex": c["codex"]["version"],
            "tmux": c["tmux"]["version"]}


# --------------------------------------------------------------- paths ----------
def seated():
    """This updater runs as the node daemon's seat (_fleetnode, #3668) with the root
    core answering (#3670): it downloads and checks into <state>/staging/ and asks
    the core for everything root's. Seated with no core: nothing (tick refuses)."""
    return fns.seated_self()


class P(object):
    def __init__(self):
        self.sup = fns.Paths()
        self.state = self.sup.state
        self.seated = seated()
        self.root = env("FLEET_NODE_ROOT", os.path.dirname(self.sup.runtime.rstrip("/")))
        self.current = os.path.join(self.root, "current")
        self.prev = os.path.join(self.root, ".prev")
        self.tools = os.path.join(self.root, "tools")
        # the admin agent's ccquota at ONE path for every release (issue #3433):
        # a real file, the signed copy of current's, renamed over at each switch
        self.agent_cq = os.path.join(self.root, "agent", "ccquota")
        cache = env("FLEET_BOOTSTRAP_CACHE", os.path.join(self.root, "cache"))
        self.cache = None if cache == "off" else cache
        self.file = os.path.join(self.state, "update.json")
        self.request = os.path.join(self.state, "update-restart.json")
        self.pubkey = os.path.join(self.state, "release.pub")
        self.machine_env = os.path.join(self.state, "machine.env")
        self.lock = os.path.join(self.state, "locks", "update-self.lock")
        # a release fetch's artifacts, kept across ticks so a cut one resumes
        # (`ccquota release fetch --cache`, issue #2701); its progress lines
        self.fetch_cache = os.path.join(self.root, ".fetch")
        self.progress = os.path.join(self.state, "fetch.progress")
        self.log = os.path.join(self.sup.log, "update.log")
        # the root half's own record (#3670: `root <step>` run by the core), so the
        # seat's update.json and root's writes never overwrite each other
        self.root_file = os.path.join(self.state, "update-root.json")
        # where a seated updater stages (#3670): the core takes it from there
        self.staging = os.path.join(self.state, "staging")
        if self.seated:
            self.fetch_cache = os.path.join(self.staging, ".fetch")
            self.log = os.path.join(self.sup.log, "node", "update.log")

    def rel(self, sha):
        return os.path.join(self.root, sha)

    def stage_dir(self, sha):
        """Where <sha> is staged: <root>/<sha> as root, <state>/staging/<sha> seated."""
        return os.path.join(self.staging, sha) if self.seated else self.rel(sha)


def credsep_rec():
    """The shared credential proxy's record (fleet-credsep.py's .shared.json), or
    None: no shared proxy on this machine."""
    r = read_json(os.path.join(env("FLEET_CREDSEP_ROOT_BASE", "/var/db/fleet-cred"), ".shared.json"), None)
    return r if isinstance(r, dict) and r.get("shared") and r.get("lib") else None


def admin_agents():
    """[(login, meta.json path, meta)] of every ccquota agent the credential
    launcher starts as a system service (fleet-credsep.py's meta.json under
    FLEET_CREDSEP_ROOT_BASE): `<…>/ccquota agent …`, launchd-system or
    systemd-system. root's to read (0600); another reader sees none."""
    base = env("FLEET_CREDSEP_ROOT_BASE", "/var/db/fleet-cred")
    try:
        names = sorted(os.listdir(base))
    except OSError:
        return []
    out = []
    for login in names:
        mp = os.path.join(base, login, "meta.json")
        if login.startswith(".") or not os.path.isfile(mp):
            continue
        meta = read_json(mp, None)
        if not isinstance(meta, dict) or meta.get("login") != login:
            continue
        argv = meta.get("agent_argv")
        if not agent_unit(login, meta):
            continue
        if not (isinstance(argv, list) and len(argv) > 1 and all(isinstance(a, str) for a in argv)
                and os.path.isabs(argv[0]) and os.path.basename(argv[0]) == "ccquota" and argv[1] == "agent"):
            continue
        out.append((login, mp, meta))
    return out


def agent_unit(login, meta):
    """The system service that runs <login>'s agent NOW, as {kind, label}, or None.
    meta.json's `agent` is the service credsep found at install and keeps for
    `release` to put back — for a launchd-gui agent that is the LaunchAgent it
    booted out, while what runs is the LaunchDaemon it wrote in its place,
    com.ccquota.agent.<login> (fleet-credsep.py install). Read only the kind, a
    converted Mac admin (issue #3508) was never followed: it
    stayed on its own /usr/local/bin/ccquota, said no login_join, and the
    machine opened no login."""
    svc = meta.get("agent")
    if not isinstance(svc, dict):
        return None
    if svc.get("kind") in ("launchd-system", "systemd-system") and svc.get("label"):
        return {"kind": svc["kind"], "label": svc["label"]}
    if svc.get("kind") == "launchd-gui":
        label = "com.ccquota.agent.%s" % login
        if os.path.isfile(os.path.join(env("FLEET_CREDSEP_DAEMON_DIR", "/Library/LaunchDaemons"), label + ".plist")):
            return {"kind": "launchd-system", "label": label}
    return None


def link_sha(path):
    """The release sha a link names, or None."""
    try:
        t = os.readlink(path)
    except OSError:
        return None
    b = os.path.basename(t.rstrip("/"))
    return b if SHA_RE.match(b) else None


# -- what a login's apply reads, per release (issue #4670)
HOME_LIST = os.path.join("conf", "home-inputs.list")
FOLLOW_SECS = 1200   # one login's point + apply
_HOME_HASH = {}


def home_patterns(tree):
    """<tree>'s conf/home-inputs.list -> [pattern] (`dir/` or one path), or None:
    an older release says nothing, so every login is entered."""
    try:
        with open(os.path.join(tree, HOME_LIST)) as f:
            return [l.strip() for l in f if l.strip() and not l.lstrip().startswith("#")]
    except OSError:
        return None


def home_input(rel, pats):
    return any(rel.startswith(p) if p.endswith("/") else rel == p for p in pats)


def home_hash(tree):
    """sha256 over every home input of the release <tree> (path + bytes) — the
    same for two releases ⇒ a login applied with one needs nothing for the
    other. None: no list, or unreadable. A release never changes: kept per dir."""
    key = os.path.realpath(tree)
    if key in _HOME_HASH:
        return _HOME_HASH[key]
    pats, h = home_patterns(key), None
    if pats is not None:
        try:
            d = hashlib.sha256()
            for p in sorted(set(pats)):
                base = os.path.join(key, p.rstrip("/"))
                files = []
                if p.endswith("/"):
                    for dp, dns, fs in os.walk(base):
                        dns[:] = [n for n in dns if n not in ("__pycache__", ".git")]
                        files += [os.path.join(dp, n) for n in fs]
                elif os.path.lexists(base):
                    files = [base]
                for fp in sorted(files):
                    d.update(os.path.relpath(fp, key).encode() + b"\0")
                    if os.path.islink(fp):
                        d.update(b"link " + os.readlink(fp).encode())
                    else:
                        with open(fp, "rb") as f:
                            d.update(hashlib.sha256(f.read()).digest())
                    d.update(b"\0")
            h = d.hexdigest()
        except OSError:
            h = None
    _HOME_HASH[key] = h
    return h


def swap_link(path, target):
    """Point <path> at <target> with ONE rename(2) — never a moment without it."""
    tmp = "%s.tmp-%d" % (path, os.getpid())
    try:
        os.remove(tmp)
    except OSError:
        pass
    os.symlink(target, tmp)
    os.rename(tmp, path)


def install_bin(src, dst, h):
    """<src> → <dst> (0755, one rename) unless <dst> already holds digest <h>."""
    if os.path.exists(dst) and sha256_file(dst) == h:
        return
    shutil.copyfile(src, dst + ".tmp")
    os.chmod(dst + ".tmp", 0o755)
    os.rename(dst + ".tmp", dst)


def same_bytes(a, b):
    """Do <a> and <b> hold the same bytes? (never by mtime: two releases staged in
    one second carry equal-sized binaries with equal mtimes)"""
    try:
        if os.path.getsize(a) != os.path.getsize(b):
            return False
        with open(a, "rb") as fa, open(b, "rb") as fb:
            while True:
                x, y = fa.read(1 << 20), fb.read(1 << 20)
                if x != y:
                    return False
                if not x:
                    return True
    except OSError:
        return False


def identity(p):
    """The machine's fixed signing identity (issue #3433) — None where signing is off."""
    return codesign.Identity(p.state) if codesign and codesign.enabled() else None


def agent_ccquota(p):
    """The ccquota an admin agent runs: the stable copy when it holds current's
    bytes (issue #3433), else <current>/bin/ccquota (an updater from before)."""
    cq = os.path.join(p.current, "bin", "ccquota")
    return p.agent_cq if same_bytes(p.agent_cq, cq) else cq


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def hub_url(p):
    for line in _read_lines(p.machine_env):
        if line.startswith("CCQUOTA_HUB_URL="):
            return line.split("=", 1)[1].strip().strip('"\'')
    # machine.env is root 0600: the seat reads the address root copied out of it
    # (fleet-node-supervisor.py seat_layout, #3670) — an address, no secret
    for line in _read_lines(os.path.join(p.state, "hub-url"))[:1]:
        if line.strip():
            return line.strip()
    return env("FLEET_HUB_URL", "")


def _read_lines(path):
    try:
        with open(path) as f:
            return f.read().splitlines()
    except (IOError, OSError):
        return []


def _read_bytes(path):
    try:
        with open(path, "rb") as f:
            return f.read()
    except (IOError, OSError):
        return None


def ccquota_bin(p):
    c = env("FLEET_NODE_CCQUOTA", "")
    if c:
        return c
    c = os.path.join(p.current, "bin", "ccquota")
    if os.path.exists(c):
        return c
    return shutil.which("ccquota") or ""


SHA256_RE = re.compile(r"^[0-9a-f]{64}$")


def fetch_resumable(cq):
    """Does this ccquota resume a fetch (--cache/--pinned, issue #2701)? An older
    one takes the whole release in one go, as before."""
    rc, out, err = run([cq, "release", "fetch", "-h"], timeout=30)
    return "-pinned" in (out + "\n" + err) and "-cache" in (out + "\n" + err)


def dir_bytes(d):
    n = 0
    for e in os.listdir(d) if os.path.isdir(d) else []:
        try:
            n += os.path.getsize(os.path.join(d, e))
        except OSError:
            pass
    return n


def fetch_line(p, fresh=120):
    """The last progress line of a fetch still under way (its file written in
    the last <fresh> seconds), or ""."""
    try:
        if now() - os.path.getmtime(p.progress) > fresh:
            return ""
        with open(p.progress) as f:
            lines = [l.strip() for l in f if l.strip()]
        return lines[-1] if lines else ""
    except (OSError, IOError):
        return ""


def key_id(text):
    """The fingerprint ccquota's release.KeyID prints for an `ed25519 <base64>`
    line: sha256 of the raw key, 16 hex. None when it is not one."""
    try:
        raw = base64.b64decode(text.strip().split()[-1])
    except (ValueError, IndexError, TypeError):
        return None
    return hashlib.sha256(raw).hexdigest()[:16] if len(raw) == 32 else None


def key_ids(p, hub=False):
    """(pinned, the current release's signer, the hub's key) fingerprints — None
    each when unreadable. The hub is asked only when hub=True (a network read)."""
    try:
        pinned = key_id(open(p.pubkey).read())
    except (OSError, IOError):
        pinned = None
    signer = (read_json(os.path.join(p.current, ".release", "manifest.json"), {}) or {}).get("key") or None
    served = None
    url = hub_url(p) if hub else None
    if url:
        try:
            with urlopen(url.rstrip("/") + "/v1/fleet/release/key", timeout=5) as r:
                served = key_id(r.read(4096).decode("utf-8", "replace").splitlines()[0])
        except (OSError, ValueError, IndexError):
            served = None
    return pinned, signer, served


def signed_since(st, p=None):
    """When a fetch last passed its signature check: a stage that landed (the
    switch, a commit or a rollback of a staged release) or the current release's
    staged mark. 0 when nothing says so."""
    st = st or {}
    at = [st.get("switched_at") or 0]
    at += [h.get("at") or 0 for h in st.get("history") or [] if h.get("result") in ("committed", "rolled-back")]
    if p is not None:
        try:
            at.append(int(os.path.getmtime(os.path.join(p.current, STAGED))))
        except OSError:
            pass
    return max(at)


def sig_failure(st, p=None):
    """(target, reason) of a recorded fetch that failed its signature check, or
    None. A failure a later signed fetch outlived is past tense (issue #2906): an
    updater from before #2843 never cleared `failed` after a stage that landed, so
    one torn read stayed in update.json for hours and every new release's doctor
    called it a new FAIL."""
    since = signed_since(st, p)
    for t, f in sorted(((st or {}).get("failed") or {}).items()):
        if "signature" in (f.get("reason") or "") and (f.get("at") or 0) > since:
            return t, f
    return None


def skip_rows(reason):
    """The doctor rows a rollback reason names ("new FAIL: <row> <detail>; …")."""
    r = (reason or "").split("new FAIL: ", 1)
    return sorted(set(x.split()[0] for x in r[1].split("; ") if x.split())) if len(r) > 1 else []


def cause_gone(sk, st, p):
    """A rollback made only by the key row's signature failure, and that failure
    is no longer on record — past tense (issue #2906)."""
    rows = sk.get("rows") or skip_rows(sk.get("reason"))
    return rows == ["key"] and "signature check" in (sk.get("reason") or "") and sig_failure(st, p) is None


def skip_retry(sk, st, p):
    """None = try the rolled-back release again now; else when (an epoch). A
    rejected release is not skipped forever (issue #2906): it is retried once the
    cause the rollback named is gone, else after FLEET_NODE_UPDATE_SKIP_RETRY
    (21600 s), doubling with each rollback of the same release up to a week — so
    a broken one does not flap, and a transient FAIL does not pin the machine
    until stable moves again. 0 = never (the pre-#2906 rule)."""
    if cause_gone(sk, st, p):
        return None
    base = env_num("FLEET_NODE_UPDATE_SKIP_RETRY", 21600)
    if base <= 0:
        return -1
    at = int((sk.get("at") or 0) + min(base * 2 ** max(int(sk.get("tries") or 1) - 1, 0), 604800))
    return None if now() >= at else at


def vouched(p):
    """True when the pinned key vouches for the current release's signer through
    its manifest's key_chain, no revocation naming it — the stage's own rule
    (fleet-release-verify.py signer_of, issue #3559). A pinned offline root and a
    release signed by the train's key is the normal case, not a FAIL (#4152)."""
    if rverify is None:
        return False
    m = read_json(os.path.join(p.current, ".release", "manifest.json"), {}) or {}
    try:
        anchor = rverify._pubkey(p.pubkey)
        signer, _ = rverify.signer_of(anchor, m, known=rverify.load_revoked(p.pubkey + ".revoked")[0])
    except (OSError, ValueError, TypeError, AttributeError, KeyError):
        return False
    return signer is not None


def key_row(p, st):
    """The release key (issue #2843): FAIL when the pinned key is not the one the
    current release is signed with, or when the last fetch failed its signature
    check — the hub's key said beside it, so a changed key and a torn read
    (manifest and signature from two builds) tell apart. A doctor row, not only
    an update.log backoff."""
    sf = sig_failure(st, p)
    pinned, signer, served = key_ids(p, hub=bool(sf))
    if not pinned:   # WARN: the next stage refuses with the same words; the rollback gate stays out of it
        return ("WARN", "key", "no pinned release key at %s — `sudo fleet node install` pins it" % p.pubkey)
    if signer and signer != pinned and not vouched(p):
        return ("FAIL", "key", "pinned %s, but the current release is signed by %s" % (pinned, signer))
    if sf:
        t, f = sf
        torn = served == pinned
        why = ("the hub serves the same key — a torn read (manifest and signature from two builds); "
               "the next fetch retries" if served == pinned else
               "the hub now serves %s — the hub's key changed; re-pin: sudo fleet node install --release-key <file>"
               % served if served else "the hub's key could not be read")
        # a torn read is the hub's passing state, not this machine's: WARN, so
        # it never rolls a release back (issue #2906); a changed key stays FAIL
        return ("WARN" if torn else "FAIL", "key", "%s failed its signature check %s against pinned %s: %s"
                % (t[:12], iso(f.get("at")), pinned, why))
    if signer and signer != pinned:
        return ("PASS", "key", "pinned %s · current release signed by %s, which it vouches for" % (pinned, signer))
    return ("PASS", "key", "pinned %s · current release signed by %s" % (pinned, signer or "?"))


def hold_cap():
    """FLEET_EPIC_HOLD_CAP_SECS: 0 (the default, issue #2934) = no EPIC hold at
    all; N > 0 = a batch with work holds the machine at most N seconds."""
    return max(0, env_num("FLEET_EPIC_HOLD_CAP_SECS", 0))


def hold_row(p, st):
    """An EPIC hold under way (issue #2843), said with what it is for."""
    h = (st or {}).get("hold") or {}
    cap = hold_cap()
    if not cap or (st or {}).get("result") != "deferred" or not h.get("since"):
        return None
    return ("WARN", "install", "EPIC batches hold the machine on %s, not %s, since %s (%dm of %dm, one clock for "
            "the machine) — a switch would not stop a running session (it keeps the release it started on); "
            "the hold only keeps a batch's new workers on the version its others run"
            % ((link_sha(p.current) or "?")[:12], (h.get("target") or "?")[:12], iso(h["since"]),
               (now() - h["since"]) // 60, cap // 60))


def run(cmd, timeout=600, **kw):
    try:
        r = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           universal_newlines=True, timeout=timeout, **kw)
        return r.returncode, (r.stdout or "").strip(), (r.stderr or "").strip()
    except (OSError, subprocess.SubprocessError) as e:
        return 127, "", str(e)


# --------------------------------------------------------------- the state ------
ROOT_KEYS = ("admin_agents", "helpers", "retired")


def read_nofollow(path):
    """A JSON file whose last component is never a link (root reading what the
    seat writes, #3670): <state>/update.json is root's own link into the seat's
    dir, followed once; whatever the seat put there is opened O_NOFOLLOW."""
    if os.path.islink(path):
        path = os.path.join(os.path.dirname(path), os.readlink(path))
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return None
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return None
        with os.fdopen(fd) as f:
            fd = None
            return json.loads(f.read(1 << 20))
    except (OSError, ValueError):
        return None
    finally:
        if fd is not None:
            os.close(fd)


class Updater(object):
    def __init__(self, p, root=False):
        self.p = p
        # root=True: `root <step>`, the core's (#3670) — the seat's state read, only
        # ROOT_KEYS kept, in update-root.json
        self.root = root
        self.seated = p.seated and not root
        if root:
            self.st = read_nofollow(p.file) or {}
            mine = read_json(p.root_file, {}) or {}
            for k in ROOT_KEYS:
                self.st[k] = mine.get(k) if isinstance(mine.get(k), dict) else {}
        else:
            self.st = read_json(p.file, {}) or {}
        self.st.setdefault("phase", "idle")
        self.st.setdefault("skip", {})
        self.st.setdefault("failed", {})
        self.st.setdefault("retired", {})
        self.st.setdefault("history", [])
        self.follow_held = False

    def save(self):
        if self.root:
            write_json(self.p.root_file, {k: self.st.get(k) or {} for k in ROOT_KEYS})
            return
        if not os.path.isdir(self.p.state):
            os.makedirs(self.p.state)
        write_json(self.p.file, self.st)

    def log(self, msg):
        line = "%s %s" % (iso(now()), msg)
        print(line)
        try:
            os.makedirs(os.path.dirname(self.p.log), exist_ok=True)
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
        self.st["history"] = (self.st["history"] + [{"at": now(), "result": result, "from": frm,
                                                      "to": to, "reason": reason}])[-20:]

    # -- target
    def target(self):
        t = env("FLEET_NODE_UPDATE_TARGET", "")
        if t:
            return t, "FLEET_NODE_UPDATE_TARGET"
        ex = read_json(self.p.sup.expected, None)
        if isinstance(ex, dict) and SHA_RE.match(str(ex.get("release") or "")):
            return ex["release"], "expected.json"
        hub = hub_url(self.p)
        if not hub:
            return None, "no hub (machine.env has no CCQUOTA_HUB_URL)"
        # which machine asks (issue #4915): with fleet.release_canary set the hub
        # hands a new stable to the canary first, the rest once it passed
        host = socket.gethostname() or ""
        q = ("?machine=" + quote(host, safe="")) if host else ""
        rc, out, err = run(["/usr/bin/curl", "-fsS", "--max-time", "20", hub.rstrip("/") + "/version" + q], timeout=30)
        try:
            v = json.loads(out) if rc == 0 else {}
        except ValueError:
            v = {}
        v = v if isinstance(v, dict) else {}
        # one release line (issue #4671): every platform takes stable — an older
        # hub's client_version_macos is not read
        s = v.get("stable")
        if isinstance(s, str) and SHA_RE.match(s):
            return s, "hub stable"
        return None, "the hub named no stable (%s)" % (err or out or "rc %d" % rc)[:120]

    # -- the EPIC gate (#2062 / #2247) — OFF unless FLEET_EPIC_HOLD_CAP_SECS > 0
    # (issue #2934: the person's call — a switch stops no session, so holding a
    # machine behind stable bought too little). On: any managed account's batch
    # with work holds. The clock is the MACHINE's (issue #2843): `hold.since` is the first tick
    # any batch deferred the machine, and only reaching the target clears it
    # (`current`, or a switch). A new stable or another batch taking over the
    # hold does not restart it — with 3-7 batches running in parallel and stable
    # moving every hour or two, a clock keyed on the target never reached the cap
    # (mac-d 2026-10-10: two stables behind, deferred every 5 minutes).
    # What the hold buys is small: a switch never stops a running session (it
    # keeps the release it started on); it only moves `current/` and the
    # daemons, so new workers of a batch start on the version its others run.
    def epic_hold(self, target):
        if not hold_cap():   # off by default (issue #2934): a new stable switches at once
            self.st.pop("hold", None)
            return None
        lib = env("FLEET_NODE_UPDATE_LIB", os.path.join(self.p.current, "bin", "fleet-lib.sh"))
        if not os.path.exists(lib):
            return None
        held, marks = [], []
        for login, why in fns.managed_accounts(self.p.sup).items():
            ident = fns.account_ident(login)
            if why or ident is None:
                continue
            conf = os.path.join(ident[2], ".config", "claude-fleet")
            rc, out, _ = run(["/bin/bash", "-c", '. "$1" >/dev/null 2>&1 || exit 2; fleet_epic_holding', "x", lib],
                             timeout=30, env=dict(os.environ, FLEET_CONF_DIR=conf, HOME=ident[2]))
            if rc == 0:
                held.append("%s: %s" % (login, (out.splitlines() or ["?"])[0][:120]))
                for line in out.splitlines():
                    f = line.split("\t")
                    if len(f) >= 2 and f[0] == "active":
                        marks.append((login, ident, f[1]))
        if not held:
            return None
        h = self.st.get("hold") or {}
        if not h.get("since"):
            h = {"since": now()}
        h["target"] = target
        self.st["hold"] = h
        cap = hold_cap()
        if now() - h["since"] > cap:
            if h.get("released") != target:
                h["released"] = target
                self.log("hold released — EPIC batches have held this machine since %s, more than %ds (one clock "
                         "for the machine, #2843); switching to %s. Running sessions keep the release "
                         "they started on; only current/ and the daemons move, so new workers start on %s: %s"
                         % (iso(h["since"]), int(cap), target[:12], target[:12], "; ".join(held)))
                self.note_release(marks, target, now() - h["since"], cap)
            return None
        return "%s (held %dm of %dm, since %s)" % ("; ".join(held), (now() - h["since"]) // 60, cap // 60,
                                                 iso(h["since"]))

    def note_release(self, marks, target, held, cap):
        """One record-only note on each holding batch's EPIC, posted AS the login
        whose mark it is through FLEET_EPIC_HOLD_NOTE_CMD, so the driver learns
        the floor moved. No command (the default since issue #4898 — the fleet
        writes no GitHub comment) ⇒ the log line is the record. A note that
        cannot be posted is logged; the release stands either way."""
        cur = link_sha(self.p.current) or "?"
        seen = set()
        for login, ident, mark in marks:
            try:
                kv = dict(l.split(": ", 1) for l in open(mark).read().splitlines() if ": " in l)
            except OSError:
                continue
            n, repo = kv.get("epic", ""), kv.get("repo", "")
            if not n.isdigit() or "/" not in repo or (repo, n) in seen:
                continue
            seen.add((repo, n))
            body = ("⏱ 整机更新放行：EPIC 批次已连续挡住 **%s** 的整机更新 %d 分钟（封顶 %d 分钟，按机器计，"
                    "`FLEET_EPIC_HOLD_CAP_SECS`，#2843），%s 起切换 `%s` → `%s`。\n\n"
                    "在跑的会话不受影响（各自留在起步时的版本上）；只换 `current/` 和守护，"
                    "本批之后新开的 worker 在新版本上起。"
                    % (socket.gethostname().split(".")[0], held // 60, cap // 60, iso(now()), cur[:12], target[:12]))
            uid, gid, home = ident
            if self.seated:
                # posted AS the login, which the seat cannot be (#3670): logged only
                self.log("hold note on %s#%s: not posted — the seated updater does not run as %s" % (repo, n, login))
                continue
            cmd = env("FLEET_EPIC_HOLD_NOTE_CMD", "")
            if not cmd:
                self.log("hold released on %s#%s (no note command: logged only, #4898)" % (repo, n))
                continue
            try:
                # root's own TMPDIR is not the login's to read
                fd, bf = tempfile.mkstemp(prefix="fleet-hold-note.", dir="/tmp" if os.geteuid() == 0 else None)
                with os.fdopen(fd, "w") as f:
                    f.write(body + "\n")
                os.chmod(bf, 0o644)
            except OSError as e:
                self.log("hold note: no temp file (%s) — no comment on %s#%s" % (e, repo, n))
                continue
            kw = {}
            if os.geteuid() == 0 and uid != 0:
                kw = fns.demote_kw(login, uid, gid, home)
            rc, out, err = run(cmd.split() + [n, "--repo", repo, "--note", "--from", "fleet", "--body-file", bf],
                               timeout=60, env={"HOME": home, "USER": login, "LOGNAME": login, "LANG": "en_US.UTF-8",
                                                "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
                                                "FLEET_CONF_DIR": os.path.join(home, ".config", "claude-fleet")},
                               **kw)
            try:
                os.remove(bf)
            except OSError:
                pass
            self.log("hold note on %s#%s as %s: %s" % (repo, n, login, "posted" if rc == 0 else
                     "rc %d %s — released anyway" % (rc, ((err or out).splitlines() or [""])[-1][:120])))

    def fetch(self, sha, d):
        """`ccquota release fetch` <sha> into <d> (a dir that does not exist yet),
        or StageError (.resumable: a cut fetch that left bytes to resume)."""
        cq = ccquota_bin(self.p)
        hub = hub_url(self.p)
        if not cq:
            raise StageError("no ccquota to fetch with")
        if not hub:
            raise StageError("no hub URL (machine.env)")
        if not os.path.exists(self.p.pubkey):
            raise StageError("no pinned release key (%s) — `fleet node install` pins it" % self.p.pubkey)
        os.makedirs(self.p.root, exist_ok=True)
        pin = self.fetch_pin()
        cmd = [cq, "release", "fetch", "--hub", hub, "--pubkey", pin, "--artifacts"]
        resumable = fetch_resumable(cq)
        if resumable:
            # only what release.json pins for this machine, resumed from the cache
            # (seeded with what the machine already has), no whole-fetch deadline
            os.makedirs(self.p.fetch_cache, exist_ok=True)
            self.seed_fetch_cache()
            with open(self.p.progress, "w"):
                pass
            cmd += ["--pinned", "--platform", "-".join(platform_id()), "--cache", self.p.fetch_cache,
                    "--progress", self.p.progress]
        before = dir_bytes(self.p.fetch_cache)
        tmo = env_num("FLEET_NODE_FETCH_TIMEOUT", 1500)
        rc, out, err = run(cmd + [sha, d], timeout=tmo if tmo > 0 else None)
        if rc != 0:
            shutil.rmtree(d, ignore_errors=True)
            e = StageError("fetch: %s" % (err or out or "rc %d" % rc).splitlines()[-1][:200])
            e.resumable = resumable and dir_bytes(self.p.fetch_cache) > before
            raise e
        if resumable:
            # every artifact now lives (hard-linked) in the release itself
            shutil.rmtree(self.p.fetch_cache, ignore_errors=True)
        if pin != self.p.pubkey:
            for n in ("", ".revoked"):
                if _read_bytes(pin + n) != _read_bytes(self.p.pubkey + n):
                    self.log("the release's chain moves the trust anchor (%s) — the root core keeps it at "
                             "the switch; the seat never writes it" % ("re-pin" if not n else "revoked ids"))

    def fetch_pin(self):
        """The pin ccquota checks against. Root: the anchor itself (a verified chain
        re-pins it / grows <pin>.revoked in place). Seated (#3835): a fresh private
        copy under staging — `_fleetnode` never writes the machine's trust anchor
        (BREAK-IT `seat-repin`); the core keeps what the release taught, as root, at
        the switch, after re-checking it with the anchor itself."""
        if not self.seated:
            return self.p.pubkey
        d = os.path.join(self.p.staging, ".pin")
        shutil.rmtree(d, ignore_errors=True)
        os.makedirs(d)
        pin = os.path.join(d, "release.pub")
        for n in ("", ".revoked"):
            if os.path.exists(self.p.pubkey + n):
                shutil.copyfile(self.p.pubkey + n, pin + n)
        return pin

    # -- staging: fetch, check, install the pinned tools; `staged.json` = whole
    def stage(self, sha):
        d = self.p.stage_dir(sha)
        if self.seated:
            have = os.path.join(self.p.rel(sha), STAGED)
            if os.path.exists(have):
                # already root's (a release rolled back from, the previous one):
                # the core re-checks it there, nothing is staged again
                return read_json(have, {})
            os.makedirs(self.p.staging, exist_ok=True)
            self.prune_staging(keep=sha)
        mark = os.path.join(d, STAGED)
        if os.path.exists(mark):
            return read_json(mark, {})
        if os.path.lexists(d):
            self.log("staged dir %s has no %s — a stage was cut short; fetching again" % (sha[:12], STAGED))
            shutil.rmtree(d, ignore_errors=True)
        shutil.rmtree(d + ".partial", ignore_errors=True)
        self.fetch(sha, d)
        try:
            try:
                spec = check_release(read_json(os.path.join(d, RELEASE_FILE), None))
            except ValueError as e:
                raise StageError("release.json: %s" % e)
            man = read_json(os.path.join(d, ".release", "manifest.json"), {}) or {}
            if man.get("sha") != sha:
                raise StageError("the fetched manifest is %s, not %s" % (man.get("sha"), sha))
            arts = {a["name"]: a for a in man.get("artifacts") or []}
            comps = spec["components"]
            got = {"release": sha}
            # ccquota: inside the release, so `current` carries it
            name = artifact_name(comps["ccquota"]["artifact"])
            src = self.art(d, arts, name)
            dst = os.path.join(d, "bin", "ccquota")
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            shutil.copyfile(src, dst + ".tmp")
            os.chmod(dst + ".tmp", 0o755)
            os.rename(dst + ".tmp", dst)
            got["ccquota"] = arts[name]["sha256"]
            # seated (#3670): the core signs it at the switch, with root's identity
            sig = None if self.seated else self.sign_ccquota(dst)
            if sig:
                got["codesign"] = sig
            # claude / codex / tmux: the root cache, content-addressed; the release links it
            bind = os.path.join(d, "tools", "bin")
            os.makedirs(bind, exist_ok=True)
            for tool in TOOLS:
                name = artifact_name(comps[tool]["artifact"], comps[tool]["version"])
                src = self.art(d, arts, name)
                h = arts[name]["sha256"]
                tdir = os.path.join(self.p.tools, tool, h)
                tbin = os.path.join(tdir, tool)
                if self.seated:
                    # the root cache is root's: the core fills it at the switch from
                    # the verified artifacts this map names (#3670)
                    want = got.setdefault("tools", {})
                    want["%s/%s/%s" % (tool, h, tool)] = name
                    swap_link(os.path.join(bind, tool), tbin)
                    for hname, htmpl in helpers(comps, tool):
                        hart = artifact_name(htmpl, comps[tool]["version"])
                        self.art(d, arts, hart)
                        want["%s/%s/%s" % (tool, h, hname)] = hart
                        swap_link(os.path.join(bind, hname), os.path.join(tdir, hname))
                    got[tool] = comps[tool]["version"]
                    continue
                if not (os.path.exists(tbin) and sha256_file(tbin) == h):
                    os.makedirs(tdir, exist_ok=True)
                    shutil.copyfile(src, tbin + ".tmp")
                    os.chmod(tbin + ".tmp", 0o755)
                    os.rename(tbin + ".tmp", tbin)
                swap_link(os.path.join(bind, tool), tbin)
                for hname, htmpl in helpers(comps, tool):
                    hart = artifact_name(htmpl, comps[tool]["version"])
                    install_bin(self.art(d, arts, hart), os.path.join(tdir, hname), arts[hart]["sha256"])
                    swap_link(os.path.join(bind, hname), os.path.join(tdir, hname))
                got[tool] = comps[tool]["version"]
            # root's bytecode, before current can point here (#3318): a login cannot
            # write it beside root's modules. Seated, the core makes it at the switch.
            c = getattr(fns, "core", None)
            if not self.seated and c is not None and hasattr(c, "compile_release"):
                why = c.compile_release(d)
                if why:
                    self.log("bytecode %s: %s" % (sha[:12], why))
            got["at"] = now()
            write_json(mark, got)
            return got
        except StageError:
            shutil.rmtree(d, ignore_errors=True)
            raise
        except (OSError, KeyError) as e:
            shutil.rmtree(d, ignore_errors=True)
            raise StageError("stage: %s" % e)

    # -- the machine's fixed signing identity (issue #3433)
    def release_seq(self, sha):
        """the release's place on stable's chain (its manifest's seq), or 0 when
        it does not say — staged, or the runtime's own copy."""
        for d in (self.p.rel(sha), self.p.stage_dir(sha)):
            m = read_json(os.path.join(d, ".release", "manifest.json"), None)
            if isinstance(m, dict) and m.get("sha") == sha:
                try:
                    return max(0, int(m.get("seq") or 0))
                except (TypeError, ValueError):
                    return 0
        return 0

    def backward(self, target, cur, src):
        """only forward (issue #4671): a target older than what runs here — a
        stable rolled back on the hub, a stale pin — is refused (one history row
        per target, the state says `refused`), never switched to. Its seal (the
        manifest's seq on stable's chain) says which is older; a release that
        names none, or is not on disk yet, is not judged. A failed switch's own
        rollback to .prev is not this road. FLEET_NODE_UPDATE_BACKWARD=1 is the
        operator's hatch. None = go on."""
        tseq, cseq = self.release_seq(target), (self.release_seq(cur) if cur else 0)
        if not (tseq and cseq and tseq < cseq) or env("FLEET_NODE_UPDATE_BACKWARD", "") == "1":
            return None
        why = "%s (#%d, %s) is older than the running %s (#%d) — a machine only moves forward" % (
            target[:12], tseq, src, cur[:12], cseq)
        if self.st.get("behind") != target:
            self.st["behind"] = target
            self.record("refused", cur, target, why)
        return self.end("refused", why, current=cur)

    def sign_ccquota(self, path):
        """Sign a staged ccquota with the machine's ONE identity and check it —
        so the TCC grant a person gave the admin agent survives the switch. The
        identity is made on the first stage that needs it. -> its sha1, or None
        (signing off / no identity can be made: staged ad-hoc as before, the
        doctor's `codesign` row says why). A signature that does not satisfy the
        identity's requirement refuses the stage — nothing switches."""
        ident = identity(self.p)
        if not ident:
            return None
        try:
            info = ident.ensure()
        except (codesign.CodesignError, OSError) as e:
            self.st["codesign"] = {"at": now(), "error": str(e)[:300]}
            self.log("codesign: no identity — %s; ccquota staged ad-hoc (its TCC grant will not survive)" % e)
            return None
        self.st.pop("codesign", None)
        try:
            ident.sign(path, info)
        except (codesign.CodesignError, OSError) as e:
            raise StageError("codesign: %s" % e)
        return info["sha1"]

    def sync_agent_ccquota(self):
        """<root>/agent/ccquota := <current>/bin/ccquota, byte for byte, signed
        (issue #3433). A current staged before #3433 (ad-hoc) is signed in place
        first. The path never changes, so a grant keyed on path + requirement
        holds across releases. -> notes."""
        cq = os.path.join(self.p.current, "bin", "ccquota")
        if not os.path.isfile(cq):
            return []
        notes = []
        ident = identity(self.p)
        if ident and ident.info() and not ident.satisfies(cq)[0]:
            try:
                ident.sign(cq)
                self.log("codesign: signed %s (staged before #3433)" % os.path.realpath(cq))
            except (codesign.CodesignError, OSError) as e:
                notes.append("codesign: %s: %s" % (cq, e))
        if same_bytes(self.p.agent_cq, cq):
            return notes
        try:
            d = os.path.dirname(self.p.agent_cq)
            os.makedirs(d, exist_ok=True)
            os.chmod(d, 0o755)
            shutil.copy2(cq, self.p.agent_cq + ".tmp")
            os.chmod(self.p.agent_cq + ".tmp", 0o755)
            os.rename(self.p.agent_cq + ".tmp", self.p.agent_cq)
            self.log("agent ccquota: %s ← %s" % (self.p.agent_cq, os.path.realpath(cq)))
        except OSError as e:
            notes.append("agent ccquota: %s" % e)
        return notes

    def seed_fetch_cache(self):
        """Put what this machine already holds into the fetch cache under its
        sha256 — the tools cache, the current and previous release's artifacts —
        so a release that pins the same bytes downloads none of them again."""
        have = {}
        for tool in TOOLS:
            td = os.path.join(self.p.tools, tool)
            for h in os.listdir(td) if os.path.isdir(td) else []:
                have.setdefault(h, os.path.join(td, h, tool))
        for rel in (self.p.current, self.p.prev):
            man = read_json(os.path.join(rel, ".release", "manifest.json"), {}) or {}
            for a in man.get("artifacts") or []:
                if isinstance(a, dict) and SHA256_RE.match(str(a.get("sha256", ""))) and "/" not in str(a.get("name")):
                    have.setdefault(a["sha256"], os.path.join(rel, ".release", "artifacts", str(a["name"])))
        for h, src in sorted(have.items()):
            dst = os.path.join(self.p.fetch_cache, h)
            if not SHA256_RE.match(h) or os.path.exists(dst) or not os.path.isfile(src):
                continue
            try:
                os.link(src, dst)   # ccquota re-checks the digest before it uses one
            except OSError:
                pass

    def art(self, d, arts, name):
        if name not in arts:
            raise StageError("the release ships no %s (put it in the hub's CCQUOTA_FLEET_RELEASE_ARTIFACTS)" % name)
        src = os.path.join(d, ".release", "artifacts", name)
        if not os.path.exists(src) or sha256_file(src) != arts[name]["sha256"]:
            raise StageError("%s: digest does not match the signed manifest" % name)
        return src

    # -- the seated updater's root half (#3670): one step, asked of the core
    def root_step(self, step):
        r = core_ask("update", {"step": step}, timeout=1000)
        if not r.get("ok"):
            return ["root %s: the root core said %s" % (step, r.get("why") or r.get("error") or r)]
        notes = [l[5:] for l in (r.get("out") or "").splitlines() if l.startswith("NOTE ")]
        if r.get("rc", 0) not in (0,):
            notes.append("root %s: rc %s %s" % (step, r.get("rc"), ((r.get("out") or "").strip().splitlines()
                                                                     or [""])[-1][:160]))
        return notes

    def prune_staging(self, keep=None):
        """The seat's staging: anything but <keep> (the release being staged) and
        the fetch cache goes — a refused switch's evidence stays one stage long."""
        if not os.path.isdir(self.p.staging):
            return
        for e in os.listdir(self.p.staging):
            if e != keep and e != ".fetch":
                shutil.rmtree(os.path.join(self.p.staging, e), ignore_errors=True)

    # -- the parts outside `current`: the bootstrap cache + account links
    def sync_outside(self):
        if self.seated:
            return self.root_step("outside")
        notes = self.ensure_helpers()
        spec = read_json(os.path.join(self.p.current, RELEASE_FILE), None)
        try:
            spec = check_release(spec)
        except ValueError:
            return ["no valid release.json under current"]
        cl = os.path.join(self.p.current, "tools", "bin", "claude")
        ver = spec["components"]["claude"]["version"]
        if self.p.cache and os.path.exists(cl):
            try:
                cd = os.path.join(self.p.cache, "claude")
                vd = os.path.join(cd, ver)
                vb = os.path.join(vd, "claude")
                if not (os.path.exists(vb) and sha256_file(vb) == sha256_file(cl)):
                    os.makedirs(vd, exist_ok=True)
                    shutil.copyfile(cl, vb + ".tmp")
                    os.chmod(vb + ".tmp", 0o755)
                    os.rename(vb + ".tmp", vb)
                if _read_lines(os.path.join(cd, "current"))[:1] != [ver]:
                    with open(os.path.join(cd, "current.tmp"), "w") as f:
                        f.write(ver + "\n")
                    os.chmod(os.path.join(cd, "current.tmp"), 0o644)
                    os.rename(os.path.join(cd, "current.tmp"), os.path.join(cd, "current"))
                for o in os.listdir(cd):
                    if o not in (ver, "current") and os.path.isdir(os.path.join(cd, o)):
                        shutil.rmtree(os.path.join(cd, o), ignore_errors=True)
                for dd in (self.p.cache, cd, vd):
                    os.chmod(dd, 0o755)
            except OSError as e:
                notes.append("cache: %s" % e)
        return notes + self.sync_agent_ccquota() + self.link_accounts() + self.follow_admin_agents()

    # -- an admin login's own ccquota agent follows the release (issue #3034)
    def follow_admin_agents(self):
        """Every login NOT taken over whose ccquota agent the credential
        launcher starts (an admin — never adopted, #2842 — whose agent is the
        machine's admin node and opens every new login) runs the release's
        ccquota: its credsep meta.json's agent_argv[0] → <root>/agent/ccquota, the
        signed copy of <current>/bin/ccquota at a path no release changes (issue
        #3433 — its TCC grant survives the switch; <current>/bin/ccquota when
        there is no copy) (root's file; nothing in the login's home is written), and the agent is
        kickstarted whenever the release under it moved — the switch, the
        rollback, the first tick that re-pointed it. Before this it ran its own
        ~/.local/bin/ccquota, which no release touched (mac-a prod-e715029:
        it never said login_join, so no login was ever opened there). -> notes."""
        cur = link_sha(self.p.current)
        cq = agent_ccquota(self.p)
        if not cur or not os.access(cq, os.X_OK):
            return []
        managed = fns.managed_accounts(self.p.sup)
        # an old admin agent handed over to the seat (#3725) is in the attic: not followed
        handed = fns.handed_over(self.p.sup) if hasattr(fns, "handed_over") else {}
        rec = self.st.setdefault("admin_agents", {})
        notes, seen = [], set()
        for login, mp, meta in admin_agents():
            if login in managed or login in handed:
                continue
            seen.add(login)
            argv = list(meta["agent_argv"])
            r = rec.get(login) or {}
            if argv[0] != cq:
                was = argv[0]
                argv[0] = cq
                meta["agent_argv"] = argv
                try:
                    st = os.stat(mp)
                    tmp = "%s.tmp-%d" % (mp, os.getpid())
                    with open(tmp, "w") as f:
                        f.write(json.dumps(meta, indent=1))
                    os.chmod(tmp, st.st_mode & 0o7777)
                    if os.geteuid() == 0:
                        os.chown(tmp, st.st_uid, st.st_gid)
                    os.rename(tmp, mp)
                except OSError as e:
                    notes.append("admin agent %s: cannot re-point %s: %s" % (login, mp, e))
                    continue
                self.log("admin agent %s: %s → %s" % (login, was, cq))
                r = {}
            if r.get("sha") == cur:
                continue
            svc = agent_unit(login, meta)
            if svc["kind"] == "launchd-system":
                rc = fns.launchctl("kickstart", "-k", "system/%s" % svc["label"])
            else:
                rc = fns.systemctl("restart", svc["label"])
            self.log("admin agent %s: restarted onto %s · rc %d" % (login, cur[:12], rc))
            if rc == 0:
                rec[login] = {"sha": cur, "at": now()}
            else:
                rec[login] = {"sha": None, "at": now(), "rc": rc}
                notes.append("admin agent %s: restart %s rc %d" % (login, svc["label"], rc))
        notes += self.follow_seat_agent(rec, cur, seen)
        for login in [x for x in rec if x not in seen]:
            rec.pop(login, None)
        return notes

    def follow_seat_agent(self, rec, cur, seen):
        """The admin seat's own agent (issue #3724): com.claude-fleet.admin-agent
        (fleet-admin-agent.service) runs <root>/agent/ccquota — a path no release
        changes — so following the release is only its restart once per release,
        kept under the unit's name beside the logins'. No unit ⇒ nothing. -> notes."""
        if admin_seat is None:
            return []
        try:
            unit = admin_seat.unit_path()
        except Exception:  # noqa: BLE001 — an older module: no seat agent
            return []
        if not os.path.isfile(unit):
            return []
        key = admin_seat.AGENT_LABEL if admin_seat.MAC else admin_seat.AGENT_UNIT
        seen.add(key)
        if (rec.get(key) or {}).get("sha") == cur:
            return []
        if admin_seat.MAC:
            rc = fns.launchctl("kickstart", "-k", "system/%s" % key)
        else:
            rc = fns.systemctl("restart", key)
        self.log("admin seat agent: restarted onto %s · rc %d" % (cur[:12], rc))
        if rc == 0:
            rec[key] = {"sha": cur, "at": now()}
            return []
        rec[key] = {"sha": None, "at": now(), "rc": rc}
        return ["admin seat agent: restart %s rc %d" % (key, rc)]

    def ensure_helpers(self):
        """A helper release.json pins that current/tools/bin lacks is put there
        (issue #3017) — a release staged by an updater from before helpers
        (it read only each tool's own artifact) is completed on the next tick:
        from the release's own artifacts when its fetch brought the helper, else
        fetched again (the cache seeded, so only what is missing travels), at
        most once per FLEET_NODE_UPDATE_RETRY. -> notes."""
        cur = link_sha(self.p.current)
        try:
            comps = check_release(read_json(os.path.join(self.p.current, RELEASE_FILE), None))["components"]
        except ValueError:
            return []
        bind = os.path.join(self.p.current, "tools", "bin")
        todo = [(t, h, artifact_name(a, comps[t]["version"])) for t in TOOLS for h, a in helpers(comps, t)
                if not os.path.exists(os.path.join(bind, h))]
        if not cur or not todo:
            self.st.pop("helpers", None)
            return []
        base = self.p.rel(cur)
        arts = {a.get("name"): a for a in (read_json(os.path.join(base, ".release", "manifest.json"), {}) or {})
                .get("artifacts") or [] if isinstance(a, dict)}
        tmp = None
        if not all(n in arts and os.path.exists(os.path.join(base, ".release", "artifacts", n)) for _, _, n in todo):
            if self.root:
                # root reads nothing from the hub under the core (#3670): a release
                # staged without its helpers is completed by its next stage
                return ["helpers: %s missing under %s — not fetched as root" % (", ".join(h for _, h, _ in todo), cur[:12])]
            t = self.st.get("helpers") or {}
            if t.get("sha") == cur and now() - (t.get("at") or 0) < env_num("FLEET_NODE_UPDATE_RETRY", 3600):
                return ["helpers: %s missing under %s (%s)" % (", ".join(h for _, h, _ in todo), cur[:12], t.get("said", ""))]
            self.st["helpers"] = {"sha": cur, "at": now(), "said": "fetching"}
            tmp = os.path.join(self.p.root, ".helpers-%s" % cur[:12])
            shutil.rmtree(tmp, ignore_errors=True)
        try:
            if tmp:
                self.fetch(cur, tmp)
                man = read_json(os.path.join(tmp, ".release", "manifest.json"), {}) or {}
                if man.get("sha") != cur:
                    raise StageError("the fetched manifest is %s, not %s" % (man.get("sha"), cur))
                base, arts = tmp, {a["name"]: a for a in man.get("artifacts") or []}
            for tool, h, n in todo:
                src = self.art(base, arts, n)
                tdir = os.path.dirname(os.path.realpath(os.path.join(bind, tool)))
                install_bin(src, os.path.join(tdir, h), arts[n]["sha256"])
                swap_link(os.path.join(bind, h), os.path.join(tdir, h))
                self.log("helper %s put beside %s in %s" % (h, tool, cur[:12]))
            self.st.pop("helpers", None)
            return []
        except (StageError, OSError, KeyError) as e:
            self.st["helpers"] = {"sha": cur, "at": now(), "said": str(e)[:200]}
            self.log("helpers: %s" % e)
            return ["helpers: %s" % e]
        finally:
            if tmp:
                shutil.rmtree(tmp, ignore_errors=True)

    def link_accounts(self, only=None):
        notes = []
        for login, why in fns.managed_accounts(self.p.sup).items():
            ident = fns.account_ident(login)
            if (only and login != only) or why or ident is None:
                continue
            uid, gid, home = ident
            if uid != 0 and self.seated:
                rc, out, err = as_login(login, ["link-account", login], timeout=60, root=self.p.root)
                if rc != 0:
                    notes.append("%s: %s" % (login, (err or out)[:120]))
                elif out.strip():
                    self.log("%s: %s" % (login, out.strip()[:300]))
                continue
            if uid == 0 or (os.geteuid() != 0 and uid != os.geteuid()):
                notes.append("%s: needs root to link" % login)
                continue
            rc, out, err = run([sys.executable, "-I", os.path.abspath(__file__), "link-account", login],
                               timeout=60, **fns.demote_kw(login, uid, gid, home),
                               env={"HOME": home, "USER": login, "LOGNAME": login, "PATH": "/usr/bin:/bin",
                                    "FLEET_NODE_ROOT": self.p.root})
            if rc != 0:
                notes.append("%s: %s" % (login, (err or out)[:120]))
            elif out.strip():
                self.log("%s: %s" % (login, out.strip()[:300]))
        return notes

    # -- every managed login's ~/.claude/fleet IS the release (issues #2714, #4669)
    def follow_installs(self, only=None, sha=None, force=False, frm=None):
        """A managed login's ~/.claude/fleet that is not a link to <root>/current
        gets `point <sha>` run for it, demoted (its HOME / TMPDIR /
        FLEET_CONF_DIR): one rename of its link, then that version's apply
        --tree-from/--tree-to (issue #4669). A login that points there already moved
        with `current`; the switch and the rollback (force) run its apply from
        <frm> only when the release's home inputs hash differently from what it
        was last applied with (`applied`, issue #4670) — else it is not entered
        at all. A tick at the release puts back one that drifted (a
        login pointed by hand at an own old copy — BREAK-IT
        managed-login-own-copy), unless an EPIC batch with work holds it (only
        with the hold turned on, #2934). One that did not move is tried again on
        the same release only after FLEET_NODE_UPDATE_RETRY. -> notes."""
        self.follow_held = False
        sha = sha or link_sha(self.p.current)
        if not sha or env_num("FLEET_NODE_UPDATE_FOLLOW", 1) == 0 or not os.path.isdir(self.p.rel(sha)):
            return []
        tried = self.st.setdefault("follow", {})
        applied = self.st.setdefault("applied", {})
        want = home_hash(self.p.rel(sha))
        notes, todo = [], []
        managed = fns.managed_accounts(self.p.sup)
        # root consented to a login's developer mode (issue #2779, `account dev`):
        # its ~/.claude/fleet points at its own checkout and is left there
        devs = set(l for l, a in fns.accounts_read(self.p.sup).items() if (a or {}).get("dev"))
        # a login NOT taken over whose ~/.claude/fleet stands on this root (an
        # admin bootstrapped from the runtime — issue #3248) moves with the
        # machine too: nothing else does (its install-sync answers off), and its
        # node agent exec's this release's bin/. Its own copy is never touched.
        cands = sorted(managed.items()) + [(l, None) for l, _, _, _ in linked_logins(self.p.root)
                                           if l not in managed]
        for login, why in cands:
            ident = fns.account_ident(login)
            if (only and login != only) or why or ident is None:
                continue
            if login in devs:
                tried.pop(login, None)
                continue
            uid, gid, home = ident
            path = os.path.join(home, ".claude", "fleet")
            if uid == 0:
                continue
            ist = self.install_state(login, ident, path)
            if ist is None:
                continue
            if not ist["exists"]:
                tried.pop(login, None)
                continue
            t = tried.get(login) or {}
            failed = t.get("to") == sha
            if ist.get("pointed") and not failed and not force:
                tried.pop(login, None)
                continue
            if ist.get("pointed") and not failed and want:
                # what it was last applied with — before #4670 every switch applied
                # it, so with no record that is the release it comes from
                last = applied[login] if login in applied else (home_hash(self.p.rel(frm)) if frm else None)
                if last == want:
                    applied[login] = want
                    continue
            if not (only or force) and failed and now() - (t.get("at") or 0) < env_num("FLEET_NODE_UPDATE_RETRY", 3600):
                notes.append("install %s: not on %s (%s)" % (login, sha[:12], t.get("said", "")))
                continue
            todo.append((login, ident, path))
        if todo and not (only or force):
            hold = self.epic_hold(sha)
            if hold:
                self.follow_held = True
                return notes + ["install %s: not pointed at %s yet — an EPIC batch with work: %s"
                                % (", ".join(t[0] for t in todo), sha[:12], hold)]
        for login, ident, path in todo:
            was = (self.install_state(login, ident, path, at=True) or {}).get("at")
            t0 = now()
            rc, out, err = as_login(login, ["point", sha] + (["--from", frm] if frm else []),
                                    timeout=FOLLOW_SECS, root=self.p.root)
            said = ((out + "\n" + err).strip().splitlines() or ["rc %d" % rc])[-1][:200]
            ok = rc == 0 and bool((self.install_state(login, ident, path) or {}).get("pointed"))
            self.log("install %s: %s → %s · rc %d · %s (%ds)" % (login, (was or "unreadable")[:12],
                                                                sha[:12] if ok else "not pointed", rc, said,
                                                                int(now() - t0)))
            applied[login] = want if ok else None
            self.save()     # a switch killed after this login is not entered twice
            if ok:
                tried.pop(login, None)
            else:
                tried[login] = {"at": now(), "to": sha, "rc": rc, "said": said}
                notes.append("install %s: not on %s (rc %d %s)" % (login, sha[:12], rc, said))
        return notes

    def install_state(self, login, ident, path, at=False):
        """{exists, linked, pointed, at} of a login's ~/.claude/fleet — read here
        when this process may (root, the login itself, a home it can read), else
        asked of the login through the core (`install-state`, exec-as — the seat
        reads no one's home, #3670). None: neither."""
        uid = ident[0]
        mine = os.geteuid() == 0 or uid == os.geteuid()
        if mine or not self.seated:
            if not mine:
                return None
            return install_state(login, ident, path, self.p.root, at=at)
        rc, out, err = as_login(login, ["install-state", self.p.root] + (["--at"] if at else []), timeout=60,
                                root=self.p.root)
        try:
            r = json.loads(out.strip().splitlines()[-1]) if rc == 0 else None
        except (ValueError, IndexError):
            r = None
        if not isinstance(r, dict):
            self.log("install %s: its state could not be read (rc %d %s)" % (login, rc, (err or out).strip()[-120:]))
            return None
        return r

    def linked_releases(self):
        """The releases a login stands on (any login, #3248): `current` for one
        that points there (issue #4669). A tree it keeps a while for the
        sessions started from it holds nothing by itself — a running process
        that names it is process_releases' (issue #3100)."""
        used = set()
        for login in sorted(set(fns.managed_accounts(self.p.sup)) | set(local_logins())):
            ident = fns.account_ident(login)
            if ident is None:
                continue
            try:
                sha = linked_sha(os.path.join(ident[2], ".claude", "fleet"), self.p.root)
            except OSError:
                sha = None
            if sha:
                used.add(sha)
        return used

    # -- credsep's code copy follows `current` (issue #2435, EPIC #2329 共同约定 3)
    def sync_credsep(self):
        """`<current>/bin/fleet-credsep.py machine refresh`: LIB's copy = this
        release's, and the proxy restarted on it when the bytes moved. -> notes."""
        if self.seated:
            return self.root_step("credsep")
        cs = os.path.join(self.p.current, "bin", "fleet-credsep.py")
        if not credsep_rec() or not os.path.exists(cs):
            return []
        rc, out, err = run([sys.executable, "-I", cs, "machine", "refresh"], timeout=180)
        if rc == 3:
            return []
        last = ([l for l in out.splitlines() if l.startswith("shared:")] or [""])[-1]
        if rc != 0:
            return ["credsep: machine refresh rc %d %s" % (rc, (err or out).strip()[-160:])]
        if last and not last.startswith("shared: current"):
            self.log("credsep: %s" % last)
        return self.sync_pool(cs)

    def sync_pool(self, cs):
        """`machine pool-sync` (issue #2850): the shared pool against the hub's
        manifest — pull, drop, warn — every round. rc 3 = no shared proxy / no
        hub: nothing. -> notes."""
        rc, out, err = run([sys.executable, "-I", cs, "machine", "pool-sync"], timeout=180)
        if rc == 3:
            return []
        for l in out.splitlines():
            if l.startswith("WARN pool:") or " pulled " in l or " dropped " in l or l.startswith("pool: note"):
                self.log("credsep: %s" % l)
        if rc != 0:
            return ["credsep: pool-sync rc %d %s" % (rc, (err or out).strip()[-160:])]
        return []

    # -- the switch, the verify, the rollback
    def request_restart(self, sha):
        write_json(self.p.request, {"to": sha, "at": now()})

    def switch(self):
        frm, to = self.st.get("from"), self.st["to"]
        if core_answers():
            # the root core re-checks the signature with its own key and moves the
            # links itself (#3555); a refusal leaves current where it is
            r = core_ask("switch", {"sha": to})
            if not r.get("ok") and link_sha(self.p.current) != to:
                why = "the root core refused the switch: %s" % (r.get("why") or r.get("error") or r)
                self.st["failed"] = {to: {"at": now(), "reason": why}}
                self.st.update(phase="idle")
                self.record("failed", frm, to, why)
                self.end("failed", "%s: %s" % (to[:12], why), current=frm)
                return
        else:
            if frm and os.path.isdir(self.p.rel(frm)):
                swap_link(self.p.prev, self.p.rel(frm))
            swap_link(self.p.current, self.p.rel(to))
            self.place_admin_gate(to)
        # every managed login moves WITH the machine: its install is a link to
        # `current` (issue #4669); its sessions stay as they are, and a login is
        # entered only when what its apply reads changed (issue #4670)
        notes = self.sync_outside() + self.sync_credsep() + self.follow_installs(sha=to, force=True, frm=frm)
        self.st.update(phase="switched", switched_at=now(), notes=notes)
        if frm:
            self.st["retired"][frm] = now()
        self.st["retired"].pop(to, None)
        self.save()
        self.log("switched %s → %s%s" % ((frm or "none")[:12], to[:12], (" · " + "; ".join(notes)) if notes else ""))
        self.request_restart(to)

    def place_admin_gate(self, sha):
        """With no root core the switch is this (root) updater's, so the admin seat's
        gate copies follow it here (#3696) — the core's switch does it otherwise."""
        if admin_seat is None or os.geteuid() != 0:
            return
        try:
            for n in admin_seat.place(self.p.rel(sha), self.p.state, self.p.root):
                self.log(n)
        except OSError as e:
            self.log("admin gate: %s" % e)

    def rollback(self, why):
        frm, to = self.st.get("from"), self.st["to"]
        if core_answers() and link_sha(self.p.current) != frm:
            r = core_ask("rollback", {})
            if not r.get("ok") and link_sha(self.p.current) != frm:
                # still on the rejected release: the state says rolling-back, the
                # next tick asks again (a refused rollback is the core's log line)
                self.st.update(phase="rolling-back", rollback_reason=why)
                self.save()
                self.log("rollback to %s: the root core said %s — retried next tick" % (
                    frm[:12], r.get("why") or r.get("error") or r))
                return 1
        else:
            swap_link(self.p.current, self.p.rel(frm))
            swap_link(self.p.prev, self.p.rel(to))
            self.place_admin_gate(frm)
        self.sync_outside()
        self.sync_credsep()
        self.follow_installs(sha=frm, force=True, frm=to)     # the logins go back with it
        prev = self.st["skip"].get(to) or {}
        self.st["skip"] = {to: {"at": now(), "reason": why, "rows": self.st.pop("rollback_rows", None) or skip_rows(why),
                                "tries": int(prev.get("tries") or 1) + 1 if prev else 1}}
        self.st["retired"][to] = now()
        self.st["retired"].pop(frm, None)
        self.record("rolled-back", frm, to, why)
        self.st.update(phase="idle")
        self.end("rolled-back", "%s → back to %s: %s" % (to[:12], frm[:12], why), current=frm)
        self.request_restart(frm)
        return 0

    def verify(self):
        t0 = self.st.get("switched_at") or 0
        settle = env_num("FLEET_NODE_UPDATE_SETTLE", 30)
        if now() - t0 < settle:
            return self.end("switched", "verifying %s after %ds" % (self.st["to"][:12], int(settle)))
        # a switch made by an updater from before #2435 left the copy behind:
        # refresh before judging, or this version's own credsep row rolls it back
        self.sync_credsep()
        rows = doctor_rows(self.p)
        fails = sorted(set(r[1] for r in rows if r[0] == "FAIL"))
        new = [f for f in fails if f not in (self.st.get("baseline") or [])]
        if new and self.st.get("from"):
            detail = "; ".join("%s %s" % (r[1], r[2]) for r in rows if r[0] == "FAIL" and r[1] in new)
            self.st["phase"] = "rolling-back"
            self.st["rollback_reason"] = "new FAIL: %s" % detail
            self.st["rollback_rows"] = new
            self.save()
            return self.rollback(self.st["rollback_reason"])
        self.record("committed", self.st.get("from"), self.st["to"], "; ".join(new))
        self.st.update(phase="idle", current=self.st["to"])
        # a login the switch could not move: once more, now the release stands
        self.follow_installs()
        self.prune()
        return self.end("committed", "%s%s" % (self.st["to"][:12],
                                              (" (no previous version to go back to; FAIL: %s)" % ", ".join(new)) if new else ""))

    def keep_set(self):
        """{sha: why} — the releases prune never takes (issue #3100): `current`,
        `.prev`, a switch under way, the daemon's own, every managed login's live
        tree and its .prev, and any a running process names by path."""
        keep = {}
        for sha, why in ((link_sha(self.p.current), "current"), (link_sha(self.p.prev), ".prev"),
                         (self.st.get("to") if self.st.get("phase") != "idle" else None, "switching"),
                         (self.st.get("from") if self.st.get("phase") != "idle" else None, "switching"),
                         ((self.st.get("target_seen") or {}).get("sha"), "target"),
                         (((read_json(self.p.sup.state_file, {}) or {}).get("supervisor") or {}).get("runtime"),
                          "daemon")):
            if sha:
                keep.setdefault(sha, why)
        for sha in self.linked_releases():
            keep.setdefault(sha, "login")
        used = process_releases(self.p.root)
        if used is None:
            return None     # who stands on what is unknown: prune takes nothing
        for sha in used:
            keep.setdefault(sha, "process")
        return keep

    def prune(self):
        """Every tick: a release no one stands on (keep_set) goes once it has
        been retired FLEET_NODE_UPDATE_KEEP_SECS (1 h). A version dir the record
        never named (staged, skipped, from an older updater) starts its clock
        now — so the root holds a bounded handful, never a week of releases."""
        if self.seated:
            # the release last asked for stays: switching, or the evidence of a refusal
            self.prune_staging(keep=self.st.get("to"))
            for n in self.root_step("prune"):
                self.log("prune: %s" % n)
            return []
        if not os.path.isdir(self.p.root):
            return []
        keep = self.keep_set()
        if keep is None:
            # an unreadable process snapshot (fleet_ps busy / cold / failed) is not
            # «no session uses a release»: a running session's release dir was
            # pruned that way and every shell command in it exited 127
            self.log("prune: process snapshot unreadable — nothing removed this tick")
            return []
        ttl = env_num("FLEET_NODE_UPDATE_KEEP_SECS", 3600)
        gone = []
        for e in sorted(os.listdir(self.p.root)):
            if SHA_RE.match(e) and len(e) == 40 and os.path.isdir(self.p.rel(e)) \
                    and not os.path.islink(self.p.rel(e)) and e not in keep:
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
            if os.path.isdir(self.p.rel(sha)):
                continue    # half gone (a file root cannot drop): the next tick again
            del self.st["retired"][sha]
            gone.append(sha)
            self.log("removed retired version %s" % sha[:12])
        self.prune_tools()
        return gone

    def prune_tools(self):
        used = set()
        for e in os.listdir(self.p.root) if os.path.isdir(self.p.root) else []:
            bd = os.path.join(self.p.root, e, "tools", "bin")
            if SHA_RE.match(e) and os.path.isdir(bd):
                for t in os.listdir(bd):
                    try:
                        used.add(os.path.realpath(os.path.join(bd, t)))
                    except OSError:
                        pass
        for tool in TOOLS:
            td = os.path.join(self.p.tools, tool)
            for h in os.listdir(td) if os.path.isdir(td) else []:
                if os.path.join(os.path.realpath(td), h, tool) not in used:
                    shutil.rmtree(os.path.join(td, h), ignore_errors=True)

    # -- one tick
    def tick(self):
        rc = self._tick()
        # every tick at rest, not only after a switch (issue #3100: a week of
        # releases at ~20 a day was 56 dirs, 18 GB on mac-e)
        if self.st.get("phase") == "idle" and env("FLEET_NODE_UPDATE_OWNER", "hub") not in ("image", "sidecar"):
            try:
                self.prune()
                self.save()
            except OSError as e:
                self.log("prune: %s" % e)
        return rc

    def _tick(self):
        # Image ownership wins BEFORE recovering any persisted partial switch.
        if env("FLEET_NODE_UPDATE_OWNER", "hub") == "image":
            print("image-managed: runtime updates belong to Kubernetes (its pod is rolled onto a new image; "
                  "`fleet doctor --machine` says when it is behind stable)")
            return 0
        if env("FLEET_NODE_UPDATE_OWNER", "hub") == "sidecar":
            print("sidecar-managed: runtime updates belong to the pod's updater sidecar (bin/fleet-pod-update.py, "
                  "its own container; `fleet doctor --machine` reads its state)")
            return 0
        ph = self.st["phase"]
        if ph == "switching":
            self.log("resuming a switch to %s cut short" % self.st["to"][:12])
            self.switch()
            return 0
        if ph == "switched":
            return self.verify()
        if ph == "rolling-back":
            self.log("resuming a rollback of %s cut short" % self.st["to"][:12])
            self.rollback(self.st.get("rollback_reason") or "resumed")
            return 0
        cur = link_sha(self.p.current)
        target, src = self.target()
        if not target:
            return self.end("unknown", src, current=cur)
        if not SHA_RE.match(target):
            return self.end("unknown", "%s is not a commit sha (%s)" % (target, src), current=cur)
        # when this machine first saw this target: `fleet doctor --installs` says
        # how long an install has been behind it (issue #2934)
        if (self.st.get("target_seen") or {}).get("sha") != target:
            self.st["target_seen"] = {"sha": target, "at": now()}
        if target == cur:
            self.st.pop("behind", None)
            notes = self.sync_outside() + self.sync_credsep() + self.follow_installs()
            if not self.follow_held:
                self.st.pop("hold", None)
            self.st["failed"] = {}
            return self.end("current", "%s (%s)%s" % (cur[:12], src, (" · " + "; ".join(notes)) if notes else ""),
                            current=cur, notes=notes)
        if target in self.st["skip"]:
            sk = self.st["skip"][target]
            again = skip_retry(sk, self.st, self.p)
            if again is not None:
                return self.end("skipped", "%s was rolled back: %s · retried %s" % (
                    target[:12], sk.get("reason", ""), "when its cause is gone" if again < 0 else "at " + iso(again)),
                    current=cur)
            self.log("retrying %s, rolled back %s: %s" % (target[:12], iso(sk.get("at")),
                                                          "its cause is gone" if cause_gone(sk, self.st, self.p)
                                                          else "the skip ran out"))
        f = self.st["failed"].get(target) or {}
        if f and now() - f.get("at", 0) < env_num("FLEET_NODE_UPDATE_RETRY", 3600):
            return self.end("backoff", "%s failed %s: %s" % (target[:12], iso(f["at"]), f.get("reason", "")), current=cur)
        back = self.backward(target, cur, src)   # already on disk (a .prev): no fetch
        if back is not None:
            return back
        hold = self.epic_hold(target)
        if hold:
            return self.end("deferred", "an EPIC batch with work: %s" % hold, current=cur)
        try:
            self.stage(target)
        except StageError as e:
            if e.resumable:   # no backoff: the next tick resumes where this one was cut
                self.st["failed"].pop(target, None)
            else:
                self.st["failed"] = {target: {"at": now(), "reason": str(e)}}
            self.record("failed", cur, target, str(e))
            return self.end("failed", "%s: %s" % (target[:12], e), current=cur)
        back = self.backward(target, cur, src)   # now that its manifest is here
        if back is not None:
            return back
        self.st.pop("behind", None)
        self.st["failed"] = {}      # an older target's failure says nothing now (key row, #2843)
        self.st.pop("hold", None)   # the machine reaches the target: its hold clock starts over (#2843)
        baseline = sorted(set(r[1] for r in doctor_rows(self.p) if r[0] == "FAIL")) if cur else []
        self.st.update(phase="switching", **{"from": cur, "to": target, "baseline": baseline})
        self.save()
        self.switch()
        return 0


# the login's own TMPDIR (so its tmux socket), as the supervisor's account units get it (issue #2450)
SESSIONS_SH = ('TMPDIR="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null)"; '
               '[ -n "$TMPDIR" ] || TMPDIR="/tmp/claude-fleet-$(id -u)"; export TMPDIR; exec "$@"')


class StageError(Exception):
    resumable = False   # the fetch moved: its bytes are kept, the next tick goes on
    pass


def process_releases(root):
    """The release shas a running process names by path — `<root>/<sha>/…` or a
    login's older `fleet.versions/<sha>[-linked]/…` (issue #3100): a session or daemon
    started from a version keeps it until it ends. One `ps`; FLEET_NODE_PS_CMD
    is the selftests' seam (a file of `ps` lines). None when the snapshot cannot
    be read — never an empty set, which would let prune take a release in use."""
    seam = os.environ.get("FLEET_NODE_PS_CMD")
    try:
        if seam:
            with open(seam) as f:
                out = f.read()
        else:
            out = process_rows("command=")
    except Exception:
        return None
    roots = sorted({root.rstrip("/"), os.path.realpath(root).rstrip("/")})
    pat = re.compile(r"(?:%s|fleet\.versions)/([0-9a-f]{40})(?:-linked)?(?:/|\s|$)"
                     % "|".join(re.escape(r) for r in roots))
    return set(pat.findall(out))


def runtime_usage(p):
    """(count, bytes) of the release dirs under the root — `du -sk`, one call."""
    dirs = [p.rel(e) for e in (os.listdir(p.root) if os.path.isdir(p.root) else [])
            if SHA_RE.match(e) and os.path.isdir(p.rel(e)) and not os.path.islink(p.rel(e))]
    if not dirs:
        return 0, 0
    rc, out, _ = run(["du", "-sk"] + dirs, timeout=120)
    kb = sum(int(l.split()[0]) for l in out.splitlines() if l.split() and l.split()[0].isdigit())
    return len(dirs), kb * 1024


def pod_update_row(p, cur):
    """A person's pod whose runtime is its updater sidecar's
    (FLEET_NODE_UPDATE_OWNER=sidecar): the sidecar's own record, read-only
    (FLEET_POD_UPDATE_STATE/update.json). WARN, never FAIL — it is the pod's
    health report the sidecar judges by, and nothing in this container can fix
    the sidecar. None anywhere else."""
    if env("FLEET_NODE_UPDATE_OWNER", "hub") != "sidecar":
        return None
    f = os.path.join(env("FLEET_POD_UPDATE_STATE", "/var/lib/fleet-pod-update"), "update.json")
    st = read_json(f, None)
    if not isinstance(st, dict):
        return ("WARN", "pod-update", "runtime %s; the updater sidecar has no record (%s)" % ((cur or "?")[:12], f))
    res = str(st.get("result") or "-")
    seen = ((st.get("target_seen") or {}).get("sha") or "")
    if st.get("tampered"):
        return ("WARN", "pod-update", "runtime %s is not the signed release: %s" % (
            (cur or "?")[:12], "; ".join((st["tampered"].get("what") or [])[:3])))
    if res in ("failed", "refused", "rolled-back", "skipped", "backoff", "unknown"):
        return ("WARN", "pod-update", "runtime %s · the updater sidecar: %s — %s" % (
            (cur or "?")[:12], res, str(st.get("reason") or "")[:200]))
    if seen and seen != cur and st.get("phase") == "idle":
        return ("WARN", "pod-update", "runtime %s, stable %s — the updater sidecar has not moved it (%s)" % (
            (cur or "?")[:12], seen[:12], res))
    return ("PASS", "pod-update", "runtime %s · the updater sidecar: %s %s" % (
        (cur or "?")[:12], res, "" if st.get("phase") == "idle" else "(%s)" % st.get("phase")))


def image_row(p, cur):
    """issue #4791: an image-owned runtime (FLEET_NODE_UPDATE_OWNER=image — a
    person's pod) runs no update task, so it reaches stable only when its pod is
    rolled onto a newer image (roll-user-pod, #4174). In a cluster with no
    provisioner nothing rolls it: u-3wnuf3v654 sat on c48dd07 for days and every
    new Codex task stayed `starting`. Said here against the hub's stable — WARN,
    never FAIL (nothing here can fix it). Not image-owned ⇒ no row."""
    if env("FLEET_NODE_UPDATE_OWNER", "hub") != "image":
        return None
    target, src = Updater(p).target()
    if not target or not SHA_RE.match(target):
        return ("WARN", "image", "runtime %s is the image's (no update task here); stable unknown: %s"
                % (cur[:12], src))
    if target == cur:
        return ("PASS", "image", "runtime %s is the image's and stable (%s)" % (cur[:12], src))
    host = socket.gethostname().split(".")[0] or "<pod>"
    return ("WARN", "image", "runtime %s is the image's and nothing in this pod updates it; stable is %s (%s) — "
            "the pod must be rolled onto %s's node image: the hub's roll-user-pod (needs the cluster's "
            "provisioner), or by hand `render.py --image-patch --image <node image of %s>` | "
            "`kubectl patch deploy %s --type strategic -p …`" % (
                cur[:12], target[:12], src, target[:7], target[:7], host))


def versions_row(p):
    """The root's version count and size (issue #3100): WARN past
    FLEET_NODE_VERSIONS_WARN (8) — prune keeps current, .prev and what is in use."""
    n, b = runtime_usage(p)
    lvl = "WARN" if n > env_num("FLEET_NODE_VERSIONS_WARN", 8) else "PASS"
    return (lvl, "versions", "%d release(s) under %s · %.1f GB%s" % (
        n, p.root, b / 1e9, " — more than prune should keep (update.log says why)" if lvl == "WARN" else ""))


# --------------------------------------------------------------- the doctor -----
def tool_version(path, args):
    rc, out, err = run([path] + args, timeout=30)
    return rc, ((out or err).splitlines() or [""])[0][:80]


def ccquota_row(p, cur, d):
    """Is the runtime's ccquota THIS release's (issue #2930)? A release used to
    take whatever ccquota the hub image had — 003e89bb went out with
    prod-343c92b, and a new hub + old node reran a login's creation (#2928).
    The manifest's ccquota_src (the commit's node source — shared/ + agent/
    since #4813, or a pre-split image's whole-tree digest it was built with —
    checked by the hub at build) against `ccquota version`'s `src` line: different = FAIL (the
    rollback gate). A release from before (no ccquota_src) names no source: a
    ccquota whose build commit is not the runtime's is a WARN, never a FAIL —
    its Go may well be the same."""
    rc, out, err = run([os.path.join(p.current, "bin", "ccquota"), "version"], timeout=30)
    lines = (out or err or "").splitlines()
    v = (lines or [""])[0][:80]
    if rc != 0:
        return ("FAIL", "ccquota", "bin/ccquota version: rc %d %s" % (rc, v))
    src = next((ln.split(None, 1)[1].strip() for ln in lines[1:] if ln.startswith("src ")), "")
    want = (read_json(os.path.join(d, ".release", "manifest.json"), {}) or {}).get("ccquota_src") or ""
    built = re.search(r"(?:^|[-_.g ])([0-9a-f]{7,40})(?:-dirty)?$", v)
    built = built.group(1) if built else ""
    if want:
        if src == want:
            return ("PASS", "ccquota", "%s · Go source %s = runtime %s's" % (v, want[:12], cur[:12]))
        return ("FAIL", "ccquota", "%s 的 Go 源 %s 不是 runtime %s 的 %s — 发布版带错了 ccquota（#2930）"
                % (v, (src or "未标")[:12], cur[:12], want[:12]))
    if built and not cur.startswith(built):
        return ("WARN", "ccquota", "%s 不是 runtime %s 那次提交构建的；发布版未记 Go 源（#2930 之前建的），核对不了是否落后"
                % (v, cur[:12]))
    return ("PASS", "ccquota", v)


def doctor_rows(p):
    """[(LEVEL, row, message)] — the machine half of `fleet doctor`. FAIL = a part
    that does not work or is not the release's; the updater's rollback gate."""
    rows = []
    cur = link_sha(p.current)
    if not cur:
        if not os.path.lexists(p.current):
            return [("WARN", "runtime", "no %s — this machine has no root runtime (not managed)" % p.current)]
        return [("FAIL", "runtime", "%s does not name a release" % p.current)]
    d = p.rel(cur)
    try:
        spec = check_release(read_json(os.path.join(d, RELEASE_FILE), None))
    except ValueError as e:
        return [("FAIL", "runtime", "%s: release.json %s" % (cur[:12], e))]
    if not os.path.exists(os.path.join(d, STAGED)):
        rows.append(("FAIL", "runtime", "%s was never staged whole (no %s)" % (cur[:12], STAGED)))
    else:
        rows.append(("PASS", "runtime", "%s · release.json schema 1" % cur[:12]))
    rows.append(ccquota_row(p, cur, d))
    if platform.system() == "Darwin":
        # Read-only probe; pressure must never roll back a healthy release.
        rc, out, _ = run(["/usr/bin/python3", os.path.join(os.path.dirname(__file__), "fleet-fseventsd.py"), "doctor"], timeout=35)
        rows.append(("INFO", "machine", out.strip() if rc == 0 and out.strip() else "fseventsd RSS unknown; system swap unknown"))
    off = er.refused_tools()
    for tool in TOOLS:
        if tool in off:
            # a pod that never starts this agent fetched none of it (a Codex-only
            # pod: no Claude Code, fleet-pod-update.py skipped_tools) — not broken
            rows.append(("PASS", tool, "not on this machine — %s" % er.refused(tool)))
            continue
        want = spec["components"][tool]["version"]
        tb = os.path.join(p.current, "tools", "bin", tool)
        rc, v = tool_version(tb, ["-V"] if tool == "tmux" else ["--version"])
        if rc == 0 and want in v:
            rows.append(("PASS", tool, "%s (release.json %s)" % (v, want)))
        else:
            rows.append(("FAIL", tool, "release.json pins %s, %s answers rc %d %s" % (want, tb, rc, v)))
        # a helper missing is drift, not a broken release (issue #3017): a release
        # staged before helpers existed lacks it until ensure_helpers' next tick
        miss = [h for h, _ in helpers(spec["components"], tool)
                if not os.access(os.path.join(p.current, "tools", "bin", h), os.X_OK)]
        if miss:
            rows.append(("WARN", "helper", "%s without its helper %s under current/tools/bin (put there on the next tick)"
                         % (tool, ", ".join(miss))))
    st = read_json(p.sup.state_file, {}) or {}
    code, word = fns.health(p.sup, st)
    if code == 2:
        rows.append(("WARN", "daemon", "com.claude-fleet.node not installed"))
    elif code in (1, 5):    # 5: alive but silent — no task runs (issue #3100)
        rows.append(("FAIL", "daemon", word))
    else:
        rt = (st.get("supervisor") or {}).get("runtime")
        if rt and rt != cur:
            rows.append(("FAIL", "daemon", "running %s, current is %s — it did not restart" % (rt[:12], cur[:12])))
        else:
            rows.append(("PASS", "daemon", "running %s" % ((rt or "?")[:12])))
            sup = fns.Supervisor.__new__(fns.Supervisor)
            sup.p = p.sup
            for c in fns.load_table(p.sup)["children"]:
                cs = (st.get("children") or {}).get(c["name"]) or {}
                if sup.child_status(c) in ("pending", "waiting", "legacy"):
                    continue
                if not fns.pid_alive(cs.get("pid")):
                    rows.append(("FAIL", "child", "%s is down (last rc %s)" % (c["name"], cs.get("last_rc"))))
    if p.cache and "claude" not in off:
        cv = _read_lines(os.path.join(p.cache, "claude", "current"))[:1]
        want = spec["components"]["claude"]["version"]
        rows.append(("PASS", "cache", "new accounts get claude %s" % want) if cv == [want]
                    else ("WARN", "cache", "the bootstrap cache has claude %s, release.json %s" % ((cv or ["none"])[0], want)))
    for login, why in fns.managed_accounts(p.sup).items():
        ident = fns.account_ident(login)
        if why or ident is None:
            continue
        drift = [t for t, rel in sorted(ACCOUNT_LINKS.items()) if t not in off
                 and os.path.realpath(os.path.join(ident[2], rel)) != os.path.realpath(account_target(p.root, t))]
        # each helper beside its tool's link (issue #3017), when the tool there is the release's
        drift += [h for t in sorted(ACCOUNT_LINKS) if t not in drift and t not in off for h, _ in helpers(spec["components"], t)
                  if os.path.realpath(os.path.join(ident[2], account_helper(t, h)))
                  != os.path.realpath(os.path.join(p.current, "tools", "bin", h))]
        # a regular file at a tool's place is the account's own install, never re-linked —
        # unless Codex's own updater wrote it (codex_self_update): each said as what it is
        place = dict((t, os.path.join(ident[2], rel)) for t, rel in ACCOUNT_LINKS.items())
        place.update((h, os.path.join(ident[2], account_helper(t, h)))
                     for t in ACCOUNT_LINKS for h, _ in helpers(spec["components"], t))
        selfup = [d for d in drift if codex_self_update(place[d], ident[2])]
        own = [d for d in drift if d in ACCOUNT_LINKS and d not in selfup
               and os.path.lexists(place[d]) and not os.path.islink(place[d])]
        said = "; ".join(["%s: Codex's self-update, restored on the next tick" % ", ".join(selfup)] * bool(selfup)
                        + ["%s: a file of its own, left" % ", ".join(own)] * bool(own)) \
            or "re-linked on the next tick"
        rows.append(("PASS", "account", "%s: claude · codex · tmux from the release" % login) if not drift
                    else ("WARN", "account", "%s: %s not the release's (%s)" % (login, ", ".join(drift), said)))
        ir = install_row(p, cur, login, ident)
        if ir:
            rows.append(ir)
    rows += admin_agent_rows(p, cur)
    rows += codesign_rows(p)
    rows += login_tree_rows(p)
    hu = hub_url_row(p)
    if hu:
        rows.append(hu)
    cr = credsep_row(p)
    if cr:
        rows.append(cr)
        pr = credpool_row(p)
        if pr:
            rows.append(pr)
    ust = read_json(p.file, {}) or {}
    rows.append(key_row(p, ust))
    hr = hold_row(p, ust)
    if hr:
        rows.append(hr)
    rows.append(shell_row(p, st))
    rows.append(versions_row(p))
    ir = image_row(p, cur) or pod_update_row(p, cur)
    if ir:
        rows.append(ir)
    # the drill's deliberate failure (issue #2336): a release carrying this marker
    # fails its own doctor, so the updater must roll it back. On trunk, so a
    # non-managed install that follows stable onto it moves forward off it again.
    if os.path.exists(os.path.join(d, DRILL_FAIL)):
        rows.append(("FAIL", "drill", "%s carries %s — a deliberate drill failure (#2336)" % (cur[:12], DRILL_FAIL)))
    return rows


def login_tree_rows(p):
    """issue #3248: a login's ~/.claude/fleet — taken over or not — that names a
    release the runtime no longer has (or a tree that is gone) runs nothing: every
    bin/ file a dangling link, so an admin's node agent could open no login and
    delete none. FAIL, one row per such login (the name is stable, so a broken
    tree from before a switch is in its baseline and rolls nothing back); one PASS
    when every linked login stands on a release that is here; no linked login and
    nothing broken ⇒ no row. A home this process cannot read is not looked at."""
    rows, ok = [], 0
    for login, ident in sorted(local_logins().items()):
        live = os.path.join(ident[2], ".claude", "fleet")
        try:
            if not os.path.islink(live):
                continue
            real = os.path.realpath(live)
            gone = not os.path.isdir(real)
            on = pointed(live, p.root)
        except OSError:
            continue
        fix = "sudo python3 '%s' follow %s" % (os.path.join(p.current, "bin", "fleet-node-update.py"), login)
        if gone:
            rows.append(("FAIL", "login-tree", "%s: ~/.claude/fleet → %s, which is gone — nothing under it runs; "
                         "sudo -u %s HOME=%s python3 '%s' point %s" % (
                             login, real, login, ident[2], os.path.join(p.current, "bin", "fleet-node-update.py"),
                             link_sha(p.current) or "<current sha>")))
        elif on:
            ok += 1
    if ok and not rows:
        rows.append(("PASS", "login-tree", "%d login(s) on releases that are here" % ok))
    return rows


def codesign_rows(p):
    """The `codesign` row (issue #3433): the machine's fixed signing identity and
    whether the admin agent's ccquota carries it — PASS naming the requirement a
    TCC grant records, WARN when there is no identity or a copy is not signed
    with it (its grant will not survive the next switch). Never a FAIL: the
    rollback gate does not read it. Signing off (not macOS …) ⇒ no row."""
    ident = identity(p)
    if not ident:
        return []
    info = ident.info()
    if not info:
        err = ((read_json(p.file, {}) or {}).get("codesign") or {}).get("error")
        return [("WARN", "codesign", "没有固定签名身份（%s）——ccquota 每次换版是新身份，TCC 授权不跨版本（#3433）"
                 % (err or "更新器下一次暂存时生成 %s" % ident.dir))]
    bad = []
    for path in (os.path.join(p.current, "bin", "ccquota"), p.agent_cq):
        if os.path.exists(path):
            ok, why = ident.satisfies(path, info)
            if not ok:
                bad.append("%s: %s" % (path, why))
        elif path == p.agent_cq:
            bad.append("%s 不存在" % path)
    if bad:
        return [("WARN", "codesign", "没签固定身份（下一轮补签）：%s" % "; ".join(bad))]
    return [("PASS", "codesign", "%s · %s · TCC 授权给 %s 跨版本有效" % (info.get("cn"), ident.requirement(info), p.agent_cq))]


def admin_agent_rows(p, cur):
    """One `admin-agent` row per login not taken over whose ccquota agent the
    credential launcher starts (issue #3034): PASS when it runs the release's
    ccquota and was restarted onto `current`, WARN when it is older — never a
    FAIL (an admin's agent is no part of the release; the rollback gate does not
    read it). As root it reads credsep's meta.json; another reader only the
    updater's record in update.json. Neither ⇒ no row."""
    cq = agent_ccquota(p)
    managed = fns.managed_accounts(p.sup)
    handed = fns.handed_over(p.sup) if hasattr(fns, "handed_over") else {}
    rec = (read_json(p.file, {}) or {}).get("admin_agents") or {}
    rows, seen = [], set()
    for login, _, meta in admin_agents():
        if login in managed or login in handed:     # handed over to the seat (#3725)
            continue
        seen.add(login)
        path = meta["agent_argv"][0]
        if path != cq:
            rc, v = tool_version(path, ["version"])
            rc2, want = tool_version(cq, ["version"])
            rows.append(("WARN", "admin-agent", "%s: 管理员 agent 跑 %s（%s），比发布版 %s（%s）旧——更新器下一轮把它指向 "
                         "%s 并重启（#3034）" % (login, path, v if rc == 0 else "rc %d" % rc,
                                                                cur[:12], want if rc2 == 0 else "?", cq)))
        elif (rec.get(login) or {}).get("sha") != cur:
            rows.append(("WARN", "admin-agent", "%s: 管理员 agent 指向发布版的 ccquota，但还没在 %s 上重启（下一轮重启）"
                         % (login, cur[:12])))
        else:
            rows.append(("PASS", "admin-agent", "%s: 管理员 agent 跑发布版 %s 的 ccquota" % (login, cur[:12])))
    for login in sorted(x for x in rec if x not in seen and x not in managed):
        if (rec[login] or {}).get("sha") == cur:
            rows.append(("PASS", "admin-agent", "%s: 管理员 agent 在发布版 %s 上重启过" % (login, cur[:12])))
        else:
            rows.append(("WARN", "admin-agent", "%s: 管理员 agent 没在发布版 %s 上重启（rc %s）"
                         % (login, cur[:12], (rec[login] or {}).get("rc", "?"))))
    return rows


def shell_row(p, st):
    """Does any TAKEN-OVER login still carry the person's client here (issue #2702)?
    Only logins/<login>.env's logins are looked at — anyone else is not the fleet's. ONE row,
    the same reading as the daemon's `status` (issue #2991): every home this
    process can read is looked at now (root: all of them); one it cannot keeps the
    last sweep's record in state.json, marked with its time. WARN, never FAIL: a
    leftover client is not the release's fault."""
    listed = fns.taken_over(p.sup)
    seen = "托管登录 %d 个，其余账号不在清单内不扫" % len(listed)
    sw = st.get("sweep") or {}
    found = fns.client_shell(p.sup, listed, stale=sw.get("clientshell"), as_of=sw.get("last"))
    if not found:
        return ("PASS", "shell", "no taken-over login carries the client shell or a login hook · " + seen)
    return ("WARN", "shell", "; ".join(fns.client_shell_says(c, p.sup) for c in found) + " · " + seen)


def account_install_sha(login, ident, path, root=None):
    """The release a login's ~/.claude/fleet is at, or None: <root>/current's
    when it links there (issue #4669), the one an older linked tree names (#2774
    — read, never run), else the commit its checkout is at. git runs AS the login (root never runs git on a tree someone else owns —
    its config could run code), and only in a dir that has its own .git (never a
    repo it merely sits inside); a doctor that is neither root nor that login
    reads only a versions link's name."""
    uid, gid, home = ident
    if root:
        ls = linked_sha(path, root)
        if ls:
            return ls
    if (os.geteuid() == 0 or uid == os.geteuid()) and os.path.lexists(os.path.join(os.path.realpath(path), ".git")):
        rc, out, _ = run(["git", "-C", path, "rev-parse", "HEAD"], timeout=30,
                         **fns.demote_kw(login, uid, gid, home),
                         env={"HOME": home, "USER": login, "LOGNAME": login,
                              "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"})
        if rc == 0 and SHA_RE.match(out):
            return out
    if os.path.islink(path):
        for t in (os.readlink(path), os.path.realpath(path)):
            name = os.path.basename(t.rstrip("/"))[:40]
            if SHA_RE.match(name):
                return name
    return None


def install_row(p, cur, login, ident):
    """Is a managed login's ~/.claude/fleet (every account task runs from it) the
    machine's release — a link straight to <root>/current (issue #4669)? An own
    copy, even of the same sha, is not (BREAK-IT managed-login-own-copy). WARN,
    never FAIL: a login that has not moved yet is not the release's fault, and a
    FAIL would roll the whole machine back. No install = no row."""
    path = os.path.join(ident[2], ".claude", "fleet")
    if not os.path.lexists(path):
        return None
    if pointed(path, p.root) and link_sha(p.current) == cur:
        return ("PASS", "install", "%s: ~/.claude/fleet → %s, the release %s" % (login, p.current, cur[:12]))
    if (fns.accounts_read(p.sup).get(login) or {}).get("dev"):
        # root consented to its developer mode (issue #2779, `account dev`): left alone
        where = os.path.realpath(path) if os.path.islink(path) else path
        return ("INFO", "install", "%s: developer mode (account dev) — ~/.claude/fleet → %s, the updater leaves it; "
                "back: fleet host dev off as %s, then account dev %s off" % (login, where, login, login))
    shape = "link" if os.path.islink(path) else "plain directory"
    sha = account_install_sha(login, ident, path, p.root)
    fix = "the updater points it at %s every tick (issue #4669); now: sudo python3 '%s' follow %s" % (
        p.current, 
        os.path.join(p.current, "bin", "fleet-node-update.py"), login)
    t = ((read_json(p.file, {}) or {}).get("follow") or {}).get(login) or {}
    if t.get("to") == cur:
        fix = "the updater's last try %s: rc %s %s; %s" % (iso(t.get("at")), t.get("rc"), t.get("said", ""), fix)
    if sha == cur:
        what = "its own copy (%s)" % shape
        return ("WARN", "install", "%s: ~/.claude/fleet at %s but %s, not a link to %s — "
                "it does not move with the machine; %s" % (login, cur[:12], what, p.current, fix))
    if not sha:
        return ("WARN", "install", "%s: ~/.claude/fleet (%s) — its version is unreadable, NOT the release's; %s"
                % (login, shape, fix))
    return ("WARN", "install", "%s: ~/.claude/fleet at %s (%s), the release is %s — this login runs old bin/ and "
            "account tasks; %s" % (login, sha[:12], shape, cur[:12], fix))


def hub_url_row(p):
    """<state>/hub-url — the seated updater's copy of machine.env's hub address
    (#3670) — equals machine.env's (task APVZ: a stale copy fetched every release
    from the old hub, and the machine fell behind). None with no copy or when
    machine.env is not readable (the seat's own doctor)."""
    copy = os.path.join(p.state, "hub-url")
    lines = _read_lines(copy)[:1]
    if not lines:
        return None
    want = ""
    for line in _read_lines(p.machine_env):
        if line.startswith("CCQUOTA_HUB_URL="):
            want = line.split("=", 1)[1].strip().strip('"\'')
    if not want:
        return None
    have = lines[0].strip()
    if have == want:
        return ("PASS", "hub-url", "the seat fetches from %s (machine.env's)" % want)
    return ("WARN", "hub-url", "the seat fetches releases from %s, machine.env says %s — the core rewrites "
            "%s within a minute (fleet-node-core.py hub_url_loop)" % (have, want, copy))


def credsep_row(p):
    """The shared credential proxy runs this release's code (issue #2435): LIB's
    copy = <current>/bin's (FAIL otherwise — the updater refreshes it every tick),
    and the live proxy's <run>/version = that copy's (FAIL after
    FLEET_NODE_CREDSEP_WAIT seconds: it did not restart on the new code).
    None when the machine has no shared proxy."""
    rec = credsep_rec()
    if not rec:
        return None
    lib, rundir = rec["lib"], rec.get("run") or ""
    cur_bin = os.path.join(p.current, "bin")
    drift = []
    for f in CREDSEP_CODE:
        try:
            if sha256_file(os.path.join(lib, f)) != sha256_file(os.path.join(cur_bin, f)):
                drift.append(f)
        except (IOError, OSError):
            drift.append(f)
    if drift:
        return ("FAIL", "credsep", "%s: %s ≠ the release's (machine refresh puts it back)" % (lib, ", ".join(drift)))
    want = sha256_file(os.path.join(cur_bin, "fleet-cred-proxy.py"))[:12]
    end = now() + env_num("FLEET_NODE_CREDSEP_WAIT", 15)
    while True:
        try:
            live = _read_lines(os.path.join(rundir, "version"))[:1]
            pid = int((_read_lines(os.path.join(rundir, "pid")) or ["0"])[0] or 0)
        except ValueError:
            live, pid = [], 0
        up = bool(pid) and fns.pid_alive(pid)
        if (live == [want] and up) or now() >= end:
            break
        time.sleep(0.5)
    if live == [want] and up:
        return ("PASS", "credsep", "the shared proxy runs the release's code (%s)" % want)
    if not live:
        return ("WARN", "credsep", "the shared proxy's %s cannot be read — copy = release %s" % (
            os.path.join(rundir, "version"), want))
    if not up:
        return ("FAIL", "credsep", "the shared proxy is not running (pid %s, last version %s)" % (pid or "-", live[0]))
    return ("FAIL", "credsep", "the shared proxy runs %s, the release's copy is %s — it did not restart on the new code"
            % (live[0], want))


def credpool_row(p):
    """One token held twice on the shared proxy (issue #2849): the pool's copy
    and a login's own accounts/<label>.hub — `fleet-credsep.py machine pooldup`,
    a WARN (never a FAIL: no rollback for it). None when it cannot tell."""
    cs = os.path.join(p.current, "bin", "fleet-credsep.py")
    if not os.path.exists(cs):
        return None
    rc, out, _ = run([sys.executable, "-I", cs, "machine", "pooldup"], timeout=60)
    m = re.match(r"^pooldup: (OK|WARN) — (.*)$", (out.splitlines() or [""])[-1])
    if not m or rc not in (0, 1):
        return None
    return ("PASS" if m.group(1) == "OK" else "WARN", "credpool", m.group(2))


_VER_RE = re.compile(r"\d+(?:\.\d+)+[0-9A-Za-z.+-]*")


POD_IMAGE_LIST = os.path.join("conf", "pod-image-inputs.list")


def pod_image_key(tree):
    """sha256 over what a pod whose runtime is its updater sidecar's takes from
    its IMAGE (the files <tree>'s own conf/pod-image-inputs.list names, by path
    and content, selftests left out — the set bin/fleet-node-image-key.sh keys a
    build on in its pod mode), or None: no list, or unreadable. A `-<path> <ERE>`
    line keys <path> without its lines matching <ERE> (the MCP pins: a bump alone
    rolls no pod)."""
    try:
        with open(os.path.join(tree, POD_IMAGE_LIST)) as f:
            lines = [l.strip() for l in f if l.strip() and not l.lstrip().startswith("#")]
    except OSError:
        return None
    pats = [l for l in lines if not l.startswith("-")]
    soft = {}
    for l in lines:
        fp, _, rx = l[1:].partition(" ")
        if l.startswith("-") and fp and rx.strip():
            try:
                soft.setdefault(fp, []).append(re.compile(rx.strip()))
            except re.error:
                return None
    d = hashlib.sha256()
    try:
        files = []
        for pat in sorted(set(pats)):
            base = os.path.join(tree, pat.rstrip("/"))
            if pat.endswith("/"):
                for dp, dns, fs in os.walk(base):
                    dns[:] = [n for n in dns if n != "__pycache__"]
                    files += [os.path.relpath(os.path.join(dp, n), tree) for n in fs]
            elif os.path.isfile(base):
                files.append(pat)
        for rel in sorted(set(f for f in files if "selftest" not in f)):
            with open(os.path.join(tree, rel), "rb") as fh:
                data = fh.read()
            if rel in soft:
                data = b"".join(ln for ln in data.splitlines(True)
                                if not any(r.search(ln.decode("utf-8", "replace")) for r in soft[rel]))
            d.update(rel.encode() + b"\0" + hashlib.sha256(data).digest() + b"\0")
    except OSError:
        return None
    return d.hexdigest()


def pod_image_reading(p, cur):
    """{owner, seed, behind} of a pod whose runtime is its updater sidecar's: the
    image's seed release, and whether the image and the runtime disagree on what
    the pod takes from its image (then the hub rolls it onto the node image the
    cluster's template names). behind is only ever said when both keys are read."""
    seed_root = env("FLEET_NODE_SEED", "/opt/claude-fleet/seed")
    seed = link_sha(os.path.join(seed_root, "current"))
    out = {"owner": "sidecar"}
    if seed:
        out["seed"] = seed
    if seed and cur:
        a, b = pod_image_key(os.path.join(seed_root, seed)), pod_image_key(p.rel(cur))
        if a and b:
            out["behind"] = a != b
    return out


def versions_json(p):
    """The machine's 版本与更新 as the machine link's beat carries it (issue
    #2798, control.Versions): the release sha, what each part answers, what
    release.json pins, the daemon's release, the updater's own record. Every
    part best effort — one that does not answer is "", never a guess."""
    out = {}
    cur = link_sha(p.current)
    if cur:
        out["runtime"] = cur
        try:
            out["want"] = {k: v for k, v in wanted(check_release(
                read_json(os.path.join(p.rel(cur), RELEASE_FILE), None))).items() if v}
        except ValueError:
            pass
        actual = {}
        off = er.refused_tools()
        for t in off:
            out.get("want", {}).pop(t, None)     # never fetched here: not behind
        for name, path, args in [("ccquota", os.path.join(p.current, "bin", "ccquota"), ["version"])] + [
                (t, os.path.join(p.current, "tools", "bin", t), ["-V"] if t == "tmux" else ["--version"])
                for t in TOOLS if t not in off]:
            rc, v = tool_version(path, args) if os.path.exists(path) else (127, "")
            m = _VER_RE.search(v) if rc == 0 else None
            # ccquota says `ccquota prod-<sha>`: its last word is its version
            actual[name] = m.group(0) if m else (v.split()[-1] if rc == 0 and v.split() else "")
        out["actual"] = actual
    st = read_json(p.sup.state_file, {}) or {}
    rt = (st.get("supervisor") or {}).get("runtime")
    if rt:
        out["daemon"] = rt
    sidecar = env("FLEET_NODE_UPDATE_OWNER", "hub") == "sidecar"
    if sidecar:
        out["image"] = pod_image_reading(p, cur)
    # a sidecar-owned pod's updater is its sidecar: its record, read-only
    u = read_json(os.path.join(env("FLEET_POD_UPDATE_STATE", "/var/lib/fleet-pod-update"), "update.json")
                  if sidecar else p.file, None)
    if isinstance(u, dict):
        upd = {k: u[k] for k in ("result", "phase", "reason") if u.get(k)}
        if u.get("at"):
            upd["at"] = iso(u["at"])
        out["update"] = upd
    return out


def versions_line(p):
    cur = link_sha(p.current)
    if not cur:
        return "version  no release on this machine"
    try:
        spec = check_release(read_json(os.path.join(p.rel(cur), RELEASE_FILE), None))
    except ValueError:
        return "version  %s · no valid release.json" % cur[:12]
    got = {}
    for r in doctor_rows(p):
        if r[1] in TOOLS + ("ccquota",):
            got[r[1]] = (r[0], r[2])
    parts, ok = ["runtime %s" % cur[:12]], True
    for name in ("ccquota",) + tuple(t for t in TOOLS if t not in er.refused_tools()):
        lvl, msg = got.get(name, ("FAIL", "?"))
        ok = ok and lvl == "PASS"
        parts.append("%s %s" % (name, msg.split(" (")[0] if lvl == "PASS" else "≠ " + (wanted(spec)[name] or "release")))
    st = read_json(p.sup.state_file, {}) or {}
    rt = (st.get("supervisor") or {}).get("runtime")
    parts.append("daemon %s" % ((rt or "?")[:12]))
    ok = ok and rt == cur
    return "version  %s — %s" % (" · ".join(parts), "各部件 = 发布版声明" if ok else "与发布版声明不一致")


# --------------------------------------------------------------- link-account ---
def codex_self_update(path, home):
    """Is <path> (an account's ~/.local/bin/<codex tool>) what Codex's own updater left
    there — a symlink into one of SELF_UPDATE_DIRS, or a wrapper whose one command is
    `exec <such a path> "$@"` — ending in the same tool name? -> bool. Read only."""
    name = os.path.basename(path)
    if name not in SELF_UPDATE_TOOLS:
        return False
    roots = [os.path.join(home, d) + os.sep for d in SELF_UPDATE_DIRS]

    def ours(target):
        if not os.path.isabs(target):
            target = os.path.join(os.path.dirname(path), target)
        target = os.path.normpath(target)
        return os.path.basename(target) == name and any(target.startswith(r) for r in roots)
    try:
        if os.path.islink(path):
            return ours(os.readlink(path))
        st = os.lstat(path)
        if not stat.S_ISREG(st.st_mode) or st.st_size > SELF_UPDATE_MAX:
            return False
        with open(path, "rb") as f:
            text = f.read(SELF_UPDATE_MAX + 1).decode("utf-8")
    except (OSError, UnicodeDecodeError):
        return False
    cmds = [ln.strip() for ln in text.splitlines() if ln.strip() and not ln.strip().startswith("#")]
    m = _WRAP_RE.match(cmds[0]) if len(cmds) == 1 else None
    if not m:
        return False
    target = m.group(2)
    for pre in ("~/", "$HOME/", "${HOME}/"):
        if target.startswith(pre):
            target = os.path.join(home, target[len(pre):])
            break
    return os.path.isabs(target) and ours(target)


def link_account(login):
    """Run AS <login>: ~/.local/bin/{claude,codex} and the vendor tmux → the
    release's (codex on a bare-agent pod → its shim: account_target). A regular
    file is the account's own install: left, reported — unless it is what Codex's own
    updater left there (codex_self_update): then the link is put back, said on stdout."""
    root = env("FLEET_NODE_ROOT", fns.DEFAULT_ROOT)
    home = os.environ.get("HOME") or os.path.expanduser("~")
    bad, fixed = [], []
    try:
        comps = check_release(read_json(os.path.join(root, "current", RELEASE_FILE), None))["components"]
    except ValueError:
        comps = None
    for tool, rel in sorted(ACCOUNT_LINKS.items()):
        dst = os.path.join(home, rel)
        want = account_target(root, tool)
        selfup = codex_self_update(dst, home)
        if os.path.lexists(dst) and not os.path.islink(dst) and not selfup:
            bad.append("%s is a file (its own install), left" % rel)
            continue
        if selfup:
            fixed.append("%s was Codex's self-update (%s) — the release's link put back"
                         % (rel, "a link into its own install" if os.path.islink(dst) else "a wrapper"))
        if not (os.path.islink(dst) and os.readlink(dst) == want):
            try:
                os.makedirs(os.path.dirname(dst), exist_ok=True)
                swap_link(dst, want)
            except OSError as e:
                bad.append("%s: %s" % (rel, e))
                continue
        # the tool's helpers beside its link (issue #3017) — the tool looks next
        # to the path it was started from. The tool is the release's here, so
        # whatever sits at a helper's place (a copy put there by hand) is
        # replaced: a helper of another version beside it is broken anyway
        for h, _ in helpers(comps, tool) if comps else []:
            hw = os.path.join(root, "current", "tools", "bin", h)
            hd = os.path.join(home, account_helper(tool, h))
            if not os.path.exists(hw) or (os.path.islink(hd) and os.readlink(hd) == hw):
                continue
            try:
                if os.path.isdir(hd) and not os.path.islink(hd):
                    raise OSError("a directory, left")
                if codex_self_update(hd, home):
                    fixed.append("%s was Codex's self-update — the release's link put back"
                                 % account_helper(tool, h))
                swap_link(hd, hw)
            except OSError as e:
                bad.append("%s: %s" % (account_helper(tool, h), e))
    bad += follow_shell_mirror(home)
    if fixed:
        print("; ".join(fixed))
    if bad:
        print("; ".join(bad), file=sys.stderr)
        return 1
    return 0


def follow_shell_mirror(home):
    """Run AS the login (issue #2714): a client-shell mirror an older fleet-shell.sh
    pinned to one version dir (~/.cache/claude-fleet/shell/{bin,conf}/<f> →
    ~/.claude/fleet.versions/<key>/<rel>) is re-pointed THROUGH the login's
    ~/.claude/fleet link — what fleet-shell.sh's mirror does since #2692 — so it
    moves with the install instead of sitting on <key> until its next start. Only
    such links are touched; no mirror, or no versions link, = nothing. -> errors."""
    live = os.path.join(home, ".claude", "fleet")
    vers = live + ".versions" + os.sep
    cache = os.path.join(home, ".cache", "claude-fleet", "shell")
    if not os.path.islink(live) or not os.path.isdir(cache):
        return []
    bad = []
    for sub in ("bin", "conf"):
        d = os.path.join(cache, sub)
        for name in sorted(os.listdir(d)) if os.path.isdir(d) and not os.path.islink(d) else []:
            f = os.path.join(d, name)
            if not os.path.islink(f):
                continue
            t = os.readlink(f)
            if not t.startswith(vers):
                continue
            rest = t[len(vers):].split(os.sep, 1)
            if len(rest) != 2 or not rest[1]:
                continue
            try:
                swap_link(f, os.path.join(live, rest[1]))
            except OSError as e:
                bad.append("%s: %s" % (f, e))
    return bad


# --------------------------------------------------------------- point ----------
# A managed login's ~/.claude/fleet IS the machine's runtime (issue #4669, EPIC
# #4667 C2): ONE link, straight to <root>/current — so the switch that moves
# `current` moves every login with it, and nothing is built per login. The
# install is read-only (#4668: every record a login writes is its
# $FLEET_CONF_DIR/logs); the mod loads from the release's real directory
# (fleet_mod_dir prints the physical path), so no copy of it per login either.
# A copy `point` moves aside goes once FLEET_INSTALL_VERSIONS_KEEP_SECS has passed.
# what the runtime has that is not the version's code (the release's own record,
# the tool artifacts current/tools/bin carries) — never copied into an own copy
TREE_SKIP_TOP = (".release", "tools")
TREE_SKIP = ("__pycache__", ".DS_Store")


def pointed(path, root):
    """True when <path> (a login's ~/.claude/fleet) is a link straight to
    <root>/current (issue #4669): the machine's release, moved with it."""
    try:
        t = os.readlink(path).rstrip("/")
    except OSError:
        return False
    if not os.path.isabs(t):
        t = os.path.join(os.path.dirname(path), t)
    return os.path.basename(t) == "current" and \
        os.path.realpath(os.path.dirname(t)) == os.path.realpath(root)


def install_state(login, ident, path, root, at=False):
    """What follow_installs needs of <path> (a login's ~/.claude/fleet); with <at>
    also the release it is at (account_install_sha — may run git as the login)."""
    if not os.path.lexists(path):
        return {"exists": False, "linked": None, "pointed": False, "at": None}
    return {"exists": True, "linked": linked_sha(path, root), "pointed": pointed(path, root),
            "at": account_install_sha(login, ident, path, root) if at else None}


def linked_sha(path, root):
    """The release <path> (a login's ~/.claude/fleet) stands on under <root>, or
    None: <root>/current's when it links there; never a plain checkout or an own
    copy."""
    if not os.path.islink(path) or not pointed(path, root):
        return None
    return link_sha(os.path.join(root, "current"))


def local_logins():
    """{login: (uid, gid, home)} of every login on this machine (issue #3248):
    the passwd database's, never root or a system account. The selftests'
    FLEET_NODE_PASSWD (under FLEET_NODE_TEST=1) is the list instead."""
    fake = os.environ.get("FLEET_NODE_PASSWD")
    if fake and env("FLEET_NODE_TEST", "") == "1":
        names = sorted(read_json(fake, {}) or {})
    else:
        try:
            import pwd
            names = sorted({p.pw_name for p in pwd.getpwall() if p.pw_uid >= 500 and not p.pw_name.startswith("_")})
        except Exception:
            names = []
    out = {}
    for login in names:
        ident = fns.account_ident(login)
        if ident and os.path.isdir(ident[2]):
            out[login] = ident
    return out


def linked_logins(root):
    """[(login, ident, live, sha)] of every login — taken over or not (an admin,
    issue #3248) — whose ~/.claude/fleet stands on <root> (linked_sha); a login's
    own copy (a git checkout) is never one. A home this process cannot read is
    not looked at."""
    out = []
    for login, ident in sorted(local_logins().items()):
        live = os.path.join(ident[2], ".claude", "fleet")
        try:
            sha = linked_sha(live, root)
        except OSError:
            continue
        if sha:
            out.append((login, ident, live, sha))
    return out


def _build_tree(src, dst):
    """<dst> = a copy of release <src>'s files (an own copy — `release-copy`)."""
    os.makedirs(dst)
    for d, dirs, files in os.walk(src):
        rel = os.path.relpath(d, src)
        dirs[:] = sorted(n for n in dirs if n not in TREE_SKIP and not (rel == "." and n in TREE_SKIP_TOP))
        for n in dirs:
            p = os.path.join(d, n)
            q = os.path.normpath(os.path.join(dst, rel, n))
            if os.path.islink(p):
                os.symlink(os.readlink(p), q)
            else:
                os.mkdir(q)
        for n in files:
            if n in TREE_SKIP:
                continue
            p = os.path.join(d, n)
            q = os.path.normpath(os.path.join(dst, rel, n))
            if os.path.islink(p):
                os.symlink(os.readlink(p), q)
            else:
                shutil.copy2(p, q)
    for d, dirs, _ in os.walk(dst):
        dirs[:] = [n for n in dirs if not os.path.islink(os.path.join(d, n))]
        os.chmod(d, 0o755)


def _retire(vers, key, when=None):
    rd = os.path.join(vers, ".retired")
    try:
        os.makedirs(rd, exist_ok=True)
        if when is None:
            os.remove(os.path.join(rd, key))
        else:
            with open(os.path.join(rd, key), "w") as f:
                f.write("%d\n" % when)
    except OSError:
        pass


def _aside(live, vers):
    """A plain-directory ~/.claude/fleet (an own copy, a checkout) moves to
    <vers>/<its HEAD> — kept, never deleted. -> where it went."""
    rc, out, _ = run(["git", "-C", live, "rev-parse", "HEAD"], timeout=30)
    key = out if rc == 0 and SHA_RE.match(out) else "own-%d" % int(now())
    if os.path.lexists(os.path.join(vers, key)):
        key = "%s-%d" % (key, int(now()))
    os.makedirs(vers, exist_ok=True)
    os.rename(live, os.path.join(vers, key))
    return os.path.join(vers, key)


def _prune_login_versions(live, vers):
    """What is left under ~/.claude/fleet.versions once the login points at
    <root>/current — every version dir (install-sync's checkouts, a copy moved
    aside) is retired, and goes once FLEET_INSTALL_VERSIONS_KEEP_SECS (7 days —
    the sessions still running from it) has passed. Nothing installs from there.
    When no version dir is left, the whole ~/.claude/fleet.versions goes."""
    if not os.path.isdir(vers) or os.path.islink(vers):
        return
    keep = os.path.basename(os.path.realpath(live)) if os.path.realpath(live).startswith(vers + os.sep) else ""
    ttl = env_num("FLEET_INSTALL_VERSIONS_KEEP_SECS", 604800)
    for n in os.listdir(vers):
        d = os.path.join(vers, n)
        if n.startswith(".") or n == keep or os.path.islink(d) or not os.path.isdir(d):
            continue
        t = (_read_lines(os.path.join(vers, ".retired", n)) or [""])[0]
        if not t.isdigit():
            _retire(vers, n, now())
            continue
        elif now() - int(t) < ttl:
            continue
        shutil.rmtree(d, ignore_errors=True)
        if not os.path.lexists(d):
            _retire(vers, n)
    left = [n for n in os.listdir(vers) if not n.startswith(".")]
    sh = os.path.join(vers, ".shared")
    if not left and not (os.path.isdir(sh) and os.listdir(sh)):
        shutil.rmtree(vers, ignore_errors=True)


def point(sha, frm=None, apply=True):
    """Run AS the login (issue #4669): ~/.claude/fleet → <root>/current (the
    release <sha> names, which must be current), then that version's
    fleet-install-apply.sh --tree-from <the release before> --tree-to <root>/<sha>
    (daemons reloaded, hooks merged, skills installed). <frm> is the release the
    machine moved from (a switch, a rollback); else the one the login stood on.
    Already pointed and no <frm>: nothing to apply. Prints ONE line `pointed …`
    (or `at …`); rc 1 = not moved."""
    root = env("FLEET_NODE_ROOT", fns.DEFAULT_ROOT)
    home = os.environ.get("HOME") or os.path.expanduser("~")
    live = os.path.join(home, ".claude", "fleet")
    vers = live + ".versions"
    cur = os.path.join(root, "current")
    new = os.path.join(root, sha)
    if not SHA_RE.match(sha) or not os.path.isdir(os.path.join(new, "bin")):
        print("point: no release %s under %s" % (sha[:12], root), file=sys.stderr)
        return 1
    if link_sha(cur) != sha:
        print("point: %s is not the release %s names (%s)" % (sha[:12], cur, (link_sha(cur) or "none")[:12]),
              file=sys.stderr)
        return 1
    old = os.path.join(root, frm) if frm and frm != sha and SHA_RE.match(frm) \
        and os.path.isdir(os.path.join(root, frm, "bin")) else None
    was = None
    if not pointed(live, root) and os.path.lexists(live):
        try:
            if os.path.islink(live):
                was = os.path.realpath(live)
                if old is None and os.path.isdir(was):
                    old = was
            elif os.path.isdir(live):
                was = _aside(live, vers)
                old = old or was
        except OSError as e:
            print("point: moving %s aside: %s" % (live, e), file=sys.stderr)
            return 1
    if not pointed(live, root):
        try:
            os.makedirs(os.path.dirname(live), exist_ok=True)
            swap_link(live, cur)
        except OSError as e:
            print("point: switching %s: %s" % (live, e), file=sys.stderr)
            return 1
    said = "no apply"
    ap = os.path.join(live, "bin", "fleet-install-apply.sh")
    if apply and old and os.path.isdir(old) and os.path.realpath(old) != os.path.realpath(new) \
            and os.path.exists(ap):
        ok = os.path.basename(old)[:40]
        rc, out, err = run(["/bin/bash", ap, "--tree-from", old, "--tree-to", new, "--root", live,
                            "--from", ok if SHA_RE.match(ok) else "none", "--to", sha],
                           timeout=FOLLOW_SECS)
        said = ([l[len("apply: "):] for l in (out + "\n" + err).splitlines() if l.startswith("apply: ")]
                or ["apply exit %d: %s" % (rc, ((err or out).strip().splitlines() or [""])[-1][:120])])[-1]
    if was and was.startswith(vers + os.sep):
        _retire(vers, os.path.basename(was), now())
    _prune_login_versions(live, vers)
    if was is None and not old:
        print("at %s — ~/.claude/fleet → %s" % (sha[:12], cur))
        return 0
    print("pointed %s → %s (%s) · apply: %s" % (
        os.path.basename(old)[:12] if old else "none", sha[:12], cur, said))
    return 0


# ------------------------------------------- a pod whose runtime is the sidecar's
POD_REPORT_DEFAULT = "/run/fleet-pod-report"
POD_OLD_ROOT = "/var/db/fleet-node/runtime"    # the image-owned layout's, the login's own


def _write_report(d, name, obj):
    os.makedirs(d, exist_ok=True)
    tmp = os.path.join(d, ".%s.%d" % (name, os.getpid()))
    with open(tmp, "w") as f:
        json.dump(obj, f, sort_keys=True)
    os.replace(tmp, os.path.join(d, name))


def proc_releases(root):
    """Release shas a process here stands on by its executable or working
    directory under <root> (Linux /proc; what `ps` argv cannot say for a binary
    started through `current`). An unreadable /proc says nothing."""
    out = set()
    roots = {os.path.realpath(root).rstrip("/") + os.sep}
    try:
        pids = [x for x in os.listdir("/proc") if x.isdigit()]
    except OSError:
        return out
    for pid in pids:
        for what in ("exe", "cwd"):
            try:
                t = os.path.realpath(os.path.join("/proc", pid, what))
            except OSError:
                continue
            for r in roots:
                if t.startswith(r):
                    head = t[len(r):].split(os.sep, 1)[0]
                    if SHA_RE.match(head):
                        out.add(head)
    return out


def pod_report(p):
    """Run AS the login in the pod's `fleet` container (the supervisor's
    pod-report task): <report>/health.json — the release the daemon RUNS (so the
    sidecar waits for the restart), the FAIL rows of this machine's doctor, now —
    and <report>/in-use.json — every release a process here stands on. The
    sidecar trusts neither for anything but its own pod's verify and prune."""
    d = env("FLEET_POD_REPORT_DIR", POD_REPORT_DEFAULT)
    st = read_json(p.sup.state_file, {}) or {}
    runtime = (st.get("supervisor") or {}).get("runtime")
    rows = doctor_rows(p)
    fail = sorted(set(r[1] for r in rows if r[0] == "FAIL"))
    _write_report(d, "health.json", {"runtime": runtime, "current": link_sha(p.current), "at": now(),
                                     "fail": fail})
    used = process_releases(p.root)
    if used is not None:
        used = set(used) | proc_releases(p.root) | ({runtime} if runtime else set())
        _write_report(d, "in-use.json", {"at": now(), "releases": sorted(used)})
    print("pod-report: %s · %d FAIL%s" % ((runtime or "?")[:12], len(fail), (" (%s)" % ", ".join(fail)) if fail else ""))
    return 0


def pod_follow(p):
    """Run AS the login (the supervisor's pod-follow task): the login's
    ~/.claude/fleet onto <root>/current and that release's apply, once per move
    of what its apply reads (#4670's rule: the release's home inputs hash). The
    first time on the sidecar's runtime it comes from the image-owned layout's
    own copy (POD_OLD_ROOT), which goes once nothing stands on it.

    Each follow also runs link-account for this login: the container ran it
    once, at its start (fleet-node-linux.py activate), against the release it
    started on — so a release the sidecar moved in place whose account_target
    differs (#5959: a bare-agent pod's ~/.local/bin/codex → bin/pod-agent/codex)
    never reached the link until the container restarted. link_account is
    idempotent (a link already right is not touched); a note it leaves (an own
    install at the link's place) is said, never this task's failure."""
    cur = link_sha(p.current)
    if not cur:
        print("pod-follow: no %s yet" % p.current, file=sys.stderr)
        return 1
    home = os.environ.get("HOME") or os.path.expanduser("~")
    live = os.path.join(home, ".claude", "fleet")
    rec_f = os.path.join(p.state, "pod-follow.json")
    rec = read_json(rec_f, {}) or {}
    want = home_hash(p.rel(cur))
    if pointed(live, p.root) and rec.get("sha") == cur:
        rc = 0
    elif pointed(live, p.root) and want is not None and rec.get("applied") == want:
        rec["sha"] = cur
        rc = 0
    else:
        frm = rec.get("sha") if rec.get("sha") and os.path.isdir(p.rel(rec["sha"])) else None
        rc = point(cur, frm=frm)
        if rc == 0:
            rec.update(sha=cur, applied=want, at=now())
    write_json(rec_f, rec)
    if rc == 0:
        try:
            login = pwd.getpwuid(os.geteuid()).pw_name
        except KeyError:
            login = os.environ.get("USER") or ""
        if login and link_account(login) != 0:
            print("pod-follow: link-account left a note (above)", file=sys.stderr)
    old = env("FLEET_POD_OLD_ROOT", POD_OLD_ROOT)
    if rc == 0 and pointed(live, p.root) and os.path.realpath(old) != os.path.realpath(p.root) \
            and os.path.isdir(old) and not os.path.islink(old):
        used = process_releases(old)
        if used is not None and not used and not proc_releases(old):
            shutil.rmtree(old, ignore_errors=True)
            print("pod-follow: removed the image-owned layout's runtime %s" % old)
    return rc


def release_copy():
    """Run AS the login being released (`account release`, issue #2774): its
    ~/.claude/fleet (a link to <root>/current) becomes an OWN copy — the same
    files, copied — that is a checkout of one commit `fleet-release: <sha>
    seq=<n>` (what fleet-install-sync.sh's hub road imports, #2773), so the login
    lives and follows on its own after the machine lets it go. Not on the
    runtime: nothing."""
    root = env("FLEET_NODE_ROOT", fns.DEFAULT_ROOT)
    home = os.environ.get("HOME") or os.path.expanduser("~")
    live = os.path.join(home, ".claude", "fleet")
    vers = live + ".versions"
    sha = linked_sha(live, root)
    if not sha:
        print("own copy already — ~/.claude/fleet is not linked to a runtime")
        return 0
    src = os.path.join(root, sha)
    if not os.path.isdir(src):
        print("release-copy: the runtime's %s is gone (%s)" % (sha[:12], src), file=sys.stderr)
        return 1
    key = sha + "-own"
    if os.path.lexists(os.path.join(vers, key)):
        key = "%s-own-%d" % (sha, int(now()))
    os.makedirs(vers, exist_ok=True)
    tmp = os.path.join(vers, ".copying.%d" % os.getpid())
    shutil.rmtree(tmp, ignore_errors=True)
    seq = (read_json(os.path.join(src, ".release", "manifest.json"), {}) or {}).get("seq") or 0
    genv = dict(os.environ, GIT_AUTHOR_NAME="fleet-release", GIT_AUTHOR_EMAIL="fleet-release@localhost",
                GIT_COMMITTER_NAME="fleet-release", GIT_COMMITTER_EMAIL="fleet-release@localhost")
    try:
        _build_tree(src, tmp)
        for c in (["git", "init", "-q", "-b", "master", tmp],
                  ["git", "-C", tmp, "add", "-A", "-f", "."],
                  ["git", "-C", tmp, "commit", "-q", "--no-verify", "-m", "fleet-release: %s seq=%d" % (sha, int(seq))]):
            rc, out, err = run(c, timeout=300, env=genv)
            if rc != 0:
                raise OSError("%s: %s" % (" ".join(c[:3]), (err or out).strip()[-160:]))
        os.rename(tmp, os.path.join(vers, key))
    except (OSError, ValueError) as e:
        shutil.rmtree(tmp, ignore_errors=True)
        print("release-copy: %s" % e, file=sys.stderr)
        return 1
    swap_link(live, os.path.join(vers, key))
    print("own copy %s — ~/.claude/fleet no longer links to %s" % (key, root))
    return 0


# `root <step>`: this process IS the core's (#3670) — it never asks the core
# (which answers only the seat) and demotes by itself, as a root updater did
ROOT_MODE = False


def core_answers():
    if ROOT_MODE:
        return False
    c = getattr(fns, "core", None)
    return c is not None and c.available()


def core_ask(op, args, timeout=None):
    """One request to the root core (#3555) -> its reply; an error dict when it went."""
    try:
        return fns.core.call(op, args, timeout=timeout)
    except (OSError, ValueError) as e:
        return {"error": "the root core: %s" % e}


def pwd_name():
    try:
        return pwd.getpwuid(os.geteuid()).pw_name
    except KeyError:
        return env("USER", "")


def as_login(login, args, timeout=1200, root=None):
    """`fleet-node-update.py <args…>` demoted to <login> (its HOME / USER /
    TMPDIR / FLEET_CONF_DIR, the runtime's tools first on PATH) -> (rc, out, err).
    With the root core answering, the core runs it (exec-as, #3555): this file
    must then be the one under its <current>/bin/."""
    if core_answers():
        r = core_ask("exec-as", {"login": login, "argv": [os.path.abspath(__file__)] + list(args)},
                     timeout=timeout + 60)
        if r.get("ok"):
            return r.get("rc", 1), r.get("out", ""), r.get("err", "")
        return 1, "", "the root core: %s" % (r.get("why") or r.get("error") or r)
    ident = fns.account_ident(login)
    if ident is None:
        return 1, "", "no such account %s" % login
    uid, gid, home = ident
    root = root or env("FLEET_NODE_ROOT", os.path.dirname(fns.Paths().runtime.rstrip("/")))
    tb = os.path.join(root, "current", "tools", "bin")
    e = {"HOME": home, "USER": login, "LOGNAME": login, "LANG": "en_US.UTF-8",
         "PATH": "%s:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" % tb,
         "FLEET_CONF_DIR": os.path.join(home, ".config", "claude-fleet"),
         "FLEET_NODE_ROOT": root, "FLEET_NODE_STATE": env("FLEET_NODE_STATE", fns.Paths().state)}
    if env("FLEET_INSTALL_VERSIONS_KEEP_SECS", ""):
        e["FLEET_INSTALL_VERSIONS_KEEP_SECS"] = env("FLEET_INSTALL_VERSIONS_KEEP_SECS", "")
    return run(["/bin/sh", "-c", SESSIONS_SH, "fleet-node-update", sys.executable, "-I",
                os.path.abspath(__file__)] + list(args),
               timeout=timeout, env=e, **fns.demote_kw(login, uid, gid, home))


# --------------------------------------------------------------- main -----------
def main(argv):
    cmd = argv[1] if len(argv) > 1 else "status"
    rest = argv[2:]
    if cmd in ("-h", "--help", "help"):
        print(__doc__)
        return 0
    if cmd == "check-release":
        src = rest[0] if rest else "-"
        try:
            raw = sys.stdin.read() if src == "-" else open(src).read()
            check_release(json.loads(raw))
        except (ValueError, IOError, OSError) as e:
            print("release.json: %s" % e, file=sys.stderr)
            return 1
        print("release.json ok")
        return 0
    if cmd == "pinned-artifacts":
        src = rest[0] if rest else "-"
        try:
            raw = sys.stdin.read() if src == "-" else open(src).read()
            names = pinned_artifacts(json.loads(raw), rest[1:] or ["darwin-arm64"])
        except (ValueError, IOError, OSError) as e:
            print("release.json: %s" % e, file=sys.stderr)
            return 1
        print("\n".join(names))
        return 0
    if cmd == "link-account" and rest:
        return link_account(rest[0])
    if cmd == "point" and rest:
        frm = rest[rest.index("--from") + 1] if "--from" in rest[1:-1] else None
        return point(rest[0], frm=frm, apply="--no-apply" not in rest[1:])
    if cmd == "release-copy":
        return release_copy()
    if cmd in ("pod-report", "pod-follow"):
        if env("FLEET_NODE_UPDATE_OWNER", "hub") != "sidecar":
            print("fleet-node-update: %s is for a pod whose runtime is its updater sidecar's "
                  "(FLEET_NODE_UPDATE_OWNER=sidecar)" % cmd, file=sys.stderr)
            return 2
        return (pod_report if cmd == "pod-report" else pod_follow)(P())
    if cmd == "install-state" and rest:
        # (internal, AS the login, #3670) what the seat may not read in its home
        login = env("USER", "") or pwd_name()
        ident = fns.account_ident(login) or (os.geteuid(), os.getegid(), os.path.expanduser("~"))
        print(json.dumps(install_state(login, ident, os.path.join(ident[2], ".claude", "fleet"), rest[0],
                                       at="--at" in rest[1:]), sort_keys=True))
        return 0
    p = P()
    if cmd == "root" and len(rest) == 1:
        # the seated updater's root half (#3670): run by the root core's `update
        # {step}` from the release it switched to — never by the seat itself
        if os.geteuid() != 0 and env("FLEET_NODE_TEST", "") != "1":
            print("fleet-node-update: root <step> is the root core's to run", file=sys.stderr)
            return 1
        global ROOT_MODE
        ROOT_MODE = True
        p.seated = False
        u = Updater(p, root=True)
        if rest[0] == "outside":
            notes = u.sync_outside()
        elif rest[0] == "credsep":
            notes = u.sync_credsep()
        elif rest[0] == "prune":
            notes = ["removed %s" % x[:12] for x in u.prune()]
        else:
            print("fleet-node-update: root outside|credsep|prune", file=sys.stderr)
            return 2
        u.save()
        for n in notes:
            print("NOTE %s" % n)
        return 0
    if cmd == "follow" and rest:
        # `account adopt` (issue #2714): the login's links and install onto the
        # release at once, not on the next tick; the tick's state is not written
        if os.geteuid() != 0 and env("FLEET_NODE_TEST", "") != "1":
            print("fleet-node-update: follow runs as the login it names — the machine daemon's root does it",
                  file=sys.stderr)
            return 1
        u = Updater(p)
        notes = u.link_accounts(only=rest[0]) + u.follow_installs(only=rest[0])
        for n in notes:
            print(n, file=sys.stderr)
        return 1 if notes else 0
    if cmd == "release-install" and rest:
        # `account release` (issue #2774): the login's linked install becomes an
        # own copy before the machine lets it go
        if os.geteuid() != 0 and env("FLEET_NODE_TEST", "") != "1":
            print("fleet-node-update: release-install runs as the login it names — the machine daemon's root does it",
                  file=sys.stderr)
            return 1
        rc, out, err = as_login(rest[0], ["release-copy"], timeout=600, root=p.root)
        for line in (out + "\n" + err).strip().splitlines():
            print(line, file=sys.stderr if rc else sys.stdout)
        return rc
    if cmd == "codesign":
        if not codesign:
            sys.stderr.write("fleet_node_codesign.py is not beside this updater\n")
            return 2
        return codesign.main(["fleet_node_codesign.py"] + (rest or ["status"]))
    if cmd == "doctor":
        rows = doctor_rows(p)
        for lvl, row, msg in rows:
            print("  %-4s  %-8s %s" % (lvl, row, msg))
        print("  INFO  %s" % versions_line(p)[len("version  "):])
        return sum(1 for r in rows if r[0] == "FAIL")
    if cmd == "versions":
        if "--json" in rest:
            print(json.dumps(versions_json(p), sort_keys=True))
            return 0
        print(versions_line(p))
        return 0
    if cmd == "status":
        st = read_json(p.file, None)
        if st is None:
            if "--check" not in rest:
                print("update  not set up (no %s)" % p.file)
            return 2 if "--check" in rest else 0
        if "--json" in rest:
            print(json.dumps(st, indent=1, sort_keys=True))
            return 0
        line = "update  %s · %s · current %s · phase %s · %s" % (
            st.get("result", "-"), iso(st.get("at")), (link_sha(p.current) or "none")[:12],
            st.get("phase", "idle"), st.get("reason", ""))
        print(line)
        sf = sig_failure(st, p)
        pinned, signer, served = key_ids(p, hub=bool(sf) or "--keys" in rest)
        print("key     pinned %s · current release signed by %s%s" % (
            pinned or "none (%s)" % p.pubkey, signer or "?",
            (" · hub serves %s" % (served or "? (unreadable)")) if (sf or "--keys" in rest) else ""))
        if sf:
            print("        %s failed its signature check: %s" % (sf[0][:12], sf[1].get("reason", "")))
        if not hold_cap():
            print("hold    off — a new stable switches at once, EPIC batch or not "
                  "(FLEET_EPIC_HOLD_CAP_SECS=<secs> turns the capped hold on, #2934)")
        elif (st.get("hold") or {}).get("since"):
            h = st["hold"]
            print("hold    EPIC batches since %s (one clock for the machine, cap %dm)%s" % (
                iso(h["since"]), hold_cap() // 60,
                " · released for %s" % h["released"][:12] if h.get("released") else ""))
        fl = fetch_line(p)
        if fl:
            print("fetch   %s" % fl)
        if "--check" in rest:
            bad = st.get("result") in ("failed", "rolled-back", "skipped", "refused") or bool(sf) or (
                st.get("phase") != "idle" and now() - (st.get("at") or 0) > 3600)
            return 1 if bad else 0
        return 0
    if cmd == "tick":
        if p.seated:
            # the seat (#3670): download + check into staging; the switch is the core's
            if not core_answers():
                print("fleet-node-update: seated, and the root core does not answer — nothing switches until it "
                      "does", file=sys.stderr)
                return 1
        elif os.geteuid() != 0 and env("FLEET_NODE_TEST", "") != "1":
            print("fleet-node-update: tick swaps the root runtime — the machine daemon runs it as root",
                  file=sys.stderr)
            return 1
        os.makedirs(os.path.dirname(p.lock), exist_ok=True)
        lk = os.open(p.lock, os.O_RDWR | os.O_CREAT, 0o644)
        try:
            fcntl.flock(lk, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            print("fleet-node-update: another tick holds %s" % p.lock, file=sys.stderr)
            return 3
        return Updater(p).tick()
    print("usage: fleet-node-update.py tick|status [--json|--check|--keys]|doctor|versions|check-release <f>",
          file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
