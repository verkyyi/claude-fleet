#!/usr/bin/env python3
"""fleet-node-supervisor.py — the machine's ONE fleet daemon (issue #2331, EPIC #2329 C3).

`com.claude-fleet.node` runs this as root under launchd (KeepAlive). It does the
machine's work ONCE, however many logins the machine carries:

  * children  — long-running programs it keeps up: the shared credential proxy
                (today's `cred-proxy-shared` launcher) and, from C5, the node
                program. A child that dies is restarted after a backoff that
                doubles on every quick death (1 s … FLEET_NODE_BACKOFF_MAX) and
                resets once it has stayed up FLEET_NODE_BACKOFF_RESET seconds.
                While a child's OLD LaunchDaemon is still installed, launchd owns
                it and this daemon only reports it (`legacy`) — 共同约定 5.
  * tasks     — the machine-level periodic jobs (diskguard, memguard, the orphan
                watchdog, Spotlight off and a static desktop on a Mac …), each run as at most ONE copy: a task still running
                when it is due again is skipped, and every run holds
                `locks/<task>.lock`, so a hand-run `tick` cannot double it either.
  * accounts  — the account-level jobs (issue #2332, C4): ONE table, read from
                the runtime's `launchd/com.claude-fleet.*.plist.tmpl` (every unit
                but the machine-level ones), run for every account the daemon
                MANAGES, each demoted to that account (initgroups/setgid/setuid)
                with its HOME / USER / PATH / FLEET_CONF_DIR / TMPDIR — an interval
                unit as a task, a KeepAlive unit (the spinner) as a child.
                The template's own interval, environment and log paths; the log
                is opened by the demoted process, never by root. One account's
                failing task never touches another's. No account runs a proxy of
                its own (issue #4674): an account on the machine's shared
                credential proxy (credsep.json "shared") has its relay pass
                renewed by `cred-relay` (`fleet-cred-proxy.sh relay-tick`, issues
                #3524, #4674 — ACCOUNT_BUILTIN, no template) — run only when the
                shared proxy asks (`relay-want.<login>`, issue #3561).
                A unit conf/node-tasks.tsv marks `session` (the spinner)
                runs only while the login's collector publishes a session count
                above 0 (issue #3671); a restart adopts a live account unit by its
                own process (the wrapper sh exec'd), an orphaned copy is stopped,
                and an earlier run's still-running task is never doubled.
                An account becomes managed by `account adopt <login>`: its own
                fleet LaunchAgents / LaunchDaemons are booted out and moved to the
                attic (kept until released); one that will not unload puts every
                one back. Its own node agent (com.ccquota.agent.<login>, #2387)
                moves with them, and only once all are out its settings — the
                agent plist's CCQUOTA_* / FLEET_CONF_DIR + its node.env's CCQUOTA_*
                (a separated login's from the credsep store) — land in
                <state>/logins/<login>.env (root 0600), where the machine's one
                node program (C5) serves it from; that child restarts whenever
                logins/ changes — held while an account op it runs is in its
                book (<state>/agent/<login>/account-ops.json, #2918: opening a
                login writes that .env mid-op), at most FLEET_NODE_RELOAD_HOLD
                (960 s). `account release <login>` is the way back, one
                command: the env goes first, then the old services come back.
                expected.json's `accounts` (C2), when present, narrows who runs.
  * services  — the login-level register (issue #2525, EPIC #2524 C1): a program a
                person keeps running as themselves is one root-owned entry,
                <state>/logins/<login>/services/<name>.json, which this daemon runs
                as a child demoted to that login — kept up with the children's
                backoff, its output in <log>/logins/<login>/<name>.log, the
                credentials it names injected at start from
                <state>/logins/<login>/creds/. `fleet service` (bin/fleet-service.sh)
                is the person's command; `status --json` carries `services[]`.
                `service move` hands one entry to another login whole — its
                paths[], log and credentials with it (issue #2528); `account
                release` refuses (6) while the login still has entries.
                Its second kind, `kind: task` (issue #2529, C5), is a scheduled agent
                session: at each slot (`at` / `cron`, a tz) the daemon runs
                bin/fleet-task-run.sh as the login — the login's own dash-raw-session.sh
                opens the session — retries a failed run, then marks it failed and
                writes an alert. `fleet task` (bin/fleet-task.sh) is its command.
  * update    — the machine's one updater (issue #2334, C6): a task like the
                rest (fleet-node-update.py tick). When it moves `current` it asks
                this daemon to restart (<state>/update-restart.json): the daemon
                stops its children and exits, and launchd starts the new code.
  * entry     — the address's entry port (issue #3070, EPIC #3067 C3), only with
                FLEET_ENTRY=1 (the environment, else machine.env): a SECOND sshd
                (`sshd -D -e -f <state>/entry/sshd_config`, its own host key, port
                FLEET_ENTRY_PORT = 22022) as a child, reloaded by SIGHUP; its keys
                files <state>/entry/keys/<login> (root 0644) written only from the
                hub's list (`entry pull`, run by the node program on an entry_keys
                push) and put back every FLEET_ENTRY_EVERY when someone else changed
                them; AllowUsers = the list's taken-over, non-admin logins — none ⇒
                no config, no listener. The system's sshd is never touched.
                `entry reach` (issue #3072, C6; the node program runs it every 5
                minutes): the global IPv6, the router asked to forward the port
                (FLEET_ENTRY_PORTMAP), POSTed to the hub, which dials each address
                and answers; <state>/entry/reach.json feeds the doctor's `public` row.
  * ci-runner — the machine's one test runner (issue #3144, EPIC #3139 C5), only
                while <state>/ci.env exists: bin/fleet-ci-runner.py `loop` as a
                child (restarted on a new ci.env); its word, <state>/ci-runner.json,
                goes into state.json `ci_runner` and the status `ci-runner` line;
                its login (fleet-ci) is one of the tenants the doctor checks.
  * sweep     — fleet plist leftovers (`*.plist.bak*`, `.pre-move`, `.retired*`,
                `.disabled*` …) in /Library/LaunchDaemons and every login's
                ~/Library/LaunchAgents are MOVED to the attic
                (`/var/db/fleet-node/attic/`), kept FLEET_NODE_ATTIC_DAYS (7) days,
                and can be put back (`attic restore <id>`). On a managed machine
                (expected.json) a fleet unit OUTSIDE its expected set is booted out
                and moved there too (issue #2981): a machine unit this daemon does
                not run, a taken-over login's left behind, a gone login's, and a child's old LaunchDaemon
                once the child can start here (cred-proxy-shared). The expected set:
                this daemon, expected.json's `labels`, <state>/keep-labels, each
                existing login's own credential proxy (credsep.<login>), and every
                unit of an admin login (never taken over, #2842 — its agent is the
                machine's admin node; issue #2997). A
                login not taken over keeps its units, named (`account adopt` is
                its road); a unit that will not unload stays, named; a running
                process named in FLEET_NODE_SWEEP_HOLD (never a command line that
                merely names it — issue #2991) holds every removal until the next sweep.
                The admin login's own units with nothing left to do go too (issue
                #4363, expected.json or not): com.claude-fleet.<admin>.<unit> whose
                unit this release ships no template for (dispatch), and its
                install-sync once its ~/.claude/fleet stands on this root (→ current).
                One log line before, one after.
                It also clears a taken-over login that still carries the person's
                client here (issue #2702): `~/.cache/claude-fleet/shell` or a
                `~/.zshrc` line that sources shell/fleet-login.zsh / cw.zsh / the
                old bootstrap block / the fleet's header comment above one
                (shell_hooks, the one rule) — a managed machine is no one's client — by
                running bin/fleet-node-shell-retire.sh --login <login> --if-idle
                itself (issue #2981; a client still running is named and left for
                the next sweep). Handwritten units and the client shell look ONLY
                at the logins this daemon took over (logins/<login>.env): an admin,
                a local user who never used the fleet — not the fleet's, never named.

State survives a restart: `state.json` (0644, so any login's doctor can read it)
carries every task's last run and every child's pid; a restarted supervisor ADOPTS
a child still alive from the last run instead of starting a second one.

Root only ever runs code from the root runtime (共同约定 3,
`/Library/Application Support/claude-fleet/current`), and refuses a script there
that is not root-owned or that a group / other may write.

Usage:
  fleet-node-supervisor.py run                 the daemon loop (what launchd runs)
  fleet-node-supervisor.py tick                one pass: due tasks (waited for) + the sweep
  fleet-node-supervisor.py shell-hooks <zshrc> [--dry-run]
                                               take the fleet's login-shell hook lines out of one
                                               file — the ONE rule (issue #2991); what
                                               fleet-node-shell-retire.sh runs as the login
  fleet-node-supervisor.py status [--json] [--check]
                                               one line per item: what · last run · result.
                                               --check: exit 0 healthy · 1 installed but not
                                               running (stale heartbeat) · 2 not installed ·
                                               3 running, but the hub refuses a login's lane
                                               (令牌失效 · 需要 relogin, issue #2501)
                                               · 4 running, but without Full Disk Access
                                               (the hub's account removes are refused, #2973)
                                               · 5 WEDGED: alive, its main loop stopped (#3086)
                                               · 6 the machine's TCC is stuck: the FDA probe
                                               timed out FLEET_NODE_TCC_STUCK times running —
                                               every user delete fails until sandboxd is
                                               restarted (issue #3167)
                                               · 7 running, but the root core it has (or,
                                               seated, needs) does not answer (issue #3810)
  fleet-node-supervisor.py tenants [--json] [--check]
                                               the taken-over logins' abilities (issue #2842):
                                               admin group · sudo rules · sudoers. --check: exit
                                               0 none can · 1 one can (the doctor's FAIL) · 2 no
                                               taken-over login · 3 the sudo half unread (not
                                               root, no daemon reading yet). `account adopt`
                                               refuses (5) a login that can.
  fleet-node-supervisor.py seats [--json] [--check]
                                               a personal account runs no fleet machine or
                                               management service (issue #3556): the process
                                               table + the system's unit files. --check: exit 0
                                               none · 1 one does (the doctor's FAIL, named) ·
                                               2 not a managed machine · 3 only the admin agent,
                                               before its role account _fleetadmin exists (C15)
  fleet-node-supervisor.py entry pull [--version N] | apply <file|-> [--force] | ensure | status [--check]
                                               the entry port (#3070): pull the hub's list
                                               (0 applied · 1 the hub did not answer, the
                                               last list stands · 3 off); apply a list in
                                               hand; one converge pass; --check is the
                                               doctor's row (0 ok · 1 WARN · 2 off)
  fleet-node-supervisor.py sweep [--dry-run]   the leftover sweep, now
  fleet-node-supervisor.py admin-handover [--dry-run]
                                               the admin login's old node agent
                                               (com.ccquota.agent.<admin> / ccquota-agent-<admin>
                                               .service) into the attic once the seat's own
                                               agent is connected and the old one's
                                               account-ops.json holds nothing (issue #3725; the
                                               sweep does it too, every 5 min while one waits):
                                               0 none left · 3 waiting · 1 one would not unload
  fleet-node-supervisor.py attic [list | restore <id> | purge]
  fleet-node-supervisor.py service add|rm|stop|start|restart|move|run|schedule|cred|ls|logs …
                                               the login-level register (#2525; writes as root,
                                               ls / logs as anyone who may read them)
  fleet-node-supervisor.py install | uninstall write / remove the LaunchDaemon (root)
  fleet-node-supervisor.py install --seat      make the daemon's own account (_fleetnode /
                                               fleetnode) and move the daemon onto it in the
                                               same step, its children handed over (#3668);
                                               needs the root core answering
  fleet-node-supervisor.py install --check     exit 0 = already installed as install writes it
                                               and loaded (fleet-node-install.sh, #2330)
  fleet-node-supervisor.py account [list | adopt <login> | release <login> [--force] | manages <login>]
                                               the account half (#2332); manages: exit 0 = this
                                               daemon runs <login>'s tasks (install-apply, doctor)
  fleet-node-supervisor.py account dev <login> [on|off]
                                               root's consent (issue #2779): <login> may point its
                                               ~/.claude/fleet at its own checkout (`fleet host dev
                                               on`) and the machine updater leaves that link alone
                                               until `off`; no argument prints the consent
  fleet-node-supervisor.py account forget <login> [--force]
                                               a login being DELETED (fleet-login-remove.sh, #2924):
                                               its tasks stop, its entry and logins/<login>.env go,
                                               its attic copies are never loaded back; release of a
                                               login no longer on the machine does only this
  fleet-node-supervisor.py account adopt <login> --rejoin [--hub <url>]
                                               a new node token for <login> on the machine's hub
                                               (machine.env; --hub names another): the machine
                                               vouches for its own login (POST /v1/node/login-token,
                                               a trusted machine only), else its device key asks
                                               (`fleet-login.py node-pass`, run as <login>, issue
                                               #2501); token + hub go into the credential store +
                                               logins/<login>.env, the login's fleet.conf hub lines
                                               follow — the way back when the hub refuses its lane
                                               and after a hub switch; no browser
  fleet-node-supervisor.py account follow-hub [--hub <url>] [--dry-run] [--retire-previous=<endpoint id>]…
                                               every login whose node token (logins/<login>.env or
                                               its credential store) names a hub other than
                                               machine.env's is rejoined there (as --rejoin); one
                                               `follow-hub: <login> ok|failed` line each. `fleet
                                               node install` runs it every time, so a hub switch
                                               that stopped half way is finished by the next run.
                                               A credential store moved ⇒ the machine's shared
                                               credential proxy is reloaded once (`fleet-credsep.py
                                               machine reload`; `credential proxy reload: rc N`),
                                               so its central route follows the new hub.
                                               A 409 root_twin (another live root endpoint under
                                               this machine's name) prints `root-twin: <id>
                                               <enrolled> <last heard> <connected>`; only the
                                               ids named by --retire-previous=<id> (the operator's
                                               word that THAT one is this machine's own earlier
                                               one) are proved with the set-aside key and retired
                                               by the hub (`retired-previous: …`) — never on its own

Seams (sandbox tests, docs/dev/BREAK-IT.md `node-supervisor-dead`):
  FLEET_NODE_STATE      /var/db/fleet-node          FLEET_NODE_LOG   /var/log/fleet-node
  FLEET_NODE_RUNTIME    /Library/Application Support/claude-fleet/current
  FLEET_NODE_DAEMON_DIR /Library/LaunchDaemons      FLEET_NODE_USERS /Users
  FLEET_NODE_LOGIN_PY   fleet-login.py --rejoin runs (default <runtime>/bin/fleet-login.py)
  FLEET_NODE_TABLE      a JSON {"children": [...], "tasks": [...]} that REPLACES the
                        built-in table
  FLEET_NODE_TICK (1 s)  FLEET_NODE_BACKOFF_MAX (60)  FLEET_NODE_BACKOFF_RESET (60)
  FLEET_NODE_IDLE_BACKOFF (1)  the idle beat (issue #4359, EPIC #4354 共同约定 4): once the
                        machine has been idle FLEET_NODE_IDLE_HOLD (120 s) — no login's
                        published working state says working or unknown, no CI job
                        (fleet-idle-cost.py published_idle: files only, no fork) — a task
                        under FLEET_NODE_IDLE_CAP (300 s) runs every
                        min(max(every × FLEET_NODE_IDLE_FACTOR (3), FLEET_NODE_IDLE_FLOOR
                        (60)), FLEET_NODE_IDLE_CAP) instead (a table entry's `idle_every`
                        wins; `"idle": false` keeps its clock); memguard only while the
                        kernel says memory is calm (read in-process). Busy again ⇒ the
                        normal clocks at once. 0 = off. status's `idle` line says which.
  FLEET_NODE_LOGIN_IDLE (1)  the idle-login clocks: a managed login with nothing to do —
                        its own row (fleet_machine_sessions_publish) counts 0 sessions
                        and says `held-v1 0` (none parked, none on a recovery page),
                        and its activity marker `.idle-<login>` has been still — for
                        FLEET_NODE_LOGIN_IDLE_HOLD (600 s) runs its interval units
                        every FLEET_NODE_LOGIN_IDLE_EVERY (300 s; the collector at most
                        0.8 × FLEET_MACHINE_SESSIONS_STALE, so its row stays fresh)
                        instead of their own clocks. A spawn, a session start or any
                        session event touches the marker: every clock back within one
                        read (5 s). Unreadable = not idle. 0 = off. status's
                        `idle logins` line names them.
  FLEET_NODE_ATTIC_DAYS (7)  FLEET_NODE_SWEEP_EVERY (3600)  FLEET_NODE_HEARTBEAT_STALE (120)
  FLEET_NODE_WATCHDOG_SECS (300)  a loop that has not come round this long logs the
                        phase it is stuck in, dumps its stacks and exits 70 for launchd
                        to restart it (0 = off); FLEET_NODE_WATCHDOG_SWEEP_SECS (900)
                        for a pass that sweeps (#3079, #3086) — and for its stop too:
                        FLEET_NODE_STOP_SECS (30) a task still running that long after
                        the stop's TERM is left to run, never waited on (#4144)
  SIGUSR1               `sudo kill -USR1 <pid>` writes every thread's Python stack into
                        supervisor.log and the loop goes on (#3084)
  FLEET_NODE_FDA_TIMEOUT (20)  the Full Disk Access probe (a child) is killed past this
  FLEET_NODE_TCC_STUCK (2)  that many probe timeouts in a row = the machine's TCC is
                        stuck (status --check exit 6, the doctor's FAIL — #3167)
  FLEET_NODE_TEST_HANG <phase>:<fifo>  (FLEET_NODE_TEST=1 only) that phase blocks in an
                        open() of the FIFO — the watchdog drills' wedge
  FLEET_NODE_LAUNCHCTL  launchctl's path ('' = do not load/unload)
  FLEET_NODE_TEST=1     skip the root-ownership check on the runtime
  FLEET_NODE_PASSWD     a JSON {login: {uid, gid, home[, groups, sudo]}} read instead of
                        the passwd database and the tenant check (tests; under
                        FLEET_NODE_TEST only)
  FLEET_NODE_TENANT_EVERY (300)  how often the daemon re-reads the tenants' abilities
  FLEET_ENTRY_SSHD (/usr/sbin/sshd)  FLEET_ENTRY_KEYGEN (/usr/bin/ssh-keygen)  FLEET_ENTRY_EVERY (60)
  FLEET_ENTRY_LSOF  FLEET_ENTRY_DSEDITGROUP (/usr/sbin/dseditgroup on macOS; '' = leave
                        com.apple.access_ssh alone)  FLEET_ENTRY_PULL_SECS (10)
  FLEET_ENTRY_TEST_SETENV  (FLEET_NODE_TEST only) more `K=V …` for the entry's SetEnv
  FLEET_NODE_BREW_PREFIX  __BREW_PREFIX__ in the templates (default /opt/homebrew, or
                        /usr/local when that is where brew is)
  FLEET_NODE_SEAT_NAME  the seat account's name (default _fleetnode / fleetnode; a
                        seam names an existing user)  FLEET_NODE_SEAT_CMD  (tests) run
                        in place of each account-making command
  FLEET_NODE_SEATED=1   (FLEET_NODE_TEST only) this process is the seated daemon
"""
from __future__ import print_function

import datetime
import errno
import faulthandler
import fcntl
import glob
import grp
import json
import os
import plistlib
import pwd
import re
import shutil
import signal
import stat
import subprocess
import threading
import sys
import tempfile
import time

# the root core's client (#3555); a copy of this file without its sibling (an older
# tree, a selftest's sandbox bin) has no core — the old road, byte for byte
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fleet_ps import rows as process_rows
from fleet_tick_lock import acquire as acquire_tick_lock
try:
    import fleet_node_core as core  # noqa: E402
except ImportError:
    core = None

# Existing launchd fixtures run on Linux CI too; this seam never applies on a node.
MAC = sys.platform == "darwin" or (os.environ.get("FLEET_NODE_TEST") == "1"
                                     and "FLEET_NODE_LAUNCHCTL" in os.environ)
LABEL = "com.claude-fleet.node"
# the root core (bin/fleet-node-core.py, #3555): installed beside this daemon,
# never a leftover — the sweep booting it out was how it vanished (#3857)
CORE_LABEL = "com.claude-fleet.node-core"
SYSTEMD_UNIT = "claude-fleet-node.service"
DEFAULT_ROOT = "/Library/Application Support/claude-fleet" if MAC else "/opt/claude-fleet"
# Non-secret managed settings needed by root children AND demoted tenant jobs.
NODE_ENV_KEYS = ("FLEET_NODE_ROOT", "FLEET_NODE_STATE", "FLEET_NODE_RUNTIME", "FLEET_NODE_LOG",
                 "FLEET_NODE_USERS", "FLEET_NODE_SERVICE", "FLEET_NODE_UPDATE_OWNER", "FLEET_NODE_BOOT_ID",
                 "FLEET_CREDSEP_LIB", "FLEET_CREDSEP_ROOT_BASE", "FLEET_CREDSEP_RUN_BASE",
                 "FLEET_CREDSEP_ROLE", "FLEET_NODE_RUN_SSHD", "FLEET_ENTRY", "FLEET_ENTRY_PORT",
                 # one person's pod (#3550): its profile, and the hello's CapUserPod;
                 # the one login it is made for (#3757) and the cluster credential
                 # proxy every session routes to — read by `login open` under the
                 # node program
                 "FLEET_NODE_PROFILE", "FLEET_USER_POD", "FLEET_POD_LOGIN", "FLEET_POD_UID",
                 "FLEET_CRED_CENTRAL_URL",
                 # the hub's in-cluster Service a pod's machine-to-hub calls dial
                 # (#4175): the node program's control link, a login's own proxy
                 "FLEET_HUB_INTERNAL_URL",
                 # a pod whose runtime is its updater sidecar's: where the node
                 # program wakes it and pod-report writes, where its state is read
                 "FLEET_POD_REPORT_DIR", "FLEET_POD_UPDATE_STATE",
                 # the cluster's one door (#3549): its switch and where its host key is mounted
                 "FLEET_DOOR", "FLEET_DOOR_NAMESPACE", "FLEET_DOOR_SECRET",
                 # a container's entry= route (#3213): `entry reach` runs under the node
                 # program, and the hub must knock on the load balancer, not the NAT
                 "CCQUOTA_FLEET_NODE_ROUTES",
                 # the root core (#3555): where it listens, and FLEET_NODE_CORE=0 = the old road
                 "FLEET_NODE_CORE", "FLEET_NODE_CORE_SOCK")


def node_environment():
    return {k: os.environ[k] for k in NODE_ENV_KEYS if os.environ.get(k)}

# A fleet plist name, and a LEFTOVER of one: anything after `.plist`.
FLEET_PLIST_RE = re.compile(r"^(com\.claude-fleet\.|com\.ccquota\.)")
LEFTOVER_RE = re.compile(r"^(com\.claude-fleet\.|com\.ccquota\.).*\.plist\..+$")
# Units the machine runs ONCE (the table below); every other launchd template is
# an account unit (issue #2332). cred-proxy-shared has no template — it is listed
# so an account's adopt never boots the machine's proxy out.
MACHINE_UNITS = ("memguard", "node", "cred-proxy-shared")
# Account units with no launchd template (issue #4674): the per-login proxy's
# template is gone, and what it still did for a login on the shared proxy — renew
# its relay pass when the proxy asks — is this one (fleet-machine-tasks.py
# reads the names: a row of kind unit each).
ACCOUNT_BUILTIN = ("cred-relay",)
# The locale every child is started in (issue #3514): macOS always has
# en_US.UTF-8, a slim Linux image only C.UTF-8 — there en_US.UTF-8 named a locale
# that does not exist, perl warned on every call and python's setlocale raised,
# so the 看台's ⌘P table was never built on linux-a.
NODE_LANG = "en_US.UTF-8" if sys.platform == "darwin" else "C.UTF-8"
ACCOUNT_ENV_DROP = ("UserName", "GroupName")


def env(name, default):
    v = os.environ.get(name)
    return default if v is None or v == "" else v


def env_num(name, default):
    try:
        return float(env(name, default))
    except ValueError:
        return float(default)


class Paths(object):
    def __init__(self):
        self.state = env("FLEET_NODE_STATE", "/var/db/fleet-node")
        self.log = env("FLEET_NODE_LOG", "/var/log/fleet-node")
        self.runtime = env("FLEET_NODE_RUNTIME", os.path.join(env("FLEET_NODE_ROOT", DEFAULT_ROOT), "current"))
        self.daemon_dir = env("FLEET_NODE_DAEMON_DIR", "/Library/LaunchDaemons" if MAC else "/etc/systemd/system")
        self.users = env("FLEET_NODE_USERS", "/Users" if MAC else "/home")
        self.state_file = os.path.join(self.state, "state.json")
        self.attic = os.path.join(self.state, "attic")
        self.attic_index = os.path.join(self.attic, "index.json")
        self.locks = os.path.join(self.state, "locks")
        self.main_lock = os.path.join(self.state, "supervisor.lock")
        self.expected = os.path.join(self.state, "expected.json")
        self.accounts = os.path.join(self.state, "accounts.json")
        self.logins = os.path.join(self.state, "logins")
        self.plist = os.path.join(self.daemon_dir, LABEL + ".plist" if MAC else SYSTEMD_UNIT)


def now():
    return time.time()


def runtime_sha(paths):
    """The release the runtime link names (its directory's name), or None."""
    b = os.path.basename(os.path.realpath(paths.runtime))
    return b if re.match(r"^[0-9a-f]{40}$", b) else None


def iso(t):
    if not t:
        return "-"
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t))


def ago(t):
    if not t:
        return "-"
    s = int(max(0, now() - t))
    if s < 120:
        return "%ds" % s
    if s < 7200:
        return "%dm" % (s // 60)
    if s < 172800:
        return "%dh" % (s // 3600)
    return "%dd" % (s // 86400)


def write_json(path, obj, mode=0o644, gid=None):
    # state.json is a link into the seat's own directory on a seated machine
    # (#3668): the write lands where the link points, and the temporary file is
    # created fresh, never through a name someone else planted
    if os.path.islink(path):
        path = os.path.join(os.path.dirname(path), os.readlink(path))
    d = os.path.dirname(path)
    tmp = os.path.join(d, ".%s.%d" % (os.path.basename(path), os.getpid()))
    try:
        os.unlink(tmp)
    except OSError:
        pass
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(obj, f, indent=1, sort_keys=True)
        f.write("\n")
    if gid is not None:
        os.chown(tmp, -1, gid)       # a group's before the name exists (the seat's: task S9F7)
    os.chmod(tmp, mode)
    os.rename(tmp, path)


def update_verify_due(paths, t, since):
    """True when the updater (fleet-node-update.py) switched a release and its
    settle has passed, so its verify need not wait for the task's next slot."""
    settle = env_num("FLEET_NODE_UPDATE_SETTLE", 30)
    if since < settle:
        return False
    u = read_json(os.path.join(paths.state, "update.json"), None)
    if not isinstance(u, dict) or u.get("phase") != "switched":
        return False
    try:
        return t - float(u.get("switched_at") or 0) >= settle
    except (TypeError, ValueError):
        return False


def update_now_path(paths):
    # the node program running as the seat (#3669) writes it where the seat may
    if seat_agent_on(paths):
        return os.path.join(paths.state, "node", "update-now")
    return os.path.join(paths.state, "update-now")


# the update-now file a seated daemon already took (#3670): <state> is root's, so
# the seat cannot unlink it — the same file never wakes the update twice
_UPDATE_NOW_TAKEN = [None]


def _update_now_key(st):
    return (st.st_ino, st.st_mtime, st.st_size)


def update_now_due(paths):
    """True when a pushed release asked for the update now (issue #3146): the
    machine's node program (`ccquota agent --machine`, root) wrote
    <state>/update-now on the hub's `release {sha}`. Only a regular file root's
    (or this daemon's own user's) counts, and not one already taken."""
    try:
        st = os.lstat(update_now_path(paths))
    except OSError:
        return False
    return stat.S_ISREG(st.st_mode) and st.st_uid in (0, os.geteuid()) \
        and _update_now_key(st) != _UPDATE_NOW_TAKEN[0]


def update_now_take(paths):
    """Consume update-now as the update task starts: a push that lands while it
    runs writes a new file and wakes the next one. The sha it named, or ''."""
    if not update_now_due(paths):
        return ""
    p = update_now_path(paths)
    try:
        with open(p) as fh:
            sha = fh.read(64).strip()
    except OSError:
        sha = ""
    try:
        _UPDATE_NOW_TAKEN[0] = _update_now_key(os.lstat(p))
        os.unlink(p)
    except OSError:
        pass
    return sha if re.match(r"^[0-9a-f]{40}$", sha) else "?"


def read_json(path, default):
    """A JSON file, or `default`. Opened O_NONBLOCK and read only when it is a
    regular file (issue #3086): a FIFO / device planted at the path answers
    `default` at once instead of holding the main loop in open()."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
    except OSError:
        return default
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            os.close(fd)
            return default
        with os.fdopen(fd) as f:
            return json.load(f)
    except (IOError, OSError, ValueError):
        return default


def open_ro(path, follow=False):
    """An fd for root's read of a file in a place it does not keep — a login's
    home, its LaunchAgents, a tenant's log or credential (issue #3084): read_json's
    rule (#3086) for the rest of root's reads — O_NONBLOCK, so a FIFO or a device
    planted there answers at once instead of holding the loop in open(), then
    refused unless it is a regular file; a symlink only when follow. OSError
    otherwise."""
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | (0 if follow else getattr(os, "O_NOFOLLOW", 0)))
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise OSError(errno.EINVAL, "not a regular file", path)
        fcntl.fcntl(fd, fcntl.F_SETFL, fcntl.fcntl(fd, fcntl.F_GETFL) & ~os.O_NONBLOCK)
    except OSError:
        os.close(fd)
        raise
    return fd


def pid_alive(pid):
    if not pid:
        return False
    try:
        os.kill(int(pid), 0)
    except OSError as e:
        return e.errno == errno.EPERM
    return True


def pid_uid(pid):
    try:
        return int(subprocess.check_output(["ps", "-o", "uid=", "-p", str(int(pid))],
                                           stderr=subprocess.DEVNULL).decode().strip())
    except Exception:
        return None


def pid_cmd(pid):
    try:
        return subprocess.check_output(["ps", "-o", "command=", "-p", str(int(pid))],
                                       stderr=subprocess.DEVNULL).decode("utf-8", "replace").strip()
    except Exception:
        return ""


def stop_processes(targets, grace=5.0, reap=None):
    """Stop (pid, owns_group) targets together, including descendants after the
    leader exits (#3135). Only a group we created or verified as pid == pgid is
    passed here; never signal an inherited process group. The deadline is shared
    by the batch, so many strays cannot wedge the supervisor's stop."""
    targets = [(int(pid), group) for pid, group in targets if int(pid) > 1 and int(pid) != os.getpid()]

    def send(pid, group, sig):
        try:
            (os.killpg if group else os.kill)(pid, sig)
            return True
        except OSError as e:
            return e.errno == errno.EPERM

    for pid, group in targets:
        send(pid, group, signal.SIGTERM)
    end = time.monotonic() + grace
    pending = targets
    while time.monotonic() < end:
        if reap:
            reap()  # our exited children must not keep their groups as zombies
        pending = [(pid, group) for pid, group in pending if send(pid, group, 0)]
        if not pending:
            break
        time.sleep(0.05)
    for pid, group in pending:
        # Always address the original group, even if its leader has been reaped.
        send(pid, group, signal.SIGKILL)


def child_group(pid):
    try:
        return os.getpgid(pid) == pid
    except OSError:
        return False


def pid_parent(pid):
    try:
        return int(subprocess.check_output(["ps", "-o", "ppid=", "-p", str(pid)],
                                           stderr=subprocess.DEVNULL, timeout=10).strip())
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def script_process_is(script, args, cmd):
    """A script actually executing, not mentioned in another job's arguments.
    Compare the known path as text: ps does not quote spaces in macOS's
    Application Support. Only a direct script or a plain interpreter may precede
    it, never another script or shell -c payload."""
    tail = " ".join([script] + list(args))
    if cmd == tail:
        return True
    if not cmd.endswith(" " + tail):
        return False
    prefix = cmd[:-len(tail)].strip()
    return bool(re.fullmatch(r"(?:[^\s]+/)?(?:ba|da|z)?sh|"
                             r"(?:[^\s]+/)?(?:python[0-9.]*|Python)(?: -(?:I|u|B|E|s|S|O|OO))*", prefix))


# An OpenSSH listener rewrites its own title (T702): ps shows
# `sshd: /usr/sbin/sshd -D -e -f <cfg> [listener] 0 of 10-60 startups`.
SSHD_TITLE_RE = re.compile(r"^sshd: (.+?) \[listener\]")


def proc_title_cmd(argv0, cmd):
    """The command a process of a job whose argv[0] is <argv0> was started with,
    from what ps shows: an sshd listener's rewritten title gives back its argv;
    anything else is cmd as it is."""
    if os.path.basename(argv0) == "sshd":
        m = SSHD_TITLE_RE.match(cmd)
        if m:
            return m.group(1)
    return cmd


def shared_proxy_pid(ent):
    """The shared launcher's exec'd role-account process, by its public pid
    record AND exact installed script/tenant paths/uid. Root uses this both at
    daemon recovery and through the core's named machine job; the seat never
    needs access to the credential store (#3135)."""
    argv = ent.get("cmd") or []
    if ent.get("name") != "cred-proxy-shared" or not argv or argv[-1] != "shared":
        return None
    launcher = script_of(argv)
    if os.path.basename(launcher) != "fleet-credsep-launch.py":
        return None
    base = env("FLEET_CREDSEP_ROOT_BASE", "/var/db/fleet-cred")
    record = os.path.join(base, ".shared.json")
    if not trusted(record):
        return None
    rec = read_json(record, {})
    if not isinstance(rec, dict):
        return None
    try:
        uid = pwd.getpwnam(rec.get("user") or "_fleetcred").pw_uid
        run = os.path.join(env("FLEET_CREDSEP_RUN_BASE", "/var/run/fleet-cred"), ".shared", "pid")
        with os.fdopen(open_ro(run)) as f:
            pid = int(f.read(64).strip())
    except (OSError, ValueError, KeyError):
        return None
    proxy = os.path.join(os.path.dirname(launcher), "fleet-cred-proxy.py")
    args = ["serve", "--shared", os.path.join(base, ".shared", "tenants.json")]
    if pid > 1 and pid != os.getpid() and pid_uid(pid) == uid and script_process_is(proxy, args, pid_cmd(pid)):
        return pid
    return None


def requirement_met(r):
    """One requirement: a path that exists, a pattern (`*`) that matches something,
    {"line": <file>, "is": "<KEY>=<value>"} — the file holds that very line (one
    it cannot read holds none) — or {"any": [...]}, one of them (issue #4010)."""
    if isinstance(r, dict):
        if "any" in r:
            return any(requirement_met(x) for x in r["any"])
        try:
            with open(r["line"]) as f:
                return any(ln.rstrip("\n") == r["is"] for ln in f)
        except (OSError, KeyError, UnicodeDecodeError):
            return False
    return bool(glob.glob(r)) if "*" in r else os.path.exists(r)


def requirement_text(r):
    if isinstance(r, dict):
        if "any" in r:
            return " or ".join(requirement_text(x) for x in r["any"])
        return "%s in %s" % (r.get("is"), r.get("line"))
    return r


def requires_missing(c):
    """The child's requirements not met yet: a path that does not exist, or a
    pattern (`*`) that matches nothing — `logins/*.env` on an empty directory."""
    return [requirement_text(r) for r in c.get("requires") or [] if not requirement_met(r)]


def dir_sig(d):
    """What a directory holds, as one string: each entry's name, size and mtime.
    A pattern (`*`) is the files it matches, a file is itself (issue #2525)."""
    if "*" in d:
        names = sorted(glob.glob(d))
    elif os.path.isfile(d):
        names = [d]
    else:
        try:
            names = sorted(os.listdir(d))
        except OSError:
            return ""
    out = []
    for n in names:
        try:
            st = os.lstat(os.path.join(d, n))
            out.append("%s:%d:%d" % (n, st.st_size, st.st_mtime_ns))
        except OSError:
            pass
    return "|".join(out)


def reload_sig(r):
    """dir_sig of a child's `reload`: one path / pattern, or a list of them."""
    if isinstance(r, (list, tuple)):
        return "||".join(dir_sig(x) for x in r)
    return dir_sig(r)


def trusted(path, as_root=None):
    """Root runs only a root-owned script no group / other may write, in a dir
    likewise. Off under FLEET_NODE_TEST, and for a non-root supervisor."""
    if as_root is None:
        as_root = os.geteuid() == 0 and env("FLEET_NODE_TEST", "") != "1"
    if not as_root:
        return os.path.exists(path)
    p = os.path.realpath(path)
    while True:
        try:
            st = os.stat(p)
        except OSError:
            return False
        if st.st_uid != 0 or st.st_mode & 0o022:
            return False
        parent = os.path.dirname(p)
        if parent == p:
            return True
        p = parent


def reload_held(c, pid=None):
    """What holds a child's reload (#2918): the first op its `hold` books
    (a glob of JSON files) name as running, by a live pid — "account create
    alice (op …)" — else "". A book left by a dead process holds nothing.
    No book naming one, the child's own process tree still may (#2927): a
    `hold_argv` script running under <pid> — a node program from before the
    book (the release's ccquota trails its tree) writes none, and the restart
    cut its create off all the same."""
    if not c.get("hold"):
        return ""
    for f in sorted(glob.glob(c["hold"])):
        book = read_json(f, {})
        running = book.get("inflight") if isinstance(book, dict) else None
        for op_id, x in sorted((running or {}).items()):
            if isinstance(x, dict) and pid_alive(x.get("pid")):
                return "account %s %s (op %s)" % (x.get("op"), x.get("login"), op_id)
    names = c.get("hold_argv") or []
    if pid and names:
        for cmd in descendant_cmds(pid):
            for n in names:
                if n in cmd:
                    return "%s (under pid %s)" % (cmd[cmd.find(n):][:120], pid)
    return ""


def descendant_cmds(pid):
    """The command lines of every process under <pid> (one `ps`, walked)."""
    try:
        out = subprocess.check_output(["ps", "-axo", "pid=,ppid=,command="],
                                      stderr=subprocess.DEVNULL).decode("utf-8", "replace")
    except Exception:
        return []
    kids, cmds = {}, {}
    for line in out.splitlines():
        f = line.split(None, 2)
        if len(f) < 2 or not f[0].isdigit() or not f[1].isdigit():
            continue
        kids.setdefault(int(f[1]), []).append(int(f[0]))
        cmds[int(f[0])] = f[2] if len(f) > 2 else ""
    seen, todo, res = set(), list(kids.get(int(pid), [])), []
    while todo:
        q = todo.pop()
        if q in seen:
            continue
        seen.add(q)
        res.append(cmds.get(q, ""))
        todo.extend(kids.get(q, []))
    return res


# --------------------------------------------------------------- the table -----
def default_table(paths):
    rt_bin = os.path.join(paths.runtime, "bin")
    cred_lib = env("FLEET_CREDSEP_LIB", "/Library/Application Support/claude-fleet/credsep" if MAC else "/usr/local/lib/claude-fleet/credsep")
    launcher = os.path.join(cred_lib, "fleet-credsep-launch.py")
    table = {
        "children": [
            {"name": "cred-proxy-shared",
             "cmd": ["/usr/bin/python3", "-I", launcher, "shared"],
             "legacy": "com.claude-fleet.cred-proxy-shared",
             # only while the machine has a shared proxy (`fleet-credsep.py machine
             # install`): without its record the launcher exits at once, and a
             # `machine uninstall` stops the daemon's copy (issue #2981)
             "requires": [os.path.join(env("FLEET_CREDSEP_ROOT_BASE", "/var/db/fleet-cred"), ".shared.json")],
             # it runs root's code copy in LIB, which the updater refreshes from
             # `current` on every switch / rollback (issue #2435): a new copy (or a
             # login's <L>.conf) starts it again on the new bytes
             "reload": cred_lib,
             # …without a moment of nobody listening on 18923 (T595): the new one
             # takes the old one's listening sockets (FLEET_CRED_HANDOFF, the
             # launcher passes it on) and the old one drains — so the reload starts
             # the new one first and lets the old one go by itself
             "env": {"FLEET_CRED_HANDOFF": "1"}, "handoff": True,
             # …and the daemon's own restart onto a new release leaves it running:
             # the next daemon adopts it, the reload above decides (T595)
             "keep_on_restart": True},
            # The one node program for every login (C5, #2333): one link to the
            # hub with the machine's token, each login a tenant run as itself.
            # Waits until the machine has its token (machine.env) and at least
            # one login in it (logins/*.env, #2421: an empty directory made
            # ccquota exit 1 once a minute) — the migration writes both, login
            # by login.
            {"name": "node-agent",
             "cmd": [os.path.join(rt_bin, "ccquota"), "agent", "--machine",
                     "--machine-env", os.path.join(paths.state, "machine.env"),
                     "--logins", os.path.join(paths.state, "logins"),
                     "--state", os.path.join(paths.state, "agent")],
             "requires": [os.path.join(paths.state, "machine.env"),
                          os.path.join(paths.state, "logins", "*.env")],
             # it reads its tenants once, at start: an adopt / release (#2387)
             # changes them, and the daemon starts it again on them — the
             # <login>.env files only: a login's services/ (#2525) is not a tenant
             "reload": [os.path.join(paths.state, "logins", "*.env"),
                        # …and machine.env: its token, and FLEET_ENTRY, which
                        # decides whether it follows the entry keys (#3070)
                        os.path.join(paths.state, "machine.env")],
             # …but never under an account op it is running (#2918): opening a
             # login writes that login's .env half way through, and the restart
             # cut off the very create that wrote it. Each tenant's book names
             # the op running; the restart waits for it (reload_held)
             "hold": os.path.join(paths.state, "agent", "*", "account-ops.json"),
             # …and, book or none, the account scripts still running under it
             # (#2927: the release's ccquota predated the book, nothing held)
             "hold_argv": ["fleet-login-new.sh", "fleet-login-remove.sh"],
             # the seat runs it as itself once root switched it there (`install
             # --seat --agent`, #3669): never a job of the core's, which only
             # stops the root copy an older daemon left
             "seat_agent": True,
             "note": "C5 #2333"},
        ],
        "tasks": [
            # One trusted process census for all logins; never stretched by idle
            # backoff. Readers skip an unavailable sample, not run their own ps.
            {"name": "process-snapshot", "every": 5, "idle": False, "timeout": 15,
             "cmd": ["/usr/bin/python3", os.path.join(rt_bin, "fleet_ps.py"), "--publish"]},
            # --watch runs the orphan watchdog too; it is its own task below, all
            # users at once, so it is switched off here (one copy).
            {"name": "diskguard", "every": 60,
             "cmd": ["/bin/bash", os.path.join(rt_bin, "fleet-diskguard.sh"), "--watch"],
             "env": {"FLEET_ORPHAN_CPU_PCT": "0"}},
            # "core": what the root core does for it when one answers (#3555) —
            # the daemon's own child then only asks; no core = cmd, as root
            {"name": "memguard", "every": 10,
             "cmd": ["/bin/bash", os.path.join(rt_bin, "fleet-memguard.sh"), "--once"],
             "core": {"op": "memguard", "args": {"level": "once"}}},
            # macOS file-event leak: one machine clock, even while idle. The
            # seated supervisor uses the core's fixed `machine` job table.
            *([{"name": "fseventsd", "every": 60, "idle": False, "timeout": 90,
                "cmd": ["/usr/bin/python3", "-I", os.path.join(rt_bin, "fleet-fseventsd.py"), "tick"],
                "env": {"FLEET_NODE_STATE": paths.state}}] if MAC else []),
            # Every trial login held to its share of the machine (claude-fleet WACK
            # C4): the hub's fleet.trial.limits, renice → pause on sustained full
            # load, a miner / pool / scan paused at once, home over its size warned
            # and past 120 % paused — the actions through the core's `trial` op.
            # Root's job (the hub's list with the machine's token); nobody on trial
            # here = one GET and nothing else.
            {"name": "trial-guard", "every": env_num("FLEET_TRIAL_GUARD_EVERY", 60), "timeout": 300,
             "cmd": ["/usr/bin/python3", "-I", os.path.join(rt_bin, "fleet-trial-guard.py"), "tick"],
             "env": {"FLEET_NODE_STATE": paths.state}},
            {"name": "orphans", "every": 60,
             "cmd": ["/bin/bash", os.path.join(rt_bin, "fleet-diskguard.sh"), "--orphan-watch"],
             "env": {"FLEET_ORPHAN_ALL_USERS": "1"}},
            # The machine's shared dirs (#2299): /Users/Shared/claude-fleet and its
            # heavy/ + sessions/ root's and 1777, the heavy slots root's 0644, any
            # file planted under another login's name swept — each login its own.
            {"name": "shared-dirs", "every": 60,
             "cmd": ["/usr/bin/python3", "-I", os.path.join(rt_bin, "fleet-shared-dirs.py")]},
            # The machine's ONE reading (#3546, EPIC #3500 C1): memory pressure,
            # total memory, load per core — once every 15 s into <state>/cluster/
            # machine.json, which a login with FLEET_MACHINE_TASKS=off reads instead
            # of probing for itself. "seat": a seated daemon writes it as itself
            # into the cluster/ root made for it (seat_share); no root needed.
            # Idle (#4359): every 45 s — inside the readers' 60 s bound
            # (FLEET_MACHINE_READING_SECS), so none of them probes for itself.
            {"name": "machine-reading", "every": 15, "idle_every": 45, "timeout": 30, "seat": True,
             "cmd": ["/usr/bin/python3", "-I", os.path.join(rt_bin, "fleet-machine-tasks.py"), "tick",
                     "--out", os.path.join(paths.state, "cluster")]},
            # Spotlight off on a managed Mac (#3402): every volume's index and each
            # person's CoreSpotlight knowledge agents — run at the daemon's start
            # (a new machine is off once it is up) and hourly (a macOS update
            # turns indexing back on). <state>/spotlight.keep leaves it on.
            *([{"name": "spotlight", "every": 3600, "timeout": 300,
                "cmd": ["/bin/bash", os.path.join(rt_bin, "fleet-spotlight.sh"), "off", "--tick"],
                "core": {"op": "power", "args": {"profile": "spotlight-off"}}}]
              if MAC else []),
            # A static desktop on a headless managed Mac (#4362): a login running the
            # Aerial wallpaper with no display connected gets a solid picture and no
            # screen saver, once (<state>/wallpaper/<login>; switched back by hand =
            # the person's choice, only the doctor's `wallpaper` row says so). At the
            # daemon's start and hourly; FLEET_KEEP_WALLPAPER=1 / wallpaper.keep skip it.
            *([{"name": "wallpaper", "every": 3600, "timeout": 120,
                "cmd": ["/bin/bash", os.path.join(rt_bin, "fleet-wallpaper.sh"), "off", "--tick"],
                "core": {"op": "power", "args": {"profile": "wallpaper-off"}}}]
              if MAC else []),
            # The one updater (C6, #2334): every part of the machine to the hub's
            # release, or none. A switch ends in a restart request (below). A new
            # stable the hub pushes (issue #3146: the node program writes
            # <state>/update-now) runs it at once — task_due; the clock stays.
            # "seat": a seated daemon runs it AS ITSELF (#3670) — it downloads and
            # checks into <state>/staging and asks the root core to switch
            {"name": "update", "every": env_num("FLEET_NODE_UPDATE_EVERY", 300), "timeout": 1800, "seat": True,
             "cmd": ["/usr/bin/python3", "-I", os.path.join(rt_bin, "fleet-node-update.py"), "tick"]},
            # Every fleet login separated, by the machine itself (#4607): one not
            # separated (an old login, one a person opened by hand, one put back) is
            # taken into the credential store as a tenant of the shared proxy —
            # nobody types a sudo. Root's job (no "seat": a seated daemon asks the
            # core to run it by this name). Each try is a line of
            # /var/log/fleet-cred/enforce.log, the verdicts <state>/credsep-enforce.json,
            # which the doctor's credsep-logins row reads; a login it cannot take
            # in fails the task and stays red there.
            {"name": "credsep-enforce", "every": env_num("FLEET_CREDSEP_ENFORCE_EVERY", 300), "timeout": 900,
             "cmd": ["/usr/bin/python3", "-I", os.path.join(rt_bin, "fleet-credsep.py"), "machine", "enforce"],
             "env": {"FLEET_NODE_STATE": paths.state}},
        ],
        # None = the runtime's launchd templates (account_units); a table file may
        # give the list itself, in account_units' shape.
        "account": None,
    }
    if env("FLEET_NODE_UPDATE_OWNER", "hub") in ("image", "sidecar"):
        table["tasks"] = [t for t in table["tasks"] if t["name"] != "update"]
        table["tasks"].append({"name": "credential-pool", "every": 300, "timeout": 180,
                               "cmd": ["/usr/bin/python3", "-I", os.path.join(rt_bin, "fleet-credsep.py"),
                                       "machine", "pool-sync"]})
    if not MAC and env("FLEET_NODE_RUN_SSHD", "0") == "1":
        table["children"].append({"name": "sshd", "cmd": ["/usr/sbin/sshd", "-D", "-e"]})
    if not MAC:
        # A Linux machine that opens its own logins (FLEET_NODE_ACCOUNT_OPS=1,
        # the installer's default) starts its node program with none: the hub's
        # first create comes down this program's own link, so waiting for the
        # logins/*.env only that create writes left a new machine's first login
        # pending until it failed (#4010; the pod's #3554). The Go side runs a
        # link with no tenant only there (RunMachine's AccountOpener).
        for c in table["children"]:
            if c["name"] == "node-agent":
                c["requires"] = [{"any": [r, {"line": os.path.join(paths.state, "machine.env"),
                                              "is": "FLEET_NODE_ACCOUNT_OPS=1"}]}
                                 if isinstance(r, str) and r.endswith("*.env") else r
                                 for r in c["requires"]]
    if user_pod():
        # One person's pod (#3550, EPIC #3500 C5): the machine-level loops are
        # the cluster's (its one ops copy) — only the updater that moves this
        # pod's own runtime stays. Its children are its own (agent, proxy, sshd).
        table["tasks"] = [t for t in table["tasks"] if t["name"] in USER_POD_TASKS]
    if pod_own():
        # …and once it runs as its login (#3757): no task at all — the runtime is
        # the image's, nothing is leased — and of the children the node program
        # and the machine's proxy (issue #4674): the same `serve --shared` a
        # managed machine runs, as the login, its one tenant routing central
        # (pod_login_open writes <conf>/cred-proxy/machine.json); sshd is the
        # pod's other container
        table["tasks"] = pod_sidecar_tasks(rt_bin)
        table["children"] = [c for c in table["children"] if c["name"] == "node-agent"] + pod_proxy_child(paths)
        # …which starts with no login: the hub's create for the pod's one login
        # comes down this program's own machine link, so it may not wait for a
        # logins/*.env only that create writes (#3554 — the pod sat pending)
        for c in table["children"]:
            c["requires"] = [r for r in c["requires"] if isinstance(r, str) and not r.endswith("*.env")]
    if door_profile():
        # The cluster's one door (#3549, EPIC #3500 C4): its sshd (the entry child)
        # and its pull, nothing else — no node program, no login, no machine loop.
        table["children"], table["tasks"], table["account"] = [], [], []
    return table


# A user pod keeps only these machine tasks (#3550): the rest run once for the
# cluster, never once per person.
USER_POD_TASKS = ("update", "credential-pool")


def user_pod():
    """FLEET_NODE_PROFILE=user-pod (extras/managed-node/render.py --user-pod)."""
    return not MAC and env("FLEET_NODE_PROFILE", "") == "user-pod"


def pod_own():
    """A person's pod run as its one login (render.py --user-pod --login, #3757):
    the whole daemon is that login, nothing in it is root."""
    return user_pod() and bool(env("FLEET_POD_LOGIN", ""))


def pod_sidecar_tasks(rt_bin):
    """A person's pod whose runtime is its updater sidecar's
    (FLEET_NODE_UPDATE_OWNER=sidecar, render.py --runtime-owner sidecar): the
    two things only this container can do for it, as the login — `pod-report`
    (every 30 s — well inside the sidecar's 180 s wait after a switch: the
    pod's health on the release it runs and the releases its processes stand
    on, into the report directory the sidecar reads) and `pod-follow` (the
    login's ~/.claude/fleet onto `current` and its apply, when the sidecar moved
    it). [] anywhere else: an image-owned pod runs no task, byte for byte."""
    if env("FLEET_NODE_UPDATE_OWNER", "hub") != "sidecar":
        return []
    upd = os.path.join(rt_bin, "fleet-node-update.py")
    return [{"name": "pod-report", "every": env_num("FLEET_POD_REPORT_EVERY", 30), "timeout": 120,
             "cmd": ["/usr/bin/python3", "-I", upd, "pod-report"]},
            {"name": "pod-follow", "every": 60, "timeout": 1200,
             "cmd": ["/usr/bin/python3", "-I", upd, "pod-follow"]}]


def pod_proxy_child(paths):
    """[the pod's machine proxy child] — waits for its tenants file (issue #4674)."""
    login = env("FLEET_POD_LOGIN", "")
    ident = account_ident(login)
    home = ident[2] if ident else os.path.join(paths.users, login)
    conf = os.path.join(home, ".config", "claude-fleet")
    spec = os.path.join(conf, "cred-proxy", "machine.json")
    py = "/usr/bin/python3" if os.path.exists("/usr/bin/python3") else (shutil.which("python3") or "python3")
    return [{"name": "cred-proxy-shared",
             "cmd": [py, "-I", os.path.join(paths.runtime, "bin", "fleet-cred-proxy.py"), "serve", "--shared", spec],
             "env": {"FLEET_CONF_DIR": conf, "HOME": home},
             "requires": [spec]}]


def pod_self_uid(login):
    """The pod's login's uid when <login> is it and this daemon runs as it, else None."""
    ident = account_ident(login) if pod_own() and login == env("FLEET_POD_LOGIN", "") else None
    return ident[0] if ident and ident[0] == os.geteuid() and os.geteuid() != 0 else None


def door_profile():
    """FLEET_NODE_PROFILE=door (extras/managed-node/render.py --door)."""
    return not MAC and env("FLEET_NODE_PROFILE", "") == "door"


def load_table(paths):
    path = os.environ.get("FLEET_NODE_TABLE")
    if path:
        t = read_json(path, None)
        if not isinstance(t, dict):
            raise SystemExit("fleet-node-supervisor: FLEET_NODE_TABLE %s is not a JSON object" % path)
        t.setdefault("children", [])
        t.setdefault("tasks", [])
        t.setdefault("account", [])
        return t
    return default_table(paths)


# --------------------------------------------------------------- accounts -------
def brew_prefix():
    v = os.environ.get("FLEET_NODE_BREW_PREFIX")
    if v:
        return v
    if not MAC:
        return "/usr"
    return "/opt/homebrew" if os.path.isdir("/opt/homebrew") or not os.path.isdir("/usr/local/bin") else "/usr/local"


def table_units(runtime, cls):
    """The launchd units conf/node-tasks.tsv puts in class `cls`. No table (an
    older runtime) ⇒ none."""
    out = set()
    try:
        with open(os.path.join(runtime, "conf", "node-tasks.tsv")) as f:
            for line in f:
                p = line.rstrip("\n").split("\t")
                if len(p) >= 3 and not p[0].startswith("#") and p[1] == "unit" and p[2] == cls:
                    out.add(p[0])
    except OSError:
        pass
    return out


def table_machine_units(runtime):
    """The launchd units conf/node-tasks.tsv marks `machine` (issue #3546): run
    once for the machine, never once per login. No table (an older runtime) ⇒
    none — MACHINE_UNITS alone, as before."""
    return table_units(runtime, "machine")


def table_session_units(runtime):
    """The launchd units conf/node-tasks.tsv marks `session` (issue #3671): a
    login's loop that only serves its live sessions — run while it has one."""
    return table_units(runtime, "session")


def table_worker_units(runtime):
    """The launchd units conf/node-tasks.tsv marks `worker` (issue #4231): a
    login's GitHub loop that serves its worker windows, awake or asleep — run
    while it has one. A spare login with no session asks GitHub nothing."""
    return table_units(runtime, "worker")


def account_units(paths, table=None):
    """The ONE account task table: [{name, argv, env, every | keepalive, out, err}],
    argv/env/out/err still carrying __HOME__ (filled per account). From the table
    file when it names one, else every `launchd/com.claude-fleet.<u>.plist.tmpl` of
    the runtime but MACHINE_UNITS — so a unit's interval, environment and log paths
    are the template's own, and a new template is a new account task."""
    if table is not None and table.get("account") is not None:
        return list(table["account"])
    out = []
    machine_class = table_machine_units(paths.runtime)
    session_class = table_session_units(paths.runtime)
    worker_class = table_worker_units(paths.runtime)
    pat = os.path.join(paths.runtime, "launchd", "com.claude-fleet.*.plist.tmpl")
    for f in sorted(glob.glob(pat)):
        u = os.path.basename(f)[len("com.claude-fleet."):-len(".plist.tmpl")]
        if u in MACHINE_UNITS or u in machine_class:
            continue
        try:
            with open(f, "rb") as fh:
                # launchd tolerates a `--` inside a comment, expat does not
                pl = plistlib.loads(re.sub(rb"<!--.*?-->", b"", fh.read(), flags=re.S))
        except Exception:
            continue
        argv = [str(a) for a in pl.get("ProgramArguments") or []]
        if not argv:
            continue
        ent = {"name": u, "argv": argv,
               "env": dict((k, str(v)) for k, v in (pl.get("EnvironmentVariables") or {}).items()),
               "out": pl.get("StandardOutPath") or "/dev/null",
               "err": pl.get("StandardErrorPath") or "/dev/null"}
        if pl.get("KeepAlive"):
            ent["keepalive"] = True
        else:
            ent["every"] = float(pl.get("StartInterval") or 60)
        if u in session_class:
            ent["session"] = True
        elif u in worker_class:
            ent["session"] = ent["asleep"] = True
        if u == "diskguard":
            # its orphan watchdog runs once for every user, as the machine's
            # `orphans` task — an account copy would notify twice
            ent["env"]["FLEET_ORPHAN_CPU_PCT"] = "0"
        out.append(ent)
    out.append(cred_relay_unit())
    return out


def cred_relay_unit():
    """The login's relay pass, renewed when the machine's shared proxy asks
    (`<run>/relay-want.<login>`, issues #3524, #3561): `fleet-cred-proxy.sh
    relay-tick` as the login. No clock — account_unit_for gives it its request
    file, and leaves it out for a login not on the shared proxy."""
    pyc = "__HOME__/Library/Caches/claude-fleet/pycache" if MAC else "__HOME__/.cache/claude-fleet/pycache"
    return {"name": "cred-relay", "timeout": 600,
            "argv": ["/bin/bash", "__HOME__/.claude/fleet/bin/fleet-cred-proxy.sh", "relay-tick"],
            "env": {"HOME": "__HOME__", "LANG": "en_US.UTF-8", "PYTHONPYCACHEPREFIX": pyc,
                    "PATH": "__HOME__/.local/bin:__BREW_PREFIX__/bin:__BREW_PREFIX__/sbin:"
                            "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"},
            "out": "/dev/null", "err": "__HOME__/.config/claude-fleet/logs/cred-proxy.launchd.log"}


def script_of(cmd):
    """The file a command runs: the first argv entry after an interpreter."""
    # sys.executable can name python3.15 (Homebrew/CI) or the framework's
    # Python. Returning that executable hides the proxy/account script from
    # recovery and checks trust on the interpreter instead of the script.
    interpreter = bool(cmd and re.fullmatch(
        r"bash|sh|python(?:[0-9]+(?:\.[0-9]+)*)?|Python", os.path.basename(cmd[0])))
    for a in cmd[1:] if len(cmd) > 1 and interpreter else cmd[:1]:
        if not a.startswith("-"):
            return a
    return cmd[0]


def account_ident(login):
    """(uid, gid, home) of a login, or None. Never root, never a system account."""
    fake = os.environ.get("FLEET_NODE_PASSWD")
    if fake and env("FLEET_NODE_TEST", "") == "1":
        e = (read_json(fake, {}) or {}).get(login)
        return (int(e["uid"]), int(e["gid"]), e["home"]) if e else None
    try:
        pw = pwd.getpwnam(login)
    except KeyError:
        return None
    if pw.pw_uid < 500:
        return None
    return pw.pw_uid, pw.pw_gid, pw.pw_dir


def accounts_read(paths):
    a = read_json(paths.accounts, {})
    return a if isinstance(a, dict) else {}


# -- tenants (issue #2842): a taken-over login is a TENANT — no admin, no sudo.
# What a session may destroy is what its login can do, never a rule in a prompt:
# the fleet keeps that true by checking it here, refusing to adopt an admin and
# FAILing the doctor's `tenants` row when a tenant gains the ability.
SUDOERS = ("/etc/sudoers", "/etc/sudoers.d")


def _sudoers_files():
    out = []
    for p in SUDOERS:
        if os.path.isdir(p):
            try:
                out += [os.path.join(p, n) for n in sorted(os.listdir(p))
                        if not n.startswith(".") and not n.endswith("~")]
            except OSError:
                pass
        elif os.path.exists(p):
            out.append(p)
    return out


def tenant_privileges(login):
    """(why, complete): what lets <login> do what only an admin may — `admin 组`,
    `sudo -l: …`, `sudoers: <file>` — [] when nothing. complete is False when this
    reader could not look at all of it: the sudo rules and the sudoers files are
    root's to read, the groups anyone's. Test mode reads the fake passwd entry's
    `groups` / `sudo` instead."""
    if pod_self_uid(login) is not None:
        # a person's own pod (#3757): this process IS the login, and the kernel
        # says what it may become — no capability, no_new_privs (no setuid sudo)
        return pod_privileges(), True
    fake = os.environ.get("FLEET_NODE_PASSWD")
    if fake and env("FLEET_NODE_TEST", "") == "1":
        e = (read_json(fake, {}) or {}).get(login) or {}
        why = ["admin 组"] if "admin" in (e.get("groups") or []) else []
        if e.get("sudo"):
            why.append("sudo -l: %s" % e["sudo"])
        return why, True
    why = []
    try:
        g = subprocess.check_output(["id", "-Gn", login], stderr=subprocess.DEVNULL,
                                    universal_newlines=True, timeout=10).split()
    except (OSError, subprocess.SubprocessError):
        g = []
    for group in (("admin",) if MAC else ("sudo", "wheel", "admin", "docker", "lxd", "incus")):
        if group in g:
            why.append("%s 组" % group)
    if os.geteuid() != 0:
        return why, False
    try:
        r = subprocess.run(["sudo", "-n", "-l", "-U", login], stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, universal_newlines=True, timeout=10)
        if r.returncode == 0 and "may run" in r.stdout:
            rules = [l.strip() for l in r.stdout.split("may run", 1)[1].splitlines()[1:] if l.strip()]
            why.append("sudo -l: %s" % (rules[0] if rules else "has rules"))
    except (OSError, subprocess.SubprocessError):
        pass
    word = re.compile(r"(^|[\s,=:!])%s($|[\s,=])" % re.escape(login))
    for f in _sudoers_files():
        try:
            with open(f, errors="replace") as fh:
                if any(word.search(l) for l in fh if l.strip() and not l.lstrip().startswith("#")):
                    why.append("sudoers: %s" % f)
        except OSError:
            pass
    return why, True


def pod_privileges():
    """[why] this process could become anything but itself (fleet-node-linux.py's twin)."""
    try:
        with open("/proc/self/status") as f:
            st = dict(l.split(":", 1) for l in f.read().splitlines() if ":" in l)
    except OSError:
        return ["/proc/self/status unreadable"]
    why = ["%s %s" % (k, st[k].strip()) for k in ("CapPrm", "CapEff", "CapBnd", "CapAmb")
           if int((st.get(k) or "0").strip() or "0", 16)]
    if (st.get("NoNewPrivs") or "").strip() != "1":
        why.append("NoNewPrivs off (a setuid program could raise it)")
    return why


def tenant_logins(paths):
    """Every login this daemon took over: managed in accounts.json, or with a
    logins/<login>.env — and the test runner's login (#3144), which must be one too."""
    ci = ci_login(paths)
    return sorted({k for k, v in accounts_read(paths).items() if (v or {}).get("managed")}
                  | taken_over(paths) | ({ci} if ci and account_ident(ci) else set()))


def tenants_reading(paths):
    """{"at", "complete", "bad": {login: [why]}, "logins": [...]} for every tenant."""
    bad, complete = {}, True
    logins = tenant_logins(paths)
    for login in logins:
        why, full = tenant_privileges(login)
        complete = complete and full
        if why:
            bad[login] = why
    return {"at": now(), "complete": complete, "bad": bad, "logins": logins}


def fda_reading():
    """Does THIS process hold macOS Full Disk Access (issue #2973)? The TCC
    database is unreadable without it, even to root. True · False · None (no
    such file: not macOS, or nothing to tell). `program` is what a person grants
    it to — the interpreter launchd runs this daemon with, which every child (the
    node program and the account ops it runs) inherits as its responsible one."""
    p = fda_probe_start()
    try:
        rc = p.wait(timeout=fda_timeout())
    except subprocess.TimeoutExpired:
        fda_probe_kill(p)
        rc = None
    return fda_probe_result(rc)


# The probe runs in a CHILD (issue #3086): on mac-f 2026-10-11 tccd stopped
# answering — even `ls` of the TCC directory came back EINTR — and the daemon's
# own open() of TCC.db never returned: its main loop stopped for good, every task
# with it, and every restart wedged again (the probe is due at once). A child
# inherits the daemon's responsible process, so its answer is the daemon's; the
# loop polls it and never waits, and one that does not answer in
# FLEET_NODE_FDA_TIMEOUT (20 s) is killed and read as «unknown».
FDA_PROBE = ("import errno, sys\n"
             "try:\n"
             "    f = open(sys.argv[1], 'rb'); f.read(1); f.close(); sys.exit(0)\n"
             "except FileNotFoundError:\n"
             "    sys.exit(3)\n"
             "except OSError:\n"
             "    sys.exit(1)\n")


def fda_timeout():
    return env_num("FLEET_NODE_FDA_TIMEOUT", 20)


def fda_probe_start():
    db = env("FLEET_NODE_TCC_DB", "/Library/Application Support/com.apple.TCC/TCC.db")
    return subprocess.Popen([sys.executable, "-I", "-c", FDA_PROBE, db], stdin=subprocess.DEVNULL,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                            start_new_session=True, close_fds=True)


def fda_probe_kill(p):
    try:
        os.killpg(p.pid, signal.SIGKILL)
    except OSError:
        pass


def fda_probe_result(rc):
    """rc 0 → True · 3 (no such file) → None · other → False · None (no answer
    in time) → None with `timeout` set: nothing known, nothing to tell a person."""
    r = {"ok": True if rc == 0 else None if rc in (3, None) else False, "at": now(),
         "program": os.path.realpath(sys.executable)}
    if rc is None:
        r["timeout"] = fda_timeout()
    return r


def tcc_stuck_line(state):
    """The words for a machine whose TCC stopped answering, or "" (issue #3167).
    The FDA probe is a plain open() of TCC.db; it times out only when sandboxd /
    tccd do not answer. On mac-a that was an authorization dialog nobody was
    there to click — the user tccd waiting on it forever, sandboxd's synchronous
    approval queues full behind it — and every user delete on the machine then
    failed «disallowed by sandbox», even sudo dscl. One timeout can be a slow
    moment; FLEET_NODE_TCC_STUCK (2) in a row is the wedge."""
    f = state.get("fda") or {}
    n = f.get("stuck") or 0
    if n < env_num("FLEET_NODE_TCC_STUCK", 2):
        return ""
    return ("macOS 隐私检查（TCC）卡住了：FDA 探针连续 %d 次 %ss 没有回应——本机删不掉任何用户（dscl -14120 "
            "「disallowed by sandbox」），入口发的删号都会失败。多半是控制台上有一个没人点的授权框。处置：屏幕前点掉它；"
            "或 sudo kill -9 $(pgrep -f 'TCC.framework/Support/tccd$')（各登录的用户级 tccd），"
            "sandboxd 还卡着就 sudo killall -9 sandboxd（launchd 会拉起）" % (n, f.get("timeout") or fda_timeout()))


def fda_line(state):
    """The words for a daemon without Full Disk Access, or "" (issue #2973)."""
    f = state.get("fda") or {}
    if f.get("ok") is not False:
        return ""
    return ("没有完全磁盘访问：入口下发的删号会被 macOS 拒（dscl eDSPermissionError），入口一直 removing — "
            "系统设置 › 隐私与安全性 › 完全磁盘访问 里加上 %s，再 sudo launchctl kickstart -k system/%s"
            % (f.get("program") or "python3", LABEL))


def tenants_now(paths, state):
    """The tenants reading: fresh where this reader sees all of it (root), else the
    daemon's last complete reading in state.json with this reader's own fresh look
    (the groups) on top."""
    cur = tenants_reading(paths)
    if cur["complete"]:
        return cur
    last = state.get("tenants") or {}
    for login, why in (last.get("bad") or {}).items():
        if login in cur["logins"]:
            cur["bad"][login] = sorted(set(cur["bad"].get(login, [])) | set(why))
    cur["daemon_at"] = last.get("at")
    return cur


# -- seats (issue #3556, EPIC #3500 C14 · 共同约定 11): a personal account runs no
# fleet machine or management service. The machine's daemon, its root core, the
# machine's node program, the shared credential proxy and memguard are the
# machine's — root's or a role account's (_fleet*), never a person's login; the
# admin agent (today com.ccquota.agent.<admin login>, a management service) moves
# to its own role account _fleetadmin (C15 #3557). Read from what anyone can see:
# the process table and the system's unit files — never a home directory.
SEAT_ROLES = ("_fleetnode", "_fleetcred", "_fleetadmin", "fleetnode", "fleetcred", "fleetadmin")
SEAT_ADMIN_ROLE = "_fleetadmin" if MAC else "fleetadmin"
SEAT_PROGRAMS = (
    (re.compile(r"fleet-node-supervisor\.py\s+run(\s|$)"), "节点守护 fleet-node-supervisor"),
    (re.compile(r"fleet-node-core\.py\s+serve(\s|$)"), "root 核心 fleet-node-core"),
    (re.compile(r"ccquota\s+agent\s.*--machine(\s|$)"), "机器的节点程序 ccquota agent --machine"),
    (re.compile(r"fleet-credsep-launch\.py\s+shared(\s|$)"), "共享凭据代理 cred-proxy-shared"),
    (re.compile(r"fleet-memguard\.sh\s+--daemon(\s|$)"), "整机 memguard"),
)
SEAT_ADMIN_AGENT = re.compile(r"(^|/)ccquota\s+agent(\s|$)")
# the seat's own unit (#3696): com.claude-fleet.admin-agent, UserName _fleetadmin
SEAT_ADMIN_UNITS = ("com.claude-fleet.admin-agent", "fleet-admin-agent.service")


def _seat_passwd():
    fake = os.environ.get("FLEET_NODE_PASSWD")
    return (read_json(fake, {}) or {}) if fake and env("FLEET_NODE_TEST", "") == "1" else None


def seat_uid(user):
    """A user's uid, or None."""
    fake = _seat_passwd()
    if fake is not None:
        e = fake.get(user)
        return int(e["uid"]) if e else None
    try:
        return pwd.getpwnam(user).pw_uid
    except KeyError:
        return None


def seat_personal(user):
    """A person's login: a real account (uid ≥ 500 / 1000), never root, a system
    account (`_…`) or one of the fleet's role accounts."""
    if not user or user.startswith("_") or user in SEAT_ROLES:
        return False
    uid = seat_uid(user)
    return uid is not None and uid >= (500 if MAC else 1000)


def seat_admin(user):
    """An admin login — whose ccquota agent is the machine's admin node (#2997)."""
    return bool(tenant_privileges(user)[0])


def _seat_units(paths):
    """[(label, user, path)] of the system's fleet units a non-root user runs as."""
    out = []
    d = paths.daemon_dir
    try:
        names = sorted(os.listdir(d))
    except OSError:
        return out
    for n in names:
        p = os.path.join(d, n)
        if MAC or n.endswith(".plist"):
            if not (n.endswith(".plist") and FLEET_PLIST_RE.match(n)):
                continue
            try:
                with open(p, "rb") as fh:
                    pl = plistlib.loads(re.sub(rb"<!--.*?-->", b"", fh.read(), flags=re.S))
            except Exception:
                continue
            user = str(pl.get("UserName") or "")
            argv = [str(a) for a in pl.get("ProgramArguments") or []]
            label = str(pl.get("Label") or n[:-len(".plist")])
        else:
            if not (n.endswith(".service") and re.match(r"^(claude-fleet-|fleet-node-|ccquota-agent-)", n)):
                continue
            try:
                with open(p, errors="replace") as fh:
                    body = fh.read()
            except OSError:
                continue
            m = re.search(r"^User=(\S+)", body, re.M)
            user = m.group(1) if m else ""
            m = re.search(r"^ExecStart=(.*)$", body, re.M)
            argv = (m.group(1) if m else "").split()
            label = n[:-len(".service")]
        # the credsep launcher starts a login's agent demoted to that login
        for i, a in enumerate(argv):
            if a.endswith("fleet-credsep-launch.py") and argv[i + 1:i + 2] == ["agent"] and len(argv) > i + 2:
                user = argv[i + 2]
        if user and user != "root":
            out.append((label, user, p))
    return out


def _seat_procs():
    """[(user, pid, command)] — one `ps`; FLEET_NODE_SEATS_PS is the selftests'
    seam (a file of `user pid command` lines, FLEET_NODE_TEST only)."""
    seam = os.environ.get("FLEET_NODE_SEATS_PS") if env("FLEET_NODE_TEST", "") == "1" else None
    try:
        if seam:
            with open(seam) as f:
                text = f.read()
        else:
            names = {}
            lines = []
            for line in process_rows("uid,pid,command").splitlines():
                uid, pid, command = line.split(None, 2)
                if uid not in names:
                    try: names[uid] = pwd.getpwuid(int(uid)).pw_name
                    except KeyError: names[uid] = uid
                lines.append("%s %s %s" % (names[uid], pid, command))
            text = "\n".join(lines)
    except (OSError, subprocess.SubprocessError):
        return []
    out = []
    for ln in text.splitlines():
        f = ln.split(None, 2)
        if len(f) == 3 and f[1].isdigit():
            out.append((f[0], int(f[1]), f[2]))
    return out


def seats_reading(paths):
    """{"machine": [{login, what, where}], "admin": [...], "admin_role": bool}: every
    fleet machine service (machine) and admin agent (admin) a personal account runs.
    admin_role: the admin seat is UP — its role account runs the admin agent (its
    unit's UserName, or a `ccquota agent` process as it, #3696) — so an admin agent
    still under a person's login is no longer the only one there is."""
    found = {"machine": {}, "admin": {}}
    seat_up = [False]
    personal, admin = {}, {}

    def put(kind, login, what, where):
        found[kind].setdefault((login, what), []).append(where)

    def is_personal(u):
        if u not in personal:
            personal[u] = seat_personal(u)
        return personal[u]

    def is_admin(u):
        if u not in admin:
            admin[u] = seat_admin(u)
        return admin[u]

    for label, user, path in _seat_units(paths):
        if user == SEAT_ADMIN_ROLE and label in SEAT_ADMIN_UNITS:
            seat_up[0] = True
        if not is_personal(user):
            continue
        if label.startswith("com.ccquota.agent") or label.startswith("ccquota-agent"):
            if is_admin(user):
                put("admin", user, "管理员 agent", path)
        else:
            put("machine", user, label, path)
    for user, pid, cmd in _seat_procs():
        if user == SEAT_ADMIN_ROLE and SEAT_ADMIN_AGENT.search(cmd):
            seat_up[0] = True
        if not is_personal(user):
            continue
        for rx, what in SEAT_PROGRAMS:
            if rx.search(cmd):
                put("machine", user, what, "pid %d" % pid)
                break
        else:
            if SEAT_ADMIN_AGENT.search(cmd) and is_admin(user):
                put("admin", user, "管理员 agent", "pid %d" % pid)
    rows = lambda k: [{"login": l, "what": w, "where": sorted(found[k][(l, w)])}
                      for l, w in sorted(found[k])]
    return {"at": now(), "machine": rows("machine"), "admin": rows("admin"),
            "admin_role": seat_up[0] and seat_uid(SEAT_ADMIN_ROLE) is not None}


def seats_check(cur):
    """(exit code, line): 0 none · 1 FAIL (a machine service, or an admin agent once
    its role account runs the seat's agent) · 3 WARN (an admin agent before the seat
    is up — C15·b #3696)."""
    say = lambda rs: "; ".join("%s: %s（%s）" % (r["login"], r["what"], " · ".join(r["where"])) for r in rs)
    if cur["machine"] or (cur["admin"] and cur["admin_role"]):
        line = "个人账号在跑 fleet 整机 / 管理服务 — " + say(cur["machine"] + (cur["admin"] if cur["admin_role"] else []))
        if cur["admin"] and cur["admin_role"]:
            # the seat is up: the sweep hands the old one over once its book is empty (#3725)
            line += "；旧管理员 agent 等手上的单做完就交接进 attic（sudo fleet-node-supervisor.py admin-handover）"
        return 1, line
    if cur["admin"]:
        return 3, "管理员 agent 还在个人账号名下（%s 的 agent 还没起来，C15 #3696 把它搬过去）— %s" % (SEAT_ADMIN_ROLE, say(cur["admin"]))
    return 0, "没有个人账号在跑 fleet 整机或管理服务"


def expected_accounts(paths):
    """The logins expected.json names (C2), or None when it names none."""
    ex = read_json(paths.expected, None)
    if not isinstance(ex, dict) or not isinstance(ex.get("accounts"), list):
        return None
    out = set()
    for x in ex["accounts"]:
        n = x.get("name") if isinstance(x, dict) else x
        if n:
            out.add(str(n))
    return out


def managed_accounts(paths):
    """{login: why-not or None}: every adopted login; None = its tasks run."""
    exp = expected_accounts(paths)
    out = {}
    for login, a in sorted(accounts_read(paths).items()):
        if not (a or {}).get("managed"):
            continue
        out[login] = None if exp is None or login in exp else "not in expected.json — paused"
    return out


def fill(s, home, brew):
    return s.replace("__HOME__", home).replace("__BREW_PREFIX__", brew)


# The demoted process opens its own logs (root never writes in a login's
# directory; they are its $FLEET_CONF_DIR/logs, made here — issue #4668; `true`,
# never `:` — dash exits on a special builtin's failed redirection) and
# takes the login's own TMPDIR, as the system-shape plists did — with none, the
# per-uid one, never the shared /tmp (issue #2450).
#
# Every periodic launch of every login goes through it, so it is counted: the two
# log directories are there on every launch but a login's first, and `mkdir -p` of
# a directory that is there is a process that changes nothing — asked of the shell
# first. (TMPDIR's `getconf` stays: only the demoted process can ask for its own.)
# FLEET_ACCOUNT_SH_FAST=0 in the daemon's environment: the wrapper as it was.
ACCOUNT_SH_HEAD = ('TMPDIR="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null)"; [ -n "$TMPDIR" ] || { TMPDIR="/tmp/claude-fleet-$(id -u)"; mkdir -p -m 700 "$TMPDIR" 2>/dev/null; }; export TMPDIR; ')
ACCOUNT_SH_TAIL = ('if true >>"$1" 2>/dev/null; then exec >>"$1"; else exec >/dev/null; fi; '
                   'if true >>"$2" 2>/dev/null; then exec 2>>"$2"; else exec 2>/dev/null; fi; '
                   'shift 2; exec "$@"')
ACCOUNT_SH_SLOW = ACCOUNT_SH_HEAD + 'mkdir -p "${1%/*}" "${2%/*}" 2>/dev/null; ' + ACCOUNT_SH_TAIL
ACCOUNT_SH = (ACCOUNT_SH_SLOW if os.environ.get("FLEET_ACCOUNT_SH_FAST") == "0" else
              ACCOUNT_SH_HEAD + '{ [ -d "${1%/*}" ] && [ -d "${2%/*}" ]; } || mkdir -p "${1%/*}" "${2%/*}" 2>/dev/null; '
              + ACCOUNT_SH_TAIL)


def periodic_command(ent):
    """Lock the actual task process, surviving supervisor/core restarts.

    Account wrappers exec in place, so the shell entrypoint sees the same PID
    and descriptor; periodic services/tasks use this road as well as plists.
    """
    cmd = ent["cmd"]
    if ent.get("keepalive") or not ("every" in ent or ent.get("want") or ent.get("periodic")):
        return cmd
    key = ent.get("unit") or ent["name"]
    if any(str(x).endswith("/fleet-diskguard.sh") for x in cmd):
        key = "diskguard"
        for flag in ("--orphan-watch", "--tree-watch", "--listen-watch", "--brew-watch"):
            if flag in cmd: key += "-" + flag[2:-6]
    if not re.fullmatch(r"[A-Za-z0-9_.-]+", key):
        import hashlib
        key = "job-" + hashlib.sha256(key.encode()).hexdigest()[:24]
    return [sys.executable, os.path.join(os.path.dirname(__file__), "fleet_tick_lock.py"),
            "run", key.replace("/", "-"), *cmd]


def account_entry(unit, login, ident, brew):
    uid, gid, home = ident
    argv = [fill(a, home, brew) for a in unit["argv"]]
    e = dict((k, fill(v, home, brew)) for k, v in (unit.get("env") or {}).items()
             if k not in ACCOUNT_ENV_DROP)
    e.setdefault("PATH", "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin")
    e.setdefault("LANG", NODE_LANG)
    # the plists' own LANG / LC_ALL are macOS's: on Linux the same words name no locale
    for k in ("LANG", "LC_ALL", "LC_CTYPE"):
        if e.get(k) == "en_US.UTF-8":
            e[k] = NODE_LANG
    e.update(HOME=home, USER=login, LOGNAME=login,
             FLEET_CONF_DIR=os.path.join(home, ".config", "claude-fleet"),
             FLEET_NODE_ACCOUNT=login)
    e.update(node_environment())
    # job: the name the root core knows it by (run-as, #3555) — never an argv
    ent = {"name": "%s/%s" % (login, unit["name"]), "account": login, "unit": unit["name"], "job": unit["name"],
           "uid": uid, "gid": gid, "home": home, "env": e, "script": None,
           "cmd": ["/bin/sh", "-c", ACCOUNT_SH, "fleet-account",
                   fill(unit.get("out") or "/dev/null", home, brew),
                   fill(unit.get("err") or "/dev/null", home, brew)] + argv}
    ent["script"] = script_of(argv)
    if unit.get("session"):
        ent["session"] = True
        if unit.get("asleep"):
            ent["asleep"] = True
    if unit.get("keepalive"):
        ent["keepalive"] = True
    else:
        if unit.get("want"):
            # run on request, never on a clock (issue #3561): the file's mtime
            ent["want"] = fill(unit["want"].replace("{login}", login), home, brew)
        else:
            ent["every"] = unit.get("every", 60)
        if unit.get("timeout"):
            ent["timeout"] = unit["timeout"]
    return ent


def machine_sessions_dir():
    """Where every login's collector publishes its session count — bin/fleet-lib.sh
    fleet_machine_sessions_dir's own answer (FLEET_MACHINE_SESSIONS_DIR its seam)."""
    d = os.environ.get("FLEET_MACHINE_SESSIONS_DIR")
    if d:
        return d
    return "/Users/Shared/claude-fleet/sessions" if sys.platform == "darwin" else "/var/tmp/claude-fleet/sessions"


def login_sessions(ident, t=None, asleep=False):
    """The live session count a login's collector published (`<count> <epoch>`,
    fleet_machine_sessions_publish — issue #3671), or None: no file, not a regular
    file the login owns, garbled, or older than FLEET_MACHINE_SESSIONS_STALE (300 s,
    the readers' own bound). None means "do not know" — a session unit runs.
    asleep: plus the row's third field, its asleep workers (issue #4231); a row
    without one (an older collector, an explicit count) adds nothing."""
    uid, _, home = ident
    p = os.path.join(machine_sessions_dir(), os.path.basename(home.rstrip("/")))
    try:
        fd = os.open(p, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0))
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        data = os.read(fd, 64)
    except OSError:
        return None
    finally:
        os.close(fd)
    if not stat.S_ISREG(st.st_mode) or st.st_uid != uid:
        return None
    w = data.decode("ascii", "replace").split()
    if len(w) < 2 or not (w[0].isdigit() and w[1].isdigit()):
        return None
    age = (t if t is not None else now()) - int(w[1])
    if age > env_num("FLEET_MACHINE_SESSIONS_STALE", 300) or age < -60:
        return None
    if asleep and len(w) > 2 and w[2].isdigit():
        return int(w[0]) + int(w[2])
    return int(w[0])


def login_quiet(ident, t, stale, hold):
    """True when a login's OWN published files certify it has nothing to do (the
    idle-login clocks, Supervisor.login_idle) — one read and one lstat, no fork:
    its row (fleet_machine_sessions_publish) is at most <stale> s old, counts 0
    sessions (awake + starting) and 0 asleep, and SAYS `held-v1 0` — no parked
    session, none on its recovery page; and its activity marker `.idle-<login>`
    (fleet-idle-activity.sh: every session state change, every spawn, every
    session start touches it) has been still for <hold> s. Anything it cannot
    read — no row, no `held-v1` line (an older publisher, an explicit count), no
    marker, a file that is not the login's own regular file — is False: a login
    is never slowed on a guess."""
    uid, _, home = ident
    name = os.path.basename(home.rstrip("/"))
    d = machine_sessions_dir()
    try:
        fd = os.open(os.path.join(d, name), os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0))
    except OSError:
        return False
    try:
        st = os.fstat(fd)
        data = os.read(fd, 8192)
    except OSError:
        return False
    finally:
        os.close(fd)
    if not stat.S_ISREG(st.st_mode) or st.st_uid != uid:
        return False
    lines = data.decode("ascii", "replace").splitlines()
    w = lines[0].split() if lines else []
    if len(w) < 2 or not (w[0].isdigit() and w[1].isdigit()):
        return False
    age = t - int(w[1])
    if age > stale or age < -60 or int(w[0]) != 0:
        return False
    if len(w) > 2 and w[2] != "0":
        return False
    held = [l.split() for l in lines[1:] if l.startswith("held-v1 ")]
    if len(held) != 1 or held[0][1:] != ["0"]:
        return False
    try:
        mk = os.lstat(os.path.join(d, ".idle-" + name))
    except OSError:
        return False
    if not stat.S_ISREG(mk.st_mode) or mk.st_uid != uid:
        return False
    return t - mk.st_mtime >= hold


_IDLE_MOD = []


def machine_idle_reason(paths):
    """The empty string when the machine is idle, else why not (issue #4359): every login's
    published working state through fleet-idle-cost.py's published_idle (C1's
    rule, #4355 — loaded from beside this file, never a copy) plus the test
    runner's own word (busy = a job). Anything unreadable is a reason."""
    try:
        if not _IDLE_MOD:
            import importlib.util
            path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fleet-idle-cost.py")
            spec = importlib.util.spec_from_file_location("fleet_idle_cost", path)
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            _IDLE_MOD.append(mod)
        ci = ci_summary(paths) if ci_on(paths) else None
        return _IDLE_MOD[0].published_idle(machine_sessions_dir(), ci_busy=bool(ci and ci.get("state") == "busy"))
    except Exception as e:  # never idle on a reader that failed
        return "unknown: %s" % e


def memory_calm():
    """True when the kernel says memory is calm, read in-process (no fork): macOS's
    kern.memorystatus_vm_pressure_level is 1 (sysctlbyname); Linux's MemAvailable
    is at least 20% of MemTotal. Anything else — or no answer — False.
    FLEET_NODE_MEM_CALM (tests): 1 / 0."""
    seam = os.environ.get("FLEET_NODE_MEM_CALM")
    if seam in ("0", "1"):
        return seam == "1"
    try:
        if sys.platform == "darwin":
            import ctypes
            import ctypes.util
            libc = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True)
            v, n = ctypes.c_int(0), ctypes.c_size_t(ctypes.sizeof(ctypes.c_int))
            if libc.sysctlbyname(b"kern.memorystatus_vm_pressure_level", ctypes.byref(v), ctypes.byref(n),
                                 None, ctypes.c_size_t(0)) != 0:
                return False
            return v.value == 1
        with open("/proc/meminfo") as fh:
            mi = dict((l.split(":")[0], int(l.split()[1])) for l in fh if ":" in l and len(l.split()) > 1)
        return mi["MemAvailable"] >= 0.2 * mi["MemTotal"]
    except Exception:
        return False


# The account units whose launcher `exec`s `python3 <same name>.py "$@"`: the live
# process reads as the .py, with the launcher's own arguments.
ACCOUNT_PY_LAUNCHERS = ("fleet-peerlink.sh", "tmux-spinner.sh")


def account_proc_is(ent, cmd):
    """Does a `ps` command line read as this account unit's own process? The
    state records the wrapper's line (`/bin/sh -c ACCOUNT_SH …`), but ACCOUNT_SH
    execs the unit's argv and a launcher may exec an interpreter in turn
    (fleet-peerlink.sh → python3 fleet-peerlink.py run; tmux-spinner.sh →
    python3 tmux-spinner.py, since #4455 — unlisted here, the spinner read as
    nobody's: never adopted, never found as a stray, one more left running at
    every restart of the daemon or the core). Match the executing script under
    this login's home and its arguments, never a stem mentioned inside some
    other job's command line (#3135)."""
    argv = (ent.get("cmd") or [])[6:]
    script = ent.get("script") or ""
    w = (cmd or "").split()
    if not argv or not script or not w or not ent.get("home"):
        return False
    if not script.startswith(ent["home"].rstrip("/") + "/") or script not in argv:
        return False
    args = argv[argv.index(script) + 1:]
    scripts = [script]
    if script.endswith(ACCOUNT_PY_LAUNCHERS):
        scripts.append(script[:-3] + ".py")  # the table's launcher execs Python
    return any(script_process_is(s, args, cmd) for s in scripts)


def shared_proxy_run(home):
    """The shared credential proxy's run dir when this login's sessions go
    through the machine's ONE shared proxy (`fleet-credsep.py machine install`:
    credsep.json "shared"), else ""."""
    try:
        with open(os.path.join(home, ".config", "claude-fleet", "credsep.json")) as f:
            rec = json.load(f)
        run = str(rec.get("run") or "")
        if rec.get("shared") is True or os.path.basename(run) == ".shared":
            return run or "/var/run/fleet-cred/.shared"
    except (OSError, ValueError, AttributeError):
        pass
    return ""


def on_shared_proxy(home):
    return bool(shared_proxy_run(home))


def account_unit_for(unit, home):
    """The unit as this login runs it, or None: not for this login. A login runs no
    proxy of its own (issue #4674 — an old table's `cred-proxy` is None). Its relay
    pass is renewed only when it is needed (issue #3561, EPIC #3500 C19): the
    shared proxy writes `<run>/relay-want.<login>` — the pass is missing, was used
    with < 20 % of its life left, or reached 80 % of it — and the daemon runs
    `cred-relay` (`relay-tick`, as the login) once per request. No clock: an idle
    login costs nothing; a login not on the shared proxy has no `cred-relay`."""
    if unit["name"] == "cred-proxy":
        return None
    if unit["name"] != "cred-relay":
        return unit
    run = shared_proxy_run(home)
    if not run:
        return None
    u = dict((k, v) for k, v in unit.items() if k not in ("keepalive", "every"))
    u["want"] = os.path.join(run, "relay-want.{login}")
    return u


def task_limit(tk):
    """How long one run of a task may take before it is ended."""
    return float(tk.get("timeout", min(600, max(30, float(tk.get("every", 60)) * 5))))


def want_stamp(path):
    """A request file's mtime (ns), 0 when there is none."""
    try:
        return os.stat(path).st_mtime_ns
    except OSError:
        return 0


def login_groups(login, gid):
    """<login>'s groups, <gid> first, at most the kernel's NGROUPS_MAX — looked up
    in the PARENT, before any fork (demote_kw)."""
    try:
        gs = os.getgrouplist(login, gid)
    except OSError:
        gs = []
    out = [gid] + [g for g in gs if g != gid]
    try:
        cap = os.sysconf("SC_NGROUPS_MAX")
    except (OSError, ValueError):
        cap = 16
    return out[:max(1, cap)]


def demote_kw(login, uid, gid, home, cwd=None):
    """Popen kwargs that run a child as <login> (issue #4144): user / group /
    extra_groups, applied by _posixsubprocess in C between fork and exec — no
    Python and no directory lookup in the child. A preexec_fn running demote() called
    initgroups() there, and a fork from a threaded parent (the root core serves a
    thread per connection, this daemon has its watchdog) can copy libinfo's cache
    lock held by another thread: on 2026-10-14 a managed Mac's core forked an exec-as
    whose child waited on that lock for good — Popen() waits for the exec, no
    timeout covers it, the updater never returned, and this daemon's stop waited
    on the updater for 111 minutes. The groups are looked up here, before the fork."""
    if cwd is None:
        cwd = home if home and os.path.isdir(home) else "/"
    kw = {"cwd": cwd}
    if os.geteuid() == 0:
        kw.update(user=uid, group=gid, extra_groups=login_groups(login, gid))
    return kw


def demote(login, uid, gid, home):
    """The in-process form: demote THIS process (a child that is about to exec
    on its own). Never as a Popen preexec_fn — demote_kw is that (issue #4144)."""
    def f():
        if os.geteuid() == 0:
            os.initgroups(login, gid)
            os.setgid(gid)
            os.setuid(uid)
        try:
            os.chdir(home)
        except OSError:
            os.chdir("/")
    return f


def account_runnable(ent, seated=False):
    """Why an account entry must not start, or None. The seat starts nothing as a
    login itself — the core does (#3668) — so it needs no root for one."""
    if ent["uid"] == 0:
        return "refused — uid 0"
    if os.geteuid() != 0 and ent["uid"] != os.geteuid() and not seated:
        return "needs root (to run as uid %d)" % ent["uid"]
    # seated, the login's home is not ours to look in (_fleetnode cannot enter
    # /Users/<login>): every script read "missing" and no account task ever ran
    # (#3556) — the core asks again as root before it starts one
    if ent.get("script") and not seated and not os.path.exists(ent["script"]):
        return "missing %s" % ent["script"]
    return None


# --------------------------------------------------------------- services -------
# The login-level register (issue #2525, EPIC #2524 C1): a program a person keeps
# running AS THEMSELVES on the machine is one root-owned JSON (0600) in
# <state>/logins/<login>/services/<name>.json — `fleet service add` (bin/
# fleet-service.sh) hands it to root through `service add`. The daemon runs each
# `kind: service` entry as a child demoted to its login (the account half's own
# road: initgroups/setgid/setuid, its HOME / USER / TMPDIR), keeps it up with the
# children's backoff, and the demoted process appends its stdout + stderr to
# <log>/logins/<login>/<name>.log (the directory is the login's; root never writes
# in it). A credential it names is injected at start from
# <state>/logins/<login>/creds/<name> (root 0600) — the entry holds the name only.
# Editing the entry (stop / start / restart rewrite it) starts it again; removing
# it stops it. `status --json` carries `services[]`.
# A session unit's status while its login has no session (issue #3671)
NO_SESSION = "idle — no session"
SVC_NAME_RE = re.compile(r"^[a-z0-9][a-z0-9._-]{0,47}$")
LOGIN_RE = re.compile(r"^[a-z0-9_][a-z0-9_.-]{0,31}$")
ENV_KEY_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]{0,63}$")
SVC_KINDS = ("service", "task")   # task: an agent session on a schedule (#2529)
SVC_STATES = ("enabled", "stopped")
SVC_ENV_DROP = ("HOME", "USER", "LOGNAME", "FLEET_SERVICE", "FLEET_NODE_ACCOUNT", "FLEET_TASK_PROMPT",
                "FLEET_TASK_WINDOW", "FLEET_TASK_DONE_FILE", "FLEET_TASK_TIMEOUT", "FLEET_TASK_IDLE",
                "FLEET_TASK_FLEET", "FLEET_TASK_ATTEMPT", "FLEET_TASK_SLOT", "FLEET_TASK_BARK_CRED")
SVC_LINE_MAX = 200
# A service that exits with SVC_IDLE_RC is done for now, not dead (issue #3647):
# the daemon does not start it again until its entry changes — `service start` /
# `service ensure` rewrite it — and `ls` / the beat say `idle`, never `down`.
# (A supervisor restart that adopted the live process cannot see its rc: that one
# is started again and goes idle again on its own clock.)
SVC_IDLE_RC = 75
# The services the node may register by NAME alone (issue #3647, EPIC #3642 D1):
# `service ensure --login L --name N` builds the entry from the login's home —
# never an argv from the hub — then starts it and waits for it to answer.
SVC_ON_DEMAND = {
    "webchat": {"exec": ["{home}/.claude/fleet/bin/fleet-webchat.sh", "serve"],
                "paths": ["{home}/.config/claude-fleet/webchat"],
                "socket": "{home}/.config/claude-fleet/webchat/chat.sock"},
}


def service_dir(paths, login):
    return os.path.join(paths.logins, login, "services")


def service_cred_dir(paths, login):
    return os.path.join(paths.logins, login, "creds")


def service_log(paths, login, name):
    return os.path.join(paths.log, "logins", login, name + ".log")


def service_check(svc, login=None, name=None):
    """Why an entry is not a valid one, or None."""
    if not isinstance(svc, dict):
        return "not a JSON object"
    if not SVC_NAME_RE.match(str(svc.get("name") or "")):
        return "bad name %r" % svc.get("name")
    if not LOGIN_RE.match(str(svc.get("login") or "")):
        return "bad login %r" % svc.get("login")
    if login is not None and svc["login"] != login:
        return "login %s in %s's register" % (svc["login"], login)
    if name is not None and svc["name"] != name:
        return "name %s in %s.json" % (svc["name"], name)
    if svc.get("kind", "service") not in SVC_KINDS:
        return "kind %r — only %s" % (svc.get("kind"), "/".join(SVC_KINDS))
    if svc.get("kind", "service") == "task":
        why = task_check(svc)
        if why:
            return why
    else:
        ex = svc.get("exec")
        if not isinstance(ex, list) or not ex or not all(isinstance(a, str) for a in ex):
            return "exec must be a non-empty list of strings"
        if not os.path.isabs(ex[0]):
            return "exec[0] %s is not an absolute path" % ex[0]
    if svc.get("state", "enabled") not in SVC_STATES:
        return "state %r" % svc.get("state")
    env_ = svc.get("env") or {}
    if not isinstance(env_, dict) or not all(ENV_KEY_RE.match(k) and isinstance(v, str)
                                              for k, v in env_.items()):
        return "env must map NAME to a string"
    for f in ("env_keys", "creds", "paths"):
        if not isinstance(svc.get(f) or [], list):
            return "%s must be a list" % f
    for c in svc.get("creds") or []:
        if not ENV_KEY_RE.match(str(c)):
            return "bad credential name %r" % c
    return None


def service_files(paths):
    """[(login, name, path, entry or None, why-not or None)] of every register."""
    out = []
    for f in sorted(glob.glob(os.path.join(paths.logins, "*", "services", "*.json"))):
        login = os.path.basename(os.path.dirname(os.path.dirname(f)))
        name = os.path.basename(f)[:-len(".json")]
        if not trusted(f):
            out.append((login, name, f, None, "REFUSED — not root-owned / writable"))
            continue
        svc = read_json(f, None)
        why = service_check(svc, login, name)
        out.append((login, name, f, None if why else svc, why))
    return out


def service_entry(paths, svc, path, ident):
    """A service as a child of the daemon (account_entry's shape)."""
    uid, gid, home = ident
    login, name = svc["login"], svc["name"]
    e = {"PATH": "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin", "LANG": NODE_LANG}
    e.update((k, v) for k, v in (svc.get("env") or {}).items() if k not in SVC_ENV_DROP)
    e.update(HOME=home, USER=login, LOGNAME=login, FLEET_SERVICE=name)
    lg = service_log(paths, login, name)
    return {"name": "svc:%s/%s" % (login, name), "account": login, "service": name, "job": "svc:" + name,
            "uid": uid, "gid": gid, "home": home, "env": e, "keepalive": True,
            "creds": list(svc.get("creds") or []), "script": svc["exec"][0],
            "logdir": os.path.dirname(lg), "reload": path,
            "cmd": ["/bin/sh", "-c", ACCOUNT_SH, "fleet-service", lg, lg] + list(svc["exec"])}


def service_creds(paths, ent):
    """{name: value} of the credentials an entry names, and the missing ones."""
    got, missing = {}, []
    d = service_cred_dir(paths, ent["account"])
    for c in ent.get("creds") or []:
        try:
            fd = open_ro(os.path.join(d, c))
            with os.fdopen(fd) as f:
                got[c] = f.read().rstrip("\n")
        except (IOError, OSError):
            missing.append(c)
    return got, missing


def service_logdir(ent):
    """<log>/logins/<login>/ — the login's own, so the demoted process opens its
    log itself; the log rotated at 1 MB (a rename: never follows a link)."""
    d = ent["logdir"]
    if not os.path.isdir(d):
        os.makedirs(d, 0o755)
    if os.geteuid() == 0:
        st = os.lstat(d)
        if st.st_uid != ent["uid"]:
            os.lchown(d, ent["uid"], ent["gid"])
    lg = ent["cmd"][4]
    try:
        st = os.lstat(lg)
        if st.st_size > 1 << 20:
            os.rename(lg, lg + ".1")
    except OSError:
        pass


def log_tail(path, n=1, limit=SVC_LINE_MAX):
    """The last n lines of a log (each at most limit bytes), or [] — never a link."""
    try:
        fd = open_ro(path)
    except OSError:
        return []
    with os.fdopen(fd, "rb") as f:
        f.seek(0, 2)
        size = f.tell()
        f.seek(max(0, size - 65536))
        lines = f.read().decode("utf-8", "replace").splitlines()
    return [l[:limit] for l in lines if l.strip()][-n:]


def services_summary(paths, state, tail=False):
    """services[] for state.json / status --json: what each entry is and how it
    runs — names only, never an env value or a credential. tail: + the log's last
    line (status, as a reader that may read it; never into the 0644 state.json)."""
    out = []
    for login, name, path, svc, why in service_files(paths):
        key = "svc:%s/%s" % (login, name)
        cs = (state.get("children") or {}).get(key) or {}
        row = {"name": name, "login": login, "kind": "service", "file": path,
               "log": service_log(paths, login, name)}
        if svc is None:
            row.update(status="invalid", why=why)
            out.append(row)
            continue
        row.update(kind=svc.get("kind", "service"), state=svc.get("state", "enabled"),
                   env_keys=sorted(set(list(svc.get("env_keys") or []) + list((svc.get("env") or {}).keys()))),
                   creds=list(svc.get("creds") or []), paths=list(svc.get("paths") or []),
                   added=svc.get("added"), pid=None)
        if row["kind"] == "task":
            row.update(task_summary(paths, svc, (state.get("agent_tasks") or {}).get("%s/%s" % (login, name)) or {}))
            if tail:
                t = log_tail(row["log"])
                row["last_line"] = t[-1] if t else None
            out.append(row)
            continue
        row.update(exec=svc["exec"], started=cs.get("started"), restarts=cs.get("restarts") or 0,
                   last_exit=cs.get("last_exit"), last_rc=cs.get("last_rc"))
        if row["state"] == "stopped":
            row["status"] = "stopped"
        elif account_ident(login) is None:
            row["status"] = "no such login"
        elif pid_alive(cs.get("pid")):
            row.update(status="running", pid=cs["pid"])
        elif cs.get("idle"):
            row["status"] = "idle"
        else:
            st = cs.get("status")
            row["status"] = st if st and st not in ("supervised", "stopped") else "down"
            row["next_start"] = cs.get("next_start")
        if tail:
            t = log_tail(row["log"])
            row["last_line"] = t[-1] if t else None
        out.append(row)
    return out


# --------------------------------------------------------------- agent tasks ----
# The register's second kind (issue #2529, EPIC #2524 C5): `kind: task` is "at this
# time, as this login, open a session that runs this prompt". The entry has no
# exec: when a slot is due the daemon runs bin/fleet-task-run.sh demoted to the
# login, which opens the session through the login's own
# `dash-raw-session.sh --no-repo --origin hub --print --name <window> --prompt <p>`
# (adopting a window of that name instead when one is already open) and, with
# `done_when.file`, waits for the session to finish with that file in place. Its
# exit code is the attempt's verdict; a failed one is tried again after
# `retry_delay` up to `retries` more times, then the task reads `failed` and an
# alert lands in <state>/logins/<login>/alerts/<name>.json (+ a Bark push when the
# entry names one). Every attempt is kept in <state>/logins/<login>/runs/<name>.json;
# state.json's `agent_tasks` and services[] carry last_run / next_run / status.
#   schedule: {"at": "07:00", "tz": "Asia/Shanghai"} or {"cron": "m h dom mon dow", "tz": …}
#   window:   the session's name, `{date}` = the slot's day (default <name>-{date});
#             a retry adds -<attempt>
HHMM_RE = re.compile(r"^([01]?[0-9]|2[0-3]):([0-5][0-9])$")
TASK_RETRIES_MAX = 10
TASK_RUNS_KEEP = 60
TASK_RC = {10: "bad setup (no prompt / spawner / fleet)", 11: "the session did not open",
           12: "timed out waiting for the session", 13: "the session finished without its output"}
# a managed attempt the hub answered «not yet» (429) before admitting it: waiting
# like 75, but nothing of it runs anywhere — a run-now may take its place
TASK_RC_DEFERRED = 73


def task_clock():
    """The schedule's clock: now, or the selftests' fake clock (FLEET_NODE_CLOCK, a
    file holding an epoch) — retries and timeouts keep the real one."""
    f = os.environ.get("FLEET_NODE_CLOCK")
    if f and env("FLEET_NODE_TEST", "") == "1":
        try:
            with open(f) as fh:
                return float(fh.read().split()[0])
        except (IOError, OSError, ValueError, IndexError):
            pass
    return now()


def task_tz(sched):
    """The schedule's zone: None = this machine's local time, False = unknown."""
    name = (sched or {}).get("tz")
    if not name:
        return None
    try:
        from zoneinfo import ZoneInfo
        return ZoneInfo(name)
    except Exception:
        return False


def _cron_field(s, lo, hi):
    out = set()
    for part in s.split(","):
        step = 1
        if "/" in part:
            part, st = part.split("/", 1)
            step = int(st)
            if step < 1:
                raise ValueError(st)
        if part == "*":
            a, b = lo, hi
        elif "-" in part:
            a, b = (int(x) for x in part.split("-", 1))
        else:
            a = b = int(part)
            if step > 1:
                b = hi
        if a < lo or b > hi or a > b:
            raise ValueError(part)
        out.update(range(a, b + 1, step))
    return out


def task_cron(sched):
    """(minutes, hours, days, months, weekdays, dom is *, dow is *) of a schedule;
    ValueError when it is neither a valid `at` nor a valid five-field `cron`."""
    sched = sched or {}
    if sched.get("at") is not None:
        m = HHMM_RE.match(str(sched["at"]))
        if not m or sched.get("cron"):
            raise ValueError("at %r is not HH:MM" % sched.get("at"))
        expr = "%d %d * * *" % (int(m.group(2)), int(m.group(1)))
    else:
        expr = str(sched.get("cron") or "")
    f = expr.split()
    if len(f) != 5:
        raise ValueError("cron %r is not five fields" % expr)
    dow = set(d % 7 for d in _cron_field(f[4], 0, 7))
    return (_cron_field(f[0], 0, 59), _cron_field(f[1], 0, 23), _cron_field(f[2], 1, 31),
            _cron_field(f[3], 1, 12), dow, f[2] == "*", f[4] == "*")


def task_slot(sched, t, direction):
    """(epoch, 'YYYY-MM-DD') of the schedule's next slot after t (direction 1) or
    its latest at or before t (-1), in the schedule's zone; (None, None) if none
    within 400 days."""
    mins, hours, dom, mon, dow, dom_any, dow_any = task_cron(sched)
    tz = task_tz(sched) or None
    day = datetime.datetime.fromtimestamp(t, tz).date()
    times = sorted((h, m) for h in hours for m in mins)
    if direction < 0:
        times.reverse()
    for i in range(400):
        d = day + datetime.timedelta(days=i * direction)
        if d.month not in mon:
            continue
        dm, dw = d.day in dom, (d.isoweekday() % 7) in dow
        if not ((dm and dw) if (dom_any or dow_any) else (dm or dw)):
            continue
        for h, m in times:
            ts = datetime.datetime(d.year, d.month, d.day, h, m, tzinfo=tz).timestamp()
            if sched.get("managed"):
                actual = datetime.datetime.fromtimestamp(ts, tz)
                if (actual.date(), actual.hour, actual.minute) != (d, h, m):
                    continue  # nonexistent local time; overlap uses fold=0 once
            if (direction > 0 and ts > t) or (direction < 0 and ts <= t):
                return ts, d.isoformat()
    return None, None


def task_when(sched):
    """The schedule in words: `daily 07:00 Asia/Shanghai` / `cron 0 7 * * 1-5 local`."""
    sched = sched or {}
    what = "daily %s" % sched["at"] if sched.get("at") else "cron %s" % sched.get("cron")
    return "%s %s" % (what, sched.get("tz") or "local")


def task_time(t, sched):
    """An epoch as the schedule's wall clock, `2026-10-09 07:00`."""
    if not t:
        return "-"
    tz = task_tz(sched) or None
    return datetime.datetime.fromtimestamp(t, tz).strftime("%Y-%m-%d %H:%M")


def task_check(svc):
    """Why a `kind: task` entry is not a valid one, or None."""
    if svc.get("agent", "") not in ("", "claude", "codex"):
        return "agent must be claude or codex (omit for fleet default)"
    if not isinstance(svc.get("prompt"), str) or not svc["prompt"].strip():
        return "a task needs a prompt"
    sched = svc.get("schedule")
    if not isinstance(sched, dict):
        return "a task needs a schedule ({at: HH:MM} or {cron: …})"
    if task_tz(sched) is False:
        return "unknown tz %r" % sched.get("tz")
    try:
        task_cron(sched)
    except ValueError as e:
        return "schedule: %s" % e
    for f, lo, hi in (("retries", 0, TASK_RETRIES_MAX), ("retry_delay", 0, 86400), ("timeout", 60, 86400),
                      ("idle", 30, 86400)):
        v = svc.get(f)
        if v is not None and (not isinstance(v, int) or isinstance(v, bool) or not lo <= v <= hi):
            return "%s must be a whole number %d..%d" % (f, lo, hi)
    win = svc.get("window")
    if win is not None and not SVC_NAME_RE.match(str(win).replace("{date}", "2026-01-01")):
        return "window %r (a-z 0-9 . _ -, {date})" % win
    dw = svc.get("done_when") or {}
    if not isinstance(dw, dict) or (dw.get("file") is not None
                                    and not str(dw["file"]).startswith(("/", "~/"))):
        return "done_when.file must be an absolute or ~/ path"
    fl = svc.get("fleet")
    if fl is not None and not SVC_NAME_RE.match(str(fl)):
        return "fleet %r" % fl
    bark = (svc.get("notify") or {}).get("bark")
    if bark is not None and not ENV_KEY_RE.match(str(bark)):
        return "notify.bark %r is not a credential name" % bark
    return None


def task_fill(s, day):
    return (s or "").replace("{date}", day)


# The longest a managed schedule's runner may live before the daemon reads it as
# hung (issue #5800): the hub's highest run ceiling (store.ScheduleCapRunMinutes).
SCHEDULE_RUN_GUARD = 12 * 3600


def task_entry(paths, svc, ident, day, attempt, manual=None, slot_t=None):
    """One attempt of a task as a process of the daemon (service_entry's shape): the
    runner, demoted to the login, its output appended to the task's log. A `run
    --now` (manual: its HHMM) gets a window of its own, never the slot's."""
    uid, gid, home = ident
    login, name = svc["login"], svc["name"]
    win = (task_fill(svc.get("window") or name + "-{date}", day) + ("-now%s" % manual if manual else "")
           + ("-%d" % attempt if attempt > 1 else ""))
    done = task_fill((svc.get("done_when") or {}).get("file"), day)
    if done.startswith("~/"):
        done = os.path.join(home, done[2:])
    e = {"PATH": "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin", "LANG": NODE_LANG}
    e.update((k, v) for k, v in (svc.get("env") or {}).items() if k not in SVC_ENV_DROP)
    e.update(HOME=home, USER=login, LOGNAME=login, FLEET_SERVICE=name,
             FLEET_CONF_DIR=os.path.join(home, ".config", "claude-fleet"),
             FLEET_TASK_PROMPT=task_fill(svc["prompt"], day), FLEET_TASK_WINDOW=win, FLEET_TASK_DONE_FILE=done,
             FLEET_TASK_TIMEOUT=str(svc.get("timeout") or 3600), FLEET_TASK_IDLE=str(svc.get("idle") or 600),
             FLEET_TASK_FLEET=svc.get("fleet") or "", FLEET_TASK_AGENT=svc.get("agent") or "",
             FLEET_TASK_ATTEMPT=str(attempt), FLEET_TASK_SLOT=day)
    if svc.get("managed_schedule"):
        e["FLEET_MANAGED_SCHEDULE"] = json.dumps(svc["managed_schedule"])
        e["FLEET_MANAGED_SLOT"] = str(manual) if manual else str(int(slot_t or 0))
        # the runner's exit for a 429 at admission (an attempt the hub never took):
        # told apart from 75 so a run-now need not queue behind it (end_agent)
        e["FLEET_SCHEDULE_DEFER_RC"] = str(TASK_RC_DEFERRED)
        import hashlib
        win = "schedule-" + hashlib.sha256((svc["managed_schedule"]["id"] + ":" + e["FLEET_MANAGED_SLOT"] + ":" + str(attempt)).encode()).hexdigest()[:24]
        e["FLEET_TASK_WINDOW"] = win
    lg = service_log(paths, login, name)
    runner = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fleet-task-run.sh")
    return {"name": "task:%s/%s" % (login, name), "account": login, "service": name, "window": win,
            "task": {"slot": day, "attempt": attempt, "manual": manual or "",
                     "managed": bool(svc.get("managed_schedule")), "slot_t": int(slot_t or 0)},
            "uid": uid, "gid": gid, "home": home, "env": e, "creds": list(svc.get("creds") or []),
            "script": runner, "logdir": os.path.dirname(lg),
            "cmd": ["/bin/sh", "-c", ACCOUNT_SH, "fleet-task", lg, lg, "/bin/bash", runner]}


def task_alert_path(paths, login, name):
    return os.path.join(paths.logins, login, "alerts", name + ".json")


def task_runs_path(paths, login, name):
    return os.path.join(paths.logins, login, "runs", name + ".json")


def task_summary(paths, svc, ts):
    """A task's half of its services[] row: its schedule and how its runs went —
    status scheduled | running | retrying | ok | failed | stopped | no such login."""
    sched = svc.get("schedule") or {}
    nxt = None
    if svc.get("state", "enabled") == "enabled":
        try:
            nxt = task_slot(sched, task_clock(), 1)[0]
        except ValueError:
            pass
    if svc.get("state", "enabled") == "stopped":
        st = "stopped"
    elif account_ident(svc["login"]) is None:
        st = "no such login"
    else:
        st = ts.get("state") or "scheduled"
        if st == "interrupted":
            st = "running"
    return {"status": st, "schedule": sched, "when": task_when(sched), "prompt": svc["prompt"][:SVC_LINE_MAX],
            "agent": svc.get("agent") or "",
            "window": svc.get("window") or svc["name"] + "-{date}", "retries": svc.get("retries", 2),
            "done_when": svc.get("done_when"), "notify": svc.get("notify"),
            "last_run": ts.get("last_run"), "last_end": ts.get("last_end"), "last_result": ts.get("last_result"),
            "last_rc": ts.get("last_rc"), "last_error": ts.get("last_error"), "slot": ts.get("slot"),
            "attempt": ts.get("attempt"), "last_window": ts.get("window"), "next_try": ts.get("next_try"),
            "next_run": nxt, "alert": ts.get("alert")}


# --------------------------------------------------------------- the daemon -----
class Supervisor(object):
    # the old road unless __init__ finds the seat (#3668) — also for a reader
    # that builds one without it (the Linux node's selftest)
    seated = False
    logroot = None

    def __init__(self, paths, table):
        self.p = paths
        self.table = table
        self.state = read_json(paths.state_file, {})
        self.state.setdefault("version", 1)
        self.state.setdefault("tasks", {})
        self.state.setdefault("children", {})
        self.state.setdefault("sweep", {})
        self.procs = {}       # child name -> Popen (started by us)
        self.adopted = {}     # child name -> pid (left alive by an earlier run)
        self.retiring = []    # (name, Popen | None, pid, since): handed over, draining (T595);
        # booked in state.json's "retiring" (T640) so a daemon restarted mid-drain keeps waiting
        self.restarting = False   # stopping onto a new release (restart_requested)
        self.running = {}     # task name -> (Popen, lock fd, t0, log fh)
        self.agent_running = {}  # "login/name" -> (Popen, t0, entry) of an agent task's attempt (#2529)
        self.notifies = []
        self.fda_probe = None  # (Popen, t0, killed) of the Full Disk Access probe (#3086)
        self.phase = "start"   # what the main loop is doing now, for the watchdog (#3086)
        self.phase_at = now()
        self.deadline = None   # the loop must come round before this, or the watchdog ends it
        self.dirty = True
        self.stop = False
        self.backoff_max = env_num("FLEET_NODE_BACKOFF_MAX", 60)
        self.backoff_reset = env_num("FLEET_NODE_BACKOFF_RESET", 60)
        self.last_save = 0
        self.units = None
        self.units_at = 0
        self.sessions = {}    # (login, asleep) -> (read at, count | None) — a session unit's gate (#3671)
        self.idle_read_at = 0.0   # the idle beat (#4359): when published_idle was last read
        self.idle_why = "starting"  # its last answer ("" = idle)
        self.idle_since = None    # since when it has said idle
        self.calm_at, self.calm = 0.0, False   # memory_calm(), read at most every 5 s
        self.busy_at = {}     # (login, asleep) -> the last time its count was above 0
        self.quiet = {}       # login -> (read at, login_quiet's answer) — the idle-login clocks
        self.quiet_since = {}  # login -> since when every reading has said quiet
        self.strays_at = 0
        # the seat (#3668): this daemon runs as _fleetnode and asks the root core
        # for everything root's — no seat = every branch below is the old road
        self.seated = seated_self()
        self.table_at = 0
        self.restart_seen = None
        # the seat writes its own logs under <log>/node; root's stay root's
        self.logroot = os.path.join(self.p.log, "node") if self.seated else self.p.log

    # -- the account half (#2332): entries built from the one table, per managed login
    def account_entries(self):
        """Every account unit of every login it runs."""
        t = now()
        if self.units is None or t - self.units_at >= 60:
            self.units = account_units(self.p, self.table)
            self.units_at = t
        out = []
        if not self.units:
            return out
        brew = brew_prefix()
        for login, why in managed_accounts(self.p).items():
            if why:
                continue
            ident = account_ident(login)
            if ident is None:
                st = self.state.setdefault("account_errors", {})
                if st.get(login) != "no such login":
                    st[login] = "no such login"
                    self.dirty = True
                continue
            for u in self.units:
                u = account_unit_for(u, ident[2])
                if u is not None:
                    out.append(account_entry(u, login, ident, brew))
        return out

    def service_entries(self):
        """The login-level register (#2525): every valid, enabled entry of a login
        this machine has, as a child."""
        out = []
        for login, name, path, svc, why in service_files(self.p):
            if svc is None or svc.get("state", "enabled") != "enabled" or svc.get("kind") == "task":
                continue
            ident = account_ident(login)
            if ident is not None:
                out.append(service_entry(self.p, svc, path, ident))
        return out

    def seat_table(self):
        """The machine half as the core sees it (#3668): the seated daemon cannot
        read machine.env (is the entry on?) — the core's `report table` says, with
        the entry, its revocation follower and the test runner already in it.
        Re-asked every minute; the last answer stands while the core is away."""
        t = now()
        if t - self.table_at >= 60:
            r = core_ask("report", {"kind": "table"}, 30)
            if isinstance(r.get("table"), dict):
                self.table = r["table"]
                self.table_at = t
            elif self.table_at == 0:
                self.log("seat: no table from the core (%s) — the built-in one stands" % (r.get("error") or r))
                self.table_at = t
        return self.table

    def all_children(self):
        if self.seated:
            return (list(self.seat_table()["children"]) + [e for e in self.account_entries() if e.get("keepalive")]
                    + self.service_entries())
        # the entry port (#3070) only where it is switched on — off, no child at all
        entry = [entry_child(self.p)] if entry_settings(self.p)[0] else []
        # the test runner (#3144) only where ci.env is — off, no child at all
        entry += [ci_child(self.p)] if ci_on(self.p) else []
        return (list(self.table["children"]) + entry + [e for e in self.account_entries() if e.get("keepalive")]
                + self.service_entries())

    def all_tasks(self):
        if self.seated:
            self.seat_table()
        return list(self.table["tasks"]) + [e for e in self.account_entries() if not e.get("keepalive")]

    def core_cmd(self, ent):
        """The daemon's own child that ASKS the root core for <ent> (#3555): an
        account job by its name (run-as, --follow: it exits with the job's rc and a
        TERM to it stops the job), a machine task by its "core" request. None = the
        old road — no core answering here, or nothing the core's table holds."""
        if ent.get("account"):
            job = ent.get("job") or (task_job(ent) if self.seated else None)
            if not job:
                return None
            op, args, follow = "run-as", {"login": ent["account"], "job": job}, True
        elif ent.get("core"):
            op, args, follow = ent["core"]["op"], ent["core"]["args"], False
        elif self.seated and (ent.get("seat") or self.seat_runs(ent)):
            # the seat's own job (#3670), or the node program once root switched it
            # onto the seat (#3669): it runs as the seat, asking the core itself
            return None
        elif self.seated:
            # a machine job by its name in the core's table (#3668): root's, so the
            # seated daemon only asks — start, and this child stands in for it
            op, args, follow = "machine", {"job": ent["name"], "action": "start"}, True
        else:
            return None
        script = os.path.join(self.p.runtime, "bin", "fleet-node-core.py")
        if core is None or not core.available() or not trusted(script):
            return None
        return (["/usr/bin/python3", "-I", script, "call", op, json.dumps(args, sort_keys=True)]
                + (["--follow"] if follow else []))

    def spawn(self, ent, fh, extra_env=None):
        """Popen one child / task: a machine one as root in the daemon's own env, an
        account one demoted to its login, its output opened by itself (ACCOUNT_SH).
        With the root core answering, what its table holds is asked of it instead."""
        cc = self.core_cmd(ent)
        if cc:
            return subprocess.Popen(cc, stdin=subprocess.DEVNULL, stdout=fh, stderr=fh,
                                    env=self.child_env(None), start_new_session=True, close_fds=True)
        if self.seated and self.seat_runs(ent):
            # the node program as the seat itself (#3669): what it does as a login
            # it asks the core (--core: exec-as), its books are the seat's
            return subprocess.Popen(seat_agent_cmd(periodic_command(ent)), stdin=subprocess.DEVNULL, stdout=fh, stderr=fh,
                                    env=self.seat_agent_env(), start_new_session=True, close_fds=True)
        if self.seated and not (ent.get("seat") and not ent.get("account")):
            # nothing here may be done as the seat: no core, no road (#3668)
            raise OSError(errno.EPERM, "seated daemon: the root core does not answer — %s waits for it" % ent["name"])
        if ent.get("account"):
            e = ent["env"]
            if ent.get("service"):
                service_logdir(ent)
                e = dict(e, **service_creds(self.p, ent)[0])
            return subprocess.Popen(periodic_command(ent), stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                    stderr=fh, env=e, start_new_session=True, close_fds=True,
                                    **demote_kw(ent["account"], ent["uid"], ent["gid"], ent["home"]))
        return subprocess.Popen(periodic_command(ent), stdin=subprocess.DEVNULL, stdout=fh, stderr=fh,
                                env=self.child_env(extra_env), start_new_session=True, close_fds=True)

    # -- plumbing
    def ensure_dirs(self):
        if self.seated:
            # root made the seat's layout (`install --seat`); the seat makes only
            # its own log directories
            for d in (self.logroot, os.path.join(self.logroot, "tasks"), os.path.join(self.logroot, "accounts")):
                os.makedirs(d, 0o755, exist_ok=True)
            return
        for d, m in ((self.p.state, 0o755), (self.p.locks, 0o755), (self.p.attic, 0o700),
                     (self.p.log, 0o755), (os.path.join(self.p.log, "tasks"), 0o755),
                     (os.path.join(self.p.log, "accounts"), 0o755),
                     (os.path.join(self.p.state, "home"), 0o700),
                     (os.path.join(self.p.state, "conf"), 0o700),
                     (os.path.join(self.p.state, "tmp"), 0o700)):
            # a `service` call may make the state dir between the look and the
            # make (#3648): theirs stands, never a FileExistsError at start
            if not os.path.isdir(d):
                try:
                    os.makedirs(d)
                except FileExistsError:
                    continue
                os.chmod(d, m)

    def save(self, force=False):
        t = now()
        if not force and not self.dirty and t - self.last_save < 15:
            return
        self.state["supervisor"] = dict(self.state.get("supervisor") or {}, pid=os.getpid(), heartbeat=t)
        try:
            self.state["services"] = services_summary(self.p, self.state)
        except Exception as e:  # the register must never take the heartbeat down
            self.log("services summary failed: %s" % e)
        ci = ci_summary(self.p)
        if ci is not None:
            self.state["ci_runner"] = ci
        else:
            self.state.pop("ci_runner", None)
        write_json(self.p.state_file, self.state)
        self.dirty = False
        self.last_save = t

    def log(self, msg):
        sys.stderr.write("%s %s\n" % (iso(now()), msg))
        sys.stderr.flush()

    def legacy_installed(self, label):
        return bool(label) and os.path.exists(os.path.join(self.p.daemon_dir, label + ".plist"))

    def logfile(self, name, sub=""):
        root = self.logroot or self.p.log
        d = os.path.join(root, sub) if sub else root
        path = os.path.join(d, name + ".log")
        try:
            if os.path.getsize(path) > 1 << 20:
                os.rename(path, path + ".1")
        except OSError:
            pass
        # O_NONBLOCK, and only ever a regular file (issue #3086): a FIFO planted at
        # the path would hold this open() — and the whole loop — until a reader came.
        flags = os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NONBLOCK
        for _ in (0, 1):
            try:
                fd = os.open(path, flags, 0o644)
            except OSError as e:
                if e.errno != errno.ENXIO:   # ENXIO: a FIFO with no reader
                    raise
                fd = None
            if fd is not None and stat.S_ISREG(os.fstat(fd).st_mode):
                fcntl.fcntl(fd, fcntl.F_SETFL, fcntl.fcntl(fd, fcntl.F_GETFL) & ~os.O_NONBLOCK)
                return os.fdopen(fd, "ab")
            if fd is not None:
                os.close(fd)
            self.log("log %s is not a regular file — moved aside to %s.not-a-file" % (path, path))
            os.rename(path, path + ".not-a-file")
        raise OSError(errno.EIO, "log %s: not a regular file" % path)

    def seat_runs(self, ent):
        """A machine child the seat runs as itself (#3669): the node program, once
        root switched it onto the seat (<state>/seat-agent) — else the core's job,
        as since #3668."""
        return bool(ent.get("seat_agent")) and seat_agent_on(self.p)

    def seat_agent_env(self):
        own = os.path.join(self.p.state, "node")
        e = self.child_env(None)
        e.update({"FLEET_NODE_ROOT": env("FLEET_NODE_ROOT", DEFAULT_ROOT), "FLEET_NODE_STATE": self.p.state,
                  "CCQUOTA_MACHINE_UPDATE_NOW": os.path.join(own, "update-now")})
        return e

    def child_env(self, extra):
        if self.seated:
            # the seat's children are only its asks of the core: its own directory
            own = os.path.join(self.p.state, "node")
            e = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": own, "TMPDIR": own, "LANG": NODE_LANG,
                 "FLEET_NODE": "1"}
            e.update(node_environment())
            return e
        return machine_env(self.p, extra)

    def script_of(self, cmd):
        return script_of(cmd)

    # -- children
    def adopt(self):
        boot = os.environ.get("FLEET_NODE_BOOT_ID")
        if boot and (self.state.get("supervisor") or {}).get("boot_id") != boot:
            self.state["children"] = {}
            for r in self.state.pop("retiring", None) or []:   # a reboot ended every one
                self.log("child %s: pid %s gone with the machine's restart" % (r.get("name"), r.get("pid")))
            return
        self.adopt_retiring(now())
        for c in self.all_children():
            cs = self.state["children"].setdefault(c["name"], {})
            pid = cs.get("pid")
            if not self.seated and self.child_status(c) == "supervised":
                shared = shared_proxy_pid(c)
                if shared and shared != pid and pid_parent(shared) == 1:
                    # No trustworthy reload signature for this unrecorded holder:
                    # adopt it now, then the normal reload stops it before start.
                    pid = shared
                    cs.update(pid=pid, cmd=pid_cmd(pid), reload_sig=None)
                    self.dirty = True
            if pid and pid_alive(pid) and cs.get("cmd") and self.is_ours(c, pid, cs["cmd"]):
                if self.seated and self.seat_runs(c) and SEAT_AGENT_FLAG not in cs["cmd"].split():
                    # the root copy (#3669): the core's job, or the old daemon's — it
                    # goes, and the seat starts its own below; never two at once
                    # (the seat's stand-in `call machine start --follow`, or a stray):
                    # the core stops the job by its name, the stand-in exits with it
                    self.seat_stop(c["name"], int(pid))
                    cs.update(pid=None, status="stopped")
                    self.dirty = True
                    self.log("child %s pid %s ran as root — stopped; the seat runs it now (#3669)" % (c["name"], pid))
                    continue
                self.adopted[c["name"]] = int(pid)
                self.log("adopted child %s pid %s" % (c["name"], pid))

    def no_session(self, c):
        """A `session` unit (conf/node-tasks.tsv, issue #3671) of a login whose
        collector says it has no session, and has said so for
        FLEET_NODE_SESSION_HOLD (120 s) — a session closing and the next opening
        never stop and start it. A count it cannot read (None) runs it, as before;
        FLEET_NODE_SESSION_UNITS=0 runs every one."""
        if not c.get("session") or env("FLEET_NODE_SESSION_UNITS", "1") == "0":
            return False
        # a `worker` unit (#4231) counts the asleep workers too: its own book
        login, t = c["account"], now()
        key = (login, bool(c.get("asleep")))
        at, n = self.sessions.get(key, (0, None))
        # read every 5 s; FLEET_NODE_SESSION_READ_SECS is the selftests' seam
        if t - at >= env_num("FLEET_NODE_SESSION_READ_SECS", 5):
            n = login_sessions((c["uid"], c["gid"], c["home"]), t, asleep=key[1])
            self.sessions[key] = (t, n)
            if n is None or n > 0:
                self.busy_at[key] = t
        if n is None or n > 0:
            return False
        return t - self.busy_at.get(key, 0) >= env_num("FLEET_NODE_SESSION_HOLD", 120)

    def is_ours(self, c, pid, cmd):
        """Is the live pid the child an earlier run started? Its recorded command —
        or, for an account unit, its own process once the wrapper exec'd: the
        state holds the wrapper's line, which no live account unit ever reads as
        again, so before issue #3671 every restart started a second copy beside
        the first."""
        live = pid_cmd(pid)
        cc = self.core_cmd(c)
        if cc and pid_uid(pid) == os.geteuid():
            # macOS's /usr/bin/python3 launcher execs the framework Python too.
            # The core stand-in is OUR uid, not the account job's uid; losing it
            # on restart makes every new caller answer "running" and exit.
            script = script_of(cc)
            if script_process_is(script, cc[cc.index(script) + 1:], live):
                return True
        if c.get("unit"):
            return pid_uid(pid) == c["uid"] and (live == cmd or account_proc_is(c, live))
        if c.get("name") == "cred-proxy-shared":
            if shared_proxy_pid(c) == pid:
                return True
            # Before exec it is our launcher; afterwards only the role-account
            # identity above may match, even if an old cmd string is identical.
            argv = c.get("cmd") or []
            script = script_of(argv) if argv else ""
            return bool(script and pid_uid(pid) == os.geteuid() and
                        script_process_is(script, argv[argv.index(script) + 1:], live))
        if live == cmd:
            return True
        return False

    def sweep_strays(self):
        """An account unit's copy no daemon tends any more (issue #3671): a run
        before the adoption fix left one behind at every restart — extra
        KeepAlive copies per idle login on a managed machine. Once a minute, an orphan (PPID 1) of a login
        this daemon runs a KeepAlive unit for, reading as that unit
        (account_proc_is), not the pid we hold, is stopped. A seat stops nothing
        of a login's itself: it asks the core's stop-as, which stops the strays of
        that (login, unit) with it (issue #4231 — seated, this sweep did nothing,
        and every core restart left one more spinner per login);
        FLEET_NODE_STRAY_SWEEP=0 is off."""
        t = now()
        if t - self.strays_at < env_num("FLEET_NODE_STRAY_SECS", 60) \
                or env("FLEET_NODE_STRAY_SWEEP", "1") == "0":
            return
        self.strays_at = t
        units = [e for e in self.account_entries() if e.get("keepalive")]
        if not units:
            return
        try:
            out = subprocess.check_output(["ps", "-axo", "pid=,ppid=,uid=,command="],
                                          text=True, timeout=10)
        except Exception:
            return
        held = set(p.pid for p in self.procs.values()) | set(self.adopted.values())
        asked, victims = {}, []
        for line in out.splitlines():
            w = line.split(None, 3)
            if len(w) < 4 or not (w[0].isdigit() and w[1] == "1" and w[2].isdigit()):
                continue
            pid, uid, cmd = int(w[0]), int(w[2]), w[3]
            if pid in held or pid == os.getpid():
                continue
            for c in units:
                if c["uid"] == uid and account_proc_is(c, cmd):
                    if self.seated:
                        asked.setdefault(c["name"], c)
                        break
                    # Recheck the uid and executing script before signalling a
                    # pid read from the snapshot; active jobs never enter here.
                    if pid_parent(pid) == 1 and pid_uid(pid) == uid and account_proc_is(c, pid_cmd(pid)):
                        victims.append((pid, child_group(pid)))
                        self.log("child %s: stray copy pid %d — TERM, then bounded group cleanup" % (c["name"], pid))
                    break
        stop_processes(victims)
        for name, c in sorted(asked.items()):
            # stop-as stops the core's own copy too: a supervised one starts again
            r = core_ask("stop-as", {"login": c["account"], "job": c["job"]}, 60)
            self.log("child %s: stray copies — the core's stop-as: %s"
                     % (name, json.dumps(r, sort_keys=True)[:120]))

    def child_status(self, c):
        if c.get("account"):
            why = account_runnable(c, self.seated)
            if not why and self.no_session(c):
                why = NO_SESSION
            if not why and c.get("creds") and not self.seated:
                missing = service_creds(self.p, c)[1]
                why = "missing credential %s" % ", ".join(missing) if missing else None
            return why or "supervised"
        if not c.get("cmd"):
            return "pending"
        if requires_missing(c):
            return "waiting"
        if self.legacy_installed(c.get("legacy")):
            return "legacy"
        if not trusted(self.script_of(c["cmd"])):
            return "untrusted"
        return "supervised"

    def tend_children(self):
        t = now()
        kids = self.all_children()
        # a child whose account was released (or whose unit left the table) stops
        live = set(c["name"] for c in kids)
        for name in [n for n in list(self.procs) + list(self.adopted) if n not in live]:
            self.stop_one(name)
        # a service removed from the register leaves no row behind (#2525)
        files = set("svc:%s/%s" % (f[0], f[1]) for f in service_files(self.p))
        for name in [n for n in self.state["children"] if n.startswith("svc:") and n not in files]:
            del self.state["children"][name]
            self.dirty = True
        for c in kids:
            name = c["name"]
            cs = self.state["children"].setdefault(name, {})
            st = self.child_status(c)
            if cs.get("status") != st:
                cs["status"] = st
                self.dirty = True
            if st != "supervised":
                # the last login released (#2421): a running one has nothing to serve;
                # nor has a session unit of a login with no session (#3671)
                if st in ("waiting", NO_SESSION) and (name in self.procs or name in self.adopted):
                    self.stop_one(name, "%s missing — waiting" % ", ".join(requires_missing(c))
                                  if st == "waiting" else "the login has no session")
                    cs["status"] = st
                if st in ("waiting", NO_SESSION) and (cs.get("fails") or cs.get("next_start")):
                    # no backoff carried over: the first start once it is met is at once
                    cs.update(fails=0, next_start=None)
                    self.dirty = True
                continue
            # an adopted pid: we cannot wait() on it, so poll — a live one still
            # gets the reload check below (#3136: a supervisor restart adopted the
            # node agent and no later logins/*.env ever reloaded it)
            if name in self.adopted and not pid_alive(self.adopted[name]):
                del self.adopted[name]
                self.died(name, cs, None, t)
                continue
            if c.get("reload") and (name in self.procs or name in self.adopted) \
                    and cs.get("reload_sig") != reload_sig(c["reload"]):
                cpid = self.procs[name].pid if name in self.procs else self.adopted.get(name)
                held = self.seat_held(c) if self.seated and not self.seat_runs(c) else reload_held(c, cpid)
                since = cs.get("reload_held_since")
                if held and (since is None or t - since < env_num("FLEET_NODE_RELOAD_HOLD", 960)):
                    if since is None:
                        cs["reload_held_since"] = t
                        self.dirty = True
                        self.log("child %s: %s changed — held while %s runs" % (name, c["reload"], held))
                elif c.get("reload_signal") and cpid:
                    # a child that re-reads its config on a signal keeps its pid and its
                    # live connections (the entry's sshd: SIGHUP re-execs on the new file)
                    if self.seated:
                        # the seat's child is only the stand-in: the core signals the job
                        if self.seat_hup(c):
                            self.log("child %s: %s changed — SIG%s (the core)" % (name, c["reload"], c["reload_signal"]))
                    else:
                        try:
                            os.kill(cpid, getattr(signal, "SIG" + c["reload_signal"]))
                            self.log("child %s: %s changed — SIG%s" % (name, c["reload"], c["reload_signal"]))
                        except OSError:
                            pass
                    cs["reload_sig"] = reload_sig(c["reload"])
                    self.dirty = True
                    continue
                elif self.handoff_ok(c):
                    # the new one first: it takes the old one's sockets and the old
                    # one drains and exits by itself (T595) — never stopped before
                    p = self.procs.pop(name, None)
                    old = p.pid if p is not None else self.adopted.pop(name, None)
                    self.retiring.append((name, p, old, t))
                    self.book_retiring()
                    self.log("child %s: %s changed — a new one takes over from pid %s" % (name, c["reload"], old))
                    self.start_child(c, cs, t)
                    continue
                else:
                    why = "%s changed — starting it again" % c["reload"]
                    if since is not None:
                        why += " (held %ds%s)" % (t - since, ", past the cap: %s still runs" % held if held else "")
                    self.stop_one(name, why)
                    self.start_child(c, cs, t)
                    continue
            if name in self.adopted:
                continue
            p = self.procs.get(name)
            if p is not None:
                rc = p.poll()
                if rc is None:
                    if cs.get("fails") and t - (cs.get("started") or t) >= self.backoff_reset:
                        cs["fails"] = 0
                        self.dirty = True
                    continue
                del self.procs[name]
                self.died(name, cs, rc, t)
            if cs.get("idle"):
                if c.get("reload") and cs["idle"] == reload_sig(c["reload"]):
                    continue
                cs.pop("idle", None)
                self.dirty = True
            if t < (cs.get("next_start") or 0):
                continue
            self.start_child(c, cs, t)

    def handoff_ok(self, c):
        """A child that hands its sockets to the next copy (T595) — only one this
        daemon starts itself: a seat's / the core's job is stopped as before."""
        return bool(c.get("handoff")) and not self.seated and self.core_cmd(c) is None

    def book_retiring(self):
        """state.json's copy of the draining list (T640): written with the state
        (one rename), read back by the next daemon's adopt()."""
        book = [{"name": n, "pid": pid, "since": since, "cmd": pid_cmd(pid) if pid else ""}
                for n, _, pid, since in self.retiring]
        old = {(r.get("name"), r.get("pid")): r.get("cmd") for r in self.state.get("retiring") or []}
        for r in book:   # a cmd read while it ran: one already gone keeps the one booked
            r["cmd"] = r["cmd"] or old.get((r["name"], r["pid"])) or ""
        if book:
            self.state["retiring"] = book
        else:
            self.state.pop("retiring", None)
        self.dirty = True

    def adopt_retiring(self, t):
        """The copies an earlier daemon left draining (T640): waited for again;
        one already gone — or a pid now someone else's — is said and dropped."""
        for r in self.state.get("retiring") or []:
            name, pid, since = r.get("name"), r.get("pid"), r.get("since") or t
            if not name or not pid:
                continue
            if pid_alive(pid) and (not r.get("cmd") or pid_cmd(pid) == r["cmd"]):
                self.retiring.append((name, None, int(pid), since))
                self.log("child %s: pid %s still draining since an earlier daemon — waiting for it" % (name, pid))
            else:
                self.log("child %s: pid %s drained and exited (before this daemon came up, %ds)" % (name, pid, t - since))
        self.book_retiring()

    def tend_retiring(self, t):
        """The copies that handed over (T595): reaped once they drained; one still
        running past FLEET_NODE_HANDOFF_SECS (960) is stopped — unless it never
        handed over and is still the one serving (its successor failed): then it
        is the child again."""
        cap = env_num("FLEET_NODE_HANDOFF_SECS", 960)
        keep = []
        for name, p, pid, since in self.retiring:
            gone = (p.poll() is not None) if p is not None else not pid_alive(pid)
            if gone:
                self.log("child %s: pid %s drained and exited (%ds)" % (name, pid, t - since))
                continue
            if t - since < cap:
                keep.append((name, p, pid, since))
                continue
            c = next((x for x in self.all_children() if x["name"] == name), None)
            serving = c is not None and shared_proxy_pid(c) == pid
            if serving:
                # still the one listening: stopping it would be the very gap
                if name not in self.procs and name not in self.adopted:
                    self.adopted[name] = pid
                    cs = self.state["children"].setdefault(name, {})
                    cs.update(pid=pid, status="supervised")
                    self.dirty = True
                    self.log("child %s: pid %s never handed over — it is the child again" % (name, pid))
                else:
                    keep.append((name, p, pid, since))
                continue
            stop_processes([(pid, p is not None or child_group(pid))], reap=p.poll if p else None)
            self.log("child %s: pid %s still ran %ds after handing over — stopped" % (name, pid, t - since))
        if len(keep) != len(self.retiring):
            self.retiring = keep
            self.book_retiring()

    def died(self, name, cs, rc, t):
        up = t - (cs.get("started") or t)
        fails = 0 if up >= self.backoff_reset else (cs.get("fails") or 0) + 1
        delay = 0 if fails == 0 else min(self.backoff_max, 2 ** (fails - 1))
        if name.startswith("svc:") and rc == SVC_IDLE_RC:
            # idle (#3647): kept off until its entry changes (the sig it started on)
            cs.update(pid=None, last_exit=t, last_rc=rc, fails=0, next_start=None,
                      idle=cs.get("reload_sig") or "-")
            self.dirty = True
            self.log("child %s went idle after %ds; started again when its entry changes" % (name, up))
            return
        cs.update(pid=None, last_exit=t, last_rc=rc, fails=fails, next_start=t + delay,
                  restarts=(cs.get("restarts") or 0) + 1)
        self.dirty = True
        self.log("child %s exited rc=%s after %ds; restart in %ds" % (name, rc, up, delay))

    def stop_one(self, name, why="no longer in the table"):
        p = self.procs.pop(name, None)
        pid = p.pid if p is not None else self.adopted.pop(name, None)
        if pid and p is None and self.seated and not own_pid(pid):
            # adopted from the root daemon before the seat (#3668): not the seat's
            # to signal — the core stops it by its job, never by a pid it is handed
            self.seat_stop(name, pid)
            pid = None
        if pid:
            stop_processes([(pid, p is not None or child_group(pid))], reap=p.poll if p else None)
            if p is not None:
                try:
                    p.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    pass
        c = next((x for x in self.all_children() if x["name"] == name), None) if self.seated else None
        if c is not None and not c.get("account") and not c.get("core") and not self.seat_runs(c) \
                and self.core_cmd(c) is not None:
            # the stand-in only ASKED the core (#3668): stopping it leaves root's job
            # running on the old code — a reload must stop the job itself, or the next
            # start finds it «running» forever (task APVZ: a shared credential proxy
            # ran a release behind for a day and every hub release was rolled back)
            r = core_ask("machine", {"job": name, "action": "stop"}, 60)
            if not r.get("ok"):
                self.log("child %s: the core did not stop its job: %s" % (name, r))
        cs = self.state["children"].get(name)
        if cs is not None:
            cs.update(pid=None, status="stopped")
        self.dirty = True
        self.log("child %s stopped (%s)" % (name, why))

    def start_child(self, c, cs, t):
        try:
            fh = self.logfile(c["account"], "accounts") if c.get("account") else self.logfile(c["name"])
            p = self.spawn(c, fh, c.get("env"))
            fh.close()
        except (OSError, subprocess.SubprocessError) as e:
            self.died(c["name"], cs, "spawn: %s" % e, t)
            return
        self.procs[c["name"]] = p
        cs.update(pid=p.pid, started=t, cmd=pid_cmd(p.pid) or " ".join(c["cmd"]))
        if c.get("reload"):
            cs["reload_sig"] = reload_sig(c["reload"])
        cs.pop("reload_held_since", None)
        self.dirty = True
        self.log("child %s started pid %d" % (c["name"], p.pid))

    def stop_children(self):
        if self.handover():
            # the seat takes over (#3668): the children stay up for it to adopt —
            # their pids are in state.json, saved below
            self.log("handover to the seat: %d child(ren) left running for it to adopt"
                     % (len(self.procs) + len(self.adopted)))
            self.procs.clear()
            self.adopted.clear()
            return
        keep = self.kept_on_restart()
        for name in keep:
            if name in self.procs or name in self.adopted:
                self.log("child %s left running (pid %s) for the next daemon to adopt"
                         % (name, self.procs[name].pid if name in self.procs else self.adopted[name]))
            self.procs.pop(name, None)
            self.adopted.pop(name, None)
        if not self.restarting:     # a copy still draining goes with a real stop
            stop_processes([(pid, p is not None or child_group(pid)) for _, p, pid, _ in self.retiring
                            if ((p.poll() is None) if p is not None else pid_alive(pid))])
            self.retiring = []
            self.book_retiring()
        else:   # a restart onto a release: the book stays for the next daemon (T640)
            self.retiring = []
        targets = [(p.pid, True) for p in self.procs.values()]
        for name, pid in self.adopted.items():
            if self.seated and not own_pid(pid):
                self.seat_stop(name, pid)
            else:
                targets.append((pid, child_group(pid)))
        stop_processes(targets, reap=lambda: [p.poll() for p in self.procs.values()])
        for c in self.procs.values():
            try:
                c.wait(timeout=1)
            except Exception:
                pass
        for name in list(self.procs) + list(self.adopted):
            self.state["children"].get(name, {})["pid"] = None
        self.procs.clear()
        self.adopted.clear()
        self.dirty = True

    def kept_on_restart(self):
        """The children a restart onto a new release leaves up (T595): its
        `keep_on_restart`, on launchd only — a child in its own session outlives
        the daemon there; systemd's KillMode=mixed takes the whole group."""
        if not self.restarting or self.seated or not MAC or env("FLEET_NODE_KEEP_ON_RESTART", "1") == "0":
            return []
        return [c["name"] for c in self.all_children() if c.get("keep_on_restart")]

    # -- tasks
    # -- the idle beat (issue #4359, EPIC #4354 共同约定 1 · 4)
    def idle_backoff(self, t):
        """True while the machine has been idle FLEET_NODE_IDLE_HOLD (120 s): read
        off what every login published (fleet-idle-cost.py published_idle — C1's
        one idle rule, files only) at most every FLEET_NODE_IDLE_READ_SECS (5 s).
        Busy, unknown or unreadable = not idle, and the normal clocks at once."""
        if env("FLEET_NODE_IDLE_BACKOFF", "1") == "0":
            return False
        if t - self.idle_read_at >= env_num("FLEET_NODE_IDLE_READ_SECS", 5):
            self.idle_read_at = t
            why = machine_idle_reason(self.p)
            if why != self.idle_why:
                self.idle_since = t if not why else None
                self.idle_why = why
                self.state["idle"] = {"idle": not why, "why": why, "since": self.idle_since or t}
                self.dirty = True
        if self.idle_why or self.idle_since is None:
            return False
        return t - self.idle_since >= env_num("FLEET_NODE_IDLE_HOLD", 120)

    # -- the idle-login clocks: a managed login with nothing to do
    def login_idle_every(self, tk):
        """The clock an idle login's unit runs on: FLEET_NODE_LOGIN_IDLE_EVERY
        (300 s) — but the collector, which writes the row every reader of the
        machine's session inventory needs fresh (FLEET_MACHINE_SESSIONS_STALE,
        300 s: the caps, published_idle, this gate), never slower than 0.8 of that."""
        le = env_num("FLEET_NODE_LOGIN_IDLE_EVERY", 300)
        if tk.get("unit") == "collect":
            le = min(le, 0.8 * env_num("FLEET_MACHINE_SESSIONS_STALE", 300))
        return le

    def login_idle(self, tk, t):
        """True while the login of account unit <tk> has had nothing to do for
        FLEET_NODE_LOGIN_IDLE_HOLD (600 s): no session awake, starting, parked or
        on its recovery page, and no session event (login_quiet — the login's own
        published row and activity marker, read at most every
        FLEET_NODE_SESSION_READ_SECS, no fork). Its interval units then run on
        login_idle_every. The first reading that is not quiet — a spawn's or a
        session start's touch of the marker, a count above 0, a row it cannot read
        — puts every clock back at once; while it sleeps its row may be as old as
        its long clock. FLEET_NODE_LOGIN_IDLE=0 is off: every clock as before."""
        if env("FLEET_NODE_LOGIN_IDLE", "1") == "0":
            return False
        login = tk["account"]
        hold = env_num("FLEET_NODE_LOGIN_IDLE_HOLD", 600)
        at, quiet = self.quiet.get(login, (0, False))
        if t - at >= env_num("FLEET_NODE_SESSION_READ_SECS", 5):
            since = self.quiet_since.get(login)
            slept = since is not None and t - since >= hold
            stale = env_num("FLEET_MACHINE_SESSIONS_STALE", 300)
            if slept:
                stale = max(stale, env_num("FLEET_NODE_LOGIN_IDLE_EVERY", 300))
            quiet = login_quiet((tk["uid"], tk["gid"], tk["home"]), t, stale, hold)
            self.quiet[login] = (t, quiet)
            if quiet:
                self.quiet_since.setdefault(login, t)
            else:
                self.quiet_since.pop(login, None)
            # the book `status` reads; an earlier daemon's entry goes until the hold is served again
            book = self.state.get("login_idle") or {}
            sleeps = quiet and t - self.quiet_since[login] >= hold
            if sleeps != (login in book):
                if sleeps:
                    book[login] = t
                    self.log("account %s: nothing to do for %ds — its tasks on the idle clock (%ds)"
                             % (login, hold, env_num("FLEET_NODE_LOGIN_IDLE_EVERY", 300)))
                else:
                    del book[login]
                    if not quiet:
                        self.log("account %s: work arrived — its tasks back on their own clocks" % login)
                self.state["login_idle"] = book
                self.dirty = True
        return quiet and t - self.quiet_since.get(login, t) >= hold

    def task_every(self, tk, t):
        """A task's clock now: its `every`, stretched while idle_backoff holds —
        and, for a login's own unit, while that login has nothing to do (login_idle)."""
        every = self.machine_every(tk, t)
        if tk.get("account") and tk.get("unit") and not tk.get("want") and tk.get("idle") is not False:
            le = self.login_idle_every(tk)
            if every < le and self.login_idle(tk, t):
                return le
        return every

    def machine_every(self, tk, t):
        """A task's `every`, stretched while the whole machine is idle (idle_backoff)."""
        every = float(tk.get("every", 60))
        cap = env_num("FLEET_NODE_IDLE_CAP", 300)
        if every >= cap or tk.get("want") or tk.get("idle") is False or not self.idle_backoff(t):
            return every
        if tk.get("name") == "memguard" and not tk.get("account"):
            # the memory guard backs off only while the kernel says memory is calm
            if t - self.calm_at >= 5:
                self.calm_at, self.calm = t, memory_calm()
            if not self.calm:
                return every
        ie = tk.get("idle_every")
        if ie is None:
            ie = min(max(every * env_num("FLEET_NODE_IDLE_FACTOR", 3), env_num("FLEET_NODE_IDLE_FLOOR", 60)), cap)
        return max(every, float(ie))

    def task_due(self, tk, t):
        ts = self.state["tasks"].get(tk["name"]) or {}
        if tk.get("want"):
            # on request only (issue #3561): a request newer than the last one run
            w = want_stamp(tk["want"])
            return w > 0 and w != ts.get("want_seen")
        since = t - max(ts.get("last_start") or 0, ts.get("last_skip") or 0)
        if since >= self.task_every(tk, t):
            return True
        # A new stable pushed by the hub (issue #3146) runs the update now; its
        # 5-minute clock stays as the fallback for a push that never came.
        if tk["name"] == "update" and update_now_due(self.p):
            return True
        # A switched release is verified FLEET_NODE_UPDATE_SETTLE (30 s) after the
        # switch, not on the next 5-minute tick (issue #2973): until then the hub
        # tells every refused newcomer the machine is 「正在更新（switched）」.
        return tk["name"] == "update" and update_verify_due(self.p, t, since)

    def task_runnable(self, tk):
        if tk.get("account"):
            # an interval unit of class session / worker too (#4231): issue-bridge and
            # pr-refresh asked GitHub every 15 s for every spare login with no session
            return account_runnable(tk, self.seated) or (NO_SESSION if self.no_session(tk) else None)
        if tk.get("scope") == "account" or not tk.get("cmd"):
            return "deferred"
        if not trusted(self.script_of(tk["cmd"])):
            return "untrusted"
        return None

    def start_task(self, tk, t):
        name = tk["name"]
        ts = self.state["tasks"].setdefault(name, {})
        why = self.task_runnable(tk)
        if why:
            if ts.get("result") != why:
                ts["result"] = why
                self.dirty = True
            return False
        if name in self.running:
            if t - ts.get("last_skip", ts.get("last_start", 0)) >= self.task_every(tk, t):
                print("fleet-job: skip: busy %s" % name, file=sys.stderr)
                ts.update(last_skip=t, skipped=(ts.get("skipped") or 0) + 1)
                self.dirty = True
            return False
        if self.task_orphan(tk, ts, t):
            print("fleet-job: skip: busy %s (previous supervisor)" % name, file=sys.stderr)
            ts.update(result="busy", last_skip=t, skipped=(ts.get("skipped") or 0) + 1)
            self.dirty = True
            return False
        lpath = os.path.join(self.p.locks, name.replace("/", "@") + ".lock")
        lf = acquire_tick_lock(lpath)
        if lf is None:
            print("fleet-job: skip: busy %s" % name, file=sys.stderr)
            ts.update(result="busy", last_skip=t, skipped=(ts.get("skipped") or 0) + 1)
            self.dirty = True
            return False
        if tk.get("account"):
            fh = self.logfile(tk["account"], "accounts")
            fh.write(("--- %s %s\n" % (iso(t), " ".join(tk["cmd"][6:]))).encode())
        else:
            fh = self.logfile(name, "tasks")
            woke = update_now_take(self.p) if name == "update" else ""
            if woke:
                ts["woken"] = {"at": t, "sha": woke}
            fh.write(("--- %s %s%s\n" % (iso(t), " ".join(tk["cmd"]),
                                          (" (pushed %s)" % woke[:12]) if woke else "")).encode())
        fh.flush()
        try:
            p = self.spawn(dict(tk, periodic=True), fh, tk.get("env"))
        except (OSError, subprocess.SubprocessError) as e:
            fh.close()
            os.close(lf)
            ts.update(last_start=t, last_end=t, rc=None, result="spawn failed: %s" % e)
            self.dirty = True
            return False
        self.running[name] = (p, lf, t, fh, tk)
        ts.update(last_start=t, result="running", pid=p.pid)
        if tk.get("want"):
            ts["want_seen"] = want_stamp(tk["want"])
        self.dirty = True
        return True

    def task_orphan(self, tk, ts, t):
        """An earlier daemon's run of this task that is still alive (issue #3671):
        its lock went with that daemon, so before this a second copy started beside
        it at every restart — five `fleet-diskguard.sh --watch` of one login on a
        managed machine. True = it still runs inside its limit: skip. Past the limit
        it is ended like any run of ours."""
        o = ts.get("orphan")
        if not o:
            return False
        if t - float(o.get("seen") or 0) < 5:
            return True
        pid = int(o.get("pid") or 0)
        script = tk.get("script") if tk.get("account") else self.script_of(tk.get("cmd") or [])
        live = pid_cmd(pid) if pid and pid_alive(pid) else ""
        if not live or not script or os.path.basename(script) not in live or self.seated:
            ts.pop("orphan", None)
            self.dirty = True
            return False
        if t - float(o.get("since") or t) <= task_limit(tk):
            o["seen"] = t
            return True
        for kill in (os.killpg, os.kill):
            try:
                kill(pid, signal.SIGKILL)
                break
            except OSError:
                pass
        ts.pop("orphan", None)
        ts.update(result="timeout", last_end=t)
        self.dirty = True
        self.log("task %s: an earlier daemon's run pid %d outlived its limit — killed" % (tk["name"], pid))
        return False

    def reap_tasks(self, wait=False):
        """wait: False — only the finished ones; True — every one, however long;
        a timestamp — every one that ends before it."""
        t = now()
        for name, (p, lf, t0, fh, tk) in list(self.running.items()):
            rc = p.poll()
            limit = task_limit(tk)
            if rc is None and t - t0 > limit:
                if self.seated:
                    # the stand-in forwards a TERM to the core (stop); a KILL would
                    # leave the root job running without it (#3668)
                    try:
                        os.killpg(p.pid, signal.SIGTERM)
                        p.wait(timeout=15)
                    except Exception:
                        pass
                try:
                    os.killpg(p.pid, signal.SIGKILL)
                except OSError:
                    pass
                rc = p.wait()
                result = "timeout"
            elif rc is None:
                if not wait:
                    continue
                if wait is not True:
                    # a deadline (the stop, #4144): one still running past it stays
                    # in self.running — state.json keeps it «running» with its pid
                    try:
                        rc = p.wait(timeout=max(0.0, wait - now()))
                    except subprocess.TimeoutExpired:
                        continue
                else:
                    rc = p.wait()
                result = None
            else:
                result = None
            t1 = now()
            fh.close()
            os.close(lf)
            del self.running[name]
            ts = self.state["tasks"].setdefault(name, {})
            ts.update(last_end=t1, rc=rc, duration=round(t1 - t0, 2), pid=None,
                      runs=(ts.get("runs") or 0) + 1,
                      result=result or ("ok" if rc == 0 else "failed"))
            self.dirty = True

    def tend_tasks(self, t):
        for tk in self.all_tasks():
            if self.task_due(tk, t) or self.task_runnable(tk):
                self.start_task(tk, t)
        self.reap_tasks()

    # -- agent tasks (#2529): a slot due → one attempt → retries → ok | failed + alert
    def tend_agent_tasks(self):
        t, clk = now(), task_clock()
        rows = self.state.setdefault("agent_tasks", {})
        seen = set()
        for login, name, path, svc, why in service_files(self.p):
            if svc is None or svc.get("kind") != "task":
                continue
            key = "%s/%s" % (login, name)
            seen.add(key)
            ts = rows.setdefault(key, {})
            if key in self.agent_running:
                self.reap_agent(key, ts, svc, t)
                if key in self.agent_running:
                    continue
            req = os.path.join(self.p.logins, login, "run", name)
            if svc.get("managed_schedule") and ts.get("managed_snapshot") and ts.get("state") in ("waiting", "interrupted") \
                    and not self.deferred_gives_way(ts, svc, req, clk):
                if t >= (ts.get("next_try") or 0):
                    ident = account_ident(login)
                    if ident is not None:
                        self.start_agent(key, ts, ts["managed_snapshot"], ident, t)
                continue  # settle the admitted attempt before consuming another request
            want = os.path.exists(req)
            request = read_json(req, {}) if want else {}
            if want:
                try:
                    os.remove(req)
                except OSError:
                    pass
            ident = account_ident(login)
            if (svc.get("state", "enabled") != "enabled" and not (want and svc.get("managed_schedule") and not svc["managed_schedule"].get("deleted"))) or ident is None:
                if want:
                    self.log("task %s: run --now ignored — %s" % (key, "stopped" if ident else "no such login"))
                continue
            try:
                prev, day = task_slot(svc["schedule"], clk, -1)
            except ValueError:
                continue
            catchup = env_num("FLEET_NODE_TASK_CATCHUP", 6 * 3600)
            if want and svc.get("managed_schedule") and not request.get("run_id"):
                # a managed run-now is admitted by its run id only: an HHMM in its place
                # is a 404 at admission and a hub run queued forever (task S9F7)
                self.log("task %s: run --now ignored — the request names no run id (unreadable?)" % key)
                ts.update(last_error="run-now request unreadable here — no run id")
                self.dirty = True
                continue
            if want:
                # run --now: a slot of its own, today's date in the task's zone
                at = datetime.datetime.fromtimestamp(clk, task_tz(svc["schedule"]) or None)
                self.new_slot(ts, clk, at.date().isoformat(), request.get("run_id") or at.strftime("%H%M"))
            elif prev and prev > (ts.get("slot_t") or 0) \
                    and prev >= max(svc.get("added") or 0, svc.get("rescheduled") or 0) \
                    and clk - prev <= catchup:
                self.new_slot(ts, prev, day, False)
            elif ts.get("state") == "interrupted":
                pass                                  # the same attempt again: the runner adopts its window
            elif ts.get("state") == "waiting" and t >= (ts.get("next_try") or 0):
                pass
            elif ts.get("state") == "retrying" and t >= (ts.get("next_try") or 0):
                ts["attempt"] = (ts.get("attempt") or 1) + 1
            else:
                continue
            self.start_agent(key, ts, svc, ident, t)
        for key in [k for k in rows if k not in seen]:
            # an entry removed from the register: its attempt stops, its row goes
            run = self.agent_running.pop(key, None)
            if run:
                self.kill_agent(run[0])
            del rows[key]
            self.dirty = True

    @staticmethod
    def deferred_gives_way(ts, svc, req, clk):
        """A scheduled attempt the hub refused to admit (429, `deferred`) holds
        nothing anywhere, so it does not hold the queue either: a run-now asked
        meanwhile goes first, and so does the schedule's next slot once due — the
        refused slot is then not tried again. A run-now that was refused keeps its
        place (its run id is the hub's, never dropped)."""
        if not ts.get("deferred") or ts.get("state") != "waiting" or ts.get("manual"):
            return False
        if os.path.exists(req):
            return True
        try:
            return task_slot(svc["schedule"], clk, -1)[0] > (ts.get("slot_t") or 0)
        except (ValueError, KeyError, TypeError):
            return False

    def new_slot(self, ts, slot_t, day, manual):
        if ts.get("deferred") and ts.get("state") == "waiting":
            self.log("task: slot %s (never admitted — %s) gives way to %s"
                     % (ts.get("manual") or ts.get("slot_t") or ts.get("slot"), ts.get("last_error"), manual or slot_t))
        ts.pop("managed_snapshot", None)
        ts.pop("deferred", None)
        ts.update(slot_t=slot_t, slot=day, attempt=1, manual=manual, next_try=None)
        self.dirty = True

    def start_agent(self, key, ts, svc, ident, t):
        if svc.get("managed_schedule"):
            ts.setdefault("managed_snapshot", svc)
            svc = ts["managed_snapshot"]
        ent = task_entry(self.p, svc, ident, ts["slot"], ts["attempt"], ts.get("manual") or None, ts.get("slot_t"))
        why = account_runnable(ent, self.seated)
        if not why and ent["creds"] and not self.seated:
            missing = service_creds(self.p, ent)[1]
            why = "missing credential %s" % ", ".join(missing) if missing else None
        ts.update(last_run=task_clock(), window=ent["window"], pid=None)
        if why:
            self.end_agent(key, ts, svc, None, t, why)
            return
        try:
            fh = self.logfile(ent["account"], "accounts")
            p = self.spawn(ent, fh)
            fh.close()
        except (OSError, subprocess.SubprocessError) as e:
            self.end_agent(key, ts, svc, None, t, "spawn: %s" % e)
            return
        self.agent_running[key] = (p, t, svc)
        ts.update(state="running", pid=p.pid)
        self.dirty = True
        self.log("task %s: slot %s attempt %d started pid %d (window %s)"
                 % (key, ts["slot"], ts["attempt"], p.pid, ent["window"]))

    def kill_agent(self, p):
        try:
            os.killpg(p.pid, signal.SIGTERM)
        except OSError:
            pass
        try:
            p.wait(timeout=5)
        except Exception:
            try:
                os.killpg(p.pid, signal.SIGKILL)
            except OSError:
                pass

    def reap_agent(self, key, ts, svc, t, wait=False):
        p, t0, running_svc = self.agent_running[key]
        if running_svc.get("managed_schedule"):
            svc = running_svc
        rc = p.poll()
        why = None
        limit = svc.get("timeout") or 3600
        if svc.get("managed_schedule"):
            # a managed run goes on past its first hour while it makes progress, up to
            # the owner's ceiling (the hub's cap, 12 h — issue #5800); the runner ends it
            limit = max(limit, SCHEDULE_RUN_GUARD)
        if rc is None and t - t0 > limit + 300:
            # the runner keeps its own deadline; this one is for a runner that hangs
            self.kill_agent(p)
            rc, why = p.poll(), "killed after %ds" % int(t - t0)
            if svc.get("managed_schedule"):
                rc = 75  # resume the same admitted run; never abandon its live session
        elif rc is None:
            if not wait:
                return
            self.kill_agent(p)
            del self.agent_running[key]
            ts.update(state="interrupted", pid=None)
            self.dirty = True
            return
        del self.agent_running[key]
        self.end_agent(key, ts, svc, rc, t, why)

    def end_agent(self, key, ts, svc, rc, t, why=None):
        login, name = key.split("/", 1)
        if rc == 74 and svc.get("managed_schedule"):
            # the hub refused admission: said, never a silent stop (task S9F7 — a seated
            # machine admitted every slot as "0" for weeks with only last_run moving).
            # No retry: the same slot is refused again; the next slot starts fresh.
            ts["attempt"] = max(ts.get("attempt") or 1, svc.get("retries", 2) + 1)
            why = "admission refused for slot %s (exit 74) — the hub has no such run, or the schedule changed" % (
                ts.get("manual") or ts.get("slot_t") or ts.get("slot"))
        if rc == TASK_RC_DEFERRED and svc.get("managed_schedule"):
            ts.update(state="waiting", deferred=True, last_error="waiting for admission — the hub said not yet (429)",
                      next_try=t + 60, pid=None)
            self.dirty = True
            return
        ts.pop("deferred", None)
        if rc == 75 and svc.get("managed_schedule"):
            ts.update(state="waiting", last_error="waiting for admission or result acknowledgement", next_try=t + 60, pid=None)
            self.dirty = True
            return
        if rc != 0 and not why:
            why = TASK_RC.get(rc, "exit %s" % rc)
        rec = {"slot": ts.get("slot"), "attempt": ts.get("attempt"), "manual": ts.get("manual"),
               "start": ts.get("last_run"), "end": t, "rc": rc, "window": ts.get("window"), "why": why}
        rp = task_runs_path(self.p, login, name)
        runs = (read_json(rp, {}) or {}).get("runs") or []
        try:
            _svc_mkdir(os.path.dirname(rp))
            write_json(rp, {"runs": (runs + [rec])[-TASK_RUNS_KEEP:]}, 0o600)
        except OSError as e:
            self.log("task %s: runs record: %s" % (key, e))
        ts.update(last_end=t, last_rc=rc, pid=None)
        ap = task_alert_path(self.p, login, name)
        retries = svc.get("retries", 2)
        if rc == 0:
            ts.update(state="ok", last_result="ok", last_error=None, next_try=None, alert=None)
            if os.path.exists(ap):
                os.remove(ap)
        elif (ts.get("attempt") or 1) <= retries:
            ts.update(state="retrying", last_result="failed", last_error=why,
                      next_try=t + (svc.get("retry_delay") if svc.get("retry_delay") is not None else 300))
        else:
            ts.update(state="failed", last_result="failed", last_error=why, next_try=None, alert=ap)
            alert = {"name": name, "login": login, "kind": "task", "slot": ts.get("slot"),
                     "attempts": ts.get("attempt"), "why": why, "at": t, "window": ts.get("window"),
                     "log": service_log(self.p, login, name), "runs": rp}
            try:
                _svc_mkdir(os.path.dirname(ap))
                write_json(ap, alert, 0o600)
            except OSError as e:
                self.log("task %s: alert: %s" % (key, e))
            self.notify_agent(svc, alert)
        self.dirty = True
        self.log("task %s: slot %s attempt %s %s" % (key, ts.get("slot"), ts.get("attempt"),
                                                    "ok" if rc == 0 else "failed — %s → %s" % (why, ts["state"])))

    def notify_agent(self, svc, alert):
        """The entry's Bark push (decision 2: optional, the hub's alert is the default):
        the runner's --notify, demoted, the key injected from the login's creds."""
        bark = (svc.get("notify") or {}).get("bark")
        ident = account_ident(svc["login"])
        if not bark or ident is None:
            return
        ent = task_entry(self.p, svc, ident, alert.get("slot") or "", 1)
        ent["creds"] = [bark]
        ent["env"].update(FLEET_TASK_BARK_CRED=bark,
                          FLEET_TASK_NOTIFY="%s 失败 %s 次：%s" % (svc["name"], alert["attempts"], alert["why"]))
        ent["cmd"] = ent["cmd"] + ["--notify"]
        try:
            fh = self.logfile(ent["account"], "accounts")
            self.notifies.append(self.spawn(ent, fh))
            fh.close()
        except (OSError, subprocess.SubprocessError) as e:
            self.log("task %s/%s: bark: %s" % (svc["login"], svc["name"], e))
        self.notifies = [p for p in self.notifies if p.poll() is None]

    # -- the root core (issue #3857)
    def tend_core(self):
        """Watch the root core: one log line when it stops answering (and when it
        is back), its down-since in state.json for status. Root (an unseated
        daemon) puts an installed core that left launchd back itself; a seated
        one cannot — the doctor's `node` row FAILs (#3810) until someone does."""
        t = now()
        if t - getattr(self, "core_at", 0) < 30:
            return
        self.core_at = t
        reading = core_reading(self.p, seated=self.seated)
        cs = self.state.setdefault("core", {})
        if reading != "down":
            if cs.get("down_since"):
                self.log("core: answering again (down %s)" % ago(cs["down_since"]))
                cs.pop("down_since", None)
                self.dirty = True
            return
        if not cs.get("down_since"):
            cs["down_since"] = t
            self.dirty = True
            self.log("core NOT ANSWERING — %s (%s)" % (core_down_why(), core.sock_path() if core else "-"))
        unit = core_unit(self.p)
        if self.seated or not MAC or not os.path.exists(unit):
            return
        target = "system/" + CORE_LABEL
        if launchctl_loaded(target):
            return
        rc = launchctl_bootstrap("system", unit)
        self.log("core: not in launchd — bootstrap %s rc=%s" % (unit, rc))

    # -- lanes (issue #2501)
    def tend_lanes(self):
        """The logins whose lane the hub refuses, from each tenant's lane.json
        (root's to read) into state.json (anyone's): status and the doctor."""
        if self.seated:
            # root's to read: the core's report, once a minute (#3668)
            t = now()
            if t - getattr(self, "lanes_at", 0) < 60:
                return
            self.lanes_at = t
            r = core_ask("report", {"kind": "lanes"}, 30)
            if not isinstance(r.get("reading"), dict):
                return
            cur = r["reading"]
        else:
            cur = lane_refusals(self.p)
        if cur != (self.state.get("lanes") or {}):
            for login in sorted(set(cur) - set(self.state.get("lanes") or {})):
                self.log("login %s: the hub refuses its lane — %s (fix: account adopt %s --rejoin)"
                         % (login, cur[login]["why"], login))
            self.state["lanes"] = cur
            self.dirty = True

    # -- tenants (issue #2842)
    def tend_tenants(self, t):
        """Every FLEET_NODE_TENANT_EVERY (300 s): the tenants' reading, root's to
        take, into state.json for every login's doctor."""
        last = self.state.get("tenants") or {}
        if t - (last.get("at") or 0) < env_num("FLEET_NODE_TENANT_EVERY", 300):
            return
        if self.seated:
            # sudo -l -U and the sudoers files are root's to read: the core's
            # report (#3668); the creds backfill (#3276) stays a root daemon's
            r = core_ask("report", {"kind": "tenants"}, 120)
            if not isinstance(r.get("reading"), dict):
                self.log("tenants: the core did not report (%s)" % (r.get("error") or r.get("why") or r))
                self.state["tenants"] = dict(last, at=t)
                self.dirty = True
                return
            cur = r["reading"]
        else:
            cur = tenants_reading(self.p)
        for login in ([] if self.seated else logins_creds_backfill(self.p)):
            self.log("tenant %s: logins/%s.env had no CCQUOTA_FLEET_CREDS — added =1, its node program now "
                     "leases its accounts (issue #3276)" % (login, login))
        for login in sorted(set(cur["bad"]) - set(last.get("bad") or {})):
            self.log("tenant %s can do what only an admin may: %s — a taken-over login has no admin "
                     "and no sudo (issue #2842)" % (login, "; ".join(cur["bad"][login])))
        self.state["tenants"] = cur
        self.dirty = True

    # -- a trial login's way out (WACK C3, bin/fleet_trial_egress.py)
    def tend_egress(self, t):
        """Every FLEET_TRIAL_EGRESS_EVERY (60 s) on a Mac: one pass of the pf anchor
        `fleet-trial` — the hub's mode and trial logins, rebuilt whole. Seated, the
        root core's `egress` op does it (pf is root's)."""
        if not MAC or t - (self.state.get("egress_at") or 0) < env_num("FLEET_TRIAL_EGRESS_EVERY", 60):
            return
        self.state["egress_at"] = t
        if self.seated:
            r = core_ask("egress", {}, 120)
            b = r.get("result") if r.get("ok") else None
            if b is None and (r.get("error") or r.get("refused")):
                self.log("egress: the core: %s" % (r.get("error") or r.get("why")))
        else:
            b = egress_pass(self.p)
        if not b:
            return
        line = "%s · %s" % (b.get("mode"), ", ".join(b.get("logins") or []) or "no trial login")
        if b.get("error") or b.get("note"):
            line += " · " + (b.get("error") or b.get("note"))
        if line != self.state.get("egress_line"):
            self.log("egress: " + line)
        self.state["egress_line"] = line
        self.dirty = True

    # -- the entry port (issue #3070)
    def tend_entry(self, t, force=False):
        """Every FLEET_ENTRY_EVERY (60 s) while the entry is on: one converge pass —
        the host key, a keys file someone else rewrote put back from the last good
        list, a login that became an admin taken off AllowUsers."""
        if not force and t - (self.state.get("entry_at") or 0) < env_num("FLEET_ENTRY_EVERY", 15 if door_on(self.p) else 60):
            return
        self.state["entry_at"] = t
        if self.seated:
            # the host key, the keys files, sshd -t, com.apple.access_ssh: root's —
            # one pass of the core's (#3668); the revocation follower is a machine
            # job of the core's table, not a thread of the seat
            r = core_ask("entry", {}, 300)
            b = r.get("result") if r.get("ok") else None
            if b is None:
                if r.get("error") or r.get("refused"):
                    self.log("entry: the core: %s" % (r.get("error") or r.get("why")))
                return
        else:
            door_pull(self.p)
            b = entry_converge(self.p)
        if b is None:
            return
        if not self.seated and not getattr(self, "rev_thread", None):
            # the door's revocation list (issue #3560): only once the entry is on
            self.rev_thread = threading.Thread(target=self.follow_revocations, name="revocations", daemon=True)
            self.rev_thread.start()
        if b.get("healed") and b["healed"].get("at") == b.get("checked_at"):
            self.log("entry: keys file(s) of %s were changed outside the hub's list — put back"
                     % ", ".join(b["healed"]["logins"]))
        if b.get("error") and b["error"] != self.state.get("entry_error"):
            self.log("entry: %s" % b["error"])
        self.state["entry_error"] = b.get("error") or ""
        self.dirty = True
        if self.seated:
            return   # the core's pass ran the audit too
        try:
            entry_audit(self.p)
        except Exception as e:  # the record must never take the entry pass down
            self.log("entry audit: %s" % e)

    # -- the seat (#3668): what the seated daemon asks the core instead
    def seat_held(self, c):
        """What holds a seated child's reload (#2918) — read by the core: the
        node program's books are root's."""
        if not c.get("hold") and not c.get("hold_argv"):
            return ""
        r = core_ask("machine", {"job": c["name"], "action": "held"}, 30)
        return r.get("held") or ""

    def seat_stop(self, name, pid):
        """Stop a child the root daemon left running (adopted at the handover): an
        account job by its (login, job) — a login's own process by the core's
        `kill` — a machine job by its name. Waits for it to go."""
        c = next((x for x in self.all_children() if x["name"] == name), None)
        if c is not None and c.get("account"):
            if c.get("job"):
                core_ask("stop-as", {"login": c["account"], "job": c["job"]}, 30)
            if pid_alive(pid):
                core_ask("kill", {"pid": int(pid)}, 30)
        else:
            r = core_ask("machine", {"job": name, "action": "stop"}, 60)
            if not r.get("ok"):
                self.log("child %s: the core did not stop pid %s: %s" % (name, pid, r.get("error") or r.get("why")))
        end = now() + 10
        while pid_alive(pid) and now() < end:
            time.sleep(0.1)
        if pid_alive(pid):
            self.log("child %s: pid %s still runs — not the seat's to signal; left to the core" % (name, pid))

    def seat_hup(self, c):
        r = core_ask("machine", {"job": c["name"], "action": "hup"}, 30)
        return bool(r.get("ok"))

    def handover(self):
        """The root daemon is being replaced by the seat (`install --seat` wrote
        <state>/seat-handover.json): exit leaving the children up."""
        if self.seated:
            return False
        h = read_json(os.path.join(self.p.state, "seat-handover.json"), None)
        return isinstance(h, dict) and now() - float(h.get("at") or 0) < 900

    def tend_fda_seated(self, t):
        """The core's Full Disk Access reading (#3668): the program that deletes a
        user is the core's chain now, not the seat's."""
        last = self.state.get("fda") or {}
        if t - (last.get("at") or 0) < env_num("FLEET_NODE_TENANT_EVERY", 300):
            return
        r = core_ask("report", {"kind": "fda"}, fda_timeout() + 30)
        cur = r.get("reading")
        if not isinstance(cur, dict):
            self.state["fda"] = dict(fda_probe_result(None), error=str(r.get("error") or r.get("why") or r))
            self.dirty = True
            return
        if cur.get("timeout"):
            cur["stuck"] = (last.get("stuck") or 0) + 1
        if cur.get("ok") is False and last.get("ok") is not False:
            self.log("no Full Disk Access for %s: the hub's account removes will be refused (issue #2973)"
                     % cur.get("program"))
        self.state["fda"] = cur
        self.dirty = True

    def follow_revocations(self):
        """The door's revocation list (issue #3560), as a thread of the daemon."""
        revocations_follow(self.p, self.log, lambda: self.stop)

    # -- Full Disk Access (issue #2973)
    def tend_fda(self, t):
        """Every FLEET_NODE_TENANT_EVERY (300 s), as root only: can this daemon's
        process chain delete a login (TCC lets nothing without Full Disk Access
        delete a user record)? Into state.json for every login's doctor."""
        if self.seated:
            return self.tend_fda_seated(t)
        if os.geteuid() != 0 and not os.environ.get("FLEET_NODE_TCC_DB"):
            return   # a non-root reader is kept out of TCC.db anyway (the seam is a sandbox's)
        last = self.state.get("fda") or {}
        probe = self.fda_probe
        if probe is not None:
            p, t0, killed = probe
            rc = p.poll()
            if rc is None and not killed and t - t0 > fda_timeout():
                fda_probe_kill(p)
                self.fda_probe = (p, t0, True)
                self.log("fda: the TCC database's open() did not return in %ds — probe pid %d killed, "
                         "reading «unknown» (tccd not answering? issue #3086)" % (fda_timeout(), p.pid))
                cur = fda_probe_result(None)
                cur["stuck"] = (last.get("stuck") or 0) + 1
                if cur["stuck"] == env_num("FLEET_NODE_TCC_STUCK", 2):
                    self.log("tcc: the FDA probe timed out %d times running — this machine's TCC is stuck, "
                             "every user delete will fail until it is cleared (issue #3167)" % cur["stuck"])
            elif rc is None:
                return   # still asking — or killed and not yet gone: never a second probe beside it
            else:
                self.fda_probe = None
                if killed:
                    return   # its reading was taken at the kill
                cur = fda_probe_result(rc)
        else:
            if t - (last.get("at") or 0) < env_num("FLEET_NODE_TENANT_EVERY", 300):
                return
            try:
                self.fda_probe = (fda_probe_start(), t, False)
            except (OSError, subprocess.SubprocessError) as e:
                self.log("fda: probe could not start: %s" % e)
                self.state["fda"] = dict(fda_probe_result(None), error=str(e))
                self.dirty = True
            return
        if cur["ok"] is False and last.get("ok") is not False:
            self.log("no Full Disk Access for %s: the hub's account removes will be refused (issue #2973)"
                     % cur["program"])
        self.state["fda"] = cur
        self.dirty = True

    # -- sweep
    def sweep_due(self, t):
        every = env_num("FLEET_NODE_SWEEP_EVERY", 3600)
        if self.state["sweep"].get("handover_waiting"):
            # an old admin agent waits for its handover (#3725): look again soon
            every = min(every, env_num("FLEET_NODE_HANDOVER_EVERY", 300))
        return t - (self.state["sweep"].get("last") or 0) >= every

    def do_sweep(self, dry=False):
        if self.seated and not dry:
            # /Library/LaunchDaemons, every login's LaunchAgents, launchctl bootout:
            # root's — the core's sweep (#3668)
            r = core_ask("sweep", {}, env_num("FLEET_NODE_WATCHDOG_SWEEP_SECS", 900) - 30)
            res = r.get("result")
            if not isinstance(res, dict):
                self.state["sweep"]["last"] = now()   # not again every pass: the next hour
                self.dirty = True
                raise RuntimeError("the core's sweep: %s" % (r.get("error") or r.get("why") or r))
        else:
            res = sweep(self.p, dry=dry)
        if not dry:
            sw = self.state["sweep"]
            sw.update(last=now(), moved=len(res["moved"]), extra=len(res["extra"]), handwritten=res["handwritten"],
                      clientshell=res["clientshell"], extras=res["extra"], hold=res["hold"],
                      removed=len(res["removed"]),
                      total_removed=(sw.get("total_removed") or 0) + len(res["removed"]),
                      purged=res["purged"], total_moved=(sw.get("total_moved") or 0) + len(res["moved"]),
                      handover_waiting=[w["login"] for w in (res.get("handover") or {}).get("waiting") or []])
            for e in (res.get("handover") or {}).get("moved") or []:
                self.log("old admin agent %s handed over: %s → attic %s" % (e.get("handover"), e.get("label"), e.get("id")))
            self.dirty = True
        return res

    # -- loops
    def run(self):
        self.ensure_dirs()
        lk = open_main_lock(self.p, self.seated)
        try:
            fcntl.flock(lk, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            self.log("another supervisor holds %s — exiting" % self.p.main_lock)
            return 3
        for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            signal.signal(s, self.on_signal)
        # `sudo kill -USR1 <pid>`: every thread's Python stack into this log, the
        # loop untouched — what `sample` cannot say: WHICH open() (issue #3084)
        faulthandler.register(signal.SIGUSR1, file=sys.stderr, all_threads=True)
        sv = self.state.get("supervisor") or {}
        self.state["supervisor"] = dict(sv, started=now(), starts=(sv.get("starts") or 0) + 1)
        # a task an earlier run left mid-flight is not OURS any more — but its
        # process may still run (a watchdog exit, a kill -9): remembered, so a
        # second copy never starts beside it (issue #3671; start_task)
        for ts in self.state["tasks"].values():
            if ts.get("result") == "running":
                if ts.get("pid"):
                    ts["orphan"] = {"pid": ts["pid"], "since": ts.get("last_start") or now()}
                ts.update(result="interrupted", pid=None)
        for ts in (self.state.get("agent_tasks") or {}).values():
            if ts.get("state") == "running":
                ts.update(state="interrupted", pid=None)
        self.state["supervisor"]["runtime"] = runtime_sha(self.p)
        self.adopt()
        self.state["supervisor"]["boot_id"] = os.environ.get("FLEET_NODE_BOOT_ID", "")
        self.log("supervisor up pid %d (start #%d) on %s" % (os.getpid(), self.state["supervisor"]["starts"],
                                                            self.state["supervisor"]["runtime"] or "?"))
        tick = env_num("FLEET_NODE_TICK", 1)
        # The watchdog (issue #3079): a loop that has not come round in
        # FLEET_NODE_WATCHDOG_SECS (900) dumps every thread's stack to this log and
        # exits, and launchd's KeepAlive starts it again — the children adopted, the
        # tasks marked interrupted. On 2026-10-10 mac-f's loop stopped mid-tick for
        # good: every account task (the collector first) stopped with it and nothing
        # said so. 0 = off.
        #
        # Issue #3086 made it say so and come back sooner: every phase of a pass
        # stamps what it is doing (`self.at`), and a watchdog THREAD — it runs while
        # the main thread sits in a system call — ends a pass that has not come round
        # in FLEET_NODE_WATCHDOG_SECS (300; a sweep, which may wait on launchctl, gets
        # FLEET_NODE_WATCHDOG_SWEEP_SECS, 900): one log line naming the phase, every
        # thread's stack, `supervisor.wedged` into state.json for `status`, exit 70.
        # faulthandler stays as the backstop for a main thread that holds the GIL.
        wd = env_num("FLEET_NODE_WATCHDOG_SECS", 300)
        wd_sweep = max(wd, env_num("FLEET_NODE_WATCHDOG_SWEEP_SECS", 900))
        if wd > 0:
            threading.Thread(target=self.watchdog, name="watchdog", daemon=True).start()
        while not self.stop:
            if wd > 0:
                faulthandler.dump_traceback_later(wd_sweep + 60, exit=True, file=sys.stderr)
                self.deadline = now() + wd
            t = now()
            self.at("restart-request")
            if self.restart_requested():
                self.restarting = True
                break
            self.at("strays")
            try:
                self.sweep_strays()
            except Exception as e:  # a sweep must never take the daemon down
                self.log("strays: %s" % e)
            self.at("children")
            self.tend_children()
            self.tend_retiring(t)
            self.at("tasks")
            self.tend_tasks(t)
            self.at("agent-tasks")
            try:
                self.tend_agent_tasks()
            except Exception as e:  # one bad entry must never take the daemon down
                self.log("agent tasks: %s" % e)
            self.at("hub-url")
            try:
                if tend_hub_url(self.p):
                    self.log("hub-url: %s (machine.env)" % machine_hub_url(self.p))
            except Exception as e:  # never takes the daemon down
                self.log("hub-url: not written: %s" % e)
            self.at("core")
            try:
                self.tend_core()
            except Exception as e:  # a check must never take the daemon down
                self.log("core: %s" % e)
            self.at("lanes")
            self.tend_lanes()
            self.at("tenants")
            try:
                self.tend_tenants(t)
            except Exception as e:  # a check must never take the daemon down
                self.log("tenants: %s" % e)
            self.at("fda")
            try:
                self.tend_fda(t)
            except Exception as e:  # a check must never take the daemon down
                self.log("fda: %s" % e)
            self.at("entry")
            try:
                self.tend_entry(t)
            except Exception as e:  # the entry must never take the daemon down
                self.log("entry: %s" % e)
            self.at("egress")
            try:
                self.tend_egress(t)
            except Exception as e:  # the trial egress must never take the daemon down
                self.log("egress: %s" % e)
            if self.sweep_due(t):
                self.at("sweep")
                if wd > 0:
                    self.deadline = now() + wd_sweep
                try:
                    self.do_sweep()
                except Exception as e:  # a sweep must never take the daemon down
                    self.log("sweep failed: %s" % e)
            self.at("save")
            self.save()
            self.at("sleep")
            time.sleep(tick)
        # The stop is bounded and watched too (issue #4144): on 2026-10-14 a managed Mac's
        # stop waited 111 minutes on an updater that never returned — the watchdog
        # was already off, the children already stopped, nothing came back. A task
        # still running past FLEET_NODE_STOP_SECS is left to run: state.json keeps
        # its pid, and the next daemon books it as an orphan (#3671), never a
        # second copy beside it.
        stop_secs = env_num("FLEET_NODE_STOP_SECS", 30)
        self.at("stopping")
        if wd > 0:
            self.deadline = now() + stop_secs + wd
            faulthandler.dump_traceback_later(stop_secs + wd + 60, exit=True, file=sys.stderr)
        self.log("supervisor stopping")
        self.stop_children()
        for name, (p, lf, t0, fh, tk) in list(self.running.items()):
            try:
                os.killpg(p.pid, signal.SIGTERM)
            except OSError:
                pass
        self.reap_tasks(wait=now() + stop_secs)
        for name, (p, lf, t0, fh, tk) in list(self.running.items()):
            self.log("task %s pid %d still running %ds after the stop — left to run; the next daemon books it"
                     % (name, p.pid, stop_secs))
        for key in list(self.agent_running):
            self.reap_agent(key, self.state["agent_tasks"][key], self.agent_running[key][2], now(), wait=True)
        self.save(force=True)
        self.deadline = None
        faulthandler.cancel_dump_traceback_later()
        return 0

    def on_signal(self, signum, frame):
        self.stop = True

    def at(self, phase):
        self.phase, self.phase_at = phase, now()
        hang = env("FLEET_NODE_TEST_HANG", "") if env("FLEET_NODE_TEST", "") == "1" else ""
        if hang and hang.split(":", 1)[0] == phase and os.path.exists(hang.split(":", 1)[1]):
            # The drills' seam (issue #3086): this phase blocks in an open() that
            # never returns — a FIFO nobody writes — as mac-f's TCC.db open did.
            os.close(os.open(hang.split(":", 1)[1], os.O_RDONLY))

    def watchdog(self):
        """The thread that ends a wedged loop (issue #3086); see run()."""
        while True:
            time.sleep(min(5.0, max(0.05, env_num("FLEET_NODE_WATCHDOG_SECS", 300) / 4.0)))
            dl = self.deadline
            if dl is None or now() <= dl:
                continue
            stuck = now() - self.phase_at
            self.log("watchdog: the main loop has not come round — stuck %ds in «%s»; dumping stacks and "
                     "exiting for launchd to restart it (issue #3086)" % (stuck, self.phase))
            faulthandler.dump_traceback(file=sys.stderr, all_threads=True)
            try:
                sv = self.state.get("supervisor") or {}
                w = {"at": now(), "phase": self.phase, "stuck": round(stuck),
                     "count": ((sv.get("wedged") or {}).get("count") or 0) + 1}
                st = read_json(self.p.state_file, {}) or {}
                st.setdefault("supervisor", {})["wedged"] = w
                write_json(self.p.state_file, st)
            except Exception as e:  # the exit below matters more than the record
                self.log("watchdog: could not record it: %s" % e)
            sys.stderr.flush()
            os._exit(70)

    def restart_requested(self):
        """The updater switched `current` (C6, #2334): this process runs the old
        code and its children the old binaries — stop them all and exit; launchd's
        KeepAlive starts the new one from `current`. A request naming the version
        this process already runs is done: removed."""
        owner = env("FLEET_NODE_UPDATE_OWNER", "hub")
        if owner == "image":
            return False
        if owner == "sidecar":
            # the pod's updater sidecar moved `current` (it cannot write here, and
            # the move itself is the request): come back on it; the new daemon's
            # pod-follow then moves the login's install, its pod-report tells the
            # sidecar it runs the new release
            cur, mine = runtime_sha(self.p), self.state["supervisor"].get("runtime")
            if cur and mine and cur != mine:
                self.log("current is %s (the pod's updater sidecar) — stopping to come back on it" % cur[:12])
                return True
            return False
        req = os.path.join(self.p.state, "update-restart.json")
        if not os.path.exists(req):
            return False
        to = (read_json(req, {}) or {}).get("to")
        mine = self.state["supervisor"].get("runtime")
        if runtime_sha(self.p) == mine:
            # done (this process is the new one), or stale (nothing moved): never a loop
            try:
                # a seated machine's is root's link into node/ (#3670): the request
                # itself is the file it names, the seat's own
                os.remove(os.path.join(self.p.state, os.readlink(req)) if os.path.islink(req) else req)
            except OSError:
                # the seat may not remove root's file (#3668): said once, then quiet
                if self.restart_seen == to:
                    return False
                self.restart_seen = to
            self.log("restart request for %s %s" % ((to or "?")[:12], "done" if to == mine else "stale — current did not move"))
            return False
        self.log("restart requested: current is %s — stopping to come back on it" % (to or "?")[:12])
        return True

    def tick_once(self):
        self.ensure_dirs()
        lk = open_main_lock(self.p, self.seated)
        try:
            fcntl.flock(lk, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            print("fleet-node-supervisor: a supervisor is running (%s held) — its next pass does this"
                  % self.p.main_lock, file=sys.stderr)
            return 3
        t = now()
        for tk in self.all_tasks():
            if self.task_due(tk, t) or self.task_runnable(tk):
                self.start_task(tk, t)
        self.reap_tasks(wait=True)
        self.do_sweep()
        self.tend_tenants(t)
        if os.geteuid() == 0 or os.environ.get("FLEET_NODE_TCC_DB"):
            self.state["fda"] = fda_reading()   # bounded: a child, killed past FLEET_NODE_FDA_TIMEOUT
        self.tend_entry(t, force=True)
        self.dirty = True
        write_json(self.p.state_file, self.state)
        return 0


# --------------------------------------------------------------- the sweep -----
def _agent_dirs(paths):
    out = [paths.daemon_dir]
    try:
        for u in sorted(os.listdir(paths.users)):
            d = os.path.join(paths.users, u, "Library", "LaunchAgents")
            if os.path.isdir(d):
                out.append(d)
    except OSError:
        pass
    return out


def _plist_label(path):
    try:
        with os.fdopen(open_ro(path, follow=True), "rb") as f:
            return plistlib.load(f).get("Label") or ""
    except Exception:
        return ""


def _seat_admin_unit(path, label):
    """The admin seat's own unit (com.claude-fleet.admin-agent, UserName the role
    — #3724): the machine's, like the daemon and the core. Its UserName is a `_`
    system account, so _unit_login read it as a machine unit no daemon runs and
    the sweep booted it out minutes after `fleet node install` made it (#4118)."""
    if label not in SEAT_ADMIN_UNITS:
        return False
    try:
        with os.fdopen(open_ro(path, follow=True), "rb") as f:
            return (plistlib.load(f) or {}).get("UserName") == SEAT_ADMIN_ROLE
    except Exception:
        return False


class attic_lock(object):
    """The attic index has two writers — the sweep and `account adopt|release`."""
    def __init__(self, paths):
        self.path = os.path.join(paths.locks, "attic.lock")

    def __enter__(self):
        d = os.path.dirname(self.path)
        if not os.path.isdir(d):
            os.makedirs(d)
        self.fd = os.open(self.path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o644)
        fcntl.flock(self.fd, fcntl.LOCK_EX)
        return self

    def __exit__(self, *a):
        os.close(self.fd)


def sweep(paths, dry=False):
    with attic_lock(paths):
        return _sweep(paths, dry)


def _handwritten(paths, d, n, src):
    """A hand-written plist that runs as a login (issue #2530, EPIC #2524 C6):
    {label, login, path}, else None. In LaunchDaemons: a `UserName` that is a
    person's (not root, not a `_` system account). In a login's LaunchAgents:
    a program under that login's home, outside ~/Library (an app's own agent).
    Report only — the way out is `fleet service|task add`, then archive it."""
    if not n.endswith(".plist") or FLEET_PLIST_RE.match(n):
        return None
    try:
        with os.fdopen(open_ro(src, follow=True), "rb") as f:
            pl = plistlib.load(f)
    except Exception:
        return None
    if not isinstance(pl, dict):
        return None
    label = pl.get("Label") or n[:-len(".plist")]
    if label == LABEL:
        return None
    if d == paths.daemon_dir:
        login = pl.get("UserName") or ""
        if not isinstance(login, str) or not login or login == "root" or login.startswith("_"):
            return None
        return {"label": label, "login": login, "path": src}
    login = os.path.basename(os.path.dirname(os.path.dirname(d)))
    home = os.path.join(paths.users, login) + "/"
    args = [pl.get("Program")] + list(pl.get("ProgramArguments") or [])
    for a in args:
        if isinstance(a, str) and home in a and (home + "Library/") not in a:
            return {"label": label, "login": login, "path": src}
    return None


def taken_over(paths):
    """The logins this daemon has taken over — the ones registered in
    logins/<login>.env — and ONLY those (issue #2702): the sweep names no one
    else. An admin, a local user who never used the fleet: their own launchd jobs
    and dotfiles are not the fleet's, and their being on the machine is normal."""
    out = set()
    try:
        for n in os.listdir(paths.logins):
            if n.endswith(".env") and re.match(r"^[A-Za-z0-9._-]+$", n[:-4]):
                out.add(n[:-4])
    except OSError:
        pass
    return out


SHELL_HOOK_RE = re.compile(r"shell/fleet-login\.zsh|shell/cw\.zsh")
# the comment lines the fleet wrote above such a hook (a guest login's header, the
# login-banner line of docs/dev/INSTALL.md) — fleet text, nothing of the person's
SHELL_HEAD_RE = re.compile(r"^#\s*(cfguest:shell\b|claude-fleet login:|banner, then an SSH login)")


def shell_hooks(lines):
    """(keep, gone, err) — THE rule for a ~/.zshrc line that hooks the fleet into a
    login shell (issues #2702, #2991), one for the sweep's count, `status` and
    bin/fleet-node-shell-retire.sh (which runs `shell-hooks`): the old first-login
    block (`# >>> claude-fleet` … `# <<< claude-fleet`, whole), a live line sourcing
    shell/fleet-login.zsh or shell/cw.zsh (a commented-out one is the person's),
    and the fleet's own header comment above one (SHELL_HEAD_RE — kept by an older
    retire, so it may stand alone). The ~/.local/bin PATH line and everything else
    stay. err: a block with no end line (everything from it counted, nothing kept)."""
    keep, gone, inblock = [], [], False
    for ln in lines:
        s = ln.strip()
        if s.startswith("# >>> claude-fleet"):
            inblock = True
        if inblock:
            gone.append(ln)
            if s.startswith("# <<< claude-fleet"):
                inblock = False
            continue
        if (SHELL_HOOK_RE.search(s) and not s.startswith("#")) or SHELL_HEAD_RE.match(s):
            gone.append(ln)
            continue
        keep.append(ln)
    return keep, gone, "a `# >>> claude-fleet` block with no end line" if inblock else ""


def client_shell_of(home):
    """{cache, zshrc} for one home, read now — or None when this process cannot
    read it (never guessed: a home it cannot read is not a clean one)."""
    cache = os.path.join(home, ".cache", "claude-fleet", "shell")
    try:
        os.stat(cache)
        has = os.path.isdir(cache)
    except OSError as ex:
        if ex.errno != errno.ENOENT:
            return None
        has = False
    try:
        with os.fdopen(open_ro(os.path.join(home, ".zshrc"), follow=True), errors="replace") as f:
            hooks = len(shell_hooks(f.read().split("\n"))[1])
    except OSError as ex:
        if ex.errno != errno.ENOENT:
            return None
        hooks = 0
    return {"cache": has, "zshrc": hooks}


def client_shell(paths, logins=None, stale=None, as_of=None):
    """[{login, cache, zshrc}] — every taken-over login whose home still carries
    the person's client (issue #2702): `cache` = ~/.cache/claude-fleet/shell is
    there, `zshrc` = how many ~/.zshrc lines shell_hooks takes out. Read only. A
    home this process cannot read is skipped — or, given `stale` (an earlier
    reading's entries, taken at `as_of`), that reading is kept, marked so (issue
    #2991): `status` re-reads every home it can instead of showing the last sweep's."""
    out = []
    old = dict((c.get("login"), c) for c in stale or [])
    for login in sorted(taken_over(paths) if logins is None else logins):
        r = client_shell_of(os.path.join(paths.users, login))
        if r is None:
            if login in old:
                out.append(dict(old[login], as_of=old[login].get("as_of") or as_of))
            continue
        if r["cache"] or r["zshrc"]:
            out.append(dict(r, login=login))
    return out


def client_shell_says(c, paths):
    """One status / doctor phrase for a client_shell entry."""
    what = []
    if c.get("cache"):
        what.append("~/.cache/claude-fleet/shell")
    if c.get("zshrc"):
        what.append("~/.zshrc %d hook line(s)" % c["zshrc"])
    return "%s: %s — a managed machine is no one's client; sudo bash '%s' --login %s%s%s" % (
        c["login"], " · ".join(what), os.path.join(paths.runtime, "bin", "fleet-node-shell-retire.sh"), c["login"],
        " (the sweep's own run: %s)" % c["retire"] if c.get("retire") else "",
        " (read at %s — this login cannot read that home now)" % iso(c["as_of"]) if c.get("as_of") else "")


# What holds the sweep's removals (issue #2981): a process running one of these
# — a drill run by hand from an admin login must not lose a launchd unit under it.
SWEEP_HOLD_ARGV = ()   # the onboarding drill that held it left with #4904


def keep_labels(paths):
    """<state>/keep-labels: one label a line (# comments) this machine keeps
    beside expected.json's — the person's word for a unit of their own the
    expected set does not name (issue #2981). Root's file: one a login could
    write is not read."""
    path = os.path.join(paths.state, "keep-labels")
    out = set()
    try:
        st = os.stat(path)
        if st.st_mode & 0o022 or (st.st_uid != 0 and env("FLEET_NODE_TEST", "") != "1"):
            return out
        with open(path, errors="replace") as f:
            for ln in f:
                ln = ln.split("#", 1)[0].strip()
                if ln:
                    out.add(ln)
    except OSError:
        pass
    return out


SHELLS = ("bash", "sh", "zsh", "dash", "ksh")


def runs_script(cmd, name):
    """Is this command line a process RUNNING the script `name` (issue #2991)? Only
    when the program itself is it (argv[0], by base name) or a shell running it as
    its script file (`bash /path/name …`, also behind `env [VAR=x]`). A line that
    merely mentions it — an ssh remote command, `pgrep -f`, `grep`, `bash -c '…'`
    — is not a drill. ps joins argv with spaces, so a path with a space in it
    reads as more words: the script's own path never has one here."""
    words = cmd.split()
    while words and os.path.basename(words[0]) == "env":
        words = words[1:]
        while words and (words[0].startswith("-") or "=" in words[0]):
            words = words[1:]
    if not words:
        return False
    if os.path.basename(words[0]) == name:
        return True
    if os.path.basename(words[0]).lstrip("-") not in SHELLS:
        return False
    for w in words[1:]:
        if w in ("-c", "-s") or (w.startswith("-") and not w.startswith("--") and "c" in w[1:]):
            return False          # an inline command / stdin, not a script file
        if w.startswith("-") or w.startswith("+"):
            continue
        return os.path.basename(w) == name
    return False


def sweep_hold():
    """"" — or what holds the sweep's removals: the first live process RUNNING one
    of SWEEP_HOLD_ARGV (FLEET_NODE_SWEEP_HOLD, comma-separated, overrides) —
    runs_script, never a substring of some other command line (issue #2991)."""
    names = [x for x in env("FLEET_NODE_SWEEP_HOLD", ",".join(SWEEP_HOLD_ARGV)).split(",") if x]
    try:
        out = subprocess.check_output(["ps", "-axo", "pid=,command="], stderr=subprocess.DEVNULL,
                                      universal_newlines=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return ""
    for ln in out.splitlines():
        pid, _, cmd = ln.strip().partition(" ")
        if pid == str(os.getpid()):
            continue
        cmd = cmd.strip()
        for n in names:
            if runs_script(cmd, n):
                return "pid %s runs %s" % (pid, cmd[cmd.find(n):][:120])
    return ""
    for ln in out.splitlines():
        pid, _, cmd = ln.strip().partition(" ")
        if pid == str(os.getpid()):
            continue
        for n in names:
            if n in cmd:
                return "pid %s runs %s" % (pid, cmd.strip()[cmd.strip().find(n):][:120])
    return ""


def _runnable_without_legacy(c):
    """Would the daemon run child <c> itself once its old LaunchDaemon is gone?
    "" yes, else why not — never take launchd's copy away before ours can start."""
    if not c.get("cmd"):
        return "no command yet"
    miss = requires_missing(c)
    if miss:
        return "%s missing" % ", ".join(miss)
    if not trusted(script_of(c["cmd"])):
        return "%s is not root-owned / is writable" % script_of(c["cmd"])
    return ""


def _unit_login(paths, d, src, label):
    """The login a fleet unit belongs to, or None (a machine unit): a LaunchAgent
    is its home's; a LaunchDaemon names it in UserName, com.ccquota.agent.<login>
    or com.claude-fleet.<login>.<unit>."""
    if d != paths.daemon_dir:
        return os.path.basename(os.path.dirname(os.path.dirname(d)))
    try:
        with os.fdopen(open_ro(src, follow=True), "rb") as f:
            u = (plistlib.load(f) or {}).get("UserName")
    except Exception:
        u = None
    if isinstance(u, str) and u and u != "root" and not u.startswith("_"):
        return u
    m = re.match(r"^com\.ccquota\.agent\.([A-Za-z0-9._-]+)$", label)
    if m:
        return m.group(1)
    m = re.match(r"^com\.claude-fleet\.([A-Za-z0-9_-]+)\.[A-Za-z0-9_-]+$", label)
    if m and account_ident(m.group(1)) is not None:
        return m.group(1)
    return None


def _extra_verdict(paths, d, src, label, legacy, managed):
    """A fleet unit not in the machine's expected set (issue #2981): (True, why)
    to boot it out into the attic, (False, why) to leave it named, (None, "") when
    it IS expected. The expected set: this daemon, expected.json's labels (the
    caller), and each existing login's own credential proxy
    (com.claude-fleet.credsep.<login>; the sweep never cuts a login's
    credentials)."""
    if d == paths.daemon_dir:
        m = re.match(r"^com\.claude-fleet\.credsep\.(.+)$", label)
        if m:
            if account_ident(m.group(1)) is not None:
                return None, ""
            return True, "the own credential proxy of %s, no such login" % m.group(1)
        if label in legacy:
            why = _runnable_without_legacy(legacy[label])
            if why:
                return False, "launchd still runs child %s: %s" % (legacy[label]["name"], why)
            return True, "child %s runs under %s from now on" % (legacy[label]["name"], LABEL)
    login = _unit_login(paths, d, src, label)
    if login is None:
        return True, "a machine unit %s does not run" % LABEL
    if account_ident(login) is None:
        return True, "no such login %s" % login
    if login in managed:
        return True, "%s is taken over: %s runs its units" % (login, LABEL)
    if tenant_privileges(login)[0]:
        # an admin is never taken over (#2842), so ITS units are the machine's
        # admin node — com.ccquota.agent.<admin> opens every login here, and its
        # fleet's daemons are its own. Never the sweep's (issue #2997: booted out
        # on both machines, the hub had no admin node and opened no newcomer).
        return None, ""
    return False, "%s is not taken over — sudo fleet-node-supervisor.py account adopt %s moves them" % (login, login)


def _attic_id(paths, stamp, index, pending=0):
    """A fresh attic id: <stamp>-<n>, never one the index or the attic holds."""
    taken = set(e.get("id") for e in index)
    n = len(index) + pending + 1
    while "%s-%d" % (stamp, n) in taken or os.path.exists(os.path.join(paths.attic, "%s-%d" % (stamp, n))):
        n += 1
    return "%s-%d" % (stamp, n)


def _retire_unit(paths, d, src, label, index, ident_, dry):
    """Boot one unit out and move it into the attic (7 days, `attic restore`).
    The attic entry, or a string: why it stays."""
    if label in (LABEL, CORE_LABEL):
        # this daemon and its root core are never a leftover (#3857): a seated
        # sweep runs IN the core, and booting it out killed it mid-sweep — gone
        # from launchd, its plist left, every child waiting on its socket
        return "%s is this machine's own daemon — never retired" % label
    if d == paths.daemon_dir:
        domain = "system"
    else:
        ident = account_ident(os.path.basename(os.path.dirname(os.path.dirname(d))))
        domain = "gui/%d" % ident[0] if ident else None
    e = {"id": ident_, "src": src, "dst": os.path.join(paths.attic, ident_, os.path.basename(src)),
         "label": label, "domain": domain}
    if dry:
        return e
    if domain:
        target = "%s/%s" % (domain, label)
        launchctl("bootout", target)
        if not launchctl_gone(target):
            return "%s did not unload" % target
    st = os.stat(src)
    os.makedirs(os.path.dirname(e["dst"]), 0o700)
    shutil.move(src, e["dst"])
    e.update(moved=now(), uid=st.st_uid, gid=st.st_gid, mode=st.st_mode & 0o7777)
    index.append(e)
    return e


def retire_client_shells(paths, entries):
    """Run the retire script for every taken-over login still carrying the person's
    client (issue #2981) — --if-idle: a client still running is left for the next
    sweep. The entries left, each with the script's last word."""
    script = os.path.join(paths.runtime, "bin", "fleet-node-shell-retire.sh")
    if not entries or not trusted(script):
        return entries
    words = {}
    for c in entries:
        try:
            r = subprocess.run(["/bin/bash", script, "--login", c["login"], "--if-idle"], stdout=subprocess.PIPE,
                               stderr=subprocess.STDOUT, universal_newlines=True, timeout=120)
            rc, out = r.returncode, r.stdout
        except (OSError, subprocess.SubprocessError) as ex:
            rc, out = 1, str(ex)
        if rc != 0:
            words[c["login"]] = "retire rc %s: %s" % (rc, (out.strip().splitlines() or ["-"])[-1][:200])
    left = client_shell(paths, [c["login"] for c in entries])
    for c in left:
        if c["login"] in words:
            c["retire"] = words[c["login"]]
    return left


def _sweep(paths, dry=False):
    moved, extra, hand, removed = [], [], [], []
    listed = taken_over(paths)
    expected = read_json(paths.expected, None)
    labels = set(expected.get("labels") or []) if isinstance(expected, dict) else None
    if labels is not None:
        labels |= keep_labels(paths)
    managed = listed | set(k for k, v in accounts_read(paths).items() if (v or {}).get("managed"))
    legacy = dict((c["legacy"], c) for c in load_table(paths).get("children") or [] if c.get("legacy"))
    hold = sweep_hold() if labels is not None else ""
    index = read_json(paths.attic_index, [])
    stamp = time.strftime("%Y%m%dT%H%M%SZ", time.gmtime())
    for d in _agent_dirs(paths):
        try:
            names = sorted(os.listdir(d))
        except OSError:
            continue
        for n in names:
            src = os.path.join(d, n)
            if not os.path.isfile(src) or os.path.islink(src):
                continue
            if LEFTOVER_RE.match(n):
                ident = "%s-%d" % (stamp, len(index) + len(moved) + 1)
                dst = os.path.join(paths.attic, ident, n)
                moved.append({"id": ident, "src": src, "dst": dst})
                if not dry:
                    st = os.stat(src)
                    os.makedirs(os.path.dirname(dst), 0o700)
                    shutil.move(src, dst)
                    index.append({"id": ident, "src": src, "dst": dst, "moved": now(),
                                  "uid": st.st_uid, "gid": st.st_gid, "mode": st.st_mode & 0o7777})
            elif labels is not None and n.endswith(".plist") and FLEET_PLIST_RE.match(n):
                # a managed machine (expected.json): what is not in its expected set
                # goes to the attic, booted out first (issue #2981)
                lb = _plist_label(src) or n[:-len(".plist")]
                if lb in labels or lb in (LABEL, CORE_LABEL) or (d == paths.daemon_dir and _seat_admin_unit(src, lb)):
                    continue
                go, why = _extra_verdict(paths, d, src, lb, legacy, managed)
                if go is None:
                    continue
                if go and hold:
                    go, why = False, "held: %s" % hold
                if go:
                    ident = _attic_id(paths, stamp, index, len(moved) + len(removed) if dry else 0)
                    e = _retire_unit(paths, d, src, lb, index, ident, dry)
                    if isinstance(e, dict):
                        removed.append(dict(e, why=why))
                        continue
                    why = e
                extra.append({"path": src, "label": lb, "why": why})
            else:
                h = _handwritten(paths, d, n, src)
                if h and h["login"] in listed:
                    hand.append(h)
    # the admin login's old node agent, once the seat's own is connected (#3725)
    ho = admin_handover(paths, index, stamp, dry)
    # the admin login's old jobs with nothing left to do (#4363)
    ao = admin_old_retire(paths, index, stamp, managed, hold if labels is not None else None, dry)
    purged = 0 if dry else attic_purge(paths, index)
    if not dry and (moved or removed or purged or ho["moved"] or ao["moved"]):
        write_json(paths.attic_index, index, 0o600)
    shells = client_shell(paths, listed)
    if not dry and labels is not None:
        shells = retire_client_shells(paths, shells)
    return {"moved": moved, "extra": extra, "removed": removed, "purged": purged, "handwritten": hand,
            "clientshell": shells, "hold": hold, "handover": ho, "admin_old": ao}


def attic_purge(paths, index):
    keep = env_num("FLEET_NODE_ATTIC_DAYS", 7) * 86400
    t = now()
    gone = 0
    for e in list(index):
        if e.get("keep"):        # an adopted account's services: kept until released
            continue
        if t - e.get("moved", t) > keep:
            shutil.rmtree(os.path.dirname(e["dst"]), ignore_errors=True)
            index.remove(e)
            gone += 1
    return gone


def attic_restore(paths, ident):
    index = read_json(paths.attic_index, [])
    for e in index:
        if e["id"] == ident:
            if os.path.exists(e["src"]):
                print("fleet-node-supervisor: %s already exists — not overwriting" % e["src"], file=sys.stderr)
                return 1
            shutil.move(e["dst"], e["src"])
            try:
                os.chown(e["src"], e["uid"], e["gid"])
            except OSError:
                pass
            os.chmod(e["src"], e["mode"])
            shutil.rmtree(os.path.dirname(e["dst"]), ignore_errors=True)
            index.remove(e)
            write_json(paths.attic_index, index, 0o600)
            if e.get("handover"):
                # an old admin agent put back: the updater follows it again
                handed = handed_over(paths)
                handed.pop(e["handover"], None)
                write_json(handover_path(paths), handed, 0o644)
            print("restored %s" % e["src"])
            return 0
    print("fleet-node-supervisor: no attic entry %s (see `attic list`)" % ident, file=sys.stderr)
    return 1


# -- the old admin agent's handover (issue #3725, EPIC #3500 C15·b-4): once the
# seat's own agent (com.claude-fleet.admin-agent, _fleetadmin — #3724) is connected
# to the hub, which then sends account ops to it and none to the old one (C15·a),
# the admin login's own com.ccquota.agent.<admin> (ccquota-agent-<admin>.service)
# finishes what it holds — its account-ops.json's inflight AND outbox empty — and is
# booted out into the attic like `account adopt`'s (kept, `attic restore <id>`).
# A book with anything in it, or one root cannot read, leaves it running. Run by the
# sweep (root's, the core's when seated) and by `fleet node install`'s step.
def handover_path(paths):
    return os.path.join(paths.state, "admin-handover.json")


def handed_over(paths):
    """{login: {label, attic, at}} of the old admin agents handed over — the
    updater stops following them (fleet-node-update.py follow_admin_agents)."""
    h = read_json(handover_path(paths), {})
    return h if isinstance(h, dict) else {}


OLD_ADMIN_UNIT = re.compile(r"^com\.ccquota\.agent\.([A-Za-z0-9._-]+)\.plist$" if MAC
                            else r"^ccquota-agent-([A-Za-z0-9._-]+)\.service$")


def _old_agent_argv(login, path):
    """The old agent's own argv: the credential launcher's meta.json agent_argv
    when it starts it (fleet-credsep-launch.py agent <login>), else the unit's."""
    meta = read_json(os.path.join(env("FLEET_CREDSEP_ROOT_BASE", "/var/db/fleet-cred"), login, "meta.json"), None)
    if isinstance(meta, dict) and meta.get("login") == login and isinstance(meta.get("agent_argv"), list):
        return [str(a) for a in meta["agent_argv"]]
    try:
        with os.fdopen(open_ro(path), "rb") as f:
            raw = f.read()
    except OSError:
        return []
    if MAC:
        try:
            return [str(a) for a in plistlib.loads(raw).get("ProgramArguments") or []]
        except Exception:
            return []
    m = re.search(r"^ExecStart=(.*)$", raw.decode("utf-8", "replace"), re.M)
    return m.group(1).split() if m else []


def _old_agent_book(argv, home):
    """<StateDir>/account-ops.json of `ccquota agent` run with <argv>: its
    --state (any flag spelling), else <home>/.ccquota (cmd/ccquota/hub.go)."""
    state = os.path.join(home, ".ccquota")
    for i, a in enumerate(argv):
        k, eq, v = a.lstrip("-").partition("=")
        if a.startswith("-") and k == "state":
            state = v if eq else (argv[i + 1] if i + 1 < len(argv) else state)
    return os.path.join(state, "account-ops.json")


def old_admin_agents(paths):
    """[{login, label, path, book}] — every admin login's own node agent unit
    still in the system's unit directory."""
    out = []
    try:
        names = sorted(os.listdir(paths.daemon_dir))
    except OSError:
        return out
    for n in names:
        m = OLD_ADMIN_UNIT.match(n)
        p = os.path.join(paths.daemon_dir, n)
        if not m or os.path.islink(p) or not os.path.isfile(p):
            continue
        login = m.group(1)
        ident = account_ident(login)
        if ident is None or not tenant_privileges(login)[0]:
            continue      # not an admin's: a tenant's agent is account adopt's
        out.append({"login": login, "label": n[:-len(".plist")] if MAC else n, "path": p,
                    "book": _old_agent_book(_old_agent_argv(login, p), ident[2])})
    return out


def _book_pending(book):
    """(n, why): n results / ops the book still holds; None when it cannot be read
    (left alone). No book = an agent that never ran an op: nothing held."""
    try:
        with os.fdopen(open_ro(book), "rb") as f:
            b = json.loads(f.read().decode("utf-8", "replace") or "{}")
    except FileNotFoundError:
        return 0, ""
    except (OSError, ValueError) as e:
        return None, "its book %s cannot be read (%s)" % (book, e)
    if not isinstance(b, dict):
        return None, "its book %s is not an object" % book
    inf, out = b.get("inflight") or {}, b.get("outbox") or {}
    n = (len(inf) if isinstance(inf, dict) else 1) + (len(out) if isinstance(out, dict) else 1)
    return n, ("inflight %d · outbox %d" % (len(inf) if isinstance(inf, dict) else -1,
                                            len(out) if isinstance(out, dict) else -1)) if n else ""


def _seat_connected(paths):
    """(True, "") once the seat's agent is connected; (False, why) otherwise."""
    adir = os.path.join(paths.state, "admin")
    if not os.path.isdir(adir) or os.path.islink(adir):
        return False, "no admin seat (%s)" % adir
    try:
        import fleet_admin_seat
    except ImportError:
        return False, "fleet_admin_seat.py is not in this runtime"
    return fleet_admin_seat.seat_connected(adir)


def _handover_one(paths, a, index, ident_, dry):
    """Boot one old admin agent out into the attic: the entry, or why it stays."""
    if MAC:
        e = _retire_unit(paths, paths.daemon_dir, a["path"], a["label"], index, ident_, dry)
        if not isinstance(e, dict):
            return e
    else:
        e = {"id": ident_, "src": a["path"], "dst": os.path.join(paths.attic, ident_, os.path.basename(a["path"])),
             "label": a["label"], "domain": None, "unit": "systemd"}
        if not dry:
            systemctl("disable", "--now", a["label"])
            if systemctl("is-active", "--quiet", a["label"]) == 0:
                return "%s did not stop" % a["label"]
            st = os.stat(a["path"])
            os.makedirs(os.path.dirname(e["dst"]), 0o700)
            shutil.move(a["path"], e["dst"])
            systemctl("daemon-reload")
            e.update(moved=now(), uid=st.st_uid, gid=st.st_gid, mode=st.st_mode & 0o7777)
            index.append(e)
    # kept like account adopt's (never purged): the way back is `attic restore`
    e.update(keep=True, handover=a["login"])
    return e


def _handover_undo(paths, index, e):
    _put_back(paths, e)
    if e.get("unit") == "systemd":
        systemctl("daemon-reload")
        systemctl("enable", "--now", e["label"])
    index.remove(e)


def admin_handover(paths, index, stamp, dry=False):
    """{"moved": [...], "waiting": [{login, why}], "seat": why-not-yet} — the
    attic lock held, index the attic's (written by the caller)."""
    olds = old_admin_agents(paths)
    res = {"moved": [], "waiting": [], "seat": ""}
    if not olds:
        return res
    up, why = _seat_connected(paths)
    if not up:
        res["seat"] = why
        res["waiting"] = [{"login": a["login"], "why": "the seat's agent is not connected: %s" % why} for a in olds]
        return res
    handed = handed_over(paths)
    for a in olds:
        n, why = _book_pending(a["book"])
        if n != 0:
            res["waiting"].append({"login": a["login"], "why": why})
            continue
        e = _handover_one(paths, a, index, _attic_id(paths, stamp, index, len(res["moved"]) if dry else 0), dry)
        if not isinstance(e, dict):
            res["waiting"].append({"login": a["login"], "why": e, "stuck": True})
            continue
        if not dry and _book_pending(a["book"])[0] != 0:
            # an op reached it between the read and the bootout: it goes back,
            # its restart resumes the op (node_accounts.go), the next sweep retries
            _handover_undo(paths, index, e)
            res["waiting"].append({"login": a["login"], "why": "an op arrived while it was stopping — put back",
                                   "stuck": True})
            continue
        res["moved"].append(e)
        handed[a["login"]] = {"label": a["label"], "attic": e["id"], "at": now()}
    if res["moved"] and not dry:
        write_json(handover_path(paths), handed, 0o644)
    return res


def admin_handover_cli(paths, dry=False):
    """`admin-handover [--dry-run]`: 0 nothing left to hand over (or handed over
    now) · 3 waiting (the seat's agent not connected, or a book not empty) · 1 an
    old agent that would not unload. One line each."""
    if os.geteuid() != 0 and env("FLEET_NODE_TEST", "") != "1":
        print("fleet-node-supervisor: admin-handover boots a system unit out — run it as root (sudo)",
              file=sys.stderr)
        return 2
    with attic_lock(paths):
        index = read_json(paths.attic_index, [])
        res = admin_handover(paths, index, time.strftime("%Y%m%dT%H%M%SZ", time.gmtime()), dry)
        if res["moved"] and not dry:
            write_json(paths.attic_index, index, 0o600)
    for e in res["moved"]:
        print("%s %s/%s → attic %s (attic restore %s puts it back)"
              % ("would hand over" if dry else "handed over", e["domain"], e["label"], e["dst"], e["id"]))
    for w in res["waiting"]:
        print("waiting: %s's old admin agent stays — %s" % (w["login"], w["why"]))
    if not res["moved"] and not res["waiting"]:
        print("no old admin agent here")
    if any(w.get("stuck") for w in res["waiting"]):
        return 1
    return 3 if res["waiting"] else 0


# -- the admin login's old jobs (issue #4363, EPIC #4354 C10): an admin is never
# taken over (#2842), so the units its early install wrote into the system's
# LaunchDaemons — com.claude-fleet.<admin>.<unit> — stayed beside the machine's
# daemon. Two of them have nothing left to do: one whose unit the release no
# longer ships (dispatch: fleet-dispatch.sh is gone — no
# launchd/com.claude-fleet.<unit>.plist.tmpl in the runtime), and install-sync
# once the admin's ~/.claude/fleet stands on this root (the machine's
# updater moves it — #3248; its own copy keeps its install-sync). Booted out into
# the attic like any leftover (7 days, `attic restore`), one log line before and
# one after. Every other unit of the admin's stays its own. The admin's own node
# agent (com.ccquota.agent.<admin>) is admin_handover's, above.
ADMIN_OLD_UNIT = re.compile(r"^com\.claude-fleet\.([A-Za-z0-9_-]+)\.([A-Za-z0-9_-]+)\.plist$")


def sweep_say(msg):
    """One line on the sweep's stderr — the daemon's supervisor.log, the core's
    core.log when seated, the person's terminal for `sweep`."""
    sys.stderr.write("%s %s\n" % (iso(now()), msg))
    sys.stderr.flush()


def _linked_into(home, root):
    """Does <home>/.claude/fleet stand on <root> — a link to <root>/current (issue
    #4669)?"""
    live = os.path.join(home, ".claude", "fleet")
    try:
        if not os.path.islink(live):
            return False
        t = os.readlink(live).rstrip("/")
        return os.path.basename(t) == "current" and \
            os.path.realpath(os.path.dirname(os.path.join(os.path.dirname(live), t))) == os.path.realpath(root)
    except OSError:
        return False


def admin_old_jobs(paths, managed=()):
    """([{login, unit, label, path, why}] to retire, [{login, label, why}] kept) —
    the admin logins' units in the system's unit directory with nothing left to do."""
    go, kept = [], []
    tmpl = os.path.join(paths.runtime, "launchd")
    shipped = set(os.path.basename(f)[len("com.claude-fleet."):-len(".plist.tmpl")]
                  for f in glob.glob(os.path.join(tmpl, "com.claude-fleet.*.plist.tmpl")))
    root = env("FLEET_NODE_ROOT", DEFAULT_ROOT)
    try:
        names = sorted(os.listdir(paths.daemon_dir))
    except OSError:
        return go, kept
    for n in names:
        m = ADMIN_OLD_UNIT.match(n)
        p = os.path.join(paths.daemon_dir, n)
        if not m or os.path.islink(p) or not os.path.isfile(p):
            continue
        login, unit = m.group(1), m.group(2)
        ident = account_ident(login)
        if ident is None or login in managed or not tenant_privileges(login)[0]:
            continue      # no such login · a taken-over one's units are account adopt's
        label = _plist_label(p) or n[:-len(".plist")]
        if unit == "install-sync":
            if _linked_into(ident[2], root):
                go.append({"login": login, "unit": unit, "label": label, "path": p,
                           "why": "%s's ~/.claude/fleet is linked into %s: the machine's updater moves it"
                                  % (login, root)})
            else:
                kept.append({"login": login, "label": label,
                             "why": "%s's ~/.claude/fleet is its own copy: install-sync is what updates it" % login})
        elif shipped and unit not in shipped:
            # an empty launchd/ (a runtime not there) says nothing is shipped: never read as «retired»
            go.append({"login": login, "unit": unit, "label": label, "path": p,
                       "why": "this release ships no unit %s (no %s/com.claude-fleet.%s.plist.tmpl)"
                              % (unit, tmpl, unit)})
    return go, kept


def admin_old_retire(paths, index, stamp, managed=(), hold=None, dry=False):
    """{"moved": [...], "kept": [...]} — the attic lock held, index the attic's
    (written by the caller). hold None = not asked yet (sweep_hold, only when
    there is something to retire)."""
    go, kept = admin_old_jobs(paths, managed)
    res = {"moved": [], "kept": kept}
    if go and hold is None:
        hold = sweep_hold()
    for a in go:
        if hold:
            res["kept"].append({"login": a["login"], "label": a["label"], "why": "held: %s" % hold})
            continue
        sweep_say("admin old job %s (%s): %s — %s" % (a["label"], a["login"], "would retire" if dry else "retiring",
                                                       a["why"]))
        ident_ = _attic_id(paths, stamp, index, len(res["moved"]) if dry else 0)
        e = _retire_unit(paths, paths.daemon_dir, a["path"], a["label"], index, ident_, dry)
        if not isinstance(e, dict):
            sweep_say("admin old job %s (%s): stays — %s" % (a["label"], a["login"], e))
            res["kept"].append({"login": a["login"], "label": a["label"], "why": e, "stuck": True})
            continue
        e.update(why=a["why"], login=a["login"])
        if not dry:
            sweep_say("admin old job %s (%s): booted out → attic %s (attic restore %s puts it back)"
                      % (a["label"], a["login"], e["id"], e["id"]))
        res["moved"].append(e)
    return res


# --------------------------------------------------------------- adopt / release --
def launchctl_loaded(target):
    """Is <domain>/<label> loaded? No launchctl (the test seam '') ⇒ no."""
    lc = os.environ.get("FLEET_NODE_LAUNCHCTL", "/bin/launchctl")
    if not lc:
        return False
    return subprocess.call([lc, "print", target], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) == 0


def launchctl_gone(target):
    """Wait for <target> to leave launchd. `bootout` of a KeepAlive job returns
    while launchd is still tearing it down, so ONE `print` right after it reads
    «still loaded» (mac-a, issue #2336): poll for FLEET_NODE_BOOTOUT_WAIT seconds."""
    end = now() + env_num("FLEET_NODE_BOOTOUT_WAIT", 15)
    while launchctl_loaded(target):
        if now() >= end:
            return False
        time.sleep(0.25)
    return True


def launchctl_bootstrap(domain, path):
    """bootstrap, retried while launchd still holds the old copy of the job
    (a bootout a moment ago answers EIO / «already loaded» until it is gone)."""
    end = now() + env_num("FLEET_NODE_BOOTOUT_WAIT", 15)
    while True:
        rc = launchctl("bootstrap", domain, path)
        if rc == 0 or now() >= end:
            return rc
        time.sleep(0.5)


def account_services(paths, login, uid, home):
    """The login's own fleet services: [{path, label, domain}] — its gui
    LaunchAgents and its system LaunchDaemons (com.claude-fleet.<login>.<unit>)."""
    out = []
    la = os.path.join(home, "Library", "LaunchAgents")
    # root moves files out of a login's directory: only out of the real one, its own
    try:
        st = os.lstat(la)
        own = not os.path.islink(la) and (st.st_uid == uid or env("FLEET_NODE_TEST", "") == "1")
    except OSError:
        own = False
    for f in sorted(glob.glob(os.path.join(la, "com.claude-fleet.*.plist"))) if own else []:
        out.append({"path": f, "domain": "gui/%d" % uid})
    for f in sorted(glob.glob(os.path.join(paths.daemon_dir, "com.claude-fleet.%s.*.plist" % login))):
        out.append({"path": f, "domain": "system"})
    keep = []
    for s in out:
        if os.path.islink(s["path"]) or not os.path.isfile(s["path"]):
            continue
        s["label"] = _plist_label(s["path"]) or os.path.basename(s["path"])[:-len(".plist")]
        if s["label"] == LABEL or s["label"].split(".")[-1] in MACHINE_UNITS[1:]:
            continue
        keep.append(s)
    return keep


# The login's own node agent (#2387): what `ccquota agent --machine` (C5, #2333)
# serves it from instead is <state>/logins/<login>.env, written here, at adopt.
AGENT_ENV_KEYS = re.compile(r"^(CCQUOTA_[A-Z0-9_]+|FLEET_CONF_DIR)$")


def seat_state_owner(path):
    """(the seat's uid,) for machine.env / logins/*.env while the node program runs
    as the seat (#3669) — the seat owns them then; () otherwise."""
    p = Paths()
    d = os.path.dirname(os.path.abspath(path))
    if d not in (os.path.abspath(p.state), os.path.abspath(p.logins)) or not seat_agent_on(p):
        return ()
    return (seat_ident()[0],)


def _env_file(path, uid, also=()):
    """KEY=VALUE lines of a node.env, PARSED (never sourced). Root reads a file in a
    login's home: never through a symlink, only one that login (or root) owns —
    or an owner in <also> (the credsep store's role account, issue #2336)."""
    try:
        fd = open_ro(path)
    except OSError:
        return None
    with os.fdopen(fd) as f:
        st = os.fstat(f.fileno())
        also = tuple(also) + seat_state_owner(path)
        if st.st_uid not in (uid, 0) + tuple(also) and (env("FLEET_NODE_TEST", "") != "1"
                                                         or env("FLEET_NODE_OWNER_CHECK", "") == "1"):
            return None
        out = {}
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("export "):
                line = line[len("export "):]
            k, eq, v = line.partition("=")
            v = v.strip()
            if len(v) >= 2 and v[0] in "\"'" and v[-1] == v[0]:
                v = v[1:-1]
            if eq and k.strip():
                out[k.strip()] = v
        return out


def _role_uids():
    try:
        return (pwd.getpwnam(env("FLEET_CREDSEP_ROLE", "_fleetcred" if MAC else "fleetcred")).pw_uid,)
    except KeyError:
        return ()


def account_agent(paths, login, uid, home):
    """The login's own ccquota node agent and the settings the machine's agent
    serves it with: {path, label, domain, env, node_env} · None (no agent) ·
    a string (an agent whose settings carry no token — adopt refuses)."""
    cands = [(os.path.join(paths.daemon_dir, "com.ccquota.agent.%s.plist" % login), "system"),
             (os.path.join(home, "Library", "LaunchAgents", "com.ccquota.agent.plist"), "gui/%d" % uid)]
    for path, domain in cands:
        if os.path.islink(path) or not os.path.isfile(path):
            continue
        try:
            with os.fdopen(open_ro(path), "rb") as f:
                pl = plistlib.load(f)
        except Exception as e:  # noqa: BLE001 — one line, no traceback
            return "%s: not a plist (%s)" % (path, e)
        pe = pl.get("EnvironmentVariables") if isinstance(pl, dict) else None
        out = {}
        for k, v in (pe if isinstance(pe, dict) else {}).items():
            if AGENT_ENV_KEYS.match(k) and isinstance(v, str) and v:
                out[k] = v
        # the token: a separated login keeps it in root's credsep store (issue
        # #1971, fleet-credsep-launch.py's agent branch), any other in its conf dir
        cbase = env("FLEET_CREDSEP_ROOT_BASE", "/var/db/fleet-cred")
        meta = read_json(os.path.join(cbase, login, "meta.json"), None)
        if isinstance(meta, dict) and meta.get("login") == login:
            ne_path = os.path.join(cbase, login, "node.env")
            # the store is the role account's (fleet-credsep.py: _fleetcred 0700),
            # under a root-owned base — mac-c (issue #2336) had every token there
            ne = _env_file(ne_path, 0, _role_uids())
            run = env("FLEET_CREDSEP_RUN_BASE", "/var/run/fleet-cred")
            store = os.path.join(run, ".shared", "ctl.sock") if meta.get("mode") == "shared" \
                else os.path.join(run, login, "ctl.sock")
        else:
            conf = out.get("FLEET_CONF_DIR") or os.path.join(home, ".config", "claude-fleet")
            ne_path = os.path.join(conf, "node.env")
            ne = _env_file(ne_path, uid)
            store = None
        for k, v in (ne or {}).items():
            if k.startswith("CCQUOTA_") and v:
                out[k] = v
        if store:
            out["CCQUOTA_FLEET_CRED_STORE"] = store
            # a login with a credential store leases its accounts from the hub
            # (issue #3276, the Mac half of #3211): node-join's node.env never says
            # so, and without it the node program never runs this tenant's lease —
            # the shared proxy holds the pool, the login holds no account. A value
            # already there (store-only, 0) is the login's, kept
            out.setdefault("CCQUOTA_FLEET_CREDS", "1")
        if not out.get("CCQUOTA_TOKEN"):
            return "%s: no CCQUOTA_TOKEN in its EnvironmentVariables or %s" % (path, ne_path)
        return {"path": path, "domain": domain, "label": _plist_label(path) or os.path.basename(path)[:-len(".plist")],
                "env": out, "node_env": ne_path}
    return None


def account_agent_store(login):
    """A recycled login whose node token the wash kept (issue #4195): no agent of
    its own was set up again (no join), the token is only in its credsep store —
    the same settings, with nothing to boot out (path None). None: no store, or no
    token in it."""
    cbase = env("FLEET_CREDSEP_ROOT_BASE", "/var/db/fleet-cred")
    meta = read_json(os.path.join(cbase, login, "meta.json"), None)
    if not isinstance(meta, dict) or meta.get("login") != login:
        return None
    ne_path = os.path.join(cbase, login, "node.env")
    out = {k: v for k, v in (_env_file(ne_path, 0, _role_uids()) or {}).items() if k.startswith("CCQUOTA_") and v}
    if not out.get("CCQUOTA_TOKEN"):
        return None
    run = env("FLEET_CREDSEP_RUN_BASE", "/var/run/fleet-cred")
    out["CCQUOTA_FLEET_CRED_STORE"] = os.path.join(run, ".shared", "ctl.sock") if meta.get("mode") == "shared" \
        else os.path.join(run, login, "ctl.sock")
    out.setdefault("CCQUOTA_FLEET_CREDS", "1")
    return {"path": None, "domain": None, "label": "credsep store (kept token)", "env": out, "node_env": ne_path}


def lane_refusals(paths):
    """login → {why, since}: every tenant of the node program whose hello the hub
    refused with WRONG_LOGIN (issue #2501) — <state>/agent/<login>/lane.json, which
    the tenant writes on the refusal and removes on the next welcome."""
    base = os.path.join(paths.state, "agent")
    out = {}
    try:
        logins = sorted(os.listdir(base))
    except OSError:
        return out
    acc = accounts_read(paths)
    for login in logins:
        st = read_json(os.path.join(base, login, "lane.json"), None)
        if isinstance(st, dict) and st.get("state") == "refused" and _lane_login_known(paths, acc, login):
            out[login] = {"why": str(st.get("why") or "")[:400], "since": str(st.get("since") or "")}
    return out


def _lane_login_known(paths, acc, login):
    """A lane counts only for a login still here (issue #3333): an OS login, an
    adopted account or a node-program tenant (logins/<login>.env). A lane.json
    a deleted login left behind is no one's to relogin — ignored."""
    if login in acc or os.path.exists(login_env_path(paths, login)):
        return True
    try:
        pwd.getpwnam(login)
        return True
    except KeyError:
        return False


def _agent_dir_retire(paths, login):
    """Move the node program's <state>/agent/<login>/ (its tenant's cursor,
    spool and lane.json) into the attic as agent-<login>-<UTC> (issue #3333): a
    removed login's refused lane.json used to stay behind for good. → the new
    path, or "" when there was none."""
    src = os.path.join(paths.state, "agent", login)
    if not login or "/" in login or login in (".", "..") or not os.path.isdir(src) or os.path.islink(src):
        return ""
    os.makedirs(paths.attic, mode=0o700, exist_ok=True)
    base = os.path.join(paths.attic, "agent-%s-%s" % (login, time.strftime("%Y%m%dT%H%M%SZ", time.gmtime())))
    dst, n = base, 1
    while os.path.exists(dst):
        n += 1
        dst = "%s.%d" % (base, n)
    os.rename(src, dst)
    return dst


def _login_py(paths):
    return env("FLEET_NODE_LOGIN_PY", os.path.join(paths.runtime, "bin", "fleet-login.py"))


LOGIN_TOKEN_PATH = "/v1/node/login-token"


# hubs whose vouch door answered 409 root_twin in this process → that answer
# (its twins: id · enrolled · last heard · connected, and the hub's own address
# a proof names). account_follow_hub names the twins, and retires this machine's
# own earlier one only when its operator said so (--retire-previous): a clone or
# a moved copy holds the same name AND key, so the key alone cannot tell.
_TWIN_SEEN = {}
RETIRE_PREVIOUS_PATH = "/v1/node/retire-previous"
TWIN_BODY_MAX = 8 << 10


def _twin_answer(body):
    """A 409 root_twin's body as {twins, hubs}, or {"unreadable": why} — a
    twin list that cannot be read is never retired from (#5937 review M2)."""
    if len(body.encode("utf-8")) > TWIN_BODY_MAX:
        return {"unreadable": "the hub's answer is over %d bytes" % TWIN_BODY_MAX}
    try:
        d = json.loads(body)
    except ValueError as e:
        return {"unreadable": "the hub's answer is not JSON (%s)" % e}
    twins = d.get("twins") if isinstance(d, dict) else None
    if not isinstance(twins, list) or not twins or not all(isinstance(t, dict) and t.get("endpoint_id") for t in twins):
        return {"unreadable": "the hub's answer lists no twins"}
    hubs = d.get("hubs")
    return {"twins": twins, "hubs": [h.rstrip("/") for h in hubs if isinstance(h, str)] if isinstance(hubs, list) else []}


def _machine_key_aside(paths):
    """The machine keys set aside on a key_taken (machine.key.old-<unix>, by
    install or the node program's nodesig.Ensure), newest first."""
    keys = []
    for p in glob.glob(os.path.join(paths.state, "machine.key.old-*")):
        tail = p.rsplit(".old-", 1)[-1]
        if tail.isdigit() and os.path.isfile(p) and not os.path.islink(p):
            keys.append((int(tail), p))
    return [p for _, p in sorted(keys, reverse=True)]


def retire_previous(paths, hub, ids):
    """This machine's own earlier root endpoint on hub, retired by the hub when
    a key this machine set aside is the one that endpoint registered (the
    hub's RetirePreviousNodePath, REPORT-3 F1): a machine back on a hub it was
    on before is no longer its own twin there. The request is signed with the
    machine's CURRENT key (the one this hub took, <key>.ok); each proof is a
    set-aside key's signature bound to this endpoint, a time and a nonce. The
    hub retires nothing in use (connected, or heard from lately) and nothing
    another key proves — the operator's /nodes stays the road for those.
    Each proof names hub — machine.env's, the one this machine knows, never an
    address the hub's answer offered. ids are the endpoints the operator named
    (--retire-previous=<id>): the hub retires no other.
    → ([retired results: endpoint_id · enrolled_at · last_heartbeat], why) —
    why is "" when something was retired."""
    me = _env_file(os.path.join(paths.state, "machine.env"), 0) or {}
    hub = (hub or "").rstrip("/")
    if (me.get("CCQUOTA_HUB_URL") or "").rstrip("/") != hub:
        return [], "the machine is not joined to %s" % hub
    olds = _machine_key_aside(paths)[:4]
    if not olds:
        return [], "no set-aside machine key here (machine.key.old-*) to prove an earlier endpoint is this machine's"
    try:
        here = os.path.dirname(os.path.abspath(__file__))
        if here not in sys.path:
            sys.path.insert(0, here)
        import fleet_node_sig
    except Exception as e:  # noqa: BLE001 — an older runtime
        return [], "no signer (%s)" % e
    mkey = os.path.join(paths.state, "machine.key")
    from urllib.request import Request, urlopen

    def call(method, path, body=None):
        url = hub + path
        auth = fleet_node_sig.confirmed_auth(mkey, method, url)
        if not auth:
            raise ValueError("machine.key is not the key %s took (<key>.ok) — run `fleet node install` first" % hub)
        data = json.dumps(body).encode() if body is not None else None
        req = Request(url, data=data, method=method, headers={"Authorization": auth, "Content-Type": "application/json",
                                                              "Accept": "application/json"})
        try:
            with urlopen(req, timeout=env_num("FLEET_NODE_REJOIN_SECS", 30)) as r:
                return r.status, json.loads(r.read().decode("utf-8"))
        except Exception as e:  # urllib raises many kinds
            code = getattr(e, "code", None)
            if code is None:
                raise
            try:
                return code, json.loads(e.read().decode("utf-8", "replace"))
            except Exception:  # noqa: BLE001
                return code, {}
    try:
        st, me_ = call("GET", "/v1/node/self")
        asker = me_.get("endpoint_id") if st == 200 and isinstance(me_, dict) else None
        if not asker:
            return [], "the hub did not say this endpoint's id (GET /v1/node/self: %s)" % st
        proofs = []
        for p in olds:
            try:
                proofs.append(fleet_node_sig.retire_proof(p, hub, asker))
            except (OSError, ValueError):
                continue
        if not proofs:
            return [], "no readable set-aside machine key"
        st, res = call("POST", RETIRE_PREVIOUS_PATH, {"endpoint_id": asker, "retire": list(ids), "proofs": proofs})
    except Exception as e:  # noqa: BLE001 — the reason is all we keep
        return [], "%s: %s" % (RETIRE_PREVIOUS_PATH, getattr(e, "reason", None) or e)
    if st in (404, 405):
        return [], "the hub has no %s (older than this runtime) — the operator retires the stale endpoint (/nodes)" % RETIRE_PREVIOUS_PATH
    if not isinstance(res, dict):
        res = {}
    done = [r for r in res.get("results") or [] if isinstance(r, dict) and r.get("retired") and r.get("endpoint_id")]
    if done:
        return done, ""
    whys = ["%s: %s" % (r.get("key_id"), r.get("why")) for r in res.get("results") or [] if isinstance(r, dict) and r.get("why")]
    return [], "the hub retired nothing (HTTP %s%s)" % (st, ": " + "; ".join(whys) if whys else (": " + str(res.get("error"))
                                                                                               if res.get("error") else ""))


def machine_login_token(paths, hub, login):
    """The machine vouches for one of its own logins (the hub's LoginTokenNodePath,
    a hub switch): POST {login} with the MACHINE's credential — its signature
    when machine.key is the one this hub took (<key>.ok), else machine.env's
    token. → (token, "") · (None, why) · ("", why) when the hub has no such door
    (404/405: an older hub — the login's own road is the way)."""
    me = _env_file(os.path.join(paths.state, "machine.env"), 0) or {}
    mhub, mtok = (me.get("CCQUOTA_HUB_URL") or "").rstrip("/"), me.get("CCQUOTA_TOKEN") or ""
    hub = (hub or "").rstrip("/")
    if mhub != hub:
        return None, "the machine is joined to %s, not %s — `fleet node install` with %s's code first" % (
            mhub or "no hub", hub, hub)
    url = hub + LOGIN_TOKEN_PATH
    auth = None
    try:
        here = os.path.dirname(os.path.abspath(__file__))
        if here not in sys.path:
            sys.path.insert(0, here)
        import fleet_node_sig  # the runtime's own signer (claude-fleet#3699)
        auth = fleet_node_sig.confirmed_auth(os.path.join(paths.state, "machine.key"), "POST", url)
    except Exception:  # an older runtime without it: the token it is
        auth = None
    if not auth:
        if not mtok:
            return None, "machine.env holds no token and machine.key is not this hub's"
        auth = "Bearer " + mtok
    from urllib.request import Request, urlopen
    try:
        req = Request(url, data=json.dumps({"login": login}).encode(), method="POST",
                      headers={"Authorization": auth, "Content-Type": "application/json", "Accept": "application/json"})
        with urlopen(req, timeout=env_num("FLEET_NODE_REJOIN_SECS", 30)) as r:
            res = json.loads(r.read().decode("utf-8"))
    except Exception as e:  # urllib raises many kinds; the reason is all we keep
        code = getattr(e, "code", None)
        body = ""
        try:
            # the whole answer (a 409 root_twin lists every twin), bounded;
            # cut only where it is shown
            body = e.read(TWIN_BODY_MAX + 1).decode("utf-8", "replace").strip()
        except Exception:
            pass
        if code in (404, 405):
            return "", "the hub has no %s (older than this runtime)" % LOGIN_TOKEN_PATH
        if code == 409 and '"root_twin"' in body:
            _TWIN_SEEN[hub] = _twin_answer(body)
        return None, "the hub answered %s%s" % (code or getattr(e, "reason", None) or e, (": " + body[:600]) if body else "")
    tok = res.get("token") if isinstance(res, dict) else None
    if not tok or not re.match(r"^[A-Za-z0-9._~+/=-]+$", tok):
        return None, "the hub's answer carried no usable token"
    return tok, ""


# The edit itself, run AS THE LOGIN (login_conf_follow_hub): its own file in its
# own home, so a link it planted reaches nothing it could not already write.
# Still one fd per file — O_NOFOLLOW, fstat'd: a regular file of its own, never a
# link — the .bak by O_EXCL|O_NOFOLLOW beside it. argv: path hub uid. Prints the
# path when it changed a line.
_CONF_FOLLOW = r"""
import os, re, stat, sys, time
path, hub, uid = sys.argv[1], sys.argv[2], int(sys.argv[3])
try:
    fd = os.open(path, os.O_RDWR | os.O_NOFOLLOW | getattr(os, "O_NONBLOCK", 0))
except OSError:
    sys.exit(0)
with os.fdopen(fd, "r+") as f:
    st = os.fstat(f.fileno())
    if not stat.S_ISREG(st.st_mode) or st.st_uid != uid or st.st_nlink != 1:
        sys.exit(0)
    old = f.read()
    rx = re.compile(r'^((?:export )?(?:FLEET_HUB_URL|CCQUOTA_HUB_URL)=)(["\']?)([^"\'\n]*)\2[ \t]*$', re.M)
    new = rx.sub(lambda m: m.group(1) + m.group(2) + hub + m.group(2), old)
    if new == old:
        sys.exit(0)
    bfd = os.open("%s.bak-rejoin-%d" % (path, int(time.time())),
                  os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(bfd, "w") as b:
        b.write(old)
    f.seek(0)
    f.write(new)
    f.truncate()
# the newest 2 .bak-rejoin-<unix> kept (each holds the old hub's lines)
d, base = os.path.split(path)
baks = []
for n in os.listdir(d or "."):
    t = n[len(base) + len(".bak-rejoin-"):]
    if n.startswith(base + ".bak-rejoin-") and t.isdigit():
        baks.append((int(t), n))
for _, n in sorted(baks)[:-2]:
    try:
        os.unlink(os.path.join(d, n))
    except OSError:
        pass
print(path)
"""


def login_conf_follow_hub(login, uid, gid, home, conf_dir, hub):
    """The login's own fleet.conf names the hub its client roads ask
    (FLEET_HUB_URL / CCQUOTA_HUB_URL): after a rejoin to another hub those lines
    follow — only those lines, in place (owner, mode and inode kept), the old
    file kept beside it as fleet.conf.bak-rejoin-<unix> (0600; the newest 2). The edit runs
    demoted to the login (BREAK-IT hub-switch-logins-stranded): root never opens
    a path in a login's home, so a symlink there (to machine.env, another
    login's logins/*.env, /etc/sudoers) reaches only what the login could
    already write; the child also refuses a link, another owner's file or a
    hard link. → the path changed, or "" (no file, no such line, already this
    hub, or refused). Raises OSError when the child cannot run."""
    path = os.path.join(conf_dir or os.path.join(home, ".config", "claude-fleet"), "fleet.conf")
    r = subprocess.run([sys.executable, "-I", "-c", _CONF_FOLLOW, path, hub, str(uid)],
                       env={"PATH": "/usr/bin:/bin", "HOME": home or "/"}, stdin=subprocess.DEVNULL,
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30,
                       **demote_kw(login, uid, gid, home))
    if r.returncode != 0:
        tail = (r.stderr or b"").decode("utf-8", "replace").strip().splitlines()
        raise OSError(tail[-1] if tail else "exit %d" % r.returncode)
    return (r.stdout or b"").decode("utf-8", "replace").strip()


def account_rejoin(paths, login, ident, dry=False, hub=None):
    """A fresh node token for login on the MACHINE's hub (one machine, one hub —
    every login follows; `--hub` names another). Two roads, in order:
      1. the machine vouches (machine_login_token, the hub's LoginTokenNodePath):
         only a machine the hub trusts, only for its own logins — the road after
         a hub switch, where the new hub knows neither the login's device key
         nor an endpoint bound to it;
      2. the login's own device key (issue #2501): `fleet-login.py node-pass`
         demoted to the login — an older hub, or a machine the hub does not trust.
    The token and the hub go together into the credential store (a separated
    login) and logins/<login>.env (a managed one); the login's own fleet.conf
    hub lines follow (login_conf_follow_hub). The token travels by file and
    stdin only, never argv. → 0 · 1."""
    uid, gid, home = ident
    say = lambda m: print("fleet-node-supervisor: rejoin %s: %s" % (login, m), file=sys.stderr)  # noqa: E731
    lenv = _env_file(login_env_path(paths, login), 0) or {}
    cbase = env("FLEET_CREDSEP_ROOT_BASE", "/var/db/fleet-cred")
    meta = read_json(os.path.join(cbase, login, "meta.json"), None)
    separated = isinstance(meta, dict) and meta.get("login") == login
    store_env = _env_file(os.path.join(cbase, login, "node.env"), 0, _role_uids()) if separated else None
    hub = (hub or (_env_file(os.path.join(paths.state, "machine.env"), 0) or {}).get("CCQUOTA_HUB_URL")
           or lenv.get("CCQUOTA_HUB_URL") or (store_env or {}).get("CCQUOTA_HUB_URL") or "").rstrip("/")
    if not hub:
        say("no hub URL (machine.env, logins/%s.env and the credential store name none)" % login)
        return 1
    if not lenv and not separated:
        say("%s is neither managed (no logins/%s.env) nor separated — its token is its own file: "
            "as %s run `fleet node join --hub %s`" % (login, login, login, hub))
        return 1
    lpy = _login_py(paths)
    if not os.path.isfile(lpy):
        say("%s is not here" % lpy)
        return 1
    if dry:
        print("would ask %s for a new node token for %s (the machine vouching, else its device key, as %s) and write it to %s"
              % (hub, login, login, " + ".join(([os.path.join(cbase, login, "node.env")] if separated else [])
                                               + ([login_env_path(paths, login)] if lenv else []))))
        return 0
    tok, mwhy = machine_login_token(paths, hub, login)
    if tok:
        return _rejoin_write(paths, login, ident, hub, tok, lenv, separated, cbase, lpy, say, "the machine vouched")
    say("the machine's road: %s — trying %s's own device key" % (mwhy, login))
    work = tempfile.mkdtemp(prefix="fleet-rejoin-")
    try:
        os.chmod(work, 0o700)
        if os.geteuid() == 0:
            os.chown(work, uid, gid)
        out = os.path.join(work, "pass.json")
        cenv = {"HOME": home, "USER": login, "LOGNAME": login, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"}
        if lenv.get("FLEET_CONF_DIR"):
            cenv["FLEET_CONF_DIR"] = lenv["FLEET_CONF_DIR"]
        try:
            r = subprocess.run([sys.executable, "-I", lpy, "node-pass", "--hub", hub, "--out", out],
                               env=cenv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                               timeout=120, **demote_kw(login, uid, gid, home))
        except (OSError, subprocess.SubprocessError) as e:
            say("node-pass did not run: %s" % e)
            say("no token — the machine's road: %s; %s's own road: node-pass did not run" % (_short(mwhy), login))
            return 1
        if r.returncode != 0:
            tail = (r.stderr or b"").decode("utf-8", "replace").strip().splitlines()
            say("the hub gave no node pass (exit %d): %s" % (r.returncode, tail[-1] if tail else "-"))
            own = ("its device key is not registered (as %s, `fleet login` once)" % login if r.returncode == 3
                   else "no node pass (exit %d)" % r.returncode)
            # the LAST line is what `fleet node install` shows: the machine's
            # road first — on a hub switch it is the one that should have
            # answered (REPORT-3 F2)
            say("no token — the machine's road: %s; %s's own road: %s" % (_short(mwhy), login, own))
            return 1
        res = read_json(out, None)
        tok = res.get("token") if isinstance(res, dict) else None
        if not tok or not re.match(r"^[A-Za-z0-9._~+/=-]+$", tok):
            say("the node pass carried no usable token")
            return 1
    finally:
        shutil.rmtree(work, ignore_errors=True)
    return _rejoin_write(paths, login, ident, hub, tok, lenv, separated, cbase, lpy, say, "its device key")


def _short(why):
    """A hub's answer as one readable phrase: its JSON error text, else the
    words as they came."""
    m = re.search(r'"error"\s*:\s*"((?:[^"\\]|\\.)*)"', why or "")
    if m:
        head = why.split(":", 1)[0] if why.startswith("the hub answered") else ""
        try:
            text = json.loads('"%s"' % m.group(1))
        except ValueError:
            text = m.group(1)
        return ("%s: %s" % (head, text)) if head else text
    return why or "-"


def _rejoin_write(paths, login, ident, hub, tok, lenv, separated, cbase, lpy, say, how):
    """account_rejoin's second half: the token and its hub written where the
    login's node program reads them, then the login's fleet.conf hub lines."""
    uid, gid, home = ident
    wrote = []
    if separated:
        cpy = os.path.join(os.path.dirname(lpy), "fleet-credsep.py")
        conf = lenv.get("FLEET_CONF_DIR") or os.path.join(home, ".config", "claude-fleet")
        # --hub-switch: the store's node.env may name another hub now — root's,
        # with this login's token for that hub in the same write
        r = subprocess.run([sys.executable, "-I", cpy, "setenv", "--login", login, "--conf-dir", conf, "--hub-switch"],
                           input=("CCQUOTA_TOKEN=%s\nCCQUOTA_HUB_URL=%s\n" % (tok, hub)).encode(),
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if r.returncode != 0:
            tail = (r.stderr or b"").decode("utf-8", "replace").strip().splitlines()
            say("the new token is not in the credential store (credsep setenv exit %d: %s) — "
                "the hub's grace on the old one is 10 minutes" % (r.returncode, tail[-1] if tail else "-"))
            return 1
        wrote.append(os.path.join(cbase, login, "node.env"))
        # the shared credential proxy read this store's node.env (its central
        # route, the hub) when it started: it is started again on the new one
        # once the run is done (shared_proxy_reload)
        _PROXY_RELOAD_DUE.add(cbase)
    if lenv:
        kv = dict(lenv, CCQUOTA_TOKEN=tok, CCQUOTA_HUB_URL=hub)
        try:
            write_login_env(paths, login, kv)
        except OSError as ex:
            say("cannot write %s (%s)" % (login_env_path(paths, login), ex.strerror or ex))
            return 1
        wrote.append(login_env_path(paths, login))
    try:
        conf = login_conf_follow_hub(login, uid, gid, home, lenv.get("FLEET_CONF_DIR"), hub)
    except OSError as ex:
        conf = ""
        say("its fleet.conf still names the old hub (%s) — set FLEET_HUB_URL / CCQUOTA_HUB_URL to %s by hand"
            % (ex.strerror or ex, hub))
    if conf:
        wrote.append(conf + " (hub lines)")
    print("rejoined %s with %s (%s): a new node token in %s; the node program reloads logins/ and says %s's hello with it"
          % (login, hub, how, " + ".join(wrote), login))
    return 0


# credential-store bases whose node.env a rejoin rewrote in this process: the
# machine's shared credential proxy still holds the old hub as its central route
# (it reads each tenant's node.env at start; follow_node_envs only widens the
# allow-list) until it is started again — shared_proxy_reload, once per run.
_PROXY_RELOAD_DUE = set()


def shared_proxy_reload(paths):
    """After a rejoin moved a credential store's node.env to another hub, ask the
    machine's shared credential proxy to start again on it: `fleet-credsep.py
    machine reload` — the one restart road bin/fleet-hub-move.py takes too (the
    machine daemon's `reload` stamp <LIB>/.restart when it runs the proxy, else
    its service); nothing new is granted. No store rewritten, or no shared proxy
    here (<base>/.shared.json) ⇒ nothing asked. A reload that fails is said, with
    the command to run; the rejoin itself stands. → the rc (0 · 3 nothing to
    reload · other) or None when nothing was asked."""
    rc = None
    for cbase in sorted(_PROXY_RELOAD_DUE):
        if not os.path.isfile(os.path.join(cbase, ".shared.json")):
            continue
        cs = os.path.join(os.path.dirname(_login_py(paths)), "fleet-credsep.py")
        hint = "run `sudo %s machine reload` by hand" % cs
        try:
            r = subprocess.run([sys.executable, "-I", cs, "machine", "reload"],
                               env=dict(os.environ, FLEET_CREDSEP_ROOT_BASE=cbase),
                               stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               timeout=120)
        except (OSError, subprocess.SubprocessError) as e:
            print("fleet-node-supervisor: the shared credential proxy still routes to the old hub (%s) — %s"
                  % (e, hint), file=sys.stderr)
            rc = 1
            continue
        note = (r.stdout or b"").decode("utf-8", "replace").strip().splitlines()
        print("credential proxy reload: rc %d%s" % (r.returncode, (" · " + note[-1]) if note else ""))
        if r.returncode not in (0, 3):
            print("fleet-node-supervisor: the shared credential proxy was not reloaded (rc %d) — %s"
                  % (r.returncode, hint), file=sys.stderr)
        rc = r.returncode
    _PROXY_RELOAD_DUE.clear()
    return rc


def _retire_opt(rest):
    """--retire-previous=<id> / --retire-previous <id>, repeatable → the ids
    (in order, once each); None when one names nothing (a blanket yes is not
    an answer)."""
    ids = []
    for i, w in enumerate(rest):
        if w == "--retire-previous":
            v = rest[i + 1] if i + 1 < len(rest) else ""
        elif w.startswith("--retire-previous="):
            v = w[len("--retire-previous="):]
        else:
            continue
        if not re.match(r"^[A-Za-z0-9_.:-]{1,80}$", v or "") or v.startswith("-"):
            return None
        if v not in ids:
            ids.append(v)
    return ids


def _hub_opt(rest):
    """--hub <url> or --hub=<url> in an argv tail; None when absent."""
    for i, w in enumerate(rest):
        if w == "--hub":
            return rest[i + 1] if i + 1 < len(rest) else None
        if w.startswith("--hub="):
            return w[len("--hub="):]
    return None


def _twin_line(t):
    """One twin (or one retired result) as `<id> <enrolled> <last heard|never>`."""
    return "%s %s %s" % (t.get("endpoint_id") or "?", t.get("enrolled_at") or "?", t.get("last_heartbeat") or "never")


def account_follow_hub(paths, dry=False, hub=None, retire=()):
    """Every login this machine keeps a node token for follows the MACHINE's hub
    (one machine, one hub — BREAK-IT hub-switch-logins-stranded): a managed
    login (logins/<login>.env) or a separated one (its credential store's
    node.env) whose hub is not machine.env's is rejoined there (account_rejoin:
    the machine vouches, else its device key). Asked of every run of `fleet node
    install` — so a run that stopped half way (a hub that did not answer, one
    login refused) is finished by the next, with no marker to lose. A login
    already on the machine's hub is not touched. One line per login on stdout:
    `follow-hub: <login> ok|failed|would`. → 0 · 1 (some login still behind).

    A vouch door that answers 409 root_twin (another live root endpoint under
    this machine's name — e.g. back on a hub it was on before) is named, one
    `root-twin: <id> <enrolled> <last heard> <connected yes|no>` line each, and
    left as it is. Only the twins named in retire (the operator's
    --retire-previous=<id>: "THAT one is this machine's past") are proved with
    the key it set aside and retired by the hub (`retired-previous: <id>
    <enrolled> <last heard>`), then the logins follow. The proof names
    machine.env's hub, and only when the hub's 409 says it is one of its own
    addresses; an answer whose twins cannot be read retires nothing."""
    me = _env_file(os.path.join(paths.state, "machine.env"), 0) or {}
    mhub = (hub or me.get("CCQUOTA_HUB_URL") or "").rstrip("/")
    if not mhub:
        print("fleet-node-supervisor: follow-hub: machine.env names no hub", file=sys.stderr)
        return 1
    cbase = env("FLEET_CREDSEP_ROOT_BASE", "/var/db/fleet-cred")
    names = set()
    try:
        names.update(n[:-4] for n in os.listdir(paths.logins) if n.endswith(".env") and not n.startswith("."))
    except OSError:
        pass
    try:
        for n in os.listdir(cbase):
            meta = None if n.startswith(".") else read_json(os.path.join(cbase, n, "meta.json"), None)
            if isinstance(meta, dict) and meta.get("login") == n:
                names.add(n)
    except OSError:
        pass
    failed = 0
    tried_previous = False
    for login in sorted(names):
        if not re.match(r"^[A-Za-z0-9_][A-Za-z0-9_.-]*$", login):
            continue
        lenv = _env_file(login_env_path(paths, login), 0) or {}
        senv = _env_file(os.path.join(cbase, login, "node.env"), 0, _role_uids()) or {}
        hubs = {h.rstrip("/") for h in (lenv.get("CCQUOTA_HUB_URL"), senv.get("CCQUOTA_HUB_URL")) if h}
        if not hubs or hubs == {mhub}:
            continue
        ident = account_ident(login)
        if ident is None:
            print("fleet-node-supervisor: follow-hub: %s is not a login here — skipped" % login, file=sys.stderr)
            print("follow-hub: %s failed" % login)
            failed += 1
            continue
        rc = account_rejoin(paths, login, ident, dry=dry, hub=mhub)
        if rc != 0 and not dry and mhub in _TWIN_SEEN and not tried_previous:
            # another live root endpoint under this name (REPORT-3 F1)
            tried_previous = True
            twin = _TWIN_SEEN.get(mhub) or {}
            listed = [t.get("endpoint_id") for t in twin.get("twins") or []]
            for t in twin.get("twins") or []:
                print("root-twin: %s %s" % (_twin_line(t), "yes" if t.get("connected") else "no"))
            unnamed = [i for i in retire if i not in listed]
            why = ""
            if not retire:
                print("fleet-node-supervisor: follow-hub: another live root endpoint is enrolled under this machine's "
                      "name — if it is this machine's own earlier one, rerun with --retire-previous=<its endpoint id>; "
                      "if not, the operator retires it (/nodes)", file=sys.stderr)
            elif twin.get("unreadable"):
                why = "the hub's twin list could not be read (%s) — nothing retired" % twin["unreadable"]
            elif mhub not in twin.get("hubs", []):
                why = ("the hub does not name %s among its own addresses (%s) — a proof is bound to the hub this "
                       "machine knows, so nothing is signed" % (mhub, ", ".join(twin.get("hubs") or []) or "none: "
                                                                "CCQUOTA_FLEET_PUBLIC_URL unset"))
            elif unnamed:
                why = "%s: not among the twins the hub listed (%s) — nothing retired" % (
                    ", ".join(unnamed), ", ".join(listed))
            if why:
                print("fleet-node-supervisor: follow-hub: this machine's earlier endpoint was not retired: %s"
                      % why, file=sys.stderr)
            elif retire:
                gone, why = retire_previous(paths, mhub, retire)
                for r in gone:
                    print("retired-previous: %s" % _twin_line(r))
                if gone:
                    _TWIN_SEEN.pop(mhub, None)
                    rc = account_rejoin(paths, login, ident, dry=dry, hub=mhub)
                else:
                    print("fleet-node-supervisor: follow-hub: this machine's earlier endpoint was not retired: %s"
                          % why, file=sys.stderr)
        print("follow-hub: %s %s" % (login, "would" if dry and rc == 0 else ("ok" if rc == 0 else "failed")))
        failed += rc != 0
    if not dry:
        shared_proxy_reload(paths)   # once, after every login moved
    return 1 if failed else 0


def login_env_path(paths, login):
    return os.path.join(paths.logins, login + ".env")


def write_login_env(paths, login, kv):
    """<state>/logins/<login>.env: root 0600, written whole by one rename."""
    if not os.path.isdir(paths.logins):
        os.makedirs(paths.logins)
    if seat_ident() is None:
        os.chmod(paths.logins, 0o700)
    # else root:seat 0750 (seat_share): the seat lists the names (#3668)
    dst = login_env_path(paths, login)
    tmp = "%s.tmp-%d" % (dst, os.getpid())
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, "w") as f:
            f.write("# claude-fleet account adopt (issue #2387): %s's node agent settings — holds its token, root 0600\n"
                    % login)
            for k in sorted(kv):
                v = kv[k].replace("\n", "")
                if v[:1] in ("'", '"'):
                    v = ("'%s'" if v[:1] == '"' else '"%s"') % v
                f.write("%s=%s\n" % (k, v))
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, 0o600)
        if seat_agent_on(paths) and os.geteuid() == 0:
            # the node program reads it as the seat (#3669)
            os.chown(tmp, *seat_ident())
        os.replace(tmp, dst)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def logins_creds_backfill(paths, settle=60):
    """Every logins/<login>.env of a login with a credential store that has no
    CCQUOTA_FLEET_CREDS line gets CCQUOTA_FLEET_CREDS=1 (issue #3276): adopted
    before account_agent said so, its node program never leased for it. The other
    lines stay as they were; a file written in the last <settle> s is left for the
    next pass (an adopt may be mid-write). The node agent reloads on the change
    (its `reload` names logins/*.env). → the logins fixed."""
    cbase = env("FLEET_CREDSEP_ROOT_BASE", "/var/db/fleet-cred")
    fixed = []
    for login in sorted(taken_over(paths)):
        meta = read_json(os.path.join(cbase, login, "meta.json"), None)
        if not (isinstance(meta, dict) and meta.get("login") == login):
            continue
        path = login_env_path(paths, login)
        try:
            if now() - os.lstat(path).st_mtime < settle:
                continue
        except OSError:
            continue
        kv = _env_file(path, 0)
        if not kv or "CCQUOTA_FLEET_CREDS" in kv or not kv.get("CCQUOTA_TOKEN"):
            continue
        kv["CCQUOTA_FLEET_CREDS"] = "1"
        try:
            write_login_env(paths, login, kv)
        except OSError:
            continue
        fixed.append(login)
    return fixed


def remove_login_env(paths, login):
    try:
        os.unlink(login_env_path(paths, login))
        return True
    except OSError:
        return False


def _accounts_write(paths, a):
    if not os.path.isdir(paths.state):
        os.makedirs(paths.state)
    write_json(paths.accounts, a, 0o644)


def _put_back(paths, e):
    """An attic entry back where it was, loaded again."""
    shutil.move(e["dst"], e["src"])
    try:
        os.chown(e["src"], e["uid"], e["gid"])
    except OSError:
        pass
    os.chmod(e["src"], e["mode"])
    shutil.rmtree(os.path.dirname(e["dst"]), ignore_errors=True)
    if e.get("domain"):
        launchctl_bootstrap(e["domain"], e["src"])


def account_adopt(paths, login, dry=False, rejoin=False, hub=None):
    ident = account_ident(login)
    if ident is None:
        print("fleet-node-supervisor: %s is not a login this daemon may run as" % login, file=sys.stderr)
        return 2
    if os.geteuid() != 0 and env("FLEET_NODE_TEST", "") != "1" and pod_self_uid(login) is None:
        print("fleet-node-supervisor: account adopt boots out %s's services — run it as root (sudo)" % login,
              file=sys.stderr)
        return 1
    why, _full = tenant_privileges(login)
    if why:
        print("fleet-node-supervisor: refusing to adopt %s — %s. A taken-over login is a tenant: no admin, "
              "no sudo (issue #2842); an admin keeps its own services. Take it out of the admin group / "
              "sudoers first, or leave it unmanaged" % (login, "; ".join(why)), file=sys.stderr)
        return 5
    uid, gid, home = ident
    a = accounts_read(paths)
    was = a.get(login) if (a.get(login) or {}).get("managed") else None
    if rejoin:
        # a new token first (issue #2501): a managed login is done with it, an
        # unmanaged separated one is then adopted reading the store it renewed
        rc = account_rejoin(paths, login, ident, dry=dry, hub=hub)
        if not dry:
            shared_proxy_reload(paths)
        if rc or was is not None:
            return rc
    agent = account_agent(paths, login, uid, home)
    if agent is None and was is None:
        agent = account_agent_store(login)
    if was is not None and agent is None:
        print("%s already managed since %s" % (login, iso(was.get("since"))))
        return 0
    # adopted before #2387: only the node agent left behind moves now
    svcs = [] if was is not None else account_services(paths, login, uid, home)
    if isinstance(agent, str):
        # the machine's agent could not serve it: its own stays, nothing moves
        print("fleet-node-supervisor: %s — nothing moved; fix the token (bin/fleet-hub-node.sh env --write) and adopt again"
              % agent, file=sys.stderr)
        return 1
    if agent and agent.get("path"):
        svcs.append(agent)
    if dry:
        for sv in svcs:
            print("would boot out %s/%s and move %s to the attic" % (sv["domain"], sv["label"], sv["path"]))
        if agent:
            print("would write %s (0600) with %s" % (login_env_path(paths, login), " ".join(sorted(agent["env"]))))
        print("would run %d account units as %s" % (len(account_units(paths, load_table(paths))), login))
        return 0
    Supervisor(paths, {"children": [], "tasks": []}).ensure_dirs()
    moved = []
    with attic_lock(paths):
        index = read_json(paths.attic_index, [])
        stamp = time.strftime("%Y%m%dT%H%M%SZ", time.gmtime())
        for sv in svcs:
            target = "%s/%s" % (sv["domain"], sv["label"])
            launchctl("bootout", target)
            if not launchctl_gone(target):
                # one that will not unload: every service of this login goes back
                print("fleet-node-supervisor: %s did not unload — putting %s's %d moved service(s) back"
                      % (target, login, len(moved)), file=sys.stderr)
                _undo(paths, index, moved)
                return 1
            ident_ = "%s-%s-%d" % (stamp, login, len(index) + 1)
            dst = os.path.join(paths.attic, ident_, os.path.basename(sv["path"]))
            st = os.stat(sv["path"])
            os.makedirs(os.path.dirname(dst), 0o700)
            shutil.move(sv["path"], dst)
            e = {"id": ident_, "src": sv["path"], "dst": dst, "moved": now(), "uid": st.st_uid,
                 "gid": st.st_gid, "mode": st.st_mode & 0o7777, "keep": True, "account": login,
                 "label": sv["label"], "domain": sv["domain"]}
            index.append(e)
            moved.append(e)
        # only once the old agent is out: never two agents speaking for one login
        if agent:
            try:
                write_login_env(paths, login, agent["env"])
            except OSError as ex:
                print("fleet-node-supervisor: cannot write %s (%s) — putting %s's %d moved service(s) back"
                      % (login_env_path(paths, login), ex.strerror or ex, login, len(moved)), file=sys.stderr)
                _undo(paths, index, moved)
                remove_login_env(paths, login)
                return 1
        write_json(paths.attic_index, index, 0o600)
    a[login] = {"managed": True, "since": (was or {}).get("since") or now(), "uid": uid, "home": home,
                "attic": list((was or {}).get("attic") or []) + [e["id"] for e in moved]}
    if agent:
        a[login]["login_env"] = login_env_path(paths, login)
    _accounts_write(paths, a)
    print("adopted %s: %d service(s) booted out and kept in the attic; its tasks now run under %s"
          % (login, len(moved), LABEL))
    if agent:
        print("  its node agent %s → %s (keys: %s)" % (agent["label"], login_env_path(paths, login),
                                                     " ".join(sorted(agent["env"]))))
    adopt_follow(paths, login)
    return 0


def adopt_credsep(paths, login):
    """A login just taken over is separated before its first session here
    (issue #4607): `fleet-credsep.py machine enforce --logins <it>` at once,
    not at the next credsep-enforce tick. Its verdict is printed; a login it
    could not take in stays on the task's list (and the doctor's red row) —
    the adopt itself stands. FLEET_NODE_CREDSEP_CMD replaces the command
    (selftest); under FLEET_NODE_TEST without it nothing runs."""
    seam = env("FLEET_NODE_CREDSEP_CMD", "")
    if not seam and env("FLEET_NODE_TEST", "") == "1":
        return None
    py = os.path.join(paths.runtime, "bin", "fleet-credsep.py")
    if not os.path.isfile(py):
        py = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fleet-credsep.py")
    cmd = (seam.split() if seam else ["/usr/bin/python3", "-I", py]) + ["machine", "enforce", "--logins", login]
    try:
        r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=900,
                           env=dict(os.environ, FLEET_NODE_STATE=paths.state))
    except (OSError, subprocess.TimeoutExpired) as e:
        print("credsep: %s — not separated yet (%s); the credsep-enforce task tries again" % (login, e))
        return 1
    last = [l for l in r.stdout.splitlines() if l.strip()][-1:] or ["rc %d" % r.returncode]
    print("credsep: %s — %s" % (login, last[0]))
    return r.returncode


def adopt_follow(paths, login):
    """Taken over = its install taken over too (issues #2714, #4669): the
    release's updater links the login's tools and points its ~/.claude/fleet at
    the runtime's current NOW, in this command — one link; the apply after it
    (daemons reloaded) is what takes the time.
    A machine with no release yet has nothing to follow."""
    upd = os.path.join(paths.runtime, "bin", "fleet-node-update.py")
    if env("FLEET_NODE_ADOPT_FOLLOW", "1") == "0" or not os.path.exists(upd):
        return
    try:
        r = subprocess.run(["/usr/bin/python3", "-I", upd, "follow", login], stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
                           timeout=1200 + 60)
    except (OSError, subprocess.SubprocessError) as e:
        print("  its install follows the release on the next update tick (%s)" % e)
        return
    if r.returncode == 0:
        print("  its ~/.claude/fleet → the runtime's current, the release %s (log: %s)"
              % ((runtime_sha(paths) or "?")[:12], os.path.join(paths.log, "update.log")))
    else:
        print("  its install did not move yet (%s) — the next update tick tries again"
              % ((r.stderr or r.stdout).strip().splitlines() or ["rc %d" % r.returncode])[-1][:200])


def release_install(paths, login):
    """Let go = its install its own again (issue #2774): its ~/.claude/fleet (a
    link to the runtime's current, #4669) becomes a copy of the same files, a checkout of one
    `fleet-release:` commit, so the login runs and follows on its own."""
    upd = os.path.join(paths.runtime, "bin", "fleet-node-update.py")
    if not os.path.exists(upd):
        return
    try:
        r = subprocess.run(["/usr/bin/python3", "-I", upd, "release-install", login], stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True, timeout=660)
    except (OSError, subprocess.SubprocessError) as e:
        print("  its ~/.claude/fleet still links to the runtime (%s) — by hand: sudo python3 %s release-install %s"
              % (e, upd, login))
        return
    line = ((r.stdout if r.returncode == 0 else (r.stderr or r.stdout)).strip().splitlines() or [""])[-1]
    print("  its ~/.claude/fleet: %s" % (line or "rc %d" % r.returncode))


def _undo(paths, index, moved):
    for e in reversed(moved):
        _put_back(paths, e)
        index.remove(e)
    write_json(paths.attic_index, index, 0o600)


def _zombies(pids):
    """Which of pids have ended: exited and only waiting to be reaped (stat Z) —
    the daemon reaps its own children on its tick, so a killed run reads alive
    for up to that long (issue #4044: 2–3 s of every recycle's forget) — or
    reaped between the caller's liveness read and this ps (issue #4278: ps then
    lists none and exits 1, and the old answer «no zombies» kept a gone pid
    running). A pid ps does not list ends only if kill(0) now says so too, so an
    EPERM or a ps that cannot run still reads alive. One ps."""
    if not pids or os.environ.get("FLEET_NODE_PS_CMD"):
        return set()
    try:
        out = subprocess.check_output(["ps", "-o", "pid=,stat=", "-p", ",".join(str(p) for p in pids)],
                                      stderr=subprocess.DEVNULL, universal_newlines=True)
    except subprocess.CalledProcessError as e:
        out = e.output or ""
    except Exception:
        return set()
    rows = [f for f in (l.split() for l in out.splitlines()) if len(f) == 2 and f[0].isdigit()]
    listed = set(int(f[0]) for f in rows)
    return (set(int(f[0]) for f in rows if f[1].startswith("Z"))
            | set(p for p in pids if p not in listed and not pid_alive(p)))


def _core_jobs(login):
    """The login's jobs the root core runs (issue #4164): on a seated machine
    state.json holds only the seat's stand-ins, and a stand-in killed — or one that
    lost its core — leaves its job running under the core. Each is a direct child
    of `fleet-node-core.py serve` (root's), as the login's uid, its own process
    group. Read from ps, never asked of the core: forget runs as root, and a seated
    core takes only _fleetnode. A test login shares this uid, so there only a
    process whose command names its home counts. One ps; none under the ps seam."""
    ident = account_ident(login)
    if ident is None or ident[0] == 0 or os.environ.get("FLEET_NODE_PS_CMD"):
        return []
    uid, home = ident[0], ident[2].rstrip("/") + "/"
    try:
        out = subprocess.check_output(["ps", "-axww", "-o", "pid=,ppid=,uid=,stat=,command="],
                                      stderr=subprocess.DEVNULL, universal_newlines=True)
    except Exception:
        return []
    rows = []
    for line in out.splitlines():
        f = line.split(None, 4)
        if len(f) == 5 and f[0].isdigit() and f[1].isdigit() and f[2].isdigit():
            rows.append((int(f[0]), int(f[1]), int(f[2]), f[3], f[4]))
    me = os.geteuid()
    cores = set(r[0] for r in rows if (r[2] == 0 or (r[2] == me and env("FLEET_NODE_TEST", "") == "1"))
                and re.search(r"fleet-node-core\.py serve(\s|$)", r[4]))
    return sorted(r[0] for r in rows if r[1] in cores and r[2] == uid and not r[3].startswith("Z")
                  and (uid != me or home in r[4]))


def _account_pids(paths, login):
    """The login's runs still running — a zombie has ended, whatever its reaper —
    and its jobs under the root core (#4164)."""
    st = read_json(paths.state_file, {})
    pids = sorted(set(int(x["pid"]) for kind in ("children", "tasks")
                      for name, x in (st.get(kind) or {}).items()
                      if name.startswith(login + "/") and x.get("pid") and pid_alive(x["pid"])))
    z = _zombies(pids)
    return sorted(set(p for p in pids if p not in z) | set(_core_jobs(login)))


def _account_running(paths, login):
    return bool(_account_pids(paths, login))


def _account_stop(paths, login):
    """Stop what still runs as <login> after the daemon dropped it (#3379): each
    run is its own process group (start_new_session) — TERM it, then KILL after
    FLEET_NODE_FORGET_KILL_WAIT seconds. True once nothing of it runs. On a seated
    machine that includes the jobs under the root core (#4164): stopped by root
    directly, the seat's stand-ins then end with them, and the core starts no new
    one — run-as refuses a login accounts.json no longer manages."""
    for sig, wait in ((signal.SIGTERM, env_num("FLEET_NODE_FORGET_KILL_WAIT", 5)), (signal.SIGKILL, 5)):
        pids = _account_pids(paths, login)
        if not pids:
            return True
        for pid in pids:
            for kill in (os.killpg, os.kill):
                try:
                    if kill is os.killpg and os.getpgid(pid) != pid:
                        continue
                    kill(pid, sig)
                    break
                except OSError:
                    pass
        print("fleet-node-supervisor: %s's run(s) %s did not end — sent %s"
              % (login, " ".join(map(str, pids)), "TERM" if sig == signal.SIGTERM else "KILL"), file=sys.stderr)
        end = now() + wait
        while now() < end and _account_running(paths, login):
            time.sleep(0.2)
    return not _account_running(paths, login)


def _node_agent_stale(paths):
    """The machine's node agent still runs on a logins/ it read before a change."""
    cs = (read_json(paths.state_file, {}).get("children") or {}).get("node-agent") or {}
    return bool(cs.get("pid")) and pid_alive(cs["pid"]) and cs.get("reload_sig") != dir_sig(paths.logins)


def account_release(paths, login, force=False):
    """The way back, one command: stop running as <login>, put its services back."""
    if os.geteuid() != 0 and env("FLEET_NODE_TEST", "") != "1":
        print("fleet-node-supervisor: account release loads %s's services back — run it as root (sudo)" % login,
              file=sys.stderr)
        return 1
    # a login on its way out keeps nothing in the register (#2528): move each
    # entry to the login that takes over, or rm it; --force releases anyway
    # (the daemon keeps running them as <login>)
    if not force and service_refuse_left(paths, login, "account release %s" % login):
        return SVC_LEFT_RC
    # a login no longer on this machine has nothing to come back to (#2924): its
    # old services would run for nobody — the agent's plist loaded, exiting 1
    # forever. Only its entry goes.
    if account_ident(login) is None:
        print("fleet-node-supervisor: %s is not a login on this machine — nothing put back, forgetting it"
              % login, file=sys.stderr)
        return account_forget(paths, login, force=force)
    a = accounts_read(paths)
    if not (a.get(login) or {}).get("managed"):
        print("fleet-node-supervisor: %s is not managed" % login, file=sys.stderr)
        return 1
    a[login] = dict(a[login], managed=False, released=now())
    _accounts_write(paths, a)
    # the machine's agent stops speaking for it (it restarts on logins/ changing)
    # before its own agent comes back below
    gone_env = remove_login_env(paths, login)
    # the running daemon drops the login's entries on its next pass; wait for it,
    # so the old services never run beside ours
    sv = read_json(paths.state_file, {}).get("supervisor") or {}
    if pid_alive(sv.get("pid")):
        end = now() + env_num("FLEET_NODE_RELEASE_WAIT", 20)
        while now() < end and (_account_running(paths, login) or (gone_env and _node_agent_stale(paths))):
            time.sleep(0.2)
    # its install its own again before its own services come back on it
    release_install(paths, login)
    back = 0
    with attic_lock(paths):
        index = read_json(paths.attic_index, [])
        for e in [x for x in index if x.get("account") == login and x.get("keep")]:
            if os.path.exists(e["src"]):
                print("fleet-node-supervisor: %s already exists — left the attic copy %s" % (e["src"], e["id"]),
                      file=sys.stderr)
                continue
            _put_back(paths, e)
            index.remove(e)
            back += 1
        write_json(paths.attic_index, index, 0o600)
    print("released %s: %d service(s) put back and loaded" % (login, back))
    # one machine, one hub (2026-12-04 incident): a released login is still this
    # machine's — never point it at another hub on its own
    hub = machine_hub_url(paths)
    print("%s stays on this machine's hub%s — to change hubs, move the whole machine: "
          "sudo fleet node install --join <码> --hub <url>, then account adopt %s"
          % (login, " (%s)" % hub if hub else "", login))
    return 0


def account_dev(paths, login, how=None):
    """Root's consent to a managed login's developer mode (issue #2779): with
    `dev` set on its accounts.json entry the machine updater does not put its
    ~/.claude/fleet back on <root>/current (follow_installs) — `fleet host dev on`
    run as the login asks for it, else refuses. on / off write it (root); no
    argument prints it (exit 0 = consented)."""
    a = accounts_read(paths)
    ent = a.get(login) or {}
    if how is None:
        print("%s: dev %s" % (login, "on since %s" % iso(ent["dev"]) if ent.get("dev") else "off"))
        return 0 if ent.get("dev") else 1
    if how not in ("on", "off"):
        print("fleet-node-supervisor: account dev %s on|off" % login, file=sys.stderr)
        return 2
    if os.geteuid() != 0 and env("FLEET_NODE_TEST", "") != "1":
        print("fleet-node-supervisor: account dev writes accounts.json — run it as root (sudo)", file=sys.stderr)
        return 1
    if not ent.get("managed"):
        print("fleet-node-supervisor: %s is not managed — its own install is its own (fleet host dev on needs no consent)"
              % login, file=sys.stderr)
        return 1
    ent = dict(ent)
    if how == "on":
        ent["dev"] = ent.get("dev") or now()
    else:
        ent.pop("dev", None)
    a[login] = ent
    _accounts_write(paths, a)
    print("%s: dev %s — %s" % (login, how, "the machine updater leaves its ~/.claude/fleet alone; it runs `fleet host dev on <checkout>`"
                                            if how == "on" else "the machine updater points its ~/.claude/fleet at current again"))
    return 0


def account_forget(paths, login, force=False):
    """A login on its way OUT (fleet-login-remove.sh, issue #2924): stop running
    as it and forget it — its entry leaves accounts.json, its logins/<login>.env
    goes, the daemon's tasks and children for it stop, and its services stay in
    the attic (no longer kept: the 7-day purge takes them), never loaded again.
    Idempotent: a login this daemon never took over prints so and exits 0."""
    if os.geteuid() != 0 and env("FLEET_NODE_TEST", "") != "1":
        print("fleet-node-supervisor: account forget stops %s's tasks — run it as root (sudo)" % login,
              file=sys.stderr)
        return 1
    if not force:
        service_drop_fleet(paths, login)    # its own on-demand entries never hold a login (#4273)
    if not force and service_refuse_left(paths, login, "account forget %s" % login):
        return SVC_LEFT_RC
    a = accounts_read(paths)
    had = login in a
    if had:
        del a[login]
        _accounts_write(paths, a)
    gone_env = remove_login_env(paths, login)
    sv = read_json(paths.state_file, {}).get("supervisor") or {}
    if pid_alive(sv.get("pid")):
        end = now() + env_num("FLEET_NODE_RELEASE_WAIT", 20)
        while now() < end and (_account_running(paths, login) or (gone_env and _node_agent_stale(paths))):
            time.sleep(0.2)
    # a run the daemon dropped but that will not end by itself (a git fetch hung on
    # the network, #3379), or a job the root core still runs for it with nobody
    # standing in (#4164 — with no daemon too), must not fail the removal: stop it
    if _account_running(paths, login) and not _account_stop(paths, login):
        print("fleet-node-supervisor: %s's tasks still run %ss on and did not stop on TERM/KILL: %s"
              % (login, env_num("FLEET_NODE_RELEASE_WAIT", 20), " ".join(map(str, _account_pids(paths, login)))),
              file=sys.stderr)
        return 1
    agent_dir = _agent_dir_retire(paths, login)
    left = 0
    with attic_lock(paths):
        index = read_json(paths.attic_index, [])
        for e in index:
            if e.get("account") == login and e.get("keep"):
                e.pop("keep", None)
                e["moved"] = now()      # the purge's clock starts at the forget
                left += 1
        if left:
            write_json(paths.attic_index, index, 0o600)
    if agent_dir:
        print("forgot %s: its node-program state moved to %s" % (login, agent_dir))
    if not (had or gone_env or left):
        print("forgot %s: nothing — this daemon never took it over" % login)
        return 0
    print("forgot %s: its tasks stopped, %d service(s) left in the attic (purged in %d days), not loaded"
          % (login, left, env_num("FLEET_NODE_ATTIC_DAYS", 7)))
    return 0


# --------------------------------------------------------------- status ---------
def live_daemons(paths):
    """Pids of this root's daemon main process (`<root>/…/fleet-node-supervisor.py
    run`) that launchd started (ppid 1) — one `ps`. FLEET_NODE_PS_CMD is the
    selftests' seam (a file of `pid ppid command` lines)."""
    seam = os.environ.get("FLEET_NODE_PS_CMD")
    try:
        if seam:
            with open(seam) as f:
                out = f.read()
        else:
            out = subprocess.check_output(["ps", "-axww", "-o", "pid=,ppid=,command="],
                                          stderr=subprocess.DEVNULL, universal_newlines=True)
    except Exception:
        return []
    pids, root = [], os.path.dirname(paths.runtime.rstrip("/")) + "/"
    for line in out.splitlines():
        f = line.split(None, 2)
        if len(f) == 3 and f[0].isdigit() and f[1] == "1" and root in f[2] \
                and re.search(r"fleet-node-supervisor\.py run(\s|$)", f[2]):
            pids.append(int(f[0]))
    return pids


def installed(paths):
    return os.path.exists(paths.plist) or os.path.exists(paths.state_file)


def health(paths, state):
    """(code, word): 0 ok · 1 installed but not running · 2 not installed ·
    5 WEDGED: the process is alive but its main loop stopped (issue #3086) —
    no task, no sweep, no check runs until the watchdog or a person restarts it."""
    if not installed(paths):
        return 2, "not installed"
    sv = state.get("supervisor") or {}
    stale = env_num("FLEET_NODE_HEARTBEAT_STALE", 120)
    hb = sv.get("heartbeat") or 0
    if not pid_alive(sv.get("pid")):
        # a daemon launchd restarted that never wrote state.json is not DOWN: it
        # is alive and silent (issue #3100 — mac-f read «DOWN» 78 min while
        # pid 28277 ran no task)
        live = [q for q in live_daemons(paths) if q != os.getpid()]
        if live and now() - hb > env_num("FLEET_NODE_HEARTBEAT_STALE", 120):
            return 5, ("WEDGED — pid %s alive but it never wrote a heartbeat (the last, pid %s's, %s ago): "
                       "no task, sweep or check runs (now: sudo launchctl kickstart -k system/%s; "
                       "its stack: sudo kill -USR1 %s, then %s)"
                       % (live[0], sv.get("pid") or "-", ago(hb), LABEL, live[0],
                          os.path.join(paths.log, "supervisor.log")))
        return 1, "DOWN (pid %s gone, heartbeat %s ago)" % (sv.get("pid") or "-", ago(hb))
    if now() - hb > stale:
        return 5, ("WEDGED — pid %s alive but its main loop stopped %s ago: no task, sweep or check runs "
                   "(the watchdog restarts it past FLEET_NODE_WATCHDOG_SECS; now: "
                   "sudo launchctl kickstart -k system/%s, its stack in %s)"
                   % (sv.get("pid"), ago(hb), LABEL, os.path.join(paths.log, "supervisor.log")))
    return 0, "ok"


def wedged_line(state):
    """The last restart the watchdog made, while it is recent (a day), or ""."""
    w = (state.get("supervisor") or {}).get("wedged") or {}
    if not w.get("at") or now() - w["at"] > 86400:
        return ""
    return ("watchdog    restarted it %s ago — the loop was stuck %ss in «%s» (%s time(s); stack in the log)"
            % (ago(w["at"]), w.get("stuck", "?"), w.get("phase", "?"), w.get("count", 1)))


def lanes_now(paths, state):
    """The refused lanes: read fresh where this reader may (root), else the
    daemon's last copy in state.json."""
    return lane_refusals(paths) or state.get("lanes") or {}


def core_unit(paths):
    return os.path.join(paths.daemon_dir, "com.claude-fleet.node-core.plist" if MAC else "fleet-node-core.service")


def core_reading(paths, seated=None):
    """The root core as this reader can tell (#3810): None = no core here and none
    needed · "serving" · "down" — installed (or under a seated daemon, which
    cannot do without it) but its socket is absent or refuses · "unknown" — the
    socket is there but not this reader's to try (a login's doctor), or a
    sandbox that names no socket of its own."""
    if core is None or core.off():
        return None
    if seated is None:
        seated = seat_ident() is not None
    sock = core.sock_path()
    if not seated and not os.path.exists(core_unit(paths)) and not os.path.exists(sock):
        return None
    if env("FLEET_NODE_TEST", "") == "1" and not os.environ.get("FLEET_NODE_CORE_SOCK"):
        return "unknown"
    if not os.path.exists(sock):
        return "down"
    try:
        core.connect(1.0).close()
    except OSError as e:
        return "unknown" if getattr(e, "errno", None) in (errno.EACCES, errno.EPERM) else "down"
    return "serving"


def core_down_why():
    return ("the daemon runs as %s: every child waits for it" % seat_name() if seat_ident() is not None
            else "every caller takes the old road")


def core_line(paths):
    """The root core (#3555), when this machine has one: serving or not, and its
    last alert (more refusals in a minute than it allows). None = no core here —
    the status is what it was."""
    reading = core_reading(paths)
    alert = read_json(os.path.join(paths.state, "core", "alert.json"), None)
    if reading is None and not isinstance(alert, dict):
        return None
    word = {"serving": "serving", "unknown": "socket there (not this reader's to try)"}.get(
        reading, "NOT ANSWERING — " + core_down_why())
    line = "core        %s · %s" % (word, core.sock_path() if core is not None else "-")
    if isinstance(alert, dict):
        line += " · alert %s: %s refusals in a minute (last %s)" % (iso(alert.get("at")), alert.get("count"),
                                                                  alert.get("last"))
    return line


def status_lines(paths, table, state):
    code, word = health(paths, state)
    sv = state.get("supervisor") or {}
    out = ["supervisor  %s · pid %s · up %s · heartbeat %s ago · starts %s"
           % (word, sv.get("pid") or "-", ago(sv.get("started")), ago(sv.get("heartbeat")),
              sv.get("starts") or 0)]
    if wedged_line(state):
        out.append(wedged_line(state))
    idl = state.get("idle")
    if isinstance(idl, dict) and env("FLEET_NODE_IDLE_BACKOFF", "1") != "0":
        out.append("idle  %s" % ("yes · since %s ago · clocks under %ss stretch after %ss" % (
            ago(idl.get("since")), int(env_num("FLEET_NODE_IDLE_CAP", 300)), int(env_num("FLEET_NODE_IDLE_HOLD", 120)))
            if idl.get("idle") else "no — %s" % (idl.get("why") or "?")))
    li = state.get("login_idle")
    if isinstance(li, dict) and li and env("FLEET_NODE_LOGIN_IDLE", "1") != "0":
        out.append("idle logins  %s · their tasks every %ss until a session starts" % (
            " · ".join("%s (%s)" % (l, ago(li[l])) for l in sorted(li)), int(env_num("FLEET_NODE_LOGIN_IDLE_EVERY", 300))))
    cl = core_line(paths)
    if cl:
        down = (state.get("core") or {}).get("down_since")
        out.append(cl + (" · down %s (the daemon's word)" % ago(down) if down and "NOT ANSWERING" in cl else ""))
    sup = Supervisor.__new__(Supervisor)
    sup.p = paths
    for c in table["children"]:
        cs = state.get("children", {}).get(c["name"]) or {}
        st = sup.child_status(c)
        if st == "pending":
            what = "not yet (%s)" % c.get("note", "")
        elif st == "waiting":
            what = "waiting — %s missing" % ", ".join(requires_missing(c))
        elif st == "legacy":
            what = "legacy — launchd's %s still runs it" % c.get("legacy")
        elif st == "untrusted":
            what = "REFUSED — %s is not root-owned / is writable" % sup.script_of(c["cmd"])
        elif pid_alive(cs.get("pid")):
            what = "running pid %s · up %s" % (cs["pid"], ago(cs.get("started")))
        else:
            what = "down · restart at %s" % iso(cs.get("next_start"))
        out.append("child  %-18s %s · restarts %s · last exit %s rc=%s"
                   % (c["name"], what, cs.get("restarts") or 0, iso(cs.get("last_exit")), cs.get("last_rc")))
    for tk in table["tasks"]:
        ts = state.get("tasks", {}).get(tk["name"]) or {}
        if tk.get("scope") == "account" or not tk.get("cmd"):
            out.append("task   %-18s deferred — an account task (%s)" % (tk["name"], tk.get("note", "")))
            continue
        out.append("task   %-18s last %s · %s rc=%s · %ss · runs %s"
                   % (tk["name"], iso(ts.get("last_start")), ts.get("result") or "never",
                      ts.get("rc"), ts.get("duration", "-"), ts.get("runs") or 0))
    for login, why in managed_accounts(paths).items():
        if why:
            out.append("account %-17s %s" % (login, why))
            continue
        units = account_units(paths, table)
        bad, ok, last = [], 0, 0
        for u in units:
            key = "%s/%s" % (login, u["name"])
            x = (state.get("children" if u.get("keepalive") else "tasks") or {}).get(key) or {}
            if u.get("keepalive"):
                # a session unit kept off while its login has none is as it should be (#3671)
                good = pid_alive(x.get("pid")) or x.get("status") == NO_SESSION
            else:
                good = x.get("result") == "ok" or (x.get("result") == "running" and x.get("rc") in (0, None))
                last = max(last, x.get("last_start") or 0)
            if good:
                ok += 1
            else:
                # mid-run, a task still carries its last run's rc: name that outcome, not "running"
                res = "failed" if x.get("result") == "running" and not u.get("keepalive") else x.get("result")
                bad.append("%s %s" % (u["name"], res or x.get("status") or "never"))
        out.append("account %-17s %d/%d ok · last run %s%s"
                   % (login, ok, len(units), iso(last), (" · " + ", ".join(bad)) if bad else ""))
    for r in services_summary(paths, state):
        if r["status"] == "invalid":
            out.append("service %-17s INVALID — %s (%s)" % ("%s/%s" % (r["login"], r["name"]), r["why"], r["file"]))
            continue
        if r["kind"] == "task":
            out.append("task    %-17s %s · %s · last %s %s · next %s%s"
                       % ("%s/%s" % (r["login"], r["name"]), r["status"], r["when"],
                          task_time(r.get("last_run"), r["schedule"]), r.get("last_result") or "-",
                          task_time(r.get("next_run"), r["schedule"]),
                          (" · %s" % r["last_error"]) if r["status"] in ("failed", "retrying") else ""))
            continue
        if r["status"] == "running":
            what = "running pid %s · up %s" % (r["pid"], ago(r.get("started")))
        elif r["status"] == "down":
            what = "down · restart at %s" % iso(r.get("next_start"))
        else:
            what = r["status"]
        out.append("service %-17s %s · restarts %s · last exit %s rc=%s · log %s"
                   % ("%s/%s" % (r["login"], r["name"]), what, r["restarts"], iso(r.get("last_exit")),
                      r.get("last_rc"), r["log"]))
    for login, ln in sorted(lanes_now(paths, state).items()):
        out.append("lane   %-18s 令牌失效 · 需要 relogin since %s — the hub: %s — fix: "
                   "sudo fleet-node-supervisor.py account adopt %s --rejoin" % (login, ln.get("since") or "-",
                                                                                ln.get("why") or "-", login))
    el = entry_line(paths, state)
    if el:
        out.append(el)
    cl = ci_line(paths)
    if cl:
        out.append(cl)
    sw = state.get("sweep") or {}
    for h in sw.get("handwritten") or []:
        out.append("handwritten %-12s runs as %s, not in the register — fleet service|task add, then "
                   "archive %s" % (h.get("label"), h.get("login"), h.get("path")))
    # read now, never the last sweep's word (issue #2991): one retired since reads clean
    for c in client_shell(paths, stale=sw.get("clientshell"), as_of=sw.get("last")):
        out.append("clientshell %-12s %s" % (c.get("login"), client_shell_says(c, paths)))
    for x in sw.get("extras") or []:
        out.append("extra  %-18s left in place — %s (%s)" % (x.get("label"), x.get("why"), x.get("path")))
    out.append("sweep  %-18s last %s · moved %s (total %s) · removed %s (total %s) · extra %s (left in place)%s"
               " · attic %d entries"
               % ("leftovers", iso(sw.get("last")), sw.get("moved", 0), sw.get("total_moved", 0),
                  sw.get("removed", 0), sw.get("total_removed", 0), sw.get("extra", 0),
                  " · held: %s" % sw["hold"] if sw.get("hold") else "", len(read_json(paths.attic_index, []))))
    return code, out


# --------------------------------------------------------------- ci-runner ------
# The machine's one test runner (issue #3144, EPIC #3139 C5): a GitHub Actions
# runner for the merged train only, under its own non-admin login. It is a child
# of this daemon — bin/fleet-ci-runner.py `loop` — only while <state>/ci.env
# (root 0600: a GitHub App's id + key file, or FLEET_CI_TOKEN — credentials that
# never leave the root loop's memory) exists;
# the loop yields to the sessions (memory, admission, load, heavy slots), mints one
# just-in-time runner at a time, and writes its word into <state>/ci-runner.json
# (0644, no secret), which save() copies into state.json's `ci_runner` — the node
# program's heartbeat carries it to the hub (`GET /v1/fleet/ci-runners`).
# No ci.env ⇒ no child, no key, no status line: byte for byte as before.
CI_DEFAULT_LOGIN = "fleet-ci"
CI_BOOK_STALE = 180


def ci_env_path(paths):
    return os.path.join(paths.state, "ci.env")


def ci_book_path(paths):
    return os.path.join(paths.state, "ci-runner.json")


def ci_on(paths):
    return os.path.exists(ci_env_path(paths))


def ci_child(paths):
    """The loop, as a child: started once ci.env exists, stopped when it goes,
    restarted on a new one (a new token, a new repo)."""
    return {"name": "ci-runner",
            "cmd": ["/usr/bin/python3", "-I", os.path.join(paths.runtime, "bin", "fleet-ci-runner.py"), "loop"],
            "requires": [ci_env_path(paths)], "reload": ci_env_path(paths), "note": "#3144"}


def ci_summary(paths):
    """{state, why, at, login, …} — the loop's word for state.json, or None while
    there is no ci.env. A word older than CI_BOOK_STALE is no word: `off`."""
    if not ci_on(paths):
        return None
    book = read_json(ci_book_path(paths), None)
    # a slow beat (#4359) writes its word once a beat: stale past 1.5 beats + 30 s
    beat = book.get("beat") if isinstance(book, dict) else None
    stale = max(CI_BOOK_STALE, beat * 1.5 + 30) if isinstance(beat, (int, float)) else CI_BOOK_STALE
    if not isinstance(book, dict) or now() - (book.get("at") or 0) > stale:
        return {"state": "off", "why": "the loop is not running", "at": now()}
    out = {k: book.get(k) for k in ("state", "why", "at", "since", "login", "runs", "last", "beat", "runtime", "pid")
           if book.get(k) is not None}
    out.setdefault("state", "off")
    # a loop on an older release than `current` (#4603): a switch did not restart it
    cur = runtime_sha(paths)
    if cur and re.match(r"^[0-9a-f]{40}$", str(out.get("runtime") or "")) and out["runtime"] != cur:
        out["stale"] = cur
    return out


def ci_line(paths):
    """`ci-runner …` for status, or None when there is no ci.env."""
    s = ci_summary(paths)
    if s is None:
        return None
    runs = s.get("runs") or {}
    last = s.get("last") or {}
    return "ci-runner  %s%s · login %s · runs %d (%d failed) · last %s%s" % (
        s.get("state"), (" — %s" % s["why"]) if s.get("why") else "", s.get("login") or CI_DEFAULT_LOGIN,
        runs.get("total") or 0, runs.get("failed") or 0, iso(last.get("at")),
        (" rc=%s %ss" % (last.get("rc"), last.get("secs"))) if last.get("at") else "") + (
        " · old code: pid %s loaded %s, current is %s — the daemon starts it again on current"
        % (s.get("pid") or "?", s["runtime"][:12], s["stale"][:12]) if s.get("stale") else "")


def ci_login(paths):
    """The test login, while there is a ci.env (the tenants check covers it)."""
    if not ci_on(paths):
        return None
    book = read_json(ci_book_path(paths), {}) or {}
    return book.get("login") or CI_DEFAULT_LOGIN


# --------------------------------------------------------------- entry ----------
# The address's port (issue #3070, EPIC #3067 C3): a SECOND sshd, the one fleet
# service that listens on the public internet on purpose. The system's sshd and
# every ~/.ssh/authorized_keys stay byte for byte: this one is a child of this
# daemon, `sshd -D -e -f <state>/entry/sshd_config`, with its own host key, and it
# reads ONE keys file per login, <state>/entry/keys/<login> (root 0644 in a root
# 0755 directory) — written only here, from the hub's list (`entry pull`, which
# the node program runs on an `entry_keys` push; `entry apply <file>` for a list
# in hand). So a key a session adds for itself opens nothing on it, a key the hub
# revoked is gone at the next pull and the connections it holds are cut (found by
# ExposeAuthInfo), and a keys file someone else rewrote is put back from the last
# good list on the next pass. AllowUsers is the list's logins this daemon took over
# that can do nothing an admin can (#2842) — never an admin; no such login ⇒ no
# config ⇒ no listener. The last list keeps working while the hub is away.
# Off (no FLEET_ENTRY=1 in the environment or machine.env) ⇒ nothing is written,
# nothing listens, status is byte for byte as before.
ENTRY_KEY_TYPES = ("ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384",
                   "ecdsa-sha2-nistp521", "ssh-rsa")
ENTRY_DEFAULT_PORT = 22022
ENTRY_ACCESS_GROUP = "com.apple.access_ssh"


class EntryPaths(object):
    def __init__(self, paths):
        self.dir = os.path.join(paths.state, "entry")
        self.cfg = os.path.join(self.dir, "sshd_config")
        self.hostkey = os.path.join(self.dir, "ssh_host_ed25519_key")
        # the hub's host certificate for it (T743): HostCertificate in the config
        self.hostcert = self.hostkey + "-cert.pub"
        self.keys = os.path.join(self.dir, "keys")
        self.pid = os.path.join(self.dir, "sshd.pid")
        # 0644 — versions, logins, fingerprints, never a key's text (any doctor reads it)
        self.book = os.path.join(self.dir, "state.json")
        # 0600 — the last good list, what a rewritten keys file is put back from
        self.list = os.path.join(self.dir, "list.json")
        self.lock = os.path.join(self.dir, ".lock")
        self.machine_env = os.path.join(paths.state, "machine.env")
        # the hub's revocation list and the KRL made of it (issue #3560) — 0644,
        # ids and serials, never a key
        self.revs = os.path.join(self.dir, "revocations.json")
        self.krl = os.path.join(self.dir, "revoked.krl")
        # the door-session CA (A5SQ): the hub's list names it; one public key, 0644
        self.door_ca = os.path.join(self.dir, "door-ca.pub")
        self.rev_ca = os.path.join(self.dir, "revocations-ca.pub")
        # the door's jump account (#4193): each routed login's keys, 0644 — what
        # bin/fleet-door-keys.py reads as `nobody`
        self.jump = os.path.join(self.dir, "jump-keys")


def entry_settings(paths):
    """(on, port, machine.env): FLEET_ENTRY / FLEET_ENTRY_PORT from the daemon's
    environment, else machine.env (what `fleet node install` writes — launchd hands
    the daemon no environment)."""
    me = _env_file(os.path.join(paths.state, "machine.env"), 0) or {}
    on = (os.environ.get("FLEET_ENTRY") or me.get("FLEET_ENTRY") or "") == "1"
    port = os.environ.get("FLEET_ENTRY_PORT") or me.get("FLEET_ENTRY_PORT") or ""
    port = int(port) if port.isdigit() and 0 < int(port) < 65536 else ENTRY_DEFAULT_PORT
    return on, port, me


def entry_machine_port(paths, port):
    """FLEET_ENTRY_MACHINE_PORT (T743): a second port the entry sshd also listens
    on — THIS machine's own (the router forwards a per-machine public port to
    it, while the home's 22022 follows the home), so one address is always one
    machine. The daemon's environment, else machine.env; not a port, or the
    entry port itself ⇒ None (one Port line, as before)."""
    me = _env_file(os.path.join(paths.state, "machine.env"), 0) or {}
    v = (os.environ.get("FLEET_ENTRY_MACHINE_PORT") or me.get("FLEET_ENTRY_MACHINE_PORT") or "").strip()
    if not v.isdigit() or not 0 < int(v) < 65536 or int(v) == port:
        return None
    return int(v)


def entry_sshd():
    return env("FLEET_ENTRY_SSHD", "/usr/sbin/sshd")


# -- the cluster's one door (issue #3549, EPIC #3500 C4) -------------------------
# The entry port above, in DOOR mode (FLEET_DOOR=1): the table comes from
# GET /v1/node/entry-routes (every person whose home is their own pod — their
# login, their keys, their pod's Service). The door makes no account and holds
# no key into any pod (T647, design #4181 A2 step 6): its sshd takes ONE account,
# the jump account baked into its image, and a person's key there opens one
# tunnel — to that person's own pod — where the pod's sshd does the login. The
# door's host key comes from the Secret mounted at FLEET_DOOR_SECRET (every
# replica the same door).
DOOR_SHADOW = "/etc/shadow"
DOOR_SERVICE_RE = r"^u-[a-z0-9]{4,20}$"   # render.py USER_POD_RE


def door_pull(paths):
    """The door has no node program to hear a push: it pulls its table each pass
    (a revoked key gone from the door within one pass). Quiet; root's (it reads
    machine.env) — the root daemon's pass, or the core's `entry` op (#3668)."""
    me = _env_file(os.path.join(paths.state, "machine.env"), 0) or {}
    if door_on(paths) and me.get("CCQUOTA_HUB_URL") and me.get("CCQUOTA_TOKEN"):
        with open(os.devnull, "w") as quiet:
            old = sys.stdout
            sys.stdout = quiet
            try:
                entry_pull(paths)
            finally:
                sys.stdout = old


def door_on(paths):
    me = _env_file(os.path.join(paths.state, "machine.env"), 0) or {}
    return (os.environ.get("FLEET_DOOR") or me.get("FLEET_DOOR") or "") == "1"


def door_namespace():
    ns = env("FLEET_DOOR_NAMESPACE", "fleet-workers")
    return ns if re.match(r"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$", ns) else "fleet-workers"


def door_routes(lst):
    """{login: service} of a door list: one valid Service per login, never a
    login two rows name (the hub drops those; a list that still has one routes
    neither — door-wrong-pod)."""
    return dict((l, v[0]) for l, v in door_route_rows(lst).items())


def door_route_rows(lst):
    """{login: (service, pod login)}: door_routes plus the login the door logs
    in as on the pod — the row's own name, or a person's second pod's
    `pod_login` (<login>.<repo> → <login>, issue #3562)."""
    seen, out = {}, {}
    for r in (lst or {}).get("routes") or []:
        if not isinstance(r, dict):
            continue
        login, svc = str(r.get("login") or ""), str(r.get("service") or "")
        pl = str(r.get("pod_login") or "") or login
        seen[login] = seen.get(login, 0) + 1
        if re.match(r"^[A-Za-z0-9._-]{1,64}$", login) and re.match(DOOR_SERVICE_RE, svc) \
                and re.match(r"^[A-Za-z0-9._-]{1,64}$", pl):
            out[login] = (svc, pl)
    return dict((l, v) for l, v in out.items() if seen.get(l) == 1)


# The door's jump account (claude-fleet#4193, design #4181 A2): ONE fixed account
# baked into the door image (never a useradd here), no shell, no session; a key
# of a person whose home is a pod may open one tunnel — to that person's own
# pod, port 22 — and nothing else (bin/fleet-door-keys.py writes the line). The
# login itself is the pod's sshd's, with the person's own key. The door's only
# account: always on AllowUsers, so a door whose table is empty still listens
# (its startup probe is tcp on the port, #3554) and lets nobody through.
DOOR_JUMP_USER = "fleet-jump"


def door_jump_user():
    """The jump account's name when this door has it, else "". The drill's seam
    (FLEET_NODE_TEST only) names a login of its own."""
    if env("FLEET_NODE_TEST", "") == "1" and env("FLEET_DOOR_JUMP_USER", ""):
        return env("FLEET_DOOR_JUMP_USER", "")
    try:
        pw = pwd.getpwnam(DOOR_JUMP_USER)
    except KeyError:
        return ""
    # a locked account (`!`) is refused by a `UsePAM no` sshd even with its key
    # (#4161): the image leaves `*`
    return DOOR_JUMP_USER if pw.pw_uid != 0 and door_shadow(DOOR_JUMP_USER) in ("*", None) else ""


def door_jump(paths):
    """(user, python, script) when this door can let jumps through, else None:
    the account, and the runtime's bin/fleet-door-keys.py."""
    user = door_jump_user()
    script = os.path.join(paths.runtime, "bin", "fleet-door-keys.py")
    if not user or not os.path.isfile(script):
        return None
    py = "/usr/bin/python3" if os.path.exists("/usr/bin/python3") else (sys.executable or "python3")
    return user, py, script


def door_jump_rows(lst, rows):
    """{login: (service, keys-file text, person, [fp…])} of every routed login
    with a key — whether or not it has a door account (the jump needs none)."""
    out = {}
    for login, (svc, _pl) in sorted(rows.items()):
        if login == "root":
            continue
        ent = lst["logins"].get(login) if isinstance(lst["logins"].get(login), dict) else {}
        lines, fps = [], []
        for k in ent.get("keys") or []:
            line = entry_key_line(k)
            if line is not None and line not in lines:
                lines.append(line)
                fps.append(str(k.get("fp")))
        if lines:
            out[login] = (svc, "".join(lines), str(ent.get("person") or ""), fps)
    return out


def door_jump_files(ep, want):
    """The jump keys files: exactly <want> ({login: text}), each 0644 (root's
    on the door). Returns the b64s of keys no longer there (to be cut)."""
    _entry_root_dir(ep.jump, 0o755)
    removed = set()
    try:
        present = [n for n in os.listdir(ep.jump) if not n.startswith(".")]
    except OSError:
        present = []
    for n in present:
        p = os.path.join(ep.jump, n)
        old = _entry_read(p)
        if n not in want:
            removed |= _entry_b64s(old)
            try:
                os.remove(p) if not os.path.isdir(p) or os.path.islink(p) else shutil.rmtree(p)
            except OSError:
                pass
        else:
            removed |= _entry_b64s(old) - _entry_b64s(want[n])
    for login, text in sorted(want.items()):
        p = os.path.join(ep.jump, login)
        try:
            st = os.lstat(p)
        except OSError:
            st = None
        if st is None or os.path.islink(p) or _entry_read(p) != text or st.st_mode & 0o7777 != 0o644 \
                or (os.geteuid() == 0 and (st.st_uid != 0 or st.st_gid != 0)):
            if st is not None and (os.path.islink(p) or os.path.isdir(p)):
                shutil.rmtree(p) if os.path.isdir(p) and not os.path.islink(p) else os.remove(p)
            _entry_put(p, text, 0o644)
    return removed


def door_jump_config(ep, jump):
    """The jump account's Match block — the config's last lines."""
    import shlex
    user, py, script = jump
    # the drill's seam (FLEET_NODE_TEST only): the "pods" are local sshds
    targets = env("FLEET_DOOR_TEST_TARGETS", "") if env("FLEET_NODE_TEST", "") == "1" else ""
    cmd = [py, "-I", script, ep.book, ep.jump, door_namespace(), user] + (["--targets", targets] if targets else [])
    return [
        # the jump account (#4193): a tunnel to the person's own pod, nothing else
        "Match User %s" % user,
        "AuthorizedKeysFile none",
        "AuthorizedKeysCommand %s %%u %%t %%k" % " ".join(shlex.quote(a) for a in cmd),
        # nobody on the door (root's sshd); a drill's non-root sshd cannot change user
        "AuthorizedKeysCommandUser %s" % ("nobody" if os.geteuid() == 0 else pwd.getpwuid(os.geteuid()).pw_name),
        "DisableForwarding no",
        "AllowTcpForwarding local",
        "AllowStreamLocalForwarding no",
        "AllowAgentForwarding no",
        "X11Forwarding no",
        "PermitListen none",
        "PermitTTY no",
        "PermitTunnel no",
        "ForceCommand /usr/bin/false",
    ]


def door_shadow(login):
    """The second field of <login>'s shadow line, None when there is none."""
    try:
        with open(DOOR_SHADOW) as f:
            for line in f:
                parts = line.rstrip("\n").split(":")
                if parts[0] == login and len(parts) > 1:
                    return parts[1]
    except OSError:
        return None
    return None


def door_hostkey(ep):
    """The Secret's host key into the door's own file (root 0600, every replica
    the same host). "" or why."""
    src = env("FLEET_DOOR_SECRET", "/run/fleet-door")
    text = _entry_read(os.path.join(src, "host_ed25519_key"))
    if not text:
        return "the door's Secret has no host_ed25519_key (%s)" % src
    if _entry_read(ep.hostkey) != text:
        _entry_put(ep.hostkey, text, 0o600)
    if os.geteuid() == 0:
        os.chown(ep.hostkey, 0, 0)
    if os.stat(ep.hostkey).st_mode & 0o7777 != 0o600:
        os.chmod(ep.hostkey, 0o600)
    pub = subprocess.run(["ssh-keygen", "-y", "-f", ep.hostkey], stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, universal_newlines=True)
    if pub.returncode == 0 and _entry_read(ep.hostkey + ".pub") != pub.stdout:
        _entry_put(ep.hostkey + ".pub", pub.stdout, 0o644)
    return ""


def door_server(paths):
    """Which program is the door's listener: "ccquota" — `ccquota door`, the one
    address routed by username (A5SQ) that also carries the pods' jump — when
    FLEET_DOOR_SERVER=ccquota (environment or machine.env) and the runtime has
    its ccquota; else "openssh", byte for byte as before. Never on a home."""
    if paths is None or not door_on(paths):
        return "openssh"
    me = _env_file(os.path.join(paths.state, "machine.env"), 0) or {}
    want = os.environ.get("FLEET_DOOR_SERVER") or me.get("FLEET_DOOR_SERVER") or ""
    if want == "ccquota" and os.access(door_ccquota(paths), os.X_OK):
        return "ccquota"
    return "openssh"


def door_ccquota(paths):
    return env("FLEET_DOOR_CCQUOTA", os.path.join(paths.runtime, "bin", "ccquota"))


def entry_child(paths):
    """The listener, as a child: started once its config exists, stopped when the
    config goes (no login has its home here), and told SIGHUP — sshd re-execs on
    the new file, its live connections untouched — whenever the config changes.
    On a door with FLEET_DOOR_SERVER=ccquota the listener is `ccquota door` (A5SQ):
    it reads its own book from the hub, so a new config needs no signal."""
    ep = EntryPaths(paths)
    if door_server(paths) == "ccquota":
        _on, port, _me = entry_settings(paths)
        return {"name": "entry", "cmd": [door_ccquota(paths), "door", "--listen", ":%d" % port,
                                         "--host-key", ep.hostkey, "--env", os.path.join(paths.state, "machine.env"),
                                         "--namespace", door_namespace(),
                                         "--audit", os.path.join(paths.log, "door-audit.ndjson")],
                "requires": [ep.cfg, ep.hostkey], "note": "A5SQ · #3549"}
    return {"name": "entry", "cmd": [entry_sshd(), "-D", "-e", "-f", ep.cfg],
            "requires": [ep.cfg], "reload": ep.cfg, "reload_signal": "HUP",
            "note": "#3070"}


def _entry_put(path, text, mode):
    d = os.path.dirname(path)
    tmp = os.path.join(d, ".%s.%d" % (os.path.basename(path), os.getpid()))
    with open(tmp, "w") as f:
        f.write(text)
    os.chmod(tmp, mode)
    os.rename(tmp, path)


def _entry_read(path):
    try:
        with open(path) as f:
            return f.read()
    except (IOError, OSError):
        return None


def _entry_root_dir(d, mode):
    if not os.path.isdir(d):
        os.makedirs(d)
    if os.geteuid() == 0:
        st = os.lstat(d)
        if st.st_uid != 0 or st.st_gid != 0:
            os.chown(d, 0, 0)
    if os.stat(d).st_mode & 0o7777 != mode:
        os.chmod(d, mode)


def _entry_state_dir(d):
    """The state dir under AuthorizedKeysFile: made 0755 when missing; one that is
    there loses its group / other write. sshd's `StrictModes yes` refuses every key
    under a group- or world-writable directory — an emptyDir here is 0777 (seen at
    the door, #4161: `bad ownership or modes for directory /var/db/fleet-node`,
    0 Accepted). A sticky dir (/tmp) is left."""
    if not os.path.isdir(d):
        _entry_root_dir(d, 0o755)
        return
    mode = os.stat(d).st_mode & 0o7777
    if mode & 0o022 and not mode & stat.S_ISVTX:
        os.chmod(d, mode & ~0o022)


def entry_door_ca(lst):
    """The door-session CA's public key from the hub's list (A5SQ) as one
    `ssh-ed25519 <b64>` line, else "" — any other shape is not trusted."""
    v = str((lst or {}).get("door_ca") or "").strip() if isinstance(lst, dict) else ""
    parts = v.split()
    if len(parts) != 2 or entry_key_line({"type": parts[0], "b64": parts[1], "fp": "door-ca"}) is None \
            or parts[0] != "ssh-ed25519":
        return ""
    return "%s %s\n" % (parts[0], parts[1])


def entry_door_ca_file(ep, lst):
    """Converge ep.door_ca to the list's (root 0644), or remove it."""
    want = entry_door_ca(lst)
    if not want:
        try:
            os.remove(ep.door_ca)
        except OSError:
            pass
        return
    try:
        st = os.lstat(ep.door_ca)
    except OSError:
        st = None
    if st is None or os.path.islink(ep.door_ca) or _entry_read(ep.door_ca) != want or st.st_mode & 0o7777 != 0o644 \
            or (os.geteuid() == 0 and (st.st_uid != 0 or st.st_gid != 0)):
        if st is not None and (os.path.islink(ep.door_ca) or os.path.isdir(ep.door_ca)):
            shutil.rmtree(ep.door_ca) if os.path.isdir(ep.door_ca) and not os.path.islink(ep.door_ca) else os.remove(ep.door_ca)
        _entry_put(ep.door_ca, want, 0o644)


def entry_key_line(k):
    """One key of the hub's list as its keys-file line `<type> <b64> fleet:<fp>`,
    or None when it is not a plain public key of a kind the entry takes. A plain
    line — no `restrict`, no `command=` (共同约定 3): the phone's key and the
    computer's open the same login."""
    if not isinstance(k, dict):
        return None
    t, b, fp = str(k.get("type") or ""), str(k.get("b64") or ""), str(k.get("fp") or "")
    if t not in ENTRY_KEY_TYPES or not re.match(r"^[A-Za-z0-9+/]{16,16384}={0,2}$", b) \
            or not re.match(r"^[A-Za-z0-9+/=:_.-]{1,128}$", fp):
        return None
    try:
        import base64
        raw = base64.b64decode(b)
        n = int.from_bytes(raw[:4], "big")
        if raw[4:4 + n].decode("ascii") != t:
            return None
    except Exception:
        return None
    return "%s %s fleet:%s\n" % (t, b, fp)


def entry_eligible(paths, logins):
    """{login: None (on the entry) | why not}. Only a login this daemon took over,
    that exists, and that holds nothing only an admin may (#2842) — never root,
    never an admin, whatever the list says."""
    tenants = set(tenant_logins(paths))
    out = {}
    for login in logins:
        if login == "root" or not re.match(r"^[A-Za-z0-9._-]{1,64}$", login):
            out[login] = "not a login the entry takes"
        elif login not in tenants:
            out[login] = "not taken over by this machine's daemon (account adopt)"
        elif account_ident(login) is None:
            out[login] = "no such login here"
        else:
            bad = tenant_privileges(login)[0]
            out[login] = ("an admin login never goes on the entry (%s)" % "; ".join(bad)) if bad else None
    return out


ENTRY_SFTP_SERVERS = ("/usr/libexec/sftp-server", "/usr/lib/openssh/sftp-server",
                      "/usr/libexec/openssh/sftp-server", "/usr/lib/ssh/sftp-server")


def entry_dispatch(paths):
    """The ForceCommand (issue #3071, 共同约定 4): the runtime's bin/fleet-entry.sh
    through the `current` link, so a release switch moves it — only once the
    runtime carries it (before that: a plain login, as #3070 shipped)."""
    script = os.path.join(paths.runtime, "bin", "fleet-entry.sh")
    return script if os.path.isfile(script) else None


def entry_config(ep, port, allow, paths=None):
    """共同约定 2, line for line — and 4: the ForceCommand that dispatches (a
    command runs as on port 22; none on a terminal is the 看台) — and C9's
    forwarding to this machine only (issue #3075)."""
    import shlex
    disp = entry_dispatch(paths) if paths is not None else None
    sftp = next((s for s in ENTRY_SFTP_SERVERS if os.access(s, os.X_OK)), None)
    mport = entry_machine_port(paths, port) if paths is not None else None
    extra = []
    door = paths is not None and door_on(paths)
    # the drill's seam (FLEET_NODE_TEST only) — ONE SetEnv line: sshd keeps only the first
    more = env("FLEET_ENTRY_TEST_SETENV", "") if env("FLEET_NODE_TEST", "") == "1" else ""
    if door:
        # the door (#3549): the pod is where everything runs — the jump account is
        # the door's one road (T647); a door without it lets nobody in (no config)
        jump = door_jump(paths)
        if not jump:
            return None
        return "".join(l + "\n" for l in [
            "# claude-fleet door (issue #3549) — written by fleet-node-supervisor.py; every",
            "# change passes `sshd -t` first. One account, the jump: a key opens a tunnel to its owner's pod.",
            "Port %d" % port,
            "HostKey %s" % ep.hostkey,
            "PidFile %s" % ep.pid,
            "AllowUsers %s" % jump[0],
            "AuthenticationMethods publickey",
            "PubkeyAuthentication yes",
            "PasswordAuthentication no",
            "KbdInteractiveAuthentication no",
            "PermitRootLogin no",
            "AuthorizedKeysFile none",
            "AuthorizedPrincipalsFile none",
            "TrustedUserCAKeys none",
        ] + (
            # the hub's revocation list (#3560) holds at the door as at any entry
            ["RevokedKeys %s" % ep.krl] if os.path.isfile(ep.krl) else []
        ) + [
            "HostbasedAuthentication no",
            "StrictModes yes",
            "UsePAM no",
            "PermitUserRC no",
            "PermitUserEnvironment no",
            # nothing runs on the door: no session, no environment, no forward but the jump's
            "DisableForwarding yes",
            "PermitTunnel no",
            "GatewayPorts no",
            "MaxAuthTries 3",
            "LoginGraceTime 20",
            "MaxStartups 10:30:60",
            "LogLevel VERBOSE",
            "ForceCommand /usr/bin/false",
        ] + door_jump_config(ep, jump))
    if disp:
        # the book (0644) names each key the hub registered — the 看台's device; the
        # drill's seam (FLEET_NODE_TEST only) adds its 看台 stand-in and conf dir.
        # ONE SetEnv line: sshd keeps only the first.
        more = env("FLEET_ENTRY_TEST_SETENV", "") if env("FLEET_NODE_TEST", "") == "1" else ""
        extra += ["ForceCommand /bin/bash %s" % shlex.quote(disp),
                  "SetEnv FLEET_ENTRY_BOOK=%s%s" % (ep.book, (" " + more) if more else "")]
    return "".join(l + "\n" for l in [
        "# claude-fleet entry port (issue #3070) — written by fleet-node-supervisor.py; every",
        "# change passes `sshd -t` first. The system's sshd and ~/.ssh/authorized_keys are not read.",
        "Port %d" % port,
    ] + (["Port %d" % mport] if mport else []) + [
        "HostKey %s" % ep.hostkey,
    ] + _entry_hostcert_lines(ep) + [
        "PidFile %s" % ep.pid,
        "AllowUsers %s" % " ".join(sorted(allow)),
        "AuthenticationMethods publickey",
        "PubkeyAuthentication yes",
        "PasswordAuthentication no",
        "KbdInteractiveAuthentication no",
        "PermitRootLogin no",
        "AuthorizedKeysFile %s/%%u" % ep.keys,
        # a door-session certificate (A5SQ): only the door-session CA, only with the
        # login's own name as its principal (AuthorizedPrincipalsFile none), only
        # from loopback (the certificate's source-address — the hub's relay)
        "AuthorizedPrincipalsFile none",
        "TrustedUserCAKeys %s" % (ep.door_ca if os.path.isfile(ep.door_ca) else "none"),
    ] + (
        # the door's sessions all arrive from loopback (the home's agent): one failed
        # login there must not lock every person's next one out of this home
        ["PerSourcePenaltyExemptList 127.0.0.1/32,::1/128"] if os.path.isfile(ep.door_ca) else []
    ) + (
        # the hub's revocation list as a KRL (issue #3560): sshd reads it on every
        # authentication, so a new list needs no restart. Only once it exists — a
        # RevokedKeys file sshd cannot read refuses every key.
        ["RevokedKeys %s" % ep.krl] if os.path.isfile(ep.krl) else []
    ) + [
        "HostbasedAuthentication no",
        "StrictModes yes",
        "UsePAM no",
        "PermitUserRC no",
        "PermitUserEnvironment no",
        "ExposeAuthInfo yes",
        # the client's own locale, as the system sshd takes it (issue #3196): without
        # it a phone arrives in the C locale and the 看台's tmux draws Chinese as `_`
        "AcceptEnv LANG LC_*",
        # forwarding only to THIS machine (issue #3075): `fleet open`'s -L and the thin
        # client pass; another address, -R, a unix socket, the agent, X11, a tunnel do not
        "AllowTcpForwarding local",
        "PermitOpen localhost:* 127.0.0.1:* [::1]:*",
        "AllowStreamLocalForwarding no",
        "AllowAgentForwarding no",
        "X11Forwarding no",
        "PermitTunnel no",
        "GatewayPorts no",
        "MaxAuthTries 3",
        "LoginGraceTime 20",
        "MaxStartups 10:30:60",
        "LogLevel VERBOSE",
        # under a ForceCommand sftp arrives as SSH_ORIGINAL_COMMAND: a real server
        # the login's shell can run (internal-sftp is sshd's own — fleet-entry.sh finds one)
        "Subsystem sftp %s" % (sftp if disp and sftp else "internal-sftp"),
    ] + extra)


def _entry_sshd_check(text, ep):
    """(ok, why, missing): `sshd -t` on <text>, then `sshd -T` must show
    PerSourcePenalties (OpenSSH ≥ 9.8) — an older sshd is not started at all."""
    tmp = os.path.join(ep.dir, ".sshd_config.check.%d" % os.getpid())
    try:
        _entry_put(tmp, text, 0o644)
        r = subprocess.run([entry_sshd(), "-t", "-f", tmp], stdout=subprocess.PIPE,
                           stderr=subprocess.STDOUT, universal_newlines=True, timeout=30)
        if r.returncode != 0:
            return False, "sshd -t: %s" % (r.stdout.strip().splitlines() or ["rc=%d" % r.returncode])[-1], []
        r = subprocess.run([entry_sshd(), "-T", "-f", tmp, "-C", "user=nobody,host=localhost,addr=127.0.0.1"],
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True, timeout=30)
        eff = dict((l.split(None, 1) + [""])[:2] for l in r.stdout.splitlines() if l.strip())
        missing = []
        if eff.get("persourcepenalties", "no").strip() in ("", "no"):
            missing.append("PerSourcePenalties (OpenSSH 9.8+)")
        for k, want in (("passwordauthentication", "no"), ("kbdinteractiveauthentication", "no"),
                        ("permitrootlogin", "no"), ("authenticationmethods", "publickey")):
            if r.returncode == 0 and eff.get(k, "").strip() != want:
                return False, "sshd -T: %s is %r, not %s" % (k, eff.get(k), want), []
        if r.returncode != 0:
            return False, "sshd -T: %s" % (r.stdout.strip().splitlines() or ["rc=%d" % r.returncode])[-1], []
        return not missing, "", missing
    except (OSError, subprocess.SubprocessError) as e:
        return False, "sshd: %s" % e, []
    finally:
        try:
            os.remove(tmp)
        except OSError:
            pass


def _entry_hostkey(ep):
    """The entry's host key is made ONCE and kept for the machine's life (T743):
    every client pinned it, so a new one is 「REMOTE HOST IDENTIFICATION HAS
    CHANGED」 on every phone. A present private key is never replaced — a lost
    .pub is derived back from it; one that will not read is an error, not a new
    key. Only a missing private key makes one."""
    keygen = env("FLEET_ENTRY_KEYGEN", "/usr/bin/ssh-keygen")
    pub = ep.hostkey + ".pub"
    if os.path.exists(ep.hostkey):
        if os.path.exists(pub):
            return ""
        r = subprocess.run([keygen, "-y", "-f", ep.hostkey], stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, universal_newlines=True, timeout=60)
        if r.returncode != 0 or not r.stdout.strip():
            return "ssh-keygen -y (the host key is kept, not replaced): %s" % r.stderr.strip()
        line = r.stdout.strip().split()
        _entry_put(pub, " ".join(line[:2] + ["fleet-entry"]) + "\n", 0o644)
        return ""
    try:
        os.remove(pub)
    except OSError:
        pass
    r = subprocess.run([keygen, "-q", "-t", "ed25519", "-N", "",
                        "-C", "fleet-entry", "-f", ep.hostkey],
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True, timeout=60)
    return "" if r.returncode == 0 else "ssh-keygen: %s" % r.stdout.strip()


ENTRY_HOSTCERT_KEEP = 7 * 86400   # a certificate with less left is replaced by the hub's newer one


def _entry_cert_facts(path):
    """(fingerprint of the key it certifies, valid-until epoch) of a HOST
    certificate file, None when it is not one (ssh-keygen -L)."""
    try:
        r = subprocess.run([env("FLEET_ENTRY_KEYGEN", "/usr/bin/ssh-keygen"), "-L", "-f", path],
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, universal_newlines=True, timeout=30)
    except (OSError, subprocess.SubprocessError):
        return None
    if r.returncode != 0:
        return None
    typ = fp = until = None
    for line in r.stdout.splitlines():
        line = line.strip()
        if line.startswith("Type:"):
            typ = line
        elif line.startswith("Public key:"):
            fp = line.split()[-1]
        elif line.startswith("Valid:"):
            w = line.split()
            if "to" in w and w.index("to") + 1 < len(w):
                try:
                    until = time.mktime(time.strptime(w[w.index("to") + 1], "%Y-%m-%dT%H:%M:%S"))
                except ValueError:
                    until = None
    if not typ or "host certificate" not in typ or not fp or until is None:
        return None
    return fp, until


def _entry_hostcert(ep):
    """The hub's host certificate for the entry key (T743), from the last reach
    answer (reach.json's verdict.host_cert): one already here for this key with
    a week left is kept; else the hub's, when it is a host certificate of THIS
    key not yet expired; else none (a stale or foreign one is taken away).
    Returns True when the file changed."""
    pub = _entry_read(ep.hostkey + ".pub") or ""
    r = subprocess.run([env("FLEET_ENTRY_KEYGEN", "/usr/bin/ssh-keygen"), "-l", "-f", ep.hostkey + ".pub"],
                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, universal_newlines=True, timeout=30) \
        if pub else None
    mine = r.stdout.split()[1] if r is not None and r.returncode == 0 and len(r.stdout.split()) > 1 else ""
    t = now()
    have = _entry_cert_facts(ep.hostcert) if os.path.exists(ep.hostcert) else None
    if have and mine and have[0] == mine and have[1] - t > ENTRY_HOSTCERT_KEEP:
        return False
    rep = read_json(os.path.join(ep.dir, "reach.json"), {}) or {}
    line = ((rep.get("verdict") or {}).get("host_cert") or "").strip()
    if line and "\n" not in line and mine:
        tmp = ep.hostcert + ".new"
        _entry_put(tmp, line + "\n", 0o644)
        got = _entry_cert_facts(tmp)
        if got and got[0] == mine and got[1] > t and (not have or got[1] > have[1] or have[0] != mine):
            if _entry_read(ep.hostcert) != line + "\n":
                os.replace(tmp, ep.hostcert)
                return True
        try:
            os.remove(tmp)
        except OSError:
            pass
    if have and (have[0] != mine or have[1] <= t):
        try:
            os.remove(ep.hostcert)
        except OSError:
            pass
        return True
    return False


def _entry_hostcert_lines(ep):
    """HostCertificate for the entry sshd while a certificate is here, with its
    digest in a comment: a new certificate changes the config, so sshd is told
    (the child's reload is the config's)."""
    import hashlib
    text = _entry_read(ep.hostcert)
    if not text:
        return []
    return ["HostCertificate %s" % ep.hostcert,
            "# host certificate %s" % hashlib.sha256(text.encode("utf-8")).hexdigest()[:16]]


def _entry_b64s(text):
    out = set()
    for line in (text or "").splitlines():
        f = line.split()
        if len(f) >= 2 and f[0] in ENTRY_KEY_TYPES:
            out.add(f[1])
    return out


def _entry_procs():
    """{pid: (ppid, command)} — one `ps`."""
    try:
        out = subprocess.check_output(["ps", "-axo", "pid=,ppid=,command="], stderr=subprocess.DEVNULL,
                                      universal_newlines=True)
    except Exception:
        return {}
    procs = {}
    for line in out.splitlines():
        f = line.split(None, 2)
        if len(f) >= 2 and f[0].isdigit() and f[1].isdigit():
            procs[int(f[0])] = (int(f[1]), f[2] if len(f) > 2 else "")
    return procs


def _entry_auth_file(pid):
    """The $SSH_USER_AUTH a process carries (ExposeAuthInfo), or None."""
    try:
        with open("/proc/%d/environ" % pid, "rb") as f:
            for kv in f.read().split(b"\0"):
                if kv.startswith(b"SSH_USER_AUTH="):
                    return kv[len(b"SSH_USER_AUTH="):].decode("utf-8", "replace")
        return None
    except (IOError, OSError):
        pass
    try:
        out = subprocess.check_output(["ps", "-wwE", "-o", "command=", "-p", str(pid)],
                                      stderr=subprocess.DEVNULL, universal_newlines=True)
    except Exception:
        return None
    m = re.search(r"(?:^|\s)SSH_USER_AUTH=(\S+)", out)
    return m.group(1) if m else None


def _entry_fp(b64):
    import base64
    import hashlib
    try:
        return "SHA256:" + base64.b64encode(hashlib.sha256(base64.b64decode(b64)).digest()).decode().rstrip("=")
    except Exception:
        return ""


def _entry_logged(logdir, fps):
    """{(addr, port): fp} for every login the entry sshd logged (LogLevel VERBOSE:
    `Accepted publickey for <login> from <addr> port <port> ssh2: <TYPE> <fp>`)
    with one of <fps> — its log is this daemon's child log, entry.log."""
    out = {}
    pat = re.compile(r"Accepted publickey for \S+ from (\S+) port (\d+) ssh2: \S+ (SHA256:\S+)")
    for f in (os.path.join(logdir, "entry.log.1"), os.path.join(logdir, "entry.log")):
        for line in (_entry_read(f) or "").splitlines():
            m = pat.search(line)
            if m and m.group(3) in fps:
                out[(m.group(1), m.group(2))] = m.group(3)
    return out


def _entry_peers(pid):
    """The (addr, port) peers of <pid>'s established TCP sockets (lsof), or set()."""
    try:
        lsof = env("FLEET_ENTRY_LSOF", "/usr/sbin/lsof" if os.path.exists("/usr/sbin/lsof") else "/usr/bin/lsof")
        out = subprocess.check_output([lsof, "-nP", "-a", "-p", str(pid),
                                       "-iTCP", "-sTCP:ESTABLISHED", "-Fn"],
                                      stderr=subprocess.DEVNULL, universal_newlines=True, timeout=10)
    except Exception:
        return set()
    peers = set()
    for line in out.splitlines():
        if line.startswith("n") and "->" in line:
            addr, _, port = line.split("->", 1)[1].rpartition(":")
            peers.add((addr.strip("[]"), port))
    return peers


def entry_cut(ep, b64s, logdir=None):
    """Close every live entry connection that logged in with one of <b64s> — its
    per-connection sshd under the listener, found by the key in the file
    $SSH_USER_AUTH names (ExposeAuthInfo; /proc on Linux), else — macOS shows no
    process's environment — by its peer port in the listener's own log line for
    that key's fingerprint. The tmux session it watched stays."""
    if not b64s:
        return []
    fps = set(f for f in (_entry_fp(b) for b in b64s) if f)
    logged = _entry_logged(logdir, fps) if logdir else {}
    procs = _entry_procs()
    mark = "-f " + ep.cfg
    listeners = [p for p, (pp, cmd) in procs.items()
                 if mark in cmd and not (pp in procs and mark in procs[pp][1])]
    kids = {}
    for p, (pp, _c) in procs.items():
        kids.setdefault(pp, []).append(p)
    cut = []
    for lst in listeners:
        for conn in kids.get(lst, []):
            todo, seen, hit = [conn], set(), False
            while todo and not hit:
                q = todo.pop()
                if q in seen:
                    continue
                seen.add(q)
                af = _entry_auth_file(q)
                if af:
                    used = _entry_b64s("\n".join(l.split(None, 1)[1] if " " in l else l
                                                  for l in (_entry_read(af) or "").splitlines()))
                    hit = bool(used & b64s)
                todo.extend(kids.get(q, []))
            if not hit and logged:
                hit = bool(_entry_peers(conn) & set(logged))
            if hit:
                try:
                    os.kill(conn, signal.SIGTERM)
                    cut.append(conn)
                except OSError:
                    pass
    return cut


def _entry_dsedit(*args):
    tool = env("FLEET_ENTRY_DSEDITGROUP", "/usr/sbin/dseditgroup" if sys.platform == "darwin" else "")
    if not tool:
        return None
    try:
        return subprocess.run([tool] + list(args), stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              universal_newlines=True, timeout=30)
    except (OSError, subprocess.SubprocessError):
        return None


def entry_access_ssh(allow, added):
    """macOS «allow access for: only these users» (com.apple.access_ssh) shuts any
    sshd to a login outside the group: while the group exists, each entry login
    joins it — only added, and booked, so only the ones the entry added leave it
    when they leave the entry. Returns the new book."""
    added = set(added or [])
    r = _entry_dsedit("-o", "read", ENTRY_ACCESS_GROUP)
    if r is None or r.returncode != 0:
        return sorted(added & set(allow)) if r is None else []
    for login in sorted(set(allow) - added):
        c = _entry_dsedit("-o", "checkmember", "-m", login, ENTRY_ACCESS_GROUP)
        if c is not None and c.returncode == 0:
            continue                       # a member already — the person's, not ours
        e = _entry_dsedit("-o", "edit", "-a", login, "-t", "user", ENTRY_ACCESS_GROUP)
        if e is not None and e.returncode == 0:
            added.add(login)
    for login in sorted(added - set(allow)):
        e = _entry_dsedit("-o", "edit", "-d", login, "-t", "user", ENTRY_ACCESS_GROUP)
        if e is not None and e.returncode == 0:
            added.discard(login)
    return sorted(added)


def entry_converge(paths, lst=None, force=False):
    """One pass: dirs + host key, the keys files from <lst> (else the last good
    list) — a file someone else rewrote is put back —, AllowUsers, the config
    through `sshd -t`, com.apple.access_ssh, and the cut of every connection a
    removed key holds. Writes the book; returns it. Off ⇒ nothing (None)."""
    on, port, _me = entry_settings(paths)
    if not on:
        return None
    ep = EntryPaths(paths)
    _entry_state_dir(paths.state)
    _entry_root_dir(ep.dir, 0o755)
    _entry_root_dir(ep.keys, 0o755)
    lk = os.open(ep.lock, os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(lk, fcntl.LOCK_EX)
        return _entry_converge(paths, ep, port, lst, force)
    finally:
        os.close(lk)


def _entry_converge(paths, ep, port, lst, force):
    book = read_json(ep.book, {}) or {}
    t = now()
    book.update(on=True, port=port, checked_at=t)
    given = lst is not None
    if given:
        if not isinstance(lst, dict) or not isinstance(lst.get("logins"), dict) \
                or not isinstance(lst.get("version"), int):
            book["error"] = "the list is not {version, logins:{…}} — kept the last one"
            write_json(ep.book, book)
            return book
        if lst["version"] < (book.get("version") or 0) and not force:
            book["error"] = "list v%d is older than v%d held here — kept" % (lst["version"], book.get("version") or 0)
            write_json(ep.book, book)
            return book
        _entry_put(ep.list, json.dumps(lst, sort_keys=True), 0o600)
        book["applied_at"] = t
    else:
        lst = read_json(ep.list, None)
        if not isinstance(lst, dict) or not isinstance(lst.get("logins"), dict):
            lst = {"version": 0, "logins": {}}
    book["error"] = ""
    door = door_on(paths)
    why = door_hostkey(ep) if door else _entry_hostkey(ep)
    if why:
        book["error"] = why
        write_json(ep.book, book)
        return book
    if not door:
        _entry_hostcert(ep)
    rows = door_route_rows(lst) if door else {}
    # the door-session CA (A5SQ): a home's only — the door itself trusts no CA
    entry_door_ca_file(ep, {} if door else lst)
    # the door's logins are its jump rows (below): no account, no keys/<login> of its own
    verdict = {} if door else entry_eligible(paths, sorted(lst["logins"]))
    want, logins_book, skipped = {}, {}, 0
    for login in ([] if door else sorted(lst["logins"])):
        ent = lst["logins"][login] if isinstance(lst["logins"][login], dict) else {}
        if verdict.get(login):
            continue
        lines, fps, names = [], [], {}
        for k in ent.get("keys") or []:
            line = entry_key_line(k)
            if line is None:
                skipped += 1
                continue
            if line not in lines:
                lines.append(line)
                fps.append(str(k.get("fp")))
                # the person's label for it (the 看台's device, #3071) — never a key's text
                nm = re.sub(r"[\x00-\x1f\x7f]", "", str(k.get("name") or ""))[:64].strip()
                if nm:
                    names[str(k.get("fp"))] = nm
        if not lines:
            continue
        want[login] = "".join(lines)
        logins_book[login] = {"person": str(ent.get("person") or ""), "fps": fps, "keys": len(lines)}
        if names:
            logins_book[login]["names"] = names
    # the keys files: exactly <want>, each root 0644; what was there and is not
    # wanted any more is a removed key — its connections are cut below (at the
    # door <want> is empty: an older door's per-login files go, T647)
    removed, healed = set(), []
    try:
        present = [n for n in os.listdir(ep.keys) if not n.startswith(".")]
    except OSError:
        present = []
    for n in present:
        p = os.path.join(ep.keys, n)
        old = _entry_read(p)
        if n not in want:
            removed |= _entry_b64s(old)
            try:
                os.remove(p) if not os.path.isdir(p) or os.path.islink(p) else shutil.rmtree(p)
            except OSError:
                pass
            continue
        st = os.lstat(p)
        bad_owner = os.geteuid() == 0 and (st.st_uid != 0 or st.st_gid != 0)
        if old != want[n] or os.path.islink(p) or bad_owner or st.st_mode & 0o7777 != 0o644:
            removed |= _entry_b64s(old) - _entry_b64s(want[n])
            if not given and old is not None:
                healed.append(n)
    for login, text in sorted(want.items()):
        p = os.path.join(ep.keys, login)
        st = None
        try:
            st = os.lstat(p)
        except OSError:
            pass
        if st is None or _entry_read(p) != text or os.path.islink(p) or st.st_mode & 0o7777 != 0o644 \
                or (os.geteuid() == 0 and (st.st_uid != 0 or st.st_gid != 0)):
            if st is not None and os.path.islink(p):
                os.remove(p)
            _entry_put(p, text, 0o644)
    allow = sorted(want)
    if door:
        # the jump account (#4193): every routed login's keys. It is the door's one
        # account and always on AllowUsers — the config stays when the table is
        # empty (issue #3554: the door's probe is tcp on the port), letting nobody through
        jump = door_jump(paths)
        jrows = door_jump_rows(lst, rows)
        removed |= door_jump_files(ep, dict((l, v[1]) for l, v in jrows.items()))
        book["jump"] = dict((l, {"service": v[0], "person": v[2], "fps": v[3]}) for l, v in jrows.items())
        book["jump_user"] = jump[0] if jump else ""
        allow = [jump[0]] if jump else []
        if not jump:
            book["error"] = "not started — the door has no jump account (%s) or no bin/fleet-door-keys.py" % DOOR_JUMP_USER
    book["missing"], book["refused"] = [], dict((l, w) for l, w in verdict.items() if w)
    if not allow:
        for f in (ep.cfg,):
            try:
                os.remove(f)
            except OSError:
                pass
    else:
        text = entry_config(ep, port, allow, paths)
        if text is None:
            try:
                os.remove(ep.cfg)
            except OSError:
                pass
            book["error"] = "not started — the door has no jump account"
        elif _entry_read(ep.cfg) != text:
            ok, why, missing = _entry_sshd_check(text, ep)
            book["missing"] = missing
            if ok:
                _entry_put(ep.cfg, text, 0o644)
            elif missing:
                # an sshd without per-source penalties is not put on the internet
                try:
                    os.remove(ep.cfg)
                except OSError:
                    pass
                book["error"] = "not started — this sshd lacks %s" % ", ".join(missing)
            else:
                book["error"] = "%s — the config before it stays" % why
    book["access_ssh"] = entry_access_ssh(allow if os.path.exists(ep.cfg) else [], book.get("access_ssh"))
    cut = entry_cut(ep, removed, paths.log)
    if given:
        book["version"] = lst.get("version", 0)
    book.update(logins=logins_book, allow=allow if os.path.exists(ep.cfg) else [], skipped=skipped)
    if healed:
        book["healed"] = {"at": t, "logins": healed}
    if cut:
        book["cut"] = {"at": t, "pids": cut}
    write_json(ep.book, book)
    return book


# The door's revocation list (issue #3560, EPIC #3500 C18, 共同约定 11): the hub
# pushes every revocation it records onto one versioned list —
# GET /v1/node/revocations?since=<v>&wait=25 with the machine's token, answered
# the moment the list moves — and the door keeps it locally: the list in
# <state>/entry/revocations.json, its connection-certificate serials as an
# OpenSSH KRL, <state>/entry/revoked.krl, which the entry sshd loads with
# RevokedKeys and reads on every authentication. So a certificate revoked on the
# hub stops at the door within seconds, and the hub away, the last list still
# refuses. The follower is a thread of the daemon (`Supervisor.follow_revocations`);
# `entry revocations pull | apply <file> | status` by hand. A hub with the list
# off (404) or an entry that is off ⇒ nothing is written, the config byte for
# byte as before.
def entry_keygen():
    return env("FLEET_ENTRY_SSH_KEYGEN", "/usr/bin/ssh-keygen")


def revocations_apply(paths, lst, fetched_at=None):
    """(ok, why): the list's certificate serials written as the KRL (one rename),
    then the list itself. A list that names certificates but no CA is refused,
    the last KRL kept."""
    if not isinstance(lst, dict) or not isinstance(lst.get("v"), int) or not isinstance(lst.get("entries"), list):
        return False, "not a revocation list"
    ep = EntryPaths(paths)
    _entry_root_dir(ep.dir, 0o755)
    t = time.time()
    serials = sorted(set(int(str(e["jti"])[4:]) for e in lst["entries"]
                         if isinstance(e, dict) and str(e.get("jti") or "").startswith("ssh:")
                         and str(e["jti"])[4:].isdigit() and isinstance(e.get("exp"), int) and e["exp"] > t))
    ca = str(lst.get("ssh_ca") or "").strip()
    if serials and not ca:
        return False, "the list names %d certificate(s) but no ssh_ca" % len(serials)
    spec = os.path.join(ep.dir, ".krl-spec.%d" % os.getpid())
    tmp = os.path.join(ep.dir, ".revoked.krl.%d" % os.getpid())
    cmd = [entry_keygen(), "-k", "-f", tmp]
    try:
        _entry_put(spec, "".join("serial: %d\n" % n for n in serials), 0o600)
        if serials:
            _entry_put(ep.rev_ca, ca + "\n", 0o644)
            cmd += ["-s", ep.rev_ca]
        r = subprocess.run(cmd + [spec], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           universal_newlines=True, timeout=30)
        if r.returncode != 0 or not os.path.isfile(tmp):
            return False, "ssh-keygen -k: %s" % ((r.stdout.strip().splitlines() or ["rc=%d" % r.returncode])[-1])
        os.chmod(tmp, 0o644)
        os.rename(tmp, ep.krl)
    except (OSError, subprocess.SubprocessError) as e:
        return False, "the KRL: %s" % e
    finally:
        for f in (spec, tmp):
            try:
                os.unlink(f)
            except OSError:
                pass
    write_json(ep.revs, {"v": lst["v"], "at": lst.get("at"), "fetched_at": fetched_at or t,
                         "serials": len(serials), "entries": lst["entries"]})
    return True, ""


def revocations_pull(paths, since=None, wait=0):
    """One ask of the hub's list: (code, why) — 0 applied · 1 the hub did not
    answer / the list did not apply (the last one stands) · 2 unchanged (304) ·
    3 off (the entry, or the hub's list)."""
    on, _port, me = entry_settings(paths)
    if not on:
        return 3, "entry off"
    hub, token = (me.get("CCQUOTA_HUB_URL") or "").rstrip("/"), me.get("CCQUOTA_TOKEN") or ""
    if not hub or not token:
        return 1, "machine.env names no hub or no token"
    from urllib.request import Request, urlopen
    q = "?since=%d&wait=%d" % (since, wait) if since is not None else ""
    try:
        req = Request(hub + "/v1/node/revocations" + q, headers={"Authorization": "Bearer " + token,
                                                                  "Accept": "application/json"})
        with urlopen(req, timeout=wait + env_num("FLEET_ENTRY_PULL_SECS", 10)) as r:
            if r.status == 304:
                return 2, ""
            lst = json.loads(r.read().decode("utf-8"))
    except Exception as e:  # urllib raises many kinds; the reason is all we keep
        code = getattr(e, "code", None)
        if code == 304:
            ep = EntryPaths(paths)
            b = read_json(ep.revs, None)
            if b is not None:
                b["fetched_at"] = time.time()
                write_json(ep.revs, b)
            return 2, ""
        if code == 404:
            return 3, "the hub's list is off"
        return 1, "the hub: %s" % (code or getattr(e, "reason", None) or e)
    ok, why = revocations_apply(paths, lst)
    return (0, "") if ok else (1, why)


def revocations_follow(paths, say, stopped, until=None):
    """Ask the hub with the version held, held up to FLEET_ENTRY_REV_WAIT (25 s),
    apply what moved, repeat — reconnecting within FLEET_ENTRY_REV_BACKOFF (5 s)
    so a hub that comes back is heard well inside the 10-second promise. Entry
    off or the hub's list off ⇒ ask again in FLEET_ENTRY_REV_IDLE, write nothing."""
    back, said = 1.0, None
    ep = EntryPaths(paths)
    while not stopped() and (until is None or time.time() < until):
        b = read_json(ep.revs, None) or {}
        code, why = revocations_pull(paths, b.get("v") if isinstance(b.get("v"), int) else None,
                                     int(env_num("FLEET_ENTRY_REV_WAIT", 25)))
        if code == 0:
            nb = read_json(ep.revs, None) or {}
            say("entry: revocation list v%s · %s certificate(s) in the KRL" % (nb.get("v"), nb.get("serials")))
        if code == 1 and why != said:
            say("entry: revocation list: %s — the last list stands" % why)
        said = why if code == 1 else None
        if code == 3:
            time.sleep(env_num("FLEET_ENTRY_REV_IDLE", 300))
        elif code == 1:
            time.sleep(back)
            back = min(back * 2, env_num("FLEET_ENTRY_REV_BACKOFF", 5))
        else:
            back = 1.0


def revocations_cli(paths, rest):
    sub = rest[0] if rest else "status"
    ep = EntryPaths(paths)
    if sub == "pull":
        b = read_json(ep.revs, None) or {}
        code, why = revocations_pull(paths, b.get("v") if "--since" in rest else None)
        b = read_json(ep.revs, None) or {}
        print("revocations v%s · %s certificate(s) in the KRL%s" % (b.get("v", "-"), b.get("serials", 0),
                                                                     " · " + why if why else ""))
        return 0 if code in (0, 2) else code
    if sub == "follow":
        secs = None
        if "--max-seconds" in rest:
            secs = float(rest[rest.index("--max-seconds") + 1])
        say = lambda m: (sys.stderr.write("%s %s\n" % (iso(now()), m)), sys.stderr.flush())
        revocations_follow(paths, say, lambda: False, time.time() + secs if secs else None)
        return 0
    if sub == "apply" and len(rest) > 1:
        try:
            lst = json.load(sys.stdin) if rest[1] == "-" else read_json(rest[1], None)
        except ValueError:
            lst = None
        ok, why = revocations_apply(paths, lst)
        if not ok:
            print("revocations apply: %s" % why, file=sys.stderr)
            return 1
        b = read_json(ep.revs, {})
        print("revocations v%s · %s certificate(s) in the KRL" % (b.get("v"), b.get("serials")))
        return 0
    if sub == "status":
        b = read_json(ep.revs, None)
        if b is None:
            print("no revocation list here")
            return 3
        age = time.time() - float(b.get("fetched_at") or 0)
        print("revocations v%s · %s certificate(s) in the KRL · fetched %ds ago%s" % (
            b.get("v"), b.get("serials"), age, " (stale)" if age > env_num("FLEET_ENTRY_REV_STALE", 600) else ""))
        return 1 if age > env_num("FLEET_ENTRY_REV_STALE", 600) else 0
    print("usage: entry revocations pull [--since] | follow [--max-seconds N] | apply <file|-> | status",
          file=sys.stderr)
    return 2


def entry_pull(paths, version=None):
    """The hub's list for this machine: GET /v1/node/entry-keys with the
    machine's token (machine.env), applied. 0 applied · 1 the hub did not answer
    (the last list stands) · 3 entry off."""
    on, _port, me = entry_settings(paths)
    if not on:
        print("entry off (FLEET_ENTRY=1 in machine.env turns it on)")
        return 3
    ep = EntryPaths(paths)
    _entry_root_dir(ep.dir, 0o755)
    book = read_json(ep.book, {}) or {}
    if version:
        book["hub_version"] = version
        book["hub_version_at"] = now()
    hub, token = (me.get("CCQUOTA_HUB_URL") or "").rstrip("/"), me.get("CCQUOTA_TOKEN") or ""
    err, lst = "", None
    if not hub or not token:
        err = "machine.env names no hub or no token"
    else:
        from urllib.request import Request, urlopen
        try:
            path = "/v1/node/entry-routes" if door_on(paths) else "/v1/node/entry-keys"
            if door_on(paths) and door_jump(paths) and "Match User " in (_entry_read(ep.cfg) or ""):
                # the jump account is on (#4193): the hub may send people through it
                path += "?jump=1&ns=" + door_namespace()
            req = Request(hub + path, headers={"Authorization": "Bearer " + token,
                                                                 "Accept": "application/json"})
            with urlopen(req, timeout=env_num("FLEET_ENTRY_PULL_SECS", 10)) as r:
                lst = json.loads(r.read().decode("utf-8"))
        except Exception as e:  # urllib raises many kinds; the reason is all we keep
            err = "the hub: %s" % (getattr(e, "code", None) or getattr(e, "reason", None) or e)
    book.update(pull_error=err, pulled_at=now() if not err else book.get("pulled_at"),
                pull_tried_at=now())
    write_json(ep.book, book)
    if err:
        print("entry pull: %s — the last list (v%s) stands" % (err, book.get("version") or 0), file=sys.stderr)
        return 1
    b = entry_converge(paths, lst)
    print("entry v%s · %d login(s) on the port%s" % (b.get("version"), len(b.get("allow") or []),
                                                     " · " + b["error"] if b.get("error") else ""))
    return 0 if not b.get("error") else 1


# The door's record (issue #3071, 共同约定 11): every arrival the listener logs
# (LogLevel VERBOSE: accepted, a key refused, a login not on it) is ONE line of
# <log>/entry.ndjson — time · person · login · key fp · machine · source IP ·
# result, never a key's text — read off its own child log, entry.log, so nothing a
# login runs can write or skip it. Each line also queues for the hub
# (POST /v1/node/entry-audit, its own id, so a resend is harmless) in
# <state>/entry/audit-pending.ndjson; the hub away, they wait for the next pass.
ENTRY_AUDIT_PATS = (
    (re.compile(r"Accepted publickey for (\S+) from (\S+) port \d+ ssh2: \S+ (SHA256:\S+)"), "ok"),
    (re.compile(r"Failed publickey for (?:invalid user )?(\S+) from (\S+) port \d+ ssh2: \S+ (SHA256:\S+)"),
     "denied: key"),
    (re.compile(r"Invalid user (\S*) from (\S+) port \d+"), "denied: no such login"),
    (re.compile(r"User (\S+) from (\S+) not allowed because"), "denied: not on the entry"),
)
ENTRY_AUDIT_KEEP = 5000


def entry_audit_lines(text, book, host, base, at):
    """[(id, line dict)] of <text> (the log from byte <base> on)."""
    out, off = [], base
    logins = (book or {}).get("logins") or {}
    for raw in text.splitlines(True):
        here, off = off, off + len(raw.encode("utf-8", "replace"))
        for pat, result in ENTRY_AUDIT_PATS:
            m = pat.search(raw)
            if not m:
                continue
            login, ip = m.group(1), m.group(2)
            fp = m.group(3) if pat.groups >= 3 else ""
            line = {"id": "%d" % here, "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(at)),
                    "kind": "enter", "person": str((logins.get(login) or {}).get("person") or ""),
                    "login": login[:64], "fp": fp[:120], "machine": host, "source_ip": ip[:64],
                    "result": result}
            if login and login == (book or {}).get("jump_user"):
                # the door's jump account (#4193): whose key it was, which pod it may reach
                who = next((l for l, e in sorted(((book or {}).get("jump") or {}).items())
                            if fp and fp in (e.get("fps") or [])), "")
                line["kind"] = "jump"
                if who:
                    j = book["jump"][who]
                    line.update(login=who[:64], person=str(j.get("person") or ""), target=str(j.get("service") or ""))
                    if result == "ok":
                        line["result"] = "ok → %s" % line["target"]
            out.append(line)
            break
    return out


def entry_audit(paths):
    """One pass over what the listener logged since the last: <log>/entry.ndjson
    and the hub's queue. Returns how many lines were new."""
    ep = EntryPaths(paths)
    mark = os.path.join(ep.dir, "audit.json")
    pend = os.path.join(ep.dir, "audit-pending.ndjson")
    st = read_json(mark, {}) or {}
    logf = os.path.join(paths.log, "entry.log")
    try:
        cur = os.stat(logf)
    except OSError:
        return 0
    chunks = []
    if st.get("ino") and st["ino"] != cur.st_ino:
        # rotated: the rest of the old file first, when it is still entry.log.1
        try:
            old = os.stat(logf + ".1")
            if old.st_ino == st["ino"]:
                chunks.append((logf + ".1", int(st.get("off") or 0), old.st_ino))
        except OSError:
            pass
        chunks.append((logf, 0, cur.st_ino))
    else:
        off = int(st.get("off") or 0)
        chunks.append((logf, off if off <= cur.st_size else 0, cur.st_ino))
    book = read_json(ep.book, {}) or {}
    host = os.uname()[1].split(".")[0]
    new = []
    for f, off, ino in chunks:
        try:
            with open(f, "rb") as fh:
                fh.seek(off)
                data = fh.read(4 << 20)
        except (IOError, OSError):
            continue
        # a half-written last line waits for the next pass
        cut = data.rfind(b"\n") + 1
        for d in entry_audit_lines(data[:cut].decode("utf-8", "replace"), book, host, off, now()):
            d["id"] = "%d-%s" % (ino, d["id"])
            new.append(d)
        st = {"ino": ino, "off": off + cut}
    write_json(mark, st, 0o600)
    if new:
        body = "".join(json.dumps(d, sort_keys=True, ensure_ascii=False) + "\n" for d in new)
        for f, mode in ((os.path.join(paths.log, "entry.ndjson"), 0o644), (pend, 0o600)):
            try:
                fd = os.open(f, os.O_WRONLY | os.O_CREAT | os.O_APPEND, mode)
                with os.fdopen(fd, "a") as fh:
                    fh.write(body)
            except OSError:
                pass
    entry_audit_send(paths, pend)
    return len(new)


def entry_audit_send(paths, pend):
    """The queue to the hub, ≤ 500 lines a request (the hub's bound); what it
    took leaves the queue, the rest waits. No hub / no token ⇒ it just waits
    (at most ENTRY_AUDIT_KEEP lines, the oldest go first)."""
    lines = [l for l in ((_entry_read(pend) or "").splitlines()) if l.strip()]
    if not lines:
        return
    if len(lines) > ENTRY_AUDIT_KEEP:
        lines = lines[-ENTRY_AUDIT_KEEP:]
    _on, _port, me = entry_settings(paths)
    hub, token = (me.get("CCQUOTA_HUB_URL") or "").rstrip("/"), me.get("CCQUOTA_TOKEN") or ""
    sent = 0
    if hub and token:
        from urllib.request import Request, urlopen
        while sent < len(lines):
            batch = []
            for l in lines[sent:sent + 500]:
                try:
                    d = json.loads(l)
                except ValueError:
                    continue
                d.pop("machine", None)        # the hub names the machine itself
                batch.append(d)
            try:
                req = Request(hub + "/v1/node/entry-audit", data=json.dumps({"lines": batch}).encode(),
                              headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"})
                with urlopen(req, timeout=env_num("FLEET_ENTRY_PULL_SECS", 10)) as r:
                    r.read()
            except Exception:  # urllib raises many kinds; the queue simply waits
                break
            sent += min(500, len(lines) - sent)
    rest = lines[sent:]
    _entry_put(pend, "".join(l + "\n" for l in rest), 0o600)


def entry_on_for_reader(paths, book):
    """(on, port) as a reader sees it: machine.env is root's 600, so a login's
    doctor that cannot read it goes by the book (0644) the daemon wrote."""
    on, port, _me = entry_settings(paths)
    if not on and book and book.get("on") and os.environ.get("FLEET_ENTRY") is None \
            and os.path.exists(EntryPaths(paths).machine_env) \
            and not os.access(EntryPaths(paths).machine_env, os.R_OK):
        return True, book.get("port") or port
    return on, port


def entry_line(paths, state):
    """`entry …` for status, or None when the entry is off and never was."""
    ep = EntryPaths(paths)
    book = read_json(ep.book, None)
    on, port = entry_on_for_reader(paths, book)
    if not on:
        return None if book is None else "entry  off · %s left from before (FLEET_ENTRY=1 turns it on)" % ep.dir
    book = book or {}
    cs = (state.get("children") or {}).get("entry") or {}
    if book.get("error"):
        what = "PROBLEM — %s" % book["error"]
    elif not book.get("allow"):
        what = "no login has its home here — not listening"
    elif pid_alive(cs.get("pid")):
        what = "listening pid %s" % cs["pid"]
    else:
        what = "not listening yet"
    pulled = ("pulled %s ago" % ago(book["pulled_at"])) if book.get("pulled_at") else "never pulled"
    if book.get("pull_error"):
        pulled += " (last try: %s)" % book["pull_error"]
    return "entry  port %d · %s · %d login(s)%s · v%s · hub v%s · %s" % (
        port, what, len(book.get("allow") or []),
        (" (%s)" % ", ".join(book["allow"])) if book.get("allow") else "",
        book.get("version") or 0, book.get("hub_version") or "-", pulled)


def entry_check(paths):
    """The doctor's `entry` row: (code, line). 0 ok · 1 WARN · 2 off."""
    book = read_json(EntryPaths(paths).book, {}) or {}
    on, port = entry_on_for_reader(paths, book)
    if not on:
        return 2, "off"
    st = read_json(paths.state_file, {})
    cs = (st.get("children") or {}).get("entry") or {}
    hub_v, mine = book.get("hub_version"), book.get("version") or 0
    line = "入口 v%s · 本机 v%s · %s · 端口 %d · %d 个登录" % (
        hub_v or "-", mine, ("拉到 %s 前" % ago(book["pulled_at"])) if book.get("pulled_at") else "没拉到过",
        port, len(book.get("allow") or []))
    if book.get("error"):
        return 1, line + " · " + book["error"]
    if book.get("allow") and not pid_alive(cs.get("pid")):
        return 1, line + " · 名单有人但入口 sshd 没在跑"
    if hub_v and hub_v > mine and now() - (book.get("hub_version_at") or now()) > 3600:
        return 1, line + " · 落后入口一小时以上（%s）" % (book.get("pull_error") or "拉取没成")
    return 0, line


# ---- can the outside reach the entry port? (issue #3072, EPIC #3067 C6) --------
# `entry reach`, run by the node program every 5 minutes (off its beat): this
# machine's global IPv6 addresses, its router asked to forward the port
# (FLEET_ENTRY_PORTMAP=auto|off: NAT-PMP, then UPnP), POSTed to the hub's
# /v1/node/entry-reach. The hub takes the public IPv4 from where it sees the report
# come from, dials every address, counts one only when the entry's own host key
# answers there, and says so; the answer lands in <state>/entry/reach.json (0644 —
# addresses and reasons, nothing secret), which `entry reach --check` (the doctor's
# `public` row) reads. A router that never answers costs a few seconds, never the
# report; the report failing costs nothing but this row.
ENTRY_REACH_STALE = 20 * 60
ENTRY_VIRTUAL_IF = ("utun", "tailscale", "tun", "wg", "docker", "veth", "br-", "bridge", "vmnet",
                    "virbr", "awdl", "llw", "anpi", "ap", "gif", "stf", "lo")
ENTRY_REASONS = {"timeout": "超时", "refused": "被拒（端口没开 / 没转发）",
                 "hostkey": "钥匙不符（那个地址上是别的机器）", "not_ssh": "不是 SSH", "unreachable": "不通"}


def entry_ifaddrs():
    """[(ifname, addr, prefixlen, flags)] of the up interfaces. FLEET_ENTRY_IFADDRS
    names a file of `<if> <addr>/<plen> [flag …]` lines (the selftests' seam)."""
    seam = os.environ.get("FLEET_ENTRY_IFADDRS")
    out = []
    if seam:
        try:
            lines = open(seam).read().splitlines()
        except (IOError, OSError):
            return []
        for ln in lines:
            f = ln.split()
            if len(f) >= 2 and "/" in f[1]:
                a, p = f[1].split("/", 1)
                out.append((f[0], a, int(p) if p.isdigit() else 0, set(f[2:])))
        return out
    if sys.platform == "darwin":
        try:
            txt = subprocess.check_output(["/sbin/ifconfig"], stderr=subprocess.DEVNULL,
                                          timeout=10).decode("utf-8", "replace")
        except (OSError, subprocess.SubprocessError):
            return []
        ifn = ""
        for ln in txt.splitlines():
            m = re.match(r"^(\S+?):\s+flags=", ln)
            if m:
                ifn = m.group(1)
                continue
            f = ln.split()
            if len(f) >= 2 and f[0] == "inet":
                plen = 0
                if "netmask" in f and f.index("netmask") + 1 < len(f):
                    try:
                        plen = bin(int(f[f.index("netmask") + 1], 16)).count("1")
                    except ValueError:
                        pass
                out.append((ifn, f[1], plen, set()))
            elif len(f) >= 2 and f[0] == "inet6":
                plen = int(f[f.index("prefixlen") + 1]) if "prefixlen" in f else 0
                out.append((ifn, f[1].split("%")[0], plen, set(f[2:])))
        return out
    for ipb in ("/usr/sbin/ip", "/sbin/ip", "/usr/bin/ip", "/bin/ip"):
        if os.path.exists(ipb):
            break
    else:
        return []
    try:
        txt = subprocess.check_output([ipb, "-o", "addr", "show", "up"], stderr=subprocess.DEVNULL,
                                      timeout=10).decode("utf-8", "replace")
    except (OSError, subprocess.SubprocessError):
        return []
    for ln in txt.splitlines():
        f = ln.split()
        if len(f) >= 4 and f[2] in ("inet", "inet6") and "/" in f[3]:
            a, p = f[3].split("/", 1)
            out.append((f[1], a, int(p) if p.isdigit() else 0, set(f[4:])))
    return out


def entry_addrs(ifaddrs, default_if=""):
    """(lan IPv4 list, global IPv6 list) a home is reached on — never a tunnel's,
    a bridge's, a temporary or deprecated IPv6. The default route's interface goes
    first: the router forwards to THAT address (mac-a's wired en0, never the Wi-Fi's)."""
    import ipaddress
    lan, v6 = [], []
    cg = ipaddress.ip_network("100.64.0.0/10")
    for ifn, a, _plen, flags in ifaddrs:
        if ifn.startswith(ENTRY_VIRTUAL_IF):
            continue
        try:
            ip = ipaddress.ip_address(a)
        except ValueError:
            continue
        if ip.version == 4:
            if ip.is_private and ip not in cg and not ip.is_loopback and not ip.is_link_local and a not in lan:
                lan.append(a)
        elif ip.is_global and not (flags & {"temporary", "deprecated", "tentative", "dadfailed", "detached"}) \
                and a not in v6:
            v6.append(a)
    if default_if:
        on = set(a for ifn, a, _p, _f in ifaddrs if ifn == default_if)
        lan.sort(key=lambda a: a not in on)
        v6.sort(key=lambda a: a not in on)
    return lan[:4], v6[:4]


def entry_default_route():
    """(gateway IPv4, interface) of the default route — ("", "") when there is none.
    FLEET_ENTRY_GATEWAY / FLEET_ENTRY_DEFAULT_IF are the selftests' seams."""
    gw, ifn = os.environ.get("FLEET_ENTRY_GATEWAY"), os.environ.get("FLEET_ENTRY_DEFAULT_IF")
    if gw is not None or ifn is not None:
        return gw or "", ifn or ""
    if sys.platform == "darwin":
        try:
            txt = subprocess.check_output(["/sbin/route", "-n", "get", "default"], stderr=subprocess.DEVNULL,
                                          timeout=5).decode("utf-8", "replace")
        except (OSError, subprocess.SubprocessError):
            return "", ""
        g = re.search(r"gateway:\s*(\d+\.\d+\.\d+\.\d+)", txt)
        i = re.search(r"interface:\s*(\S+)", txt)
        return (g.group(1) if g else ""), (i.group(1) if i else "")
    try:
        best = None
        for ln in open("/proc/net/route").read().splitlines()[1:]:
            f = ln.split()
            if len(f) > 6 and f[1] == "00000000" and f[2] != "00000000":
                if best is None or int(f[6]) < int(best[6]):
                    best = f
        if best:
            import socket
            import struct
            return socket.inet_ntoa(struct.pack("<I", int(best[2], 16))), best[0]
    except (IOError, OSError, ValueError):
        pass
    return "", ""


def entry_gateway():
    return entry_default_route()[0]


def entry_natpmp(gw, port):
    """NAT-PMP (RFC 6886): the router's outside address, then a TCP mapping of
    port. {method, external_ip, external_port} or {method, error}."""
    import socket
    import struct
    out = {"method": "natpmp"}
    dst = (gw, int(env_num("FLEET_ENTRY_NATPMP_PORT", 5351)))
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)

    def ask(req, n, op):
        for wait in (0.25, 0.5, 1.0):
            s.sendto(req, dst)
            s.settimeout(wait)
            t0 = time.time()
            while time.time() - t0 < wait:
                try:
                    data, src = s.recvfrom(64)
                except socket.timeout:
                    break
                except OSError as e:
                    raise RuntimeError("router: %s" % (e.strerror or e))
                if src[0] == gw and len(data) >= n and data[0] == 0 and data[1] == op:
                    rc = struct.unpack("!H", data[2:4])[0]
                    if rc:
                        raise RuntimeError("router refused (NAT-PMP result %d)" % rc)
                    return data
        raise RuntimeError("no answer from %s" % gw)
    try:
        d = ask(b"\x00\x00", 12, 128)
        out["external_ip"] = socket.inet_ntoa(d[8:12])
        d = ask(struct.pack("!BBHHHI", 0, 2, 0, port, port, 7200), 16, 130)
        out["external_port"] = struct.unpack("!H", d[10:12])[0]
    except (RuntimeError, OSError) as e:
        out.pop("external_ip", None)
        out["error"] = str(e)
    finally:
        s.close()
    return out


def _upnp_soap(url, stype, action, args):
    from urllib.request import Request, urlopen
    body = ('<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
            's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:%s xmlns:u="%s">%s'
            '</u:%s></s:Body></s:Envelope>') % (action, stype, "".join("<%s>%s</%s>" % (k, v, k) for k, v in args),
                                                action)
    req = Request(url, data=body.encode("utf-8"), headers={
        "Content-Type": 'text/xml; charset="utf-8"', "SOAPAction": '"%s#%s"' % (stype, action)})
    with urlopen(req, timeout=4) as r:
        return r.read(65536).decode("utf-8", "replace")


def entry_upnp(lan, port):
    """UPnP IGD: find the router on the LAN (SSDP), ask it to forward TCP port to
    lan:port, then its outside address. Only a description URL on the answering
    router's own private address is ever fetched."""
    import ipaddress
    import socket
    out = {"method": "upnp"}
    if env("FLEET_ENTRY_SSDP", "on") == "off":
        out["error"] = "SSDP off"
        return out
    st = "urn:schemas-upnp-org:device:InternetGatewayDevice:1"
    msg = ("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\n"
           "ST: %s\r\n\r\n" % st).encode("ascii")
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    loc = ""
    try:
        s.settimeout(2.5)
        s.sendto(msg, (env("FLEET_ENTRY_SSDP_ADDR", "239.255.255.250"), int(env_num("FLEET_ENTRY_SSDP_PORT", 1900))))
        t0 = time.time()
        while time.time() - t0 < 2.5 and not loc:
            try:
                data, src = s.recvfrom(4096)
            except socket.timeout:
                break
            m = re.search(r"(?im)^location:\s*(\S+)", data.decode("utf-8", "replace"))
            if not m:
                continue
            from urllib.parse import urlparse
            u = urlparse(m.group(1))
            try:
                hip = ipaddress.ip_address(u.hostname or "")
            except ValueError:
                continue
            if u.scheme == "http" and u.hostname == src[0] and (hip.is_private or hip.is_loopback):
                loc = m.group(1)
    except OSError as e:
        out["error"] = "SSDP: %s" % (e.strerror or e)
        return out
    finally:
        s.close()
    if not loc:
        out["error"] = "no UPnP router answered"
        return out
    try:
        from urllib.parse import urljoin
        from urllib.request import urlopen
        import xml.etree.ElementTree as ET
        with urlopen(loc, timeout=4) as r:
            root = ET.fromstring(r.read(65536))
        base = loc
        for el in root.iter():
            if el.tag.endswith("URLBase") and (el.text or "").strip():
                base = el.text.strip()
        ctl = stype = ""
        for el in root.iter():
            if not el.tag.endswith("}service"):
                continue
            kids = {c.tag.split("}")[-1]: (c.text or "").strip() for c in el}
            if re.search(r"WAN(IP|PPP)Connection:\d", kids.get("serviceType", "")):
                ctl, stype = urljoin(base, kids.get("controlURL", "")), kids["serviceType"]
                break
        if not ctl:
            out["error"] = "the router offers no WAN connection service"
            return out
        args = [("NewRemoteHost", ""), ("NewExternalPort", port), ("NewProtocol", "TCP"), ("NewInternalPort", port),
                ("NewInternalClient", lan), ("NewEnabled", 1), ("NewPortMappingDescription", "claude-fleet entry"),
                ("NewLeaseDuration", 7200)]
        try:
            _upnp_soap(ctl, stype, "AddPortMapping", args)
        except Exception:  # some routers take only a permanent lease (725)
            _upnp_soap(ctl, stype, "AddPortMapping", args[:-1] + [("NewLeaseDuration", 0)])
        out["external_port"] = port
        m = re.search(r"<NewExternalIPAddress>\s*([0-9.]+)\s*<", _upnp_soap(ctl, stype, "GetExternalIPAddress", []))
        if m:
            out["external_ip"] = m.group(1)
    except Exception as e:  # urllib / XML / a SOAP fault: the reason is all we keep
        out.pop("external_port", None)
        out["error"] = "UPnP: %s" % (getattr(e, "code", None) or getattr(e, "reason", None) or e)
    return out


def entry_portmap(lan, port, gw=None):
    """FLEET_ENTRY_PORTMAP (environment, else machine.env): auto (default) tries
    NAT-PMP, then UPnP; off asks no router."""
    if gw is None:
        gw = entry_gateway()
    tried = []
    if gw:
        r = entry_natpmp(gw, port)
        if not r.get("error"):
            return r
        tried.append("NAT-PMP: %s" % r["error"])
    if lan:
        r = entry_upnp(lan[0], port)
        if not r.get("error"):
            return r
        tried.append(r["error"])
    return {"method": "auto", "error": "; ".join(tried) or "no router found"}


def entry_route(paths, me):
    """(host, port) of the machine's operator-written entry route —
    CCQUOTA_FLEET_NODE_ROUTES `entry=host[:port]`, the public port the router
    forwards to the entry port (mac-b :22122, mac-a :22123) — from the environment,
    machine.env, else a taken-over login's <state>/logins/<login>.env, where the node
    program reads it. `public=` is the system sshd's and is never read here. ("", 0)
    when there is none: then the entry's own port is the one knocked on."""
    srcs = [os.environ.get("CCQUOTA_FLEET_NODE_ROUTES"), me.get("CCQUOTA_FLEET_NODE_ROUTES")]
    for f in sorted(glob.glob(os.path.join(paths.state, "logins", "*.env"))):
        srcs.append((_env_file(f, 0) or {}).get("CCQUOTA_FLEET_NODE_ROUTES"))
    for v in srcs:
        for part in (v or "").split(","):
            name, _, hp = part.strip().partition("=")
            if name.strip() != "entry" or not hp.strip():
                continue
            h, _, prt = hp.strip().partition(":")
            if not re.match(r"^[A-Za-z0-9._-]{1,253}$", h):
                continue
            n = int(prt) if prt.isdigit() else 0
            if 0 < n < 65536:
                return h, n
    return "", 0


def entry_listener(port, hostkey, child_pid=None):
    """What answers on this machine's entry port (T702): (state, held_by).
    state "ours" — 127.0.0.1:<port> answers with the entry's own host key;
    "other" — something else answers there (held_by: who, as far as lsof can
    tell); "" — nothing answers; None — no ssh-keyscan here (FLEET_ENTRY_KEYSCAN
    =off too), so the old reading (the child's pid) stands. With "ours", held_by
    names the listener when the daemon's own child (<child_pid>) is not running."""
    scan = env("FLEET_ENTRY_KEYSCAN", "/usr/bin/ssh-keyscan")
    if scan == "off" or not os.path.exists(scan):
        return None, ""
    want = (hostkey.split() + ["", ""])[:2]
    try:
        out = subprocess.run([scan, "-T", "3", "-t", want[0] or "ed25519", "-p", str(port), "127.0.0.1"],
                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, universal_newlines=True,
                             timeout=15).stdout
    except Exception:
        return None, ""
    got = [ln.split()[1:3] for ln in out.splitlines() if ln.strip() and not ln.startswith("#") and len(ln.split()) >= 3]
    holder = _entry_holder(port)
    if not got:
        return "", ""
    if want[1] and any(g == want for g in got):
        if holder and not pid_alive(child_pid):
            # the daemon's own entry is not running, yet the port answers with its
            # key: a listener an earlier daemon left (the seated book's pid is the
            # core's stand-in, never sshd's — only a dead one says anything)
            return "ours", "pid %s: %s" % holder
        return "ours", ""
    return "other", ("pid %s: %s" % holder) if holder else "another program (host key %s)" % got[0][0]


def _entry_holder(port):
    """(pid, command) of the process listening on TCP <port> (lsof; as root it
    sees every login's), or None."""
    try:
        lsof = env("FLEET_ENTRY_LSOF", "/usr/sbin/lsof" if os.path.exists("/usr/sbin/lsof") else "/usr/bin/lsof")
        out = subprocess.check_output([lsof, "-nP", "-iTCP:%d" % int(port), "-sTCP:LISTEN", "-Fp"],
                                      stderr=subprocess.DEVNULL, universal_newlines=True, timeout=10)
    except Exception:
        return None
    pids = [ln[1:] for ln in out.splitlines() if ln.startswith("p") and ln[1:].isdigit()]
    if not pids:
        return None
    try:
        cmd = subprocess.check_output(["ps", "-o", "command=", "-p", pids[0]], stderr=subprocess.DEVNULL,
                                      universal_newlines=True, timeout=10).strip()
    except Exception:
        cmd = "?"
    return pids[0], cmd[:200]


def entry_reach(paths):
    """One report: 0 the hub answered · 1 it did not (reach.json says why) · 3 entry off."""
    on, port, me = entry_settings(paths)
    if not on:
        print("entry off (FLEET_ENTRY=1 in machine.env turns it on)")
        return 3
    ep = EntryPaths(paths)
    _entry_root_dir(ep.dir, 0o755)
    book = read_json(ep.book, {}) or {}
    cs = (read_json(paths.state_file, {}).get("children") or {}).get("entry") or {}
    hostkey = " ".join((_entry_read(ep.hostkey + ".pub") or "").split()[:2])
    # T702: what really answers on the port, not only whether the child's pid
    # lives — a listener an earlier daemon left holds it while the child dies on
    # every start (its pid stays empty), and that is said, not read as "deaf"
    probe, held_by = (None, "") if not book.get("allow") else entry_listener(port, hostkey, cs.get("pid"))
    if probe == "ours":
        listening = True
    elif probe == "other":
        listening = False
    else:
        listening = bool(book.get("allow")) and pid_alive(cs.get("pid"))
    gw, default_if = entry_default_route()
    lan, v6 = entry_addrs(entry_ifaddrs(), default_if)
    rep = {"port": port, "host_key": hostkey, "listening": listening, "v6": v6, "lan": lan}
    if held_by:
        rep["held_by"] = held_by
    ent_host, ent_port = entry_route(paths, me)
    if ent_port:
        rep.update(entry_host=ent_host, entry_port=ent_port)
    mode = os.environ.get("FLEET_ENTRY_PORTMAP") or me.get("FLEET_ENTRY_PORTMAP") or "auto"
    if listening and mode != "off":
        rep["portmap"] = entry_portmap(lan, port, gw)
    out = {"at": now(), "port": port, "listening": listening, "lan": lan, "v6": v6, "default_if": default_if,
           "entry_host": ent_host, "entry_port": ent_port, "held_by": held_by,
           "portmap": rep.get("portmap"), "portmap_mode": mode, "verdict": None, "error": ""}
    hub, token = (me.get("CCQUOTA_HUB_URL") or "").rstrip("/"), me.get("CCQUOTA_TOKEN") or ""
    if not hub or not token:
        out["error"] = "machine.env names no hub or no token"
    else:
        from urllib.request import Request, urlopen
        try:
            req = Request(hub + "/v1/node/entry-reach", data=json.dumps(rep).encode("utf-8"),
                          headers={"Authorization": "Bearer " + token, "Content-Type": "application/json",
                                   "Accept": "application/json"})
            with urlopen(req, timeout=env_num("FLEET_ENTRY_REACH_SECS", 30)) as r:
                out["verdict"] = json.loads(r.read().decode("utf-8"))
        except Exception as e:  # urllib raises many kinds; the reason is all we keep
            out["error"] = "the hub: %s" % (getattr(e, "code", None) or getattr(e, "reason", None) or e)
    prev = read_json(os.path.join(ep.dir, "reach.json"), {}) or {}
    if out["error"] and prev.get("verdict"):
        out["verdict"], out["verdict_at"] = prev["verdict"], prev.get("verdict_at") or prev.get("at")
    elif out["verdict"]:
        out["verdict_at"] = out["at"]
    write_json(os.path.join(ep.dir, "reach.json"), out, 0o644)
    print(entry_reach_check(paths)[1])
    return 1 if out["error"] else 0


def _reach_addr(a):
    h = a.get("addr") or "?"
    return ("[%s]:%s" % (h, a.get("port")) if ":" in h else "%s:%s" % (h, a.get("port")))


def entry_reach_check(paths):
    """The doctor's `public` row: (code, line). 0 reachable · 1 WARN · 2 no row
    (entry off, or nobody's home here so nothing listens)."""
    ep = EntryPaths(paths)
    book = read_json(ep.book, {}) or {}
    on, port = entry_on_for_reader(paths, book)
    if not on:
        return 2, "off"
    r = read_json(os.path.join(ep.dir, "reach.json"), None)
    if r is None:
        if not book.get("allow"):
            return 2, "nobody's home here"
        return 1, "外面能不能连上还没查过（节点程序每 5 分钟查一次；现在查：sudo fleet-node-supervisor.py entry reach）"
    if r.get("held_by") and book.get("allow"):
        # T702: another listener holds the port — the entry answers with a stale
        # list, or not at all
        return 1, ("入口端口 %d 被另一个程序占着（%s），新入口起不来、名单也不生效："
                   "以管理员停掉它（sudo kill <pid>），守护一分钟内重新起入口" % (port, r["held_by"]))
    if not r.get("listening"):
        return 2, "the entry is not listening"
    lan = (r.get("lan") or [None])[0]
    there = ("%s:%d" % (lan, port)) if lan else ("这台的 %d" % port)
    # The public port the router forwards to the entry: the entry= route's, else the same.
    fwd = "在路由器上把公网 TCP %d 转发到 %s" % (r.get("entry_port") or port, there)
    v = r.get("verdict")
    if not v:
        return 1, "外面能不能连上查不了：%s" % (r.get("error") or "入口没回答")
    addrs = v.get("addrs") or []
    ok = [a for a in addrs if a.get("reachable")]
    bad = [a for a in addrs if not a.get("reachable")]
    when = "查于 %s 前" % ago(r.get("verdict_at") or r.get("at"))
    stale = now() - (r.get("verdict_at") or r.get("at") or 0) > ENTRY_REACH_STALE
    tail = []
    if r.get("error"):
        tail.append("这次没报上：%s" % r["error"])
    pm = r.get("portmap") or {}
    if pm.get("error"):
        tail.append("路由器没自动开端口（%s）" % pm["error"])
    elif pm.get("method") and pm.get("external_port"):
        tail.append("路由器已开端口（%s → %s）" % (pm["method"].upper(), pm["external_port"]))
    badtxt = "；".join("%s %s" % (_reach_addr(a), ENTRY_REASONS.get(a.get("reason"), a.get("reason") or "?"))
                      for a in bad)
    if ok:
        line = "外面连得上：%s · %s" % (" · ".join("%s（%s）" % (_reach_addr(a), "IPv6" if a.get("family") == "ipv6"
                                                              else "IPv4") for a in ok), when)
        if badtxt:
            line += " · 连不上：" + badtxt
        if tail:
            line += " · " + " · ".join(tail)
        return (1, line + " · 结果过期（超过 20 分钟没再查）") if stale else (0, line)
    if v.get("no_public") == "cgnat":
        why = "这台没有公网地址（运营商级 NAT%s）：外面的 IPv4 进不来——有 IPv6 才行，或向运营商要公网 IP 后%s" % (
            "，路由器外侧是 %s" % pm["external_ip"] if pm.get("external_ip") else "", fwd)
    elif not addrs:
        why = "入口看不到这台的公网地址（来源 %s），这台也没有全局 IPv6；%s" % (v.get("source") or "?", fwd)
    else:
        why = fwd
    line = "外面连不上：" + " · ".join(x for x in (badtxt, why, when) if x)
    if tail:
        line += " · " + " · ".join(tail)
    return 1, line


def entry_cli(paths, rest):
    sub = rest[0] if rest else "status"
    if sub == "pull":
        v = None
        if "--version" in rest[1:]:
            try:
                v = int(rest[rest.index("--version") + 1])
            except (IndexError, ValueError):
                print("usage: entry pull [--version N]", file=sys.stderr)
                return 2
        return entry_pull(paths, v)
    if sub == "apply" and len(rest) > 1:
        src = rest[1]
        try:
            lst = json.load(sys.stdin) if src == "-" else read_json(src, None)
        except ValueError:
            lst = None
        if lst is None:
            print("entry apply: %s is not JSON" % src, file=sys.stderr)
            return 2
        b = entry_converge(paths, lst, force="--force" in rest)
        if b is None:
            print("entry off (FLEET_ENTRY=1 turns it on)")
            return 3
        print("entry v%s · %d login(s) on the port%s" % (b.get("version"), len(b.get("allow") or []),
                                                         " · " + b["error"] if b.get("error") else ""))
        return 1 if b.get("error") else 0
    if sub == "revocations":
        return revocations_cli(paths, rest[1:])
    if sub == "ensure":
        b = entry_converge(paths)
        if b is None:
            return 3
        return 1 if b.get("error") else 0
    if sub == "reach":
        if "--check" in rest:
            code, line = entry_reach_check(paths)
            print(line)
            return code
        return entry_reach(paths)
    if sub == "status":
        if "--check" in rest:
            code, line = entry_check(paths)
            print(line)
            return code
        line = entry_line(paths, read_json(paths.state_file, {}))
        print(line or "entry  off")
        return 0
    print("usage: entry pull [--version N] | apply <file|-> [--force] | ensure | reach [--check] | status [--check]",
          file=sys.stderr)
    return 2



# --------------------------------------------------------------- the seat -------
# The node daemon's own account (issue #3668, EPIC #3500 C14 · 共同约定 11):
# `_fleetnode` (macOS: UID/GID 450-499, shell /usr/bin/false, home /var/empty, a
# role account — never an admin) / `fleetnode` (Linux, useradd --system). The
# daemon runs as it once `install --seat` made it; everything root's it asks the
# root core for (bin/fleet-node-core.py): an account job (run-as / stop-as), a
# machine job by its NAME in the core's own table (`machine`), the sweep, one
# entry pass, a read-only report (table · fda · tenants). The core takes requests
# from the seat the moment the account exists (its peer is read per connection),
# so making the account and moving the daemon onto it is ONE step. No seat ⇒ the
# root daemon, byte for byte.
#
# What the seat may write (root made it, `seat_layout`): <state>/node (state.json —
# <state>/state.json is a link to it), <state>/locks, <log>/node, and each login's
# register books (run/ runs/ alerts/, root:seat 0770 inside a root dir it cannot
# rename). What it may read beyond the world-readable: the register's entries
# (services/*.json root:seat 0640) and the names in logins/ (0750) — never a .env,
# a credential (creds/ stays root 0700), machine.env or the node program's books.
SEAT_NAME = "_fleetnode" if MAC else "fleetnode"
SEAT_HANDOVER = "seat-handover.json"
# task:<name>@<day>#<attempt>[~<manual>][+<slot>] — <manual> a run --now's HHMM or a
# managed schedule's run id (manual-…), <slot> a managed schedule's slot epoch: the
# core rebuilds FLEET_MANAGED_SLOT from them (task S9F7 — without them every seated
# slot was "0", one lock per schedule and an admit 404, and a run-now lost its id)
TASK_JOB_RE = re.compile(r"^task:([a-z0-9][a-z0-9._-]{0,47})@(\d{4}-\d{2}-\d{2})#([1-9][0-9]?)"
                         r"(?:~([0-9]{4}|manual-[A-Za-z0-9-]{1,100}))?(?:\+([0-9]{1,12}))?$")


def seat_name():
    return env("FLEET_NODE_SEAT_NAME", SEAT_NAME)


def seat_ident():
    """(uid, gid) of the seat account, or None (no account: the root daemon)."""
    fake = os.environ.get("FLEET_NODE_PASSWD")
    if fake and env("FLEET_NODE_TEST", "") == "1":
        e = (read_json(fake, {}) or {}).get(seat_name())
        return (int(e["uid"]), int(e["gid"])) if e else None
    try:
        pw = pwd.getpwnam(seat_name())
    except KeyError:
        return None
    return None if pw.pw_uid == 0 else (pw.pw_uid, pw.pw_gid)


def seated_self():
    """True when THIS process runs as the seat."""
    if env("FLEET_NODE_TEST", "") == "1" and env("FLEET_NODE_SEATED", "") == "1":
        return True
    s = seat_ident()
    return s is not None and os.geteuid() == s[0]


def egress_ctx(paths):
    """The trial egress pass's view of this machine (fleet_trial_egress.Ctx)."""
    import fleet_trial_egress as egress
    def managed():
        return [l for l, rec in accounts_read(paths).items() if (rec or {}).get("managed")]
    def uid_of(login):
        ident = account_ident(login)
        return ident[0] if ident and ident[0] != 0 else None
    return egress.Ctx(paths.state, paths.log, paths.runtime,
                      lambda: _env_file(os.path.join(paths.state, "machine.env"), 0) or {}, managed, uid_of)


def egress_pass(paths):
    """One pass of the pf anchor `fleet-trial` (root's): its book, JSON-safe."""
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import fleet_trial_egress as egress
    return egress.converge(egress_ctx(paths))


def core_ask(op, args, timeout=60):
    """One request to the root core, its reply; {"error"} when none answers."""
    if core is None or not core.available():
        return {"error": "no root core answering"}
    try:
        return core.call(op, args, timeout=timeout)
    except (OSError, ValueError) as e:
        return {"error": "the core: %s" % e}


def own_pid(pid):
    """True when this process may signal <pid> (it runs as us)."""
    try:
        os.kill(int(pid), 0)
    except OSError:
        return False
    return True


def open_main_lock(paths, seated):
    # flock needs no write: the seat holds root's lock file read-only
    if seated:
        return os.open(paths.main_lock, os.O_RDONLY | os.O_NOFOLLOW)
    return os.open(paths.main_lock, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o644)


def task_job(ent):
    """An agent task's attempt as the core's job name: task:<name>@<day>#<n>[~HHMM]."""
    t = ent.get("task") or {}
    if not ent.get("service") or not t.get("slot"):
        return None
    job = "task:%s@%s#%d%s" % (ent["service"], t["slot"], int(t.get("attempt") or 1),
                               "~" + t["manual"] if t.get("manual") else "")
    if t.get("managed") and not t.get("manual") and t.get("slot_t"):
        job += "+%d" % int(t["slot_t"])
    return job if TASK_JOB_RE.match(job) else None


def machine_env(paths, extra):
    """A machine job's environment: root's own home under the state dir."""
    e = {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin",
        "HOME": os.path.join(paths.state, "home"),
        "FLEET_CONF_DIR": os.path.join(paths.state, "conf"),
        "TMPDIR": os.path.join(paths.state, "tmp"),
        "LANG": NODE_LANG,
        "FLEET_NODE": "1",
    }
    e.update(node_environment())
    e.update(extra or {})
    return e


def revocations_child(paths):
    """The entry's revocation follower as a machine job (#3560): a thread of the
    root daemon, a child of the core's once the daemon is seated."""
    return {"name": "entry-revocations",
            "cmd": ["/usr/bin/python3", "-I", os.path.join(paths.runtime, "bin", "fleet-node-supervisor.py"),
                    "entry", "revocations", "follow"],
            "note": "#3560 · #3668"}


def machine_table(paths):
    """The machine half as root sees it — what the core's `machine` op runs by
    name and its `report table` hands the seat: the table's children and tasks,
    the entry's listener + revocation follower while the entry is on, the test
    runner while ci.env is there."""
    t = load_table(paths)
    ch = list(t["children"])
    if entry_settings(paths)[0]:
        ch += [entry_child(paths), revocations_child(paths)]
    if ci_on(paths):
        ch.append(ci_child(paths))
    return {"children": ch, "tasks": list(t["tasks"]), "account": t.get("account")}


def _seat_put(path, uid, gid, mode):
    st = os.lstat(path)
    if stat.S_ISLNK(st.st_mode):
        raise OSError(errno.ELOOP, "%s is a link — not touched" % path)
    if (st.st_uid, st.st_gid) != (uid, gid) and os.geteuid() == 0:
        os.lchown(path, uid, gid)
    if stat.S_IMODE(st.st_mode) != mode:
        os.chmod(path, mode)


def _seat_dir(path, uid, gid, mode):
    if not os.path.lexists(path):
        os.makedirs(path, mode)
    _seat_put(path, uid, gid, mode)


def seat_share(paths, seat=None):
    """The register, readable by the seat (root runs this after every `fleet
    service` write and in the layout): logins/ and each login's dir root:seat
    0750 (names only — a .env stays root 0600, creds/ root 0700), services/
    root:seat 0750 with its entries 0640, run/ runs/ alerts/ root:seat 0770."""
    seat = seat or seat_ident()
    if seat is None or (os.geteuid() != 0 and env("FLEET_NODE_TEST", "") != "1") or not os.path.isdir(paths.logins):
        return
    gid = seat[1]
    _seat_put(paths.logins, 0, gid, 0o750)
    for login in sorted(os.listdir(paths.logins)):
        d = os.path.join(paths.logins, login)
        if not LOGIN_RE.match(login) or os.path.islink(d) or not os.path.isdir(d):
            continue
        _seat_put(d, 0, gid, 0o750)
        sd = os.path.join(d, "services")
        if not os.path.isdir(sd) or os.path.islink(sd):
            continue
        _seat_put(sd, 0, gid, 0o750)
        for n in os.listdir(sd):
            f = os.path.join(sd, n)
            if n.endswith(".json") and not os.path.islink(f) and os.path.isfile(f):
                _seat_put(f, 0, gid, 0o640)
        for sub in ("run", "runs", "alerts"):
            _seat_dir(os.path.join(d, sub), 0, gid, 0o770)


# <state> files the seat writes, each a link into <state>/node (#3668, #3670)
SEAT_LINKS = ("state.json", "update.json", "update-restart.json", "fetch.progress")


def machine_hub_url(paths):
    """machine.env's CCQUOTA_HUB_URL ("" when unreadable or not an address)."""
    url = ""
    try:
        with open(os.path.join(paths.state, "machine.env")) as f:
            for line in f.read().splitlines():
                if line.startswith("CCQUOTA_HUB_URL="):
                    url = line.split("=", 1)[1].strip().strip('"\'')
    except OSError:
        return ""
    return url if re.match(r"^https?://[A-Za-z0-9._:/@%-]+$", url) else ""


def read_text(path):
    try:
        with open(path) as f:
            return f.read()
    except OSError:
        return None


def seat_hub_url(paths):
    """<state>/hub-url: the hub's address out of machine.env (root 0600), for the
    seated updater (#3670) — an address, root's 0644, nothing else of the file.
    The core keeps it equal to machine.env (hub_url_loop, task APVZ)."""
    url = machine_hub_url(paths)
    if not url:
        return
    dst = os.path.join(paths.state, "hub-url")
    tmp = dst + ".seat-tmp"
    try:
        os.unlink(tmp)
    except OSError:
        pass
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644)
    with os.fdopen(fd, "w") as f:
        f.write(url + "\n")
    os.rename(tmp, dst)


def tend_hub_url(paths):
    """<state>/hub-url on EVERY managed machine, not only a seated one (one
    machine, one hub): a login's `fleet node join` (fleet-node-join.sh) reads it
    to refuse a hub other than the machine's — machine.env is root 0600, the
    login cannot. Root only (a seated daemon cannot read machine.env; the core
    keeps its copy), written only when it differs; no address ⇒ nothing."""
    if os.geteuid() != 0 and env("FLEET_NODE_TEST", "") != "1":
        return False
    want = machine_hub_url(paths)
    if not want or (read_text(os.path.join(paths.state, "hub-url")) or "").strip() == want:
        return False
    seat_hub_url(paths)
    return True


def seat_layout(paths, seat):
    """What the seat may write, made by root (idempotent): <state>/node with
    state.json in it and <state>/state.json a link to it, <state>/locks (its lock
    files the seat's), <log>/node, the register shared (seat_share), the main lock
    present, the core's socket in the seat's group."""
    uid, gid = seat
    own = os.path.join(paths.state, "node")
    _seat_dir(own, 0, gid, 0o770)
    # what the daemon and its updater (#3670) write in <state>: each a link into node/
    for n in SEAT_LINKS:
        sf = os.path.join(paths.state, n)
        if os.path.islink(sf):
            continue
        if os.path.exists(sf):
            os.rename(sf, os.path.join(own, n))
        tmp = sf + ".seat-link"
        try:
            os.unlink(tmp)
        except OSError:
            pass
        os.symlink(os.path.join("node", n), tmp)
        os.rename(tmp, sf)
    # what root left in node/ before the seat (a fetch.progress the updater wrote as
    # root, a state.json moved in on an earlier pass) goes to the seat too: else its
    # every open('w') is EACCES and the update task fails each beat (#3556)
    for n in os.listdir(own):
        f = os.path.join(own, n)
        st = os.lstat(f)
        if stat.S_ISREG(st.st_mode) and (st.st_uid, st.st_gid) != (uid, gid) and os.geteuid() == 0:
            os.lchown(f, uid, gid)
    # the seated updater's staging (#3670): the core copies a release out of it
    _seat_dir(os.path.join(paths.state, "staging"), 0, gid, 0o770)
    # the machine's one reading (#3546): the seat writes cluster/machine.json, every
    # login reads it — root's dir, the seat's group may write, nobody else
    _seat_dir(os.path.join(paths.state, "cluster"), 0, gid, 0o775)
    seat_hub_url(paths)
    _seat_dir(paths.locks, 0, gid, 0o770)
    for n in os.listdir(paths.locks):
        f = os.path.join(paths.locks, n)
        if not os.path.islink(f) and os.path.isfile(f):
            _seat_put(f, uid, gid, 0o644)
    if not os.path.exists(paths.main_lock):
        os.close(os.open(paths.main_lock, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o644))
    _seat_dir(paths.log, 0, 0, 0o755)
    _seat_dir(os.path.join(paths.log, "node"), 0, gid, 0o770)
    seat_share(paths, seat)
    seat_agent_own(paths, seat=seat)    # the token files: whoever runs the node program (#3669)
    sock = core.sock_path() if core is not None else ""
    if sock and os.path.exists(sock) and os.geteuid() == 0:
        os.chown(sock, 0, gid)


# The node program on the seat (issue #3669, C14·b): `install --seat --agent` (root)
# writes <state>/seat-agent (root 0644 — the seat cannot write it, so it cannot
# switch itself onto the token files) and hands machine.env, logins/*.env (0600)
# and the node program's books agent/ (0700) to the seat; the seated daemon then
# runs `ccquota agent --machine --core <sock>` as itself, and every command it
# starts as a login goes through the core's exec-as. `install --seat --no-agent`
# is the way back (root's again, the core's job again). No marker ⇒ #3668's road,
# byte for byte.
SEAT_AGENT = "seat-agent"
SEAT_AGENT_FLAG = "--core"


def seat_agent_marker(paths):
    return os.path.join(paths.state, SEAT_AGENT)


def seat_agent_on(paths):
    """True when root switched the node program onto the seat: its marker a
    regular file root's, and the seat account there."""
    try:
        st = os.lstat(seat_agent_marker(paths))
    except OSError:
        return False
    if not stat.S_ISREG(st.st_mode) or (st.st_uid != 0 and env("FLEET_NODE_TEST", "") != "1"):
        return False
    return seat_ident() is not None


def seat_agent_cmd(cmd):
    """The node program's argv as the seat runs it: --core <the core's socket>."""
    return list(cmd) + [SEAT_AGENT_FLAG, core.sock_path() if core is not None else "/var/run/fleet-node-core.sock"]


def seat_agent_own(paths, on=None, seat=None):
    """machine.env + logins/*.env (0600) and agent/ (0700, its tree) the seat's
    while the node program runs as it, root's otherwise. Root only; idempotent;
    never through a link."""
    seat = seat or seat_ident()
    on = seat_agent_on(paths) if on is None else on
    if seat is None or (os.geteuid() != 0 and env("FLEET_NODE_TEST", "") != "1"):
        return
    uid, gid = seat if on else (0, 0)
    files = [os.path.join(paths.state, "machine.env")]
    if os.path.isdir(paths.logins) and not os.path.islink(paths.logins):
        files += [os.path.join(paths.logins, n) for n in sorted(os.listdir(paths.logins)) if n.endswith(".env")]
    for f in files:
        if os.path.isfile(f) and not os.path.islink(f):
            _seat_put(f, uid, gid, 0o600)
    top = os.path.join(paths.state, "agent")
    if not os.path.isdir(top) or os.path.islink(top):
        return
    _seat_put(top, uid, gid, 0o700)
    for root, dirs, names in os.walk(top):
        for n in dirs + names:
            f = os.path.join(root, n)
            st = os.lstat(f)
            if not stat.S_ISLNK(st.st_mode) and (st.st_uid, st.st_gid) != (uid, gid) and os.geteuid() == 0:
                os.lchown(f, uid, gid)


def seat_agent_switch(paths, on):
    """Root's switch: the marker written / removed, the files handed over / back.
    → True when it changed."""
    m = seat_agent_marker(paths)
    was = os.path.lexists(m)
    if on and not was:
        write_json(m, {"at": now(), "seat": seat_name(), "issue": 3669}, 0o644)
    elif not on and was:
        _unlink(m)
    seat_agent_own(paths, on=on)
    return was != on


def seat_make():
    """Create the seat account (fleet-credsep.py ensure_role's way): True when
    made, False when it was already there. FLEET_NODE_SEAT_CMD (tests) is a
    program run in place of each system command."""
    if seat_ident() is not None:
        return False
    if "FLEET_NODE_SEAT_NAME" in os.environ and not os.environ.get("FLEET_NODE_SEAT_CMD"):
        raise SystemExit("fleet-node-supervisor: FLEET_NODE_SEAT_NAME=%s does not exist (a seam names an existing user)"
                         % seat_name())
    name = seat_name()
    if MAC:
        used = {p.pw_uid for p in pwd.getpwall()} | {g.gr_gid for g in grp.getgrall()}
        free = [i for i in range(499, 449, -1) if i not in used]
        if not free:
            raise SystemExit("fleet-node-supervisor: no free id in 450-499 for %s" % name)
        i = str(free[0])
        cmds = [["dseditgroup", "-o", "create", "-i", i, "-r", "claude-fleet node daemon", name],
                ["sysadminctl", "-addUser", name, "-fullName", "claude-fleet node daemon", "-UID", i, "-GID", i,
                 "-shell", "/usr/bin/false", "-home", "/var/empty", "-roleAccount"]]
    else:
        cmds = [["useradd", "--system", "--user-group", "--no-create-home", "--home-dir", "/nonexistent",
                 "--shell", "/usr/sbin/nologin", "--comment", "claude-fleet node daemon", name]]
    for c in cmds:
        argv = [os.environ["FLEET_NODE_SEAT_CMD"]] + c if os.environ.get("FLEET_NODE_SEAT_CMD") else c
        if subprocess.call(argv, stdout=subprocess.DEVNULL) != 0:
            raise SystemExit("fleet-node-supervisor: %s failed" % " ".join(c))
    return True


# --------------------------------------------------------------- install --------
def plist_body(paths, seat=False):
    script = os.path.join(paths.runtime, "bin", "fleet-node-supervisor.py")
    body = {
        "Label": LABEL,
        "ProgramArguments": ["/usr/bin/python3", "-I", script, "run"],
        "RunAtLoad": True,
        "KeepAlive": True,
        "ThrottleInterval": 5,
        "ProcessType": "Standard",
        "SoftResourceLimits": {"NumberOfFiles": 65536},
        "HardResourceLimits": {"NumberOfFiles": 65536},
        # root logs never land in a login's directory (EPIC #2293, credsep `rootlog`)
        "StandardOutPath": os.path.join(paths.log, "supervisor.log"),
        "StandardErrorPath": os.path.join(paths.log, "supervisor.log"),
    }
    if seat:
        # the seat (#3668): its own account, its log in its own directory
        body.update(UserName=seat_name(), GroupName=seat_name(),
                    StandardOutPath=os.path.join(paths.log, "node", "supervisor.log"),
                    StandardErrorPath=os.path.join(paths.log, "node", "supervisor.log"))
    return body


def launchctl(*args):
    lc = os.environ.get("FLEET_NODE_LAUNCHCTL", "/bin/launchctl")
    if not lc:
        return 0
    return subprocess.call([lc] + list(args), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def systemd_body(paths, seat=False):
    # JSON quoting is also valid systemd quoted-word escaping; reject newlines.
    values = node_environment()
    values.update(FLEET_NODE_ROOT=env("FLEET_NODE_ROOT", DEFAULT_ROOT),
                  FLEET_NODE_RUNTIME=paths.runtime, FLEET_NODE_STATE=paths.state,
                  FLEET_NODE_LOG=paths.log, FLEET_NODE_USERS=paths.users)
    for v in values.values():
        if "\n" in v or "\r" in v or "%" in v:
            raise ValueError("invalid systemd setting")
    args = ["/usr/bin/python3", "-I", os.path.join(paths.runtime, "bin", "fleet-node-supervisor.py"), "run"]
    return ("[Unit]\nDescription=Fleet managed node\nAfter=network-online.target\nWants=network-online.target\n\n"
            "[Service]\nType=simple\n" +
            "".join("Environment=%s\n" % json.dumps(k + "=" + v) for k, v in sorted(values.items())) +
            ("User=%s\nGroup=%s\n" % (seat_name(), seat_name()) if seat else "") +
            # the seat's children are the core's: a stop takes only the stand-ins
            "ExecStart=%s\nRestart=always\nRestartSec=5\nKillMode=%s\nTimeoutStopSec=120\n"
            "LimitNOFILE=65536\nUMask=0022\n\n[Install]\nWantedBy=multi-user.target\n"
            % (" ".join(json.dumps(a) for a in args), "process" if seat else "mixed"))


def systemctl(*args):
    return subprocess.call([env("FLEET_NODE_SYSTEMCTL", "systemctl")] + list(args),
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def install(paths, make_seat=False, agent=None):
    if os.geteuid() != 0 and env("FLEET_NODE_TEST", "") != "1":
        print("fleet-node-supervisor: install writes %s — run it as root (sudo)" % paths.plist, file=sys.stderr)
        return 1
    script = os.path.join(paths.runtime, "bin", "fleet-node-supervisor.py")
    if not trusted(script):
        print("fleet-node-supervisor: %s is missing, not root-owned or writable — root runs only the root "
              "runtime (共同约定 3); stage it first" % script, file=sys.stderr)
        return 1
    Supervisor(paths, {"children": [], "tasks": []}).ensure_dirs()
    if env("FLEET_NODE_SERVICE", "") == "foreground":
        print("foreground: the container starts the supervisor")
        return 0
    # The seat (#3668): once its account exists the core takes requests from it
    # alone, so the daemon goes onto it in the same step — `--seat` makes it; an
    # account already there keeps the daemon on it. The root daemon being
    # replaced is told to leave its children up (the handover), and the seat
    # adopts them: nothing restarts.
    handover = os.path.join(paths.state, SEAT_HANDOVER)
    seated = seat_ident() is not None
    if make_seat and not seated:
        if core is None or not core.available():
            print("fleet-node-supervisor: --seat needs the root core answering (FLEET_NODE_CORE=1 "
                  "fleet node install) — the seat asks it for everything root's", file=sys.stderr)
            return 1
        write_json(handover, {"at": now(), "seat": seat_name()}, 0o600)
        made = seat_make()
        seated = seat_ident() is not None
        if not seated:
            print("fleet-node-supervisor: made %s but cannot find it" % seat_name(), file=sys.stderr)
            return 1
        print("seat: %s %s (uid %d)" % (seat_name(), "made" if made else "found", seat_ident()[0]))
    if seated and core_reading(paths, seated=True) == "down":
        # a seated daemon asks the core for everything root's: without it every
        # child stops (#3810) — refuse before anything is replaced
        _unlink(handover)
        print("fleet-node-supervisor: the daemon runs as %s and the root core does not answer at %s — "
              "nothing changed; bring the core back first (sudo FLEET_NODE_CORE=1 fleet node install)"
              % (seat_name(), core.sock_path()), file=sys.stderr)
        return 1
    if seated:
        seat_layout(paths, seat_ident())
        # the node program onto the seat (--agent) or back to root (--no-agent),
        # #3669; neither = as it was
        if agent is not None and seat_agent_switch(paths, agent):
            print("seat: the node program runs as %s" % (seat_name() if agent else "root (the core's job)"))
    elif agent:
        print("fleet-node-supervisor: --agent needs the seat (--seat)", file=sys.stderr)
        return 1
    if not MAC:
        os.makedirs(paths.daemon_dir, exist_ok=True)
        tmp = paths.plist + ".tmp-node"
        with open(tmp, "w") as f:
            f.write(systemd_body(paths, seated))
        os.chmod(tmp, 0o644)
        os.replace(tmp, paths.plist)
        if systemctl("daemon-reload") or systemctl("enable", "--now", SYSTEMD_UNIT):
            return 1
        rc = systemctl("restart", SYSTEMD_UNIT)
        _unlink(handover)
        return rc
    try:
        with open(paths.plist, "rb") as f:
            old = f.read()
    except OSError:
        old = None
    tmp = paths.plist + ".tmp-node"
    with open(tmp, "wb") as f:
        plistlib.dump(plist_body(paths, seated), f)
    os.chmod(tmp, 0o644)
    target = "system/" + LABEL
    launchctl("bootout", target)
    # bootout returns while launchd still tears the job down: a bootstrap right
    # after it answers EIO (rc 5) — wait, and retry (#3810)
    launchctl_gone(target)
    os.rename(tmp, paths.plist)
    rc = launchctl_bootstrap("system", paths.plist)
    _unlink(handover)
    if rc == 0:
        print("installed %s%s" % (paths.plist, " as %s" % seat_name() if seated else ""))
        return 0
    # not taken: the one it replaced goes back (MANAGED-NODE §8)
    back = "nothing to put back"
    if old is not None:
        with open(tmp, "wb") as f:
            f.write(old)
        os.chmod(tmp, 0o644)
        os.replace(tmp, paths.plist)
        brc = launchctl_bootstrap("system", paths.plist)
        back = "put the one it replaced back%s" % ("" if brc == 0 else " (its bootstrap rc=%d)" % brc)
    print("fleet-node-supervisor: launchctl bootstrap %s rc=%d — %s" % (paths.plist, rc, back), file=sys.stderr)
    return 1


def _unlink(path):
    try:
        os.unlink(path)
    except OSError:
        pass


def install_check(paths):
    """0 = the LaunchDaemon on disk is the one install writes and launchd has it
    loaded (`fleet node install`'s 守护 step skips); 1 = install would change it."""
    if env("FLEET_NODE_SERVICE", "") == "foreground":
        return 0
    seated = seat_ident() is not None
    if seated and core_reading(paths, seated=True) == "down":
        return 1    # a seated daemon without its core is not converged (#3810)
    if not MAC:
        try:
            with open(paths.plist) as f:
                if f.read() != systemd_body(paths, seated):
                    return 1
        except OSError:
            return 1
        return systemctl("is-active", "--quiet", SYSTEMD_UNIT)
    try:
        with open(paths.plist, "rb") as f:
            if plistlib.load(f) != plist_body(paths, seated):
                return 1
    except Exception:
        return 1
    return 0 if launchctl("print", "system/" + LABEL) == 0 else 1


def uninstall(paths):
    if not MAC:
        systemctl("disable", "--now", SYSTEMD_UNIT)
    else:
        launchctl("bootout", "system/" + LABEL)
    try:
        os.remove(paths.plist)
    except OSError:
        pass
    print("removed %s (state kept in %s)" % (paths.plist, paths.state))
    return 0


def register_rows(paths, state):
    """services[] for `service ls`: computed from the register when this process may
    read it (root), else the copy the daemon keeps in state.json (0644) — the
    register is root's 0700 — with the reader's own log's last line."""
    if os.access(paths.logins, os.R_OK | os.X_OK) and (os.geteuid() == 0 or env("FLEET_NODE_TEST", "") == "1"):
        return services_summary(paths, state, tail=True)
    rows = [dict(r) for r in state.get("services") or []]
    for r in rows:
        t = log_tail(r.get("log") or "")
        r["last_line"] = t[-1] if t else None
    return rows


def task_opts(opts, one):
    """The task fields of `service add --kind task`; ValueError on a bad one."""
    def num(flag):
        v = one(flag)
        if v is None:
            return None
        try:
            return int(v)
        except ValueError:
            raise ValueError("%s %r is not a whole number" % (flag, v))
    sched = {}
    if one("--at"):
        sched["at"] = one("--at")
    if one("--cron"):
        sched["cron"] = one("--cron")
    if one("--tz"):
        sched["tz"] = one("--tz")
    out = {"kind": "task", "exec": None, "prompt": one("--prompt") or "", "schedule": sched,
           "retries": 2 if num("--retries") is None else num("--retries"),
           "window": one("--window") or None}
    if "--agent" in opts:
        if one("--agent") not in ("claude", "codex"):
            raise ValueError("--agent must be claude or codex")
        out["agent"] = one("--agent")
    for flag, key in (("--retry-delay", "retry_delay"), ("--timeout", "timeout"), ("--idle", "idle")):
        if num(flag) is not None:
            out[key] = num(flag)
    if one("--done-file"):
        out["done_when"] = {"file": one("--done-file")}
    if one("--fleet"):
        out["fleet"] = one("--fleet")
    if one("--bark"):
        out["notify"] = {"bark": one("--bark")}
    return out


# --------------------------------------------------------------- service CLI ----
SERVICE_USAGE = ("usage: fleet-node-supervisor.py service add --login L --name N [--env K=V]… [--env-key K]… "
                 "[--cred C]… [--path P]… -- <exec> [args…]\n"
                 "       fleet-node-supervisor.py service add --kind task --login L --name N --prompt P "
                 "(--at HH:MM | --cron 'm h dom mon dow') [--tz Z] [--retries N] [--retry-delay S] [--window W] "
                 "[--done-file F] [--timeout S] [--idle S] [--fleet F] [--agent claude|codex] [--bark C] [--env K=V]… [--cred C]…\n"
                 "       fleet-node-supervisor.py service rm|stop|start|restart|run --login L --name N\n"
                 "       fleet-node-supervisor.py service schedule --login L --name N [--at HH:MM | --cron '…'] [--tz Z] [--agent claude|codex]\n"
                 "       fleet-node-supervisor.py service move --login L --name N --to L2\n"
                 "       fleet-node-supervisor.py service ensure --login L --name webchat [--wait TRIES]\n"
                 "       fleet-node-supervisor.py service drop-fleet --login L [--dry-run]   (its on-demand entries only)\n"
                 "       fleet-node-supervisor.py service cred set|rm --login L --name C   (the value on stdin)\n"
                 "       fleet-node-supervisor.py service ls [--login L] [--kind service|task] [--json]\n"
                 "       fleet-node-supervisor.py service logs --login L --name N [-n LINES]")


def _svc_args(rest):
    """(options {flag: [values]}, exec argv after `--`) — every option takes a value."""
    opts, ex = {}, []
    i = 0
    while i < len(rest):
        a = rest[i]
        if a == "--":
            ex = rest[i + 1:]
            break
        if a in ("--json", "--dry-run"):
            opts.setdefault(a, []).append("1")
            i += 1
            continue
        if not a.startswith("-") or i + 1 >= len(rest):
            raise ValueError("unexpected %r" % a)
        opts.setdefault(a, []).append(rest[i + 1])
        i += 2
    return opts, ex


def _svc_root(what, login=None):
    # A user pod owns its register as its sole login, not root. Only the
    # fixed on-demand ensure path opts in; verify the OS identity as well as
    # the requested login. Shared nodes retain their root-only register.
    if what == "ensure" and login and pod_self_uid(login) is not None:
        return True
    if os.geteuid() != 0 and env("FLEET_NODE_TEST", "") != "1":
        print("fleet-node-supervisor: service %s writes root's register — run it as root "
              "(bin/fleet-service.sh runs it through sudo -n)" % what, file=sys.stderr)
        return False
    return True


def _svc_mkdir(d):
    if not os.path.isdir(d):
        os.makedirs(d, 0o700)
    os.chmod(d, 0o700)


def _svc_ident(login):
    if not LOGIN_RE.match(login or ""):
        print("fleet-node-supervisor: bad login %r" % login, file=sys.stderr)
        return None
    ident = account_ident(login)
    if ident is None:
        print("fleet-node-supervisor: %s is no login of this machine (uid ≥ 500)" % login, file=sys.stderr)
    return ident


def service_cli(paths, rest):
    sub = rest[0] if rest else "ls"
    verb = rest[1] if sub == "cred" and len(rest) > 1 else None
    try:
        opts, ex = _svc_args(rest[2:] if verb else rest[1:])
    except ValueError as e:
        print("fleet-node-supervisor: %s\n%s" % (e, SERVICE_USAGE), file=sys.stderr)
        return 2
    one = lambda k: (opts.get(k) or [None])[-1]
    login, name = one("--login"), one("--name")
    if sub == "ls":
        rows = register_rows(paths, read_json(paths.state_file, {}))
        if login:
            rows = [r for r in rows if r["login"] == login]
        if one("--kind"):
            rows = [r for r in rows if r.get("kind", "service") == one("--kind")]
        if "--json" in opts:
            print(json.dumps(rows, indent=1, sort_keys=True))
            return 0
        for r in rows:
            if r.get("kind") == "task":
                sc = r.get("schedule") or {}
                print("%-24s %-9s %s · Agent %s · 上次 %s %s · 下次 %s%s" % (
                    "%s/%s" % (r["login"], r["name"]), r["status"], r.get("when") or task_when(sc),
                    r.get("agent") or "fleet 默认",
                    task_time(r.get("last_run"), sc), r.get("last_result") or "-", task_time(r.get("next_run"), sc),
                    ("  · %s" % r["last_error"]) if r.get("last_error") and r["status"] in ("failed", "retrying")
                    else ""))
                continue
            print("%-24s %-9s %s%s" % ("%s/%s" % (r["login"], r["name"]), r["status"],
                                       " ".join(r.get("exec") or []) or r.get("why", ""),
                                       ("  · %s" % r["last_line"]) if r.get("last_line") else ""))
        if not rows:
            print("(no %s registered%s)" % (one("--kind") or "service", " for %s" % login if login else ""))
        return 0
    if sub == "logs":
        if not (login and name and SVC_NAME_RE.match(name) and LOGIN_RE.match(login)):
            print(SERVICE_USAGE, file=sys.stderr)
            return 2
        lg = service_log(paths, login, name)
        if not os.path.exists(lg):
            print("fleet-node-supervisor: no log yet (%s)" % lg, file=sys.stderr)
            return 1
        for l in log_tail(lg, int(one("-n") or 50), 4096):
            print(l)
        return 0
    if sub == "cred":
        if verb not in ("set", "rm") or not login or not name or not ENV_KEY_RE.match(name):
            print(SERVICE_USAGE, file=sys.stderr)
            return 2
        if not _svc_root("cred") or _svc_ident(login) is None:
            return 1
        d = service_cred_dir(paths, login)
        _svc_mkdir(os.path.dirname(d))
        _svc_mkdir(d)
        f = os.path.join(d, name)
        if verb == "rm":
            try:
                os.remove(f)
            except OSError:
                pass
            print("removed credential %s of %s" % (name, login))
            return 0
        val = sys.stdin.read().rstrip("\n")
        if not val:
            print("fleet-node-supervisor: no value on stdin", file=sys.stderr)
            return 2
        tmp = os.path.join(d, ".%s.%d" % (name, os.getpid()))
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w") as fh:
            fh.write(val + "\n")
        os.rename(tmp, f)
        print("stored credential %s of %s (the value is never printed or logged)" % (name, login))
        return 0
    if sub == "ensure":
        if not login or not name:
            print(SERVICE_USAGE, file=sys.stderr)
            return 2
        try:
            tries = int(one("--wait") or 0)
        except ValueError:
            tries = -1
        if not 0 <= tries <= 10:
            print("fleet-node-supervisor: --wait takes 0..10 tries", file=sys.stderr)
            return 2
        return service_ensure(paths, login, name, tries)
    if sub == "drop-fleet":
        # a login on its way out (fleet-login-remove.sh, issue #4273): only the
        # entries the daemon built itself; --dry-run only reads
        if not login or not LOGIN_RE.match(login):
            print(SERVICE_USAGE, file=sys.stderr)
            return 2
        dry = "--dry-run" in opts
        if not dry and not _svc_root("drop-fleet"):
            return 1
        service_drop_fleet(paths, login, dry)
        return 0
    if sub == "move":
        if not login or not name or not one("--to"):
            print(SERVICE_USAGE, file=sys.stderr)
            return 2
        return service_move(paths, login, name, one("--to"))
    if sub not in ("add", "rm", "stop", "start", "restart", "run", "schedule") or not login or not name:
        print(SERVICE_USAGE, file=sys.stderr)
        return 2
    if not SVC_NAME_RE.match(name):
        print("fleet-node-supervisor: bad name %r (a-z 0-9 . _ -, ≤ 48)" % name, file=sys.stderr)
        return 2
    if not _svc_root(sub) or _svc_ident(login) is None:
        return 1
    d = service_dir(paths, login)
    f = os.path.join(d, name + ".json")
    if (read_json(f, {}) or {}).get("managed_schedule"):
        print("fleet-node-supervisor: managed schedule — use schedule in Tokenman", file=sys.stderr)
        return 2
    if sub == "rm":
        if not os.path.exists(f):
            print("fleet-node-supervisor: %s/%s is not registered" % (login, name), file=sys.stderr)
            return 1
        os.remove(f)
        print("removed %s/%s — the daemon stops it on its next pass" % (login, name))
        return 0
    if sub == "run":
        svc = read_json(f, None)
        if svc is None:
            print("fleet-node-supervisor: %s/%s is not registered" % (login, name), file=sys.stderr)
            return 1
        if svc.get("kind") != "task":
            print("fleet-node-supervisor: %s/%s is a service — run is a task's (restart starts a service again)"
                  % (login, name), file=sys.stderr)
            return 2
        if svc.get("state", "enabled") != "enabled":
            print("fleet-node-supervisor: %s/%s is stopped — start it first" % (login, name), file=sys.stderr)
            return 1
        rq = os.path.join(paths.logins, login, "run")
        _svc_mkdir(rq)
        write_json(os.path.join(rq, name), {"at": now()}, 0o600)
        print("%s/%s: one run now — the daemon starts it on its next pass (after a run in flight); "
              "fleet task ls shows it" % (login, name))
        return 0
    if sub == "schedule":
        # a task's new schedule (issue #2527): only the slot moves — a slot that
        # passed before the change is never caught up (`rescheduled`)
        svc = read_json(f, None)
        if svc is None:
            print("fleet-node-supervisor: %s/%s is not registered" % (login, name), file=sys.stderr)
            return 1
        if svc.get("kind") != "task":
            print("fleet-node-supervisor: %s/%s is a service — only a task has a schedule" % (login, name),
                  file=sys.stderr)
            return 2
        if not (one("--at") or one("--cron") or "--agent" in opts):
            print(SERVICE_USAGE, file=sys.stderr)
            return 2
        sched = dict(svc["schedule"])
        if one("--at") or one("--cron"):
            sched = {"at": one("--at")} if one("--at") else {"cron": one("--cron")}
        if "--agent" in opts:
            if one("--agent") not in ("claude", "codex"):
                print("fleet-node-supervisor: --agent must be claude or codex", file=sys.stderr)
                return 2
            svc["agent"] = one("--agent")
        tz = one("--tz") if "--tz" in opts else (svc.get("schedule") or {}).get("tz")
        if tz:
            sched["tz"] = tz
        if one("--at") and one("--cron"):
            sched["cron"] = one("--cron")      # task_check refuses both
        if one("--at") or one("--cron"):
            svc["rescheduled"] = task_clock()
        svc.update(schedule=sched, changed=now())
        why = service_check(svc, login, name)
        if why:
            print("fleet-node-supervisor: %s" % why, file=sys.stderr)
            return 2
        write_json(f, svc, 0o600)
        print("%s/%s: %s, next run %s" % (login, name, task_when(sched),
                                           task_time(task_slot(sched, task_clock(), 1)[0], sched)))
        return 0
    if sub in ("stop", "start", "restart"):
        svc = read_json(f, None)
        if svc is None:
            print("fleet-node-supervisor: %s/%s is not registered" % (login, name), file=sys.stderr)
            return 1
        svc["state"] = "stopped" if sub == "stop" else "enabled"
        svc["changed"] = now()     # a new entry file = the daemon starts it again
        write_json(f, svc, 0o600)
        print("%s/%s %s" % (login, name, {"stop": "stopped", "start": "enabled",
                                           "restart": "restarting"}[sub]))
        return 0
    kind = one("--kind") or "service"
    if kind not in SVC_KINDS:
        print("fleet-node-supervisor: --kind %s — service or task" % kind, file=sys.stderr)
        return 2
    if kind == "service" and not ex:
        print("fleet-node-supervisor: nothing to run — add … -- <exec> [args…]", file=sys.stderr)
        return 2
    if kind == "task" and ex:
        print("fleet-node-supervisor: a task runs a prompt, not a command — drop the `-- …`", file=sys.stderr)
        return 2
    envs = {}
    for kv in opts.get("--env") or []:
        k, sep, v = kv.partition("=")
        if not sep or not ENV_KEY_RE.match(k):
            print("fleet-node-supervisor: --env %r is not K=V" % kv, file=sys.stderr)
            return 2
        envs[k] = v
    keys = list(opts.get("--env-key") or [])
    old = read_json(f, {}) or {}
    svc = {"name": name, "login": login, "kind": "service", "exec": list(ex), "schedule": None,
           "retries": None, "env": envs, "env_keys": sorted(set(keys + list(envs))),
           "creds": list(opts.get("--cred") or []), "paths": list(opts.get("--path") or []),
           "state": "enabled", "added": old.get("added") or now(), "changed": now()}
    if kind == "task":
        try:
            svc.update(task_opts(opts, one))
        except ValueError as e:
            print("fleet-node-supervisor: %s" % e, file=sys.stderr)
            return 2
        # a slot is never older than the entry (the fake clock in the selftests)
        svc["added"] = old.get("added") if old.get("kind") == "task" else task_clock()
    why = service_check(svc, login, name)
    if why:
        print("fleet-node-supervisor: %s" % why, file=sys.stderr)
        return 2
    _svc_mkdir(os.path.dirname(d))
    _svc_mkdir(d)
    write_json(f, svc, 0o600)
    missing = [c for c in svc["creds"] if not os.path.exists(os.path.join(service_cred_dir(paths, login), c))]
    if kind == "task":
        print("%s task %s/%s — %s, next run %s, as %s; log %s"
              % ("updated" if old else "registered", login, name, task_when(svc["schedule"]),
                 task_time(task_slot(svc["schedule"], task_clock(), 1)[0], svc["schedule"]), login,
                 service_log(paths, login, name)))
    else:
        print("%s %s/%s — the daemon runs it as %s on its next pass; log %s"
              % ("updated" if old else "registered", login, name, login, service_log(paths, login, name)))
    if missing:
        print("note: credential %s not stored yet — it waits until `fleet service cred set` has it"
              % ", ".join(missing))
    return 0


# --------------------------------------------------------------- service ensure -
# On demand (issue #3647, EPIC #3642 D1): the node opens a person's chat with
# `service ensure --login L --name webchat --wait 3` — a fixed argv, the login the
# lane's own. Not registered ⇒ the entry is built from SVC_ON_DEMAND and the
# login's home; stopped or idle ⇒ enabled again (a rewrite: the daemon starts it);
# running ⇒ untouched. --wait N then waits for its socket to answer /healthz,
# N tries of FLEET_NODE_ENSURE_SECS (15) each, the entry rewritten (a restart)
# between tries: rc 0 `ready`, rc 1 `not ready`.
def _sock_healthy(sock, timeout=3):
    import socket as _socket
    try:
        c = _socket.socket(_socket.AF_UNIX, _socket.SOCK_STREAM)
        c.settimeout(timeout)
        c.connect(sock)
        c.sendall(b"GET /healthz HTTP/1.0\r\nHost: webchat\r\n\r\n")
        head = c.recv(64)
        c.close()
        return head.split(b" ")[1:2] == [b"200"]
    except (OSError, IndexError):
        return False


def service_ensure(paths, login, name, tries):
    tpl = SVC_ON_DEMAND.get(name)
    if tpl is None:
        print("fleet-node-supervisor: %s is no on-demand service (%s)" % (name, ", ".join(sorted(SVC_ON_DEMAND))),
              file=sys.stderr)
        return 2
    if not _svc_root("ensure", login):
        return 1
    ident = _svc_ident(login)
    if ident is None:
        return 1
    home = ident[2]
    fill_home = lambda x: x.replace("{home}", home)
    d = service_dir(paths, login)
    f = os.path.join(d, name + ".json")
    svc = read_json(f, None) if os.path.exists(f) else None
    if svc is None:
        svc = {"name": name, "login": login, "kind": "service", "exec": [fill_home(x) for x in tpl["exec"]],
               "schedule": None, "retries": None, "env": {}, "env_keys": [], "creds": [],
               "paths": [fill_home(x) for x in tpl["paths"]], "state": "enabled", "added": now(), "changed": now()}
        why = service_check(svc, login, name)
        if why:
            print("fleet-node-supervisor: %s" % why, file=sys.stderr)
            return 1
        _svc_mkdir(os.path.dirname(d))
        _svc_mkdir(d)
        write_json(f, svc, 0o600)
        said = "registered"
    else:
        why = service_check(svc, login, name)
        if why:
            print("fleet-node-supervisor: %s/%s is not a valid entry (%s) — fix or rm it" % (login, name, why),
                  file=sys.stderr)
            return 1
        key = "svc:%s/%s" % (login, name)
        cs = (read_json(paths.state_file, {}).get("children") or {}).get(key) or {}
        if svc.get("state", "enabled") != "enabled" or (cs.get("idle") and not pid_alive(cs.get("pid"))):
            write_json(f, dict(svc, state="enabled", changed=now()), 0o600)
            said = "started"
        else:
            said = "running"
    sock = fill_home(tpl["socket"])
    if tries == 0:
        print("%s/%s %s" % (login, name, said))
        return 0
    per = env_num("FLEET_NODE_ENSURE_SECS", 15)
    for i in range(tries):
        end = now() + per
        while now() < end:
            if _sock_healthy(sock):
                print("%s/%s %s · ready %s" % (login, name, said, sock))
                return 0
            time.sleep(0.2)
        if i + 1 < tries:
            svc = read_json(f, None) or svc
            write_json(f, dict(svc, state="enabled", changed=now()), 0o600)
    print("%s/%s %s · not ready after %d tries (%s)" % (login, name, said, tries, sock), file=sys.stderr)
    return 1


# --------------------------------------------------------------- service move ---
# A login hands its register to another (issue #2528, EPIC #2524 C4): the
# 2026-10-08 erin → dave move left the daily push under the old name, failing
# every half hour until it was carried over by hand. `service move` carries ONE
# entry whole: the daemon stops it first (no two copies ever run), every path the
# entry declares (`paths[]` — its working directory, its skill directory) moves
# from the old home to the same place in the new one and is chowned there, its
# log and the credentials it names move to the new login's, every string of
# exec / env that named the old home names the new one, and the entry is
# registered under the new login (its old state kept) — then the old one goes.
# Every check runs before the first change; a step that fails puts back what it
# moved. A path outside the old home is shared: left where it is, said so.
SVC_LEFT_RC = 6     # `account release` / fleet-login-remove.sh: entries not moved yet


def service_names(paths, login):
    """The names a login's register holds (valid or not)."""
    return sorted(os.path.basename(f)[:-len(".json")]
                  for f in glob.glob(os.path.join(service_dir(paths, login), "*.json")))


def service_fleet_made(svc, login, name, home):
    """True when the entry is one the daemon built ITSELF for this login (issue
    #4273): an on-demand name, and byte for byte what `service ensure` writes from
    SVC_ON_DEMAND and the login's home — no env, no credential, no other path. A
    person's own entry under the same name is not this, and still refuses."""
    tpl = SVC_ON_DEMAND.get(name)
    if not tpl or not isinstance(svc, dict) or not home:
        return False
    fill = lambda x: x.replace("{home}", home)
    return (svc.get("name") == name and svc.get("login") == login
            and svc.get("kind", "service") == "service"
            and list(svc.get("exec") or []) == [fill(x) for x in tpl["exec"]]
            and list(svc.get("paths") or []) == [fill(x) for x in tpl["paths"]]
            and not svc.get("env") and not svc.get("env_keys") and not svc.get("creds")
            and not svc.get("schedule"))


def service_drop_fleet(paths, login, dry=False):
    """Unregister the entries the daemon made on demand for a login on its way out
    (a wash or a removal, issue #4273) — the rest stay and still refuse. The daemon
    stops a dropped one on its next pass. Returns the names (dropped or, dry, that
    would be)."""
    ident = account_ident(login)
    if ident is None:
        return []
    out = []
    for name in service_names(paths, login):
        f = os.path.join(service_dir(paths, login), name + ".json")
        if not service_fleet_made(read_json(f, None), login, name, ident[2]):
            continue
        if not dry:
            try:
                os.remove(f)
            except OSError as e:
                print("fleet-node-supervisor: cannot drop %s/%s: %s" % (login, name, e), file=sys.stderr)
                continue
        out.append(name)
        print("%s %s/%s — the daemon made it on demand (%s)"
              % ("would drop" if dry else "dropped", login, name, "left for --apply" if dry else
                 "it stops on the next pass"))
    return out


def service_refuse_left(paths, login, what):
    """Print the refusal + the commands that clear it; True when there is one."""
    left = service_names(paths, login)
    if not left:
        return False
    print("fleet-node-supervisor: refusing %s — %s still has %d registered service(s): %s"
          % (what, login, len(left), " ".join(left)), file=sys.stderr)
    print("  move each to the login that takes over (or rm it), then run this again:", file=sys.stderr)
    for n in left:
        print("    sudo %s -I %s service move --login %s --name %s --to <新登录>"
              % (sys.executable, os.path.abspath(__file__), login, n), file=sys.stderr)
    return True


def _rehome(s, old, new):
    if isinstance(s, str) and (s == old or s.startswith(old.rstrip("/") + "/")):
        return new.rstrip("/") + s[len(old.rstrip("/")):]
    return s


def _chown_tree(top, uid, gid):
    """lchown top and everything under it (never follows a link)."""
    if os.geteuid() != 0:
        return
    os.lchown(top, uid, gid)
    if os.path.isdir(top) and not os.path.islink(top):
        for d, dirs, files in os.walk(top):
            for n in dirs + files:
                os.lchown(os.path.join(d, n), uid, gid)


def _makedirs_as(d, stop, uid, gid):
    """mkdir -p d, each directory it creates below stop owned by uid:gid."""
    made = []
    x = d
    while not os.path.isdir(x) and x.rstrip("/") != stop.rstrip("/") and x != "/":
        made.append(x)
        x = os.path.dirname(x)
    for m in reversed(made):
        os.mkdir(m, 0o755)
        if os.geteuid() == 0:
            os.lchown(m, uid, gid)


def _move_tree(src, dst):
    """rename, or copy + remove across filesystems."""
    try:
        os.rename(src, dst)
    except OSError as e:
        if e.errno != errno.EXDEV:
            raise
        if os.path.isdir(src) and not os.path.islink(src):
            shutil.copytree(src, dst, symlinks=True)
            shutil.rmtree(src)
        else:
            shutil.copy2(src, dst, follow_symlinks=False)
            os.remove(src)


def _service_wait_stopped(paths, login, name):
    """True once the daemon no longer runs <login>/<name> (or none is running)."""
    key = "svc:%s/%s" % (login, name)
    st = read_json(paths.state_file, {})
    if not pid_alive((st.get("supervisor") or {}).get("pid")):
        return not pid_alive(((st.get("children") or {}).get(key) or {}).get("pid"))
    end = now() + env_num("FLEET_NODE_RELEASE_WAIT", 20)
    while True:
        cs = (read_json(paths.state_file, {}).get("children") or {}).get(key) or {}
        if not pid_alive(cs.get("pid")):
            return True
        if now() >= end:
            return False
        time.sleep(0.2)


def service_move(paths, login, name, to):
    if not SVC_NAME_RE.match(name):
        print("fleet-node-supervisor: bad name %r" % name, file=sys.stderr)
        return 2
    if not _svc_root("move"):
        return 1
    a, b = _svc_ident(login), _svc_ident(to)
    if a is None or b is None:
        return 1
    if login == to:
        print("fleet-node-supervisor: %s/%s is already %s's" % (login, name, to), file=sys.stderr)
        return 2
    f_old = os.path.join(service_dir(paths, login), name + ".json")
    f_new = os.path.join(service_dir(paths, to), name + ".json")
    svc = read_json(f_old, None) if os.path.exists(f_old) else None
    if svc is None:
        print("fleet-node-supervisor: %s/%s is not registered" % (login, name), file=sys.stderr)
        return 1
    if svc.get("managed_schedule"):
        print("fleet-node-supervisor: managed schedule cannot move to another login", file=sys.stderr)
        return 2
    why = service_check(svc, login, name)
    if why:
        print("fleet-node-supervisor: %s/%s is not a valid entry (%s) — fix or rm it" % (login, name, why),
              file=sys.stderr)
        return 1
    if os.path.exists(f_new):
        print("fleet-node-supervisor: %s already has a service %s — rm it there first" % (to, name), file=sys.stderr)
        return 1
    (_, _, oh), (uid, gid, nh) = a, b
    # -- every check before the first change
    moves, notes, problems = [], [], []
    for p in svc.get("paths") or []:
        q = _rehome(p, oh, nh)
        if not os.path.isabs(p) or q == p:
            notes.append("path %s is outside %s's home — left where it is" % (p, login))
        elif not os.path.lexists(p):
            notes.append("path %s does not exist — nothing to move" % p)
        elif os.path.lexists(q):
            problems.append("%s already exists in %s's home" % (q, to))
        else:
            moves.append((p, q))
    lg_old, lg_new = service_log(paths, login, name), service_log(paths, to, name)
    logs = [(x, y) for x, y in ((lg_old, lg_new), (lg_old + ".1", lg_new + ".1")) if os.path.lexists(x)]
    for x, y in logs:
        if os.path.lexists(y):
            problems.append("%s already exists" % y)
    cd_old, cd_new = service_cred_dir(paths, login), service_cred_dir(paths, to)
    creds = []
    for c in svc.get("creds") or []:
        src, dst = os.path.join(cd_old, c), os.path.join(cd_new, c)
        if not os.path.exists(src):
            notes.append("credential %s is not stored for %s — set it for %s (fleet service cred set %s)"
                         % (c, login, to, c))
            continue
        if os.path.exists(dst) and open(dst).read() != open(src).read():
            problems.append("%s already holds a different credential %s" % (to, c))
            continue
        creds.append((c, src, dst))
    if problems:
        for x in problems:
            print("fleet-node-supervisor: refusing move — %s" % x, file=sys.stderr)
        return 1
    # -- stop it under the old login: never two copies running
    old_state = svc.get("state", "enabled")
    if old_state != "stopped":
        write_json(f_old, dict(svc, state="stopped", changed=now()), 0o600)
        if not _service_wait_stopped(paths, login, name):
            write_json(f_old, svc, 0o600)
            print("fleet-node-supervisor: %s/%s did not stop — nothing moved" % (login, name), file=sys.stderr)
            return 1
    done = []          # (src, dst) moved, undone in reverse on a failure
    fresh = []         # credentials this move wrote, removed on a failure
    try:
        for p, q in moves:
            _makedirs_as(os.path.dirname(q), nh, uid, gid)
            _move_tree(p, q)
            done.append((p, q))
            _chown_tree(q, uid, gid)
        for p, q in logs:
            _svc_logdir_for(os.path.dirname(q), uid, gid)
            _move_tree(p, q)
            done.append((p, q))
            _chown_tree(q, uid, gid)
        if creds:
            _svc_mkdir(os.path.dirname(cd_new))
            _svc_mkdir(cd_new)
        for c, src, dst in creds:
            if os.path.exists(dst):
                continue        # the same value already there
            tmp = os.path.join(cd_new, ".%s.%d" % (c, os.getpid()))
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w") as fh, open(src) as fs:
                fh.write(fs.read())
            os.rename(tmp, dst)
            fresh.append(dst)
        new = dict(svc, login=to, state=old_state, changed=now(),
                   exec=[_rehome(x, oh, nh) for x in svc["exec"]] if svc.get("exec") else svc.get("exec"),
                   env=dict((k, _rehome(v, oh, nh)) for k, v in (svc.get("env") or {}).items()),
                   paths=[_rehome(p, oh, nh) for p in svc.get("paths") or []],
                   moved_from={"login": login, "at": now()})
        if (svc.get("done_when") or {}).get("file"):    # a task's output (#2529)
            new["done_when"] = dict(svc["done_when"], file=_rehome(svc["done_when"]["file"], oh, nh))
        why = service_check(new, to, name)
        if why:
            raise ValueError(why)
        _svc_mkdir(os.path.dirname(service_dir(paths, to)))
        _svc_mkdir(service_dir(paths, to))
        write_json(f_new, new, 0o600)
    except Exception as e:
        for p, q in reversed(done):
            try:
                _move_tree(q, p)
                _chown_tree(p, a[0], a[1])
            except Exception as e2:
                print("fleet-node-supervisor: could not put %s back to %s: %s" % (q, p, e2), file=sys.stderr)
        for dst in fresh:
            os.remove(dst)
        write_json(f_old, svc, 0o600)
        print("fleet-node-supervisor: move failed (%s) — put back, %s/%s is as it was" % (e, login, name),
              file=sys.stderr)
        return 1
    os.remove(f_old)
    # a credential no other entry of the old login names leaves with it
    still = set(c for x in _register(paths, login) for c in (x.get("creds") or []))
    for c, src, _ in creds:
        if c not in still:
            os.remove(src)
    print("moved %s/%s → %s/%s%s" % (login, name, to, name,
                                     " (stopped, as it was)" if old_state == "stopped" else
                                     " — the daemon starts it as %s on its next pass" % to))
    for p, q in moves:
        print("  path %s → %s" % (p, q))
    for x, y in logs[:1]:
        print("  log  %s → %s" % (x, y))
    for c, _, _ in creds:
        print("  credential %s → %s's" % (c, to))
    for n in notes:
        print("  note: %s" % n)
    return 0


def _register(paths, login):
    return [svc for l, _, _, svc, _ in service_files(paths) if l == login and svc]


def _svc_logdir_for(d, uid, gid):
    if not os.path.isdir(d):
        os.makedirs(d, 0o755)
    if os.geteuid() == 0:
        os.lchown(d, uid, gid)


# --------------------------------------------------------------- main -----------
def shell_hooks_cli(path, dry):
    """`shell-hooks <~/.zshrc> [--dry-run]`: take shell_hooks' lines out of one file
    (bin/fleet-node-shell-retire.sh runs it AS the login — this touches no state).
    The old file is kept as <file>.pre-shell-retire[.<stamp>]. One line out; exit 0
    done / nothing to do · 1 a block with no end line (left as it is)."""
    try:
        with open(path) as f:
            lines = f.read().split("\n")
    except OSError:
        print("skip — no ~/.zshrc")
        return 0
    keep, gone, err = shell_hooks(lines)
    if err:
        print("FAIL — %s; left as it is" % err)
        return 1
    if not gone:
        print("skip — no fleet hook in ~/.zshrc")
        return 0
    if dry:
        print("would take out %d line(s)" % len(gone))
        return 0
    bak = path + ".pre-shell-retire"
    if os.path.exists(bak):
        bak += "." + time.strftime("%Y%m%dT%H%M%SZ", time.gmtime())
    mode = os.stat(path).st_mode & 0o777
    with open(bak, "w") as f:
        f.write("\n".join(lines))
    os.chmod(bak, mode)
    text = re.sub(r"\n{3,}", "\n\n", "\n".join(keep))
    tmp = path + ".tmp.%d" % os.getpid()
    with open(tmp, "w") as f:
        f.write(text)
    os.chmod(tmp, mode)
    os.rename(tmp, path)
    print("took out %d line(s) — the old file is %s" % (len(gone), bak.replace(os.path.dirname(path), "~", 1)))
    return 0


def main(argv):
    cmd = argv[1] if len(argv) > 1 else "status"
    rest = argv[2:]
    if cmd == "shell-hooks" and rest:
        return shell_hooks_cli(rest[0], "--dry-run" in rest[1:])
    paths = Paths()
    if cmd in ("-h", "--help", "help"):
        print(__doc__)
        return 0
    if cmd == "install":
        agent = True if "--agent" in rest else False if "--no-agent" in rest else None
        return install_check(paths) if "--check" in rest else install(paths, make_seat="--seat" in rest, agent=agent)
    if cmd == "uninstall":
        return uninstall(paths)
    if cmd == "schedule":
        import importlib.util
        spec = importlib.util.spec_from_file_location("fleet_schedule", os.path.join(os.path.dirname(__file__), "fleet_schedule.py"))
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        try:
            rc = mod.command(sys.modules[__name__], paths, rest)
            seat_share(paths)
            return rc
        except (ValueError, OSError) as e:
            print("schedule: %s" % e, file=sys.stderr)
            return 2
    if cmd == "service":
        rc = service_cli(paths, rest)
        try:
            seat_share(paths)   # the seat reads the register (#3668)
        except OSError as e:
            print("fleet-node-supervisor: seat share: %s" % e, file=sys.stderr)
        return rc
    if cmd == "entry":
        return entry_cli(paths, rest)
    if cmd == "account":
        sub = rest[0] if rest else "list"
        if sub == "list":
            for login, a in sorted(accounts_read(paths).items()):
                print("%s  %s since %s" % (login, "managed" if a.get("managed") else "released",
                                           iso(a.get("since"))))
            return 0
        if sub == "manages" and len(rest) > 1:
            return 0 if (accounts_read(paths).get(rest[1]) or {}).get("managed") else 1
        rc = None
        if sub == "adopt" and len(rest) > 1:
            rc = account_adopt(paths, rest[1], dry="--dry-run" in rest, rejoin="--rejoin" in rest,
                               hub=_hub_opt(rest))
            if rc == 0 and "--dry-run" not in rest:
                adopt_credsep(paths, rest[1])
        elif sub == "follow-hub":
            ids = _retire_opt(rest)
            if ids is None:
                print("fleet-node-supervisor: --retire-previous names an endpoint: --retire-previous=<endpoint id> "
                      "(repeatable; the ids `root-twin:` lists)", file=sys.stderr)
                return 2
            rc = account_follow_hub(paths, dry="--dry-run" in rest, hub=_hub_opt(rest), retire=ids)
        elif sub == "release" and len(rest) > 1:
            rc = account_release(paths, rest[1], force="--force" in rest)
        elif sub == "dev" and len(rest) > 1:
            return account_dev(paths, rest[1], rest[2] if len(rest) > 2 else None)
        elif sub == "forget" and len(rest) > 1:
            rc = account_forget(paths, rest[1], force="--force" in rest)
        if rc is not None:
            try:
                seat_share(paths)   # they write logins/ 0700; the seat lists its names (#3668)
            except OSError as e:
                print("fleet-node-supervisor: seat share: %s" % e, file=sys.stderr)
            return rc
    if cmd == "tenants":
        cur = tenants_now(paths, read_json(paths.state_file, {}))
        bad = cur["bad"]
        code = 2 if not cur["logins"] else 1 if bad else 0 if cur["complete"] or cur.get("daemon_at") else 3
        if "--json" in rest:
            print(json.dumps(cur, indent=1, sort_keys=True))
        elif not cur["logins"]:
            print("no taken-over login")
        elif "--check" in rest:
            if bad:
                print("; ".join("%s: %s" % (l, ", ".join(w)) for l, w in sorted(bad.items())))
            else:
                print("%d taken-over login(s), none admin or sudo-capable: %s%s" % (
                    len(cur["logins"]), " ".join(cur["logins"]),
                    "" if cur["complete"] else " (sudo rules: the daemon's reading of %s)" % iso(cur["daemon_at"])
                    if cur.get("daemon_at") else " (sudo rules unread: not root, no daemon reading yet)"))
        else:
            for login in cur["logins"]:
                print("%-16s %s" % (login, "FAIL " + "; ".join(bad[login]) if login in bad else "ok"))
        return code if "--check" in rest else 0
    if cmd == "seats":
        if not installed(paths):
            print("not a managed machine (no com.claude-fleet.node)")
            return 2 if "--check" in rest else 0
        cur = seats_reading(paths)
        code, line = seats_check(cur)
        if "--json" in rest:
            print(json.dumps(cur, indent=1, sort_keys=True))
        else:
            print(line)
        return code if "--check" in rest else 0
    table = load_table(paths)
    if cmd == "run":
        return Supervisor(paths, table).run()
    if cmd == "tick":
        return Supervisor(paths, table).tick_once()
    if cmd == "status":
        state = read_json(paths.state_file, {})
        code, lines = status_lines(paths, table, state)
        if "--json" in rest:
            print(json.dumps({"health": code, "state": state,
                              "services": services_summary(paths, state, tail=True)}, indent=1, sort_keys=True))
        elif "--check" in rest:
            # a core installed (or needed by a seated daemon) that does not answer
            # is the doctor's FAIL (#3810): seated, every child waits for it
            if code == 0 and core_reading(paths) == "down":
                print("%s · core NOT ANSWERING at %s — %s; sudo fleet node install brings it back (its log: %s)"
                      % (lines[0], core.sock_path(), core_down_why(), os.path.join(paths.log, "core.log")))
                return 7
            refused = sorted(lanes_now(paths, state)) if code == 0 else []
            if refused:
                print("%s · 令牌失效 · 需要 relogin: %s" % (lines[0], " ".join(refused)))
                return 3
            tcc = tcc_stuck_line(state) if code == 0 else ""
            if tcc:
                print("%s · %s" % (lines[0], tcc))
                return 6
            fda = fda_line(state) if code == 0 else ""
            if fda:
                print("%s · %s" % (lines[0], fda))
                return 4
            print(lines[0])
        else:
            print("\n".join(lines))
        return code if "--check" in rest else 0
    if cmd == "sweep":
        dry = "--dry-run" in rest
        sup = Supervisor(paths, table)
        sup.ensure_dirs()
        res = sup.do_sweep(dry=dry)
        if not dry:
            write_json(paths.state_file, sup.state)
        for m in res["moved"]:
            print("%s %s -> attic %s" % ("would move" if dry else "moved", m["src"], m["id"]))
        for x in res["removed"]:
            print("%s %s -> attic %s (%s)" % ("would boot out" if dry else "booted out", x["src"], x["id"], x["why"]))
        for x in res["extra"]:
            print("extra (not in the expected set, left in place — %s): %s" % (x["why"], x["path"]))
        for h in res["handwritten"]:
            print("handwritten (runs as %s, not in the register, left in place): %s" % (h["login"], h["path"]))
        for c in res["clientshell"]:
            print("clientshell (%s): %s" % ("would retire" if dry and os.path.exists(paths.expected)
                                            else "left in place", client_shell_says(c, paths)))
        for x in (res.get("handover") or {}).get("moved") or []:
            print("%s old admin agent %s -> attic %s" % ("would hand over" if dry else "handed over", x["label"], x["id"]))
        for w in (res.get("handover") or {}).get("waiting") or []:
            print("old admin agent of %s left running: %s" % (w["login"], w["why"]))
        for x in (res.get("admin_old") or {}).get("moved") or []:
            print("%s admin old job %s -> attic %s (%s)" % ("would boot out" if dry else "booted out", x["label"], x["id"],
                                                            x["why"]))
        for w in (res.get("admin_old") or {}).get("kept") or []:
            print("admin old job %s left in place: %s" % (w["label"], w["why"]))
        return 0
    if cmd == "admin-handover":
        return admin_handover_cli(paths, dry="--dry-run" in rest)
    if cmd == "attic":
        sub = rest[0] if rest else "list"
        if sub == "list":
            for e in read_json(paths.attic_index, []):
                print("%s  %s  moved %s%s" % (e["id"], e["src"], iso(e.get("moved")),
                                              ("  (old admin agent of %s, kept)" % e["handover"]) if e.get("handover")
                                              else ("  (account %s, kept)" % e.get("account")) if e.get("keep") else ""))
            return 0
        if sub == "restore" and len(rest) > 1:
            return attic_restore(paths, rest[1])
        if sub == "purge":
            index = read_json(paths.attic_index, [])
            n = attic_purge(paths, index)
            write_json(paths.attic_index, index, 0o600)
            print("purged %d" % n)
            return 0
    print("usage: fleet-node-supervisor.py run|tick|status [--json|--check]|sweep [--dry-run]|"
          "shell-hooks <zshrc> [--dry-run]|attic [list|restore <id>|purge]|account [list|adopt|release|forget|manages <login>]|tenants [--json|--check]|"
          "install|uninstall",
          file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
