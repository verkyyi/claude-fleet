"""Versioned JSON bridge. Invoked locally or as a fixed command over SSH."""

import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import socket
import stat
import subprocess
import sys
import threading
import time
import traceback
import uuid

from fleet_park_metrics import summarize as park_summary
from fleet_config_write import revision, write
from fleet_task_exit_submit import NativeExitSubmission, RECEIPT
from fleet_hub_common import (CONFIG_KEYS, GH_READS, PROTOCOL, WORKER_ACTIONS, Database, Fault,
                              canonical, fields, identifier, name, now, operation,
                              parse_worker_id, is_identity, private_dir, read_request, repo_named, run, tool_path, validate_gh_read,
                              validate_write, worker_identity, worker_key, inventory_row)

BIN = Path(__file__).absolute().parent


def direct_census(result, conf_dir, fleet):
    """<result> — a heartbeat's read of <fleet> — with what this login runs at
    its own shell, outside any window (bin/fleet_direct_sessions.py). Imported
    here and not at the top: a tree that carries this file without that one (a
    test's sandbox copies modules by name) answers its inventory as before."""
    try:
        from fleet_direct_sessions import census
    except ImportError:
        return result
    return census(result, conf_dir, fleet)


# A start the hub stopped waiting for (claude-fleet#1606): the hub waits 60 s
# for a placed start to open, then calls one this machine journalled but never
# began "never started" and hands its lease back to the asker. An executor
# that only gets to it after that must not open it behind the asker's back.
START_STALE_SECS = 60
# How long a start's executor keeps watching its new window for `t_ready` (issue
# #2238): past it the operation's timing simply has none — the start itself
# finished long before. FLEET_TIMING_READY_SECS overrides it (0 = never watch).
READY_WATCH_SECS = 120
# What @claude_state reads when the person can type into the session and their
# words are not queued behind a turn (EPIC #2230 共同约定 4).
READY_STATES = ("done", "idle", "ready")
OPS_LOG_MAX = 1 << 20
# The heartbeat's reads (issue #3514): ccquota's agent asks `discover` and every
# fleet's `fleet_status` every 5 s per login, and each answer ran the adapter
# (inventory twice, capacity, workers) — ~0.7 s of CPU and ~250 processes a beat,
# a third of a 2-core pod for three logins. Between state changes the answer is
# the same, so the heartbeat methods reuse the last one for this long (seconds),
# and ANY nudge ($FLEET_CONF_DIR/global/hub-nudge, written on every state change,
# spawn, close and restore) makes the next read fresh. FLEET_CONTROL_READ_CACHE=0
# reads every time, byte for byte as before; operations never use it.
# Not every read changes with a nudge (issue #3530): one is written on every
# @claude_state change, so on a busy login the nudge moved every beat and the
# heartbeat re-read all three — ~4500 processes a minute on a 30-session
# machine. The inventory is the fleet confs alone, so it is kept while their
# files stand still (READ_CACHE_STAMP); the capacity count moves only on a spawn
# or a close and the hub's gate re-checks on arrival, so a nudge refreshes it
# only once the kept answer is READ_CACHE_FLOOR seconds old. The workers rows
# ARE the state, and a nudge still makes them fresh at once.
READ_CACHE_TTL = {"inventory": 300, "capacity": 20, "workers": 15}
READ_CACHE_FLOOR = {"capacity": 10}
# macOS' per-user temp dir, as `getconf DARWIN_USER_TEMP_DIR` prints it
# (_CS_DARWIN_USER_TEMP_DIR; Python's confstr knows the number, not the name).
CS_DARWIN_USER_TEMP_DIR = 65537



def pod_people(socket, tmux="tmux"):
    """A person's pod's people on fleet server <socket>: (viewers, last_input).

    viewers: the PEOPLE's tmux clients (bin/fleet_clients.py's rule — the
    resident control client is nobody; issue #5794). last_input: when a person
    last gave this fleet input, unix seconds (0 = none yet) — the newest
    `client_activity` of a person's client, which tmux moves on a key or mouse
    event from that client (and sets at its attach), never on a pane's output,
    a redraw, send-keys or a command; and the newest `@park_input_at` of a
    window, stamped when a person's message is handed to its session
    (fleet_session_gate.py say). A person merely attached does not move it.
    None when the clients cannot be read; last_input None when the windows
    cannot (the hub then reads the viewers alone, as before)."""
    import fleet_clients
    rows = fleet_clients.person_clients([tmux, "-L", socket], "#{client_activity}")
    if rows is None:
        return None
    last = max([int(r.strip()) for r in rows if r.strip().isdigit()] or [0])
    try:
        p = subprocess.run([tmux, "-L", socket, "list-windows", "-a", "-F", "#{@park_input_at}"],
                           stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                           universal_newlines=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return len(rows), None
    if p.returncode != 0:
        return len(rows), None
    for line in p.stdout.splitlines():
        if line.strip().isdigit():
            last = max(last, int(line.strip()))
    return len(rows), last


# A person at a plain shell is somebody there too (BREAK-IT
# pod-sleep-under-ssh-shell). A login shell or `ssh <pod> <command>` is no tmux
# client, and it runs in the pod's sshd container, whose processes and ptys
# this census (the fleet container) cannot see — so bin/fleet-entry.sh's keeper
# leaves one record a session on the home both share,
# $FLEET_CONF_DIR/shells/<start>-<pid>: one JSON line with `at` (when it was
# written), `active` (the session's last input or output; a command with no
# terminal: `at`) and `every` (the keeper's period), all unix seconds. A record
# counts while it is FRESH — written within POD_SHELL_FRESH_PERIODS of its own
# period, so a keeper that died stops counting within minutes — and ACTIVE —
# within POD_SHELL_ACTIVE_SECS (FLEET_POD_SHELL_ACTIVE_SECS overrides; 0 = a shell
# never counts, the census as it was). The window is short on purpose: the hub's
# own quiet clock (fleet.user_pod_sleep_idle, 30 min) does the waiting and starts
# again whenever a shell counts.
POD_SHELL_ACTIVE_SECS = 300
POD_SHELL_FRESH_PERIODS = 3
POD_SHELL_EVERY = (60, 3600)   # a record that names no period · the longest one believed


def pod_shell_window():
    try:
        value = int(os.environ.get("FLEET_POD_SHELL_ACTIVE_SECS", ""))
    except ValueError:
        return POD_SHELL_ACTIVE_SECS
    return value if value >= 0 else POD_SHELL_ACTIVE_SECS


def pod_shells(conf_dir, at=None):
    """How many of this login's ssh shells / commands are there and active:
    the records bin/fleet-entry.sh's keeper leaves in <conf_dir>/shells (above).
    0 with no directory (nobody ever came that way); None when it cannot be
    read — unknown, never a known 0. A stale record (its keeper is gone) is
    not counted and is taken away here; a fresh one whose session has been
    quiet past the window is not counted and stays — its keeper is alive and
    will say when the person is back."""
    window = pod_shell_window()
    if not window:
        return 0
    at = time.time() if at is None else at
    root = os.path.join(str(conf_dir), "shells")
    try:
        names = os.listdir(root)
    except FileNotFoundError:
        return 0
    except OSError:
        return None
    count = 0
    for name in names:
        path = os.path.join(root, name)
        try:
            st = os.lstat(path)
        except OSError:
            continue   # its keeper took it away just now
        if not stat.S_ISREG(st.st_mode):
            continue
        rec, every = None, POD_SHELL_EVERY[0]
        if not name.startswith("."):   # `.<id>.tmp` is a record half written
            try:
                with open(path, "rb") as f:
                    rec = json.loads(f.read(4096).decode("utf-8"))
            except (OSError, ValueError):
                rec = None
        ok = isinstance(rec, dict) and rec.get("kind") in ("shell", "command") \
            and all(type(rec.get(k)) is int for k in ("at", "active"))
        if ok and type(rec.get("every")) is int and 1 <= rec["every"] <= POD_SHELL_EVERY[1]:
            every = rec["every"]
        # what cannot be read is judged by its file's age alone
        written = rec["at"] if ok else st.st_mtime
        if abs(at - written) > POD_SHELL_FRESH_PERIODS * every:
            try:
                os.unlink(path)
            except OSError:
                pass
            continue
        if ok and at - min(rec["active"], rec["at"]) <= window:
            count += 1
    return count


class Borrowed:
    """An answer some other reader took (the shared window rows): returned by
    cached(), never kept as this controller's own — its age is not ours to restart."""
    def __init__(self, value):
        self.value = value
SCHEMA = """
CREATE TABLE IF NOT EXISTS metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS operations (
 id TEXT PRIMARY KEY, fleet_id TEXT NOT NULL, action TEXT NOT NULL,
 request TEXT NOT NULL, actor TEXT NOT NULL, status TEXT NOT NULL,
 created REAL NOT NULL, updated REAL NOT NULL, result TEXT);
"""



def cold_repo(fleet, worktree):
    """The repo a cold park's worktree belongs to, for a record written before it
    kept one (PV5W): the one hosted repo whose name the worktree's basename starts
    with (`web-app-scratch-70` → owner/web-app), else none."""
    base = re.sub(r"-(?:scratch|issue)-[0-9]+$", "", (worktree or "").rstrip("/").rsplit("/", 1)[-1])
    hits = [r for r in fleet.get("repos") or [] if r.rsplit("/", 1)[-1] == base]
    return hits[0] if len(hits) == 1 else ""


def cold_opened(fid):
    """When an ID's ledger opened (its first event's ts), else 0."""
    try:
        import fleet_id
        with open(fleet_id.ledger_path(fid), encoding="utf-8") as f:
            return int(json.loads(f.readline()).get("ts") or 0)
    except (ImportError, OSError, ValueError, TypeError, AttributeError):
        return 0


def cold_workers(fleet):
    """The fleet's cold parks (fleet_park_cold.py) as inventory rows (PV5W): a
    parked session with no window — find_workers skips `cold` until an explicit
    entry or message restores its window, so the hub's list keeps it parked, keyed and nested instead of 看不到会话."""
    try:
        import fleet_park_cold
        recs = fleet_park_cold.records(fleet["name"])
    except Exception:
        return []
    out = []
    for r in recs:
        fid = r.get("fid") or ""
        if not is_identity(fid):
            continue
        # unknown in a fleet that hosts repos: `?`, which no key is made of (as the adapter's column 9)
        repo = r.get("repo") or cold_repo(fleet, r.get("worktree")) or ("?" if fleet.get("repos") else "")
        issue = int(r["issue"]) if str(r.get("issue") or "").isdigit() and int(r["issue"]) > 0 else None
        scratch = r.get("raw") == "1" or bool(re.search(r"scratch-[0-9]+/?$", r.get("worktree") or ""))
        key = worker_key(issue, scratch, r.get("worktree") or "", repo)
        w = dict(worker_id=worker_identity(fleet["fleet_id"], fid), key=key, window_id="", issue=issue,
                 repo=repo if repo and repo != "?" else None, scratch=scratch, worktree=r.get("worktree") or "", state="parked",
                 lifecycle="awake", agent=r.get("agent") or fleet["agent"], handle="", identity=fid,
                 name=r.get("name") or "", cold=True, can_talk=True)
        born = str(r.get("born") or "")
        if not born.isdigit():
            born = str(cold_opened(fid))   # a record written before it kept one
        if born.isdigit() and int(born) > 0:
            w["born"] = int(born)
        if is_identity(r.get("from_fid") or ""):
            w["from"] = r["from_fid"]
        if r.get("source") in ("agent", "schedule", "api"):
            w["source"] = r["source"]
        if r.get("pin") == "1":
            w["pin"] = True
        if r.get("reap"):
            w["reap"] = r["reap"]
        out.append(w)
    return out

class Unattempted(Fault):
    """A refusal raised before any side effect was attempted: always `failed`."""


class Refused(Fault):
    """A spawn the fleet refused (issue #1586): its exit code and refusal line
    go into the operation's error, so the machine that placed it can say why."""

    def __init__(self, code, message, exit_code, line, **extra):
        super().__init__(code, message)
        self.exit_code, self.line, self.extra = exit_code, line, extra

    def as_dict(self):
        return dict(super().as_dict(), exit=self.exit_code, stderr1=self.line, **self.extra)


class Control(NativeExitSubmission):
    def __init__(self, conf_dir=None, bin_dir=BIN):
        self.conf_dir = Path(conf_dir or os.environ.get("FLEET_CONF_DIR", Path.home() / ".config/claude-fleet")).absolute()
        self.bin = Path(bin_dir).absolute()
        self.store = Database(self.conf_dir / "control", SCHEMA)
        from fleet_task_execution import ExecutionFence
        self.execution = ExecutionFence(self.conf_dir)
        with self.store.connect() as db:
            db.execute("INSERT OR IGNORE INTO metadata VALUES ('machine_id', ?)", (str(uuid.uuid4()),))
            self.machine_id = db.execute("SELECT value FROM metadata WHERE key='machine_id'").fetchone()[0]

    def environment(self):
        # The remote administrator controls the installation/config, not MCP
        # arguments or a calling worker's inherited Fleet overrides.
        # TMUX_TMPDIR is where tmux's own sockets live (issue #2970): the adapter
        # must find the same servers this process does; unset, byte for byte.
        # The CA trust variables pass too (issue #4625): a hub behind a private CA
        # (a self-hosted test namespace) is verified through them, and without them
        # every start's hub read died CERTIFICATE_VERIFY_FAILED. They only add trust
        # the login already chose; unset, byte for byte.
        # Keep a configured process-census namespace across controller/adapter reads.
        # Snapshot ownership checks still apply; no producer command is forwarded.
        allowed = ("FLEET_PS_CACHE_DIR", "HOME", "PATH", "TMPDIR", "TMUX_TMPDIR", "LANG", "LC_ALL", "USER", "LOGNAME", "SSH_AUTH_SOCK",
                   "FLEET_USER_POD", "SSL_CERT_FILE", "SSL_CERT_DIR", "CURL_CA_BUNDLE", "FLEET_CA_BUNDLE")
        env = {key: os.environ[key] for key in allowed if key in os.environ}
        # PATH is inherited but never trusted to be whole (issue #1460): a launchd
        # job — ccquota's agent reading fleet_status for its heartbeat — runs us
        # under /usr/bin:/bin:/usr/sbin:/sbin, where a Homebrew tmux is not, and
        # the adapter died `tmux: command not found` (UNAVAILABLE: 0 sessions on
        # the hub for a fleet of 22). Complete it with the dirs the SSH forced
        # command exports; a whole PATH passes through unchanged.
        env["PATH"] = tool_path(env.get("PATH"), env.get("HOME"))
        env["FLEET_CONF_DIR"] = str(self.conf_dir)
        # A launchd job has no TMPDIR, and the adapter then asks `getconf
        # DARWIN_USER_TEMP_DIR` on every call (a subshell and a process, issue
        # #2355). The same confstr, asked here with no process; the adapter's own
        # test (`-d`) is applied, and anything else leaves it to ask as before.
        if "TMPDIR" not in env and sys.platform == "darwin":
            try:
                user_tmp = os.confstr(CS_DARWIN_USER_TEMP_DIR)
            except (OSError, ValueError):
                user_tmp = None
            if user_tmp and "\n" not in user_tmp and os.path.isdir(user_tmp):
                env["TMPDIR"] = user_tmp
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        # The ready watch's bound (issue #2238) reaches the detached executor.
        if os.environ.get("FLEET_TIMING_READY_SECS"):
            env["FLEET_TIMING_READY_SECS"] = os.environ["FLEET_TIMING_READY_SECS"]
        return env

    def adapter(self, mode, *args, timeout=20, payload=None, op_id=None, task=None, draft=False, dispatch=None, as_file=None,
                t0=None, execution=None, continuation=None, model=None, hints=None):
        env = self.environment()
        if hints:
            # what a beat's read tells the adapter about itself (state_hints): the
            # environment only, the argv is what it was
            env.update(hints)
        env.pop("FLEET_CONTROL_DRAFT", None)
        env.pop("FLEET_CONTROL_MODEL", None)
        if t0:
            # a start the hub sent here is clocked from this machine's acceptance
            # (T716, fleet_timing.py `session.node`): the ↵ is on another machine
            env["FLEET_TIMING_T0"] = "%.3f" % float(t0)
            env["FLEET_TIMING_WHAT"] = "session.node"
        if as_file and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.:-]{0,63}", as_file):
            # The agent file the start opens as (claude-fleet T672): one shipped
            # with the release, found here by name. Environment only: the
            # adapter's argv is what it was.
            env["FLEET_CONTROL_AS"] = as_file
        if model:
            # The model the asker chose at creation (J7BN P1): only a DeepSeek
            # profile travels — Claude Code on DeepSeek through the proxy, fixed
            # for the session's life. Anything else is said once and dropped.
            # A Claude model by name (opus · sonnet · haiku — an MCP worker_start's,
            # held to the hub's fleet.mcp_models) travels too, unfixed.
            m = str(model).strip().lower()
            if m in ("deepseek", "deepseek-pro", "opus", "sonnet", "haiku"):
                env["FLEET_CONTROL_MODEL"] = m
            else:
                print("fleet-control: start model %r ignored (only deepseek / deepseek-pro / opus / sonnet / haiku)"
                      % (str(model)[:40],), file=sys.stderr)
        if draft:
            env["FLEET_CONTROL_DRAFT"] = "1"
        if dispatch:
            env["FLEET_DISPATCH"] = json.dumps(dispatch, separators=(",", ":"))
        if execution:
            env["FLEET_TASK_EXECUTION"] = json.dumps(execution, separators=(",", ":"))
        if continuation:
            from fleet_task_continuation import validate_continuation
            validate_continuation(continuation)
            # Only the receipt ID travels; each startup boundary derives the
            # workspace from authenticated metadata and local identity history.
            if 'stop_operation_id' in continuation:
                env['FLEET_TASK_CONTINUATION_STOP'] = continuation['stop_operation_id']
            else:
                env["FLEET_TASK_CONTINUATION"] = continuation["exit_operation_id"]
        if task:
            # The hub's task record a start belongs to (issue #3325), validated
            # (T<n>): the window is stamped @task, a no-repo one files no desk
            # ticket. In the environment, so the adapter's argv is what it was.
            env["FLEET_CONTROL_TASK"] = task
        return run(["bash", str(self.bin / "fleet-control-read.sh"), mode, *args],
                   payload=payload, env=env, timeout=timeout)

    def conf_stamp(self):
        """What the inventory is read from, as one comparable value: the mtime of
        each fleet conf, identity and repos overlay, the list of them so a new one
        counts (issue #3530). A fleet's own state dir is left out — the collector
        writes into it every minute. No fork: stat calls only."""
        def mt(p):
            try:
                return p.stat().st_mtime_ns
            except OSError:
                return 0
        c = self.conf_dir
        paths = [c / "fleet.conf", c / "secrets.env", self.bin.parent / "fleet.conf"]
        paths += sorted(c.glob("*.conf"))
        for d in sorted(c.glob("fleets/*")):
            paths += [d / "conf", d / "identity", d / "repos" / ".order"]
            paths += sorted(d.glob("repos/*"))
        return [[str(p), mt(p)] for p in paths]

    def cached(self, key, ttl, read, stamp=None):
        """read() through the heartbeat cache (READ_CACHE_TTL): the last answer while
        younger than ttl AND no nudge came since it was read; else read() fresh,
        kept for the next beat. stamp (issue #3530): what the answer depends on, in
        place of the nudge; READ_CACHE_FLOOR: how old an answer must be before a
        nudge refreshes it. A cache that cannot be read or written is simply
        not used. Only JSON-able answers — a raise is never kept."""
        if not ttl or os.environ.get("FLEET_CONTROL_READ_CACHE", "1") == "0":
            return read()
        path = self.conf_dir / "control" / "read-cache" / (key + ".json")
        if stamp is not None:
            nudge = stamp()
        else:
            try:
                nudge = (self.conf_dir / "global" / "hub-nudge").stat().st_mtime_ns
            except OSError:
                nudge = 0
        floor = READ_CACHE_FLOOR.get(key, 0)
        try:
            kept = json.loads(path.read_text())
            age = time.time() - kept["at"]
            if 0 <= age < ttl and (kept.get("nudge") == nudge or age < floor):
                return kept["value"]
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            pass
        at, value = time.time(), read()
        if isinstance(value, Borrowed):
            return value.value
        try:
            path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            tmp = path.with_name(".%s.%d" % (path.name, os.getpid()))
            tmp.write_text(json.dumps({"at": at, "nudge": nudge, "value": value}))
            os.chmod(tmp, 0o600)   # the park sample reads through here too, under the collector's umask
            os.replace(tmp, path)
        except OSError:
            pass
        return value

    def inventory(self, cache=False):
        if cache:
            return self.cached("inventory", READ_CACHE_TTL["inventory"], self.inventory,
                               stamp=self.conf_stamp)
        code, output, _ = self.adapter("inventory")
        if code:
            raise Fault("UNAVAILABLE", "Cannot enumerate configured fleets")
        parts = output.decode("utf-8").split("\0")
        if parts.pop() != "" or len(parts) % 6:
            raise Fault("PROTOCOL_ERROR", "Invalid local fleet inventory")
        fleets = []
        for i in range(0, len(parts), 6):
            session, repo, checkout, agent, config, hosted = parts[i:i + 6]
            name(session)
            # repos (issue #1512): every repo the fleet hosts, for the hub's
            # placement — its own repo alone in a one-repo fleet.
            repos = [r for r in hosted.split("\n") if r] or ([repo] if repo else [])
            minted = self.mint(session, repo, checkout)
            fleet_id, frozen_from = self.frozen_identity(session)
            if not fleet_id:
                fleet_id = minted
            elif fleet_id != minted:
                # The UUID was frozen from another triplet (issue #3397): fleet-up's
                # conf existed a moment before its first repo, a repo was added to a
                # no-repo fleet, the first one was removed. The hub re-derives the
                # UUID from the repo + checkout reported here, so report the ones it
                # was minted from — the identity file's own line, else (for a file
                # older than that line) the empty triplet a repo-less fleet mints.
                for r, c in (frozen_from, ("", "")):
                    if r is not None and self.mint(session, r, c) == fleet_id:
                        repo, checkout = r, c
                        break
            fleets.append(dict(fleet_id=fleet_id, machine_id=self.machine_id, name=session,
                               repo=repo, repos=repos, checkout=checkout, agent=agent, config_path=config))
        return fleets

    def mint(self, session, repo, checkout):
        """uuid5(machine id, canonical triplet) — what fleet_uuid computes and the hub re-derives."""
        return str(uuid.uuid5(uuid.UUID(self.machine_id), canonical([session, repo, checkout])))

    def frozen_identity(self, session):
        """The fleet's UUID as fleet_uuid froze it (issue #1936): fleets/<sess>/identity,
        written once from the same uuid5 mint() computes, then never derived from a repo
        again — and, on its second line (issue #3397), the [session, repo, checkout] it
        was minted from. (uuid, (repo, checkout)); (uuid, (None, None)) for a file with
        no such line; (None, (None, None)) when absent or damaged — the caller mints it."""
        none = (None, None)
        try:
            lines = (self.conf_dir / "fleets" / session / "identity").read_text().split("\n")
            value = lines[0].strip()
            if len(value) != 36:
                return None, none
            value = str(uuid.UUID(value))
        except (OSError, IndexError, ValueError):
            return None, none
        try:
            triplet = json.loads(lines[1])
            if isinstance(triplet, list) and len(triplet) == 3 and triplet[0] == session \
                    and all(isinstance(x, str) for x in triplet):
                return value, (triplet[1], triplet[2])
        except (IndexError, ValueError):
            pass
        return value, none

    def ready(self):
        """Can this login take a NEW session (issue #1475)? The adapter's `ready`
        verdict — gh login, a usable credential, every checkout — as one object:
        {"ready": bool, "gh": bool, "creds": bool, "checkouts": bool, "missing": [...]}.
        The node agent puts it in its heartbeat; the hub's auto placement skips a
        login that says no. `repo_ready` / `repo_missing` (issue #3424) are the
        verdict for a start on a repo — gh asked even for the seed repo — passed
        on only when the adapter says them."""
        code, output, _ = self.adapter("ready")
        if code:
            raise Fault("UNAVAILABLE", "Cannot judge readiness")
        try:
            verdict = json.loads(output.decode("utf-8"))
        except ValueError:
            raise Fault("PROTOCOL_ERROR", "Invalid readiness verdict")
        if not isinstance(verdict, dict) or not isinstance(verdict.get("ready"), bool) \
                or not isinstance(verdict.get("missing"), list):
            raise Fault("PROTOCOL_ERROR", "Invalid readiness verdict")
        out = dict(ready=verdict["ready"], gh=bool(verdict.get("gh")), creds=bool(verdict.get("creds")),
                   checkouts=bool(verdict.get("checkouts")),
                   missing=[str(m) for m in verdict["missing"]], observed_at=now())
        if isinstance(verdict.get("repo_ready"), bool) and isinstance(verdict.get("repo_missing"), list):
            out.update(repo_ready=verdict["repo_ready"], repo_missing=[str(m) for m in verdict["repo_missing"]])
        return out

    def capacity(self, cache=False):
        """This login's own session cap and the count its spawn gate reads (issue
        #1587): {"sessions": n, "max_sessions": m}, m = 0 for unlimited. Best
        effort — None when the adapter cannot say, and discover then omits it, so
        the hub filters nothing (exactly what an older install sends)."""
        if cache:
            return self.cached("capacity", READ_CACHE_TTL["capacity"], self.capacity)
        code, output, _ = self.adapter("capacity")
        if code:
            return None
        try:
            got = json.loads(output.decode("utf-8"))
        except ValueError:
            return None
        if not isinstance(got, dict) or type(got.get("sessions")) is not int \
                or type(got.get("max_sessions")) is not int:
            return None
        out = dict(sessions=got["sessions"], max_sessions=got["max_sessions"])
        # The gate's own verdict rides along (issue #1836): admit (bool),
        # admit_why (the hold's reason, only with admit false) and room (how
        # many more fit in memory). A read script older than #1836 says none,
        # and the hub then filters nothing on them.
        if type(got.get("admit")) is bool:
            out["admit"] = got["admit"]
            if not got["admit"] and isinstance(got.get("admit_why"), str) and got["admit_why"]:
                out["admit_why"] = got["admit_why"]
        if type(got.get("room")) is int and got["room"] >= 0:
            out["room"] = got["room"]
        return out

    def fleet(self, fleet_id, cache=False):
        identifier(fleet_id)
        for fleet in self.inventory(cache):
            if fleet["fleet_id"] == fleet_id:
                return fleet
        raise Fault("NOT_FOUND", "Fleet is no longer configured on this machine")

    # The window rows are read by two loops on one login — this controller for the
    # node agent's beat, and the hub refresh loop (bin/fleet-hub-sessions.sh) — and
    # each kept its own copy under the same rule (15 s, and never past a nudge), so
    # every state change was read twice. They now leave the adapter's rows where
    # the other finds them: control/read-cache/workers-<fleet>.rows, its first line
    # the second the read began, its mtime that same moment on the FILE clock (a
    # stamp file's, so it compares with hub-nudge's mtime on one clock). A reader
    # takes them only under its own rule — here: younger than the TTL, and the read
    # began strictly after the last nudge (no nudge file: by age alone, as the
    # controller's own copy is) — so nobody sees an older answer than its own copy
    # could have been. FLEET_CONTROL_READ_CACHE=0 neither reads nor writes them.
    def rows_path(self, name):
        return self.conf_dir / "control" / "read-cache" / ("workers-%s.rows" % name)

    def rows_borrow(self, name):
        """(at, rows) another reader left and this controller may use, else None."""
        if os.environ.get("FLEET_CONTROL_READ_CACHE", "1") == "0":
            return None
        try:
            with open(self.rows_path(name), "rb") as book:
                began = os.fstat(book.fileno()).st_mtime_ns
                at = int(book.readline())
                rows = book.read()
            if not rows or not 0 <= time.time() - at < READ_CACHE_TTL["workers"]:
                return None
            try:
                nudge = (self.conf_dir / "global" / "hub-nudge").stat().st_mtime_ns
            except OSError:
                return at, rows
            return (at, rows) if began > nudge else None
        except (OSError, ValueError):
            return None

    def rows_begin(self, name):
        """Mark the start of a whole read: (wall second, file-clock ns), or None."""
        if os.environ.get("FLEET_CONTROL_READ_CACHE", "1") == "0":
            return None
        path = self.rows_path(name)
        stamp = path.with_name(".%s.%d.start" % (path.name, os.getpid()))
        try:
            path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            at = int(time.time())
            os.close(os.open(stamp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600))
            began = stamp.stat().st_mtime_ns
            stamp.unlink()
            return at, began
        except OSError:
            return None

    def rows_keep(self, name, begun, rows):
        if not begun or not rows:
            return
        path = self.rows_path(name)
        tmp = path.with_name(".%s.%d" % (path.name, os.getpid()))
        try:
            # the login's own, whatever umask the caller runs under (a collector tick)
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "wb") as book:
                book.write(b"%d\n" % begun[0] + rows)
            os.utime(tmp, ns=(begun[1], begun[1]))
            os.replace(tmp, path)
        except OSError:
            try:
                tmp.unlink()
            except OSError:
                pass

    def state_hints(self):
        """What the BEAT's read of the window rows tells the adapter, for the day
        its login lets it answer from the state service's snapshot
        (FLEET_STATE_READ_WORKERS, read by the adapter from the login's conf;
        docs/dev/STATE.md «The readers»): this clock, and the second of the last
        nudge. The snapshot learns of a change up to a second after tmux has it,
        and a nudge is what says «a state changed, read now» — so the adapter
        takes only a snapshot whose own read of tmux is strictly later than the
        nudge's second, and reads tmux itself otherwise. No nudge file (nothing
        nudges this login): 0. 20 ms: a file's mtime can trail the clock by a tick.
        Only the beat's read carries them: an operation's read (start, stop,
        message, wake, reap, a start's one-window check) says nothing and is
        always tmux's own answer."""
        try:
            nudge = (self.conf_dir / "global" / "hub-nudge").stat().st_mtime_ns
        except OSError:
            nudge = None
        after = 0 if nudge is None else (nudge + 20000000) // 1000000000
        return {"FLEET_STATE_READ_NOW": str(int(time.time())), "FLEET_STATE_READ_AFTER": str(after)}

    def workers(self, fleet, window="", cache=False, borrow=False):
        if cache and not window:
            return self.cached("workers-" + fleet["name"], READ_CACHE_TTL["workers"],
                               lambda: self.workers(fleet, borrow=True))
        # window (issue #2237): that one window's rows by the same reads — a start's
        # post-condition check, which over the whole fleet cost seconds.
        whole = not window   # the loop below reuses `window` for each row's
        borrowed = self.rows_borrow(fleet["name"]) if borrow and whole else None
        if borrowed:
            code, output, err = 0, borrowed[1], b""
        else:
            # only the beat's own read is left for the other loop (an operation's
            # live read is its own business, and a stand-in controller has no conf dir)
            begun = self.rows_begin(fleet["name"]) if borrow and whole else None
            code, output, err = self.adapter("workers", fleet["name"], *([window] if window else []),
                                             **({"hints": self.state_hints()} if borrow and whole else {}))
            if not code:
                self.rows_keep(fleet["name"], begun, output)
        if code == 3:
            down = {"state": "down", "workers": [], "park_metrics": park_summary([]), "observed_at": now()}
            return direct_census(down, self.conf_dir, fleet["name"]) if whole and borrow else down
        if code:
            # The adapter's last stderr line rides along (issue #1460): `tmux:
            # command not found` is the whole diagnosis, and without it the fault
            # read the same as a wedged server for a day.
            detail = [l for l in err.decode("utf-8", "replace").splitlines() if l.strip()]
            raise Fault("UNAVAILABLE", "Cannot read fleet windows" + (": " + detail[-1].strip()[-200:] if detail else ""))
        workers = []
        # The adapter emits LF records; RS/US inside orphanrep are field data
        # (#4508). splitlines() also splits RS and corrupts the whole inventory.
        lines = output.decode("utf-8").split("\n")
        if lines[-1] == "":
            lines.pop()  # empty response or ONE final LF, never skip blank rows
        for line in lines:
            if line.endswith("\r"):
                line = line[:-1]  # retain CRLF compatibility; interior CR is data
            # The adapter's columns — name, @origin_wid, needs, identity, busy … title —
            # through the one reader both inventories share (issue #1698).
            row = inventory_row(line.split("\t"))
            if row is None:
                raise Fault("PROTOCOL_ERROR", "Invalid worker inventory")
            parts, extra = row
            window, issue, scratch, worktree, state, agent, handle, _lifecycle, repo = parts
            # A window with no key — a no-repo session, a pinned guide — is listed
            # under its identity (issue #1749): the adapter mints one for every
            # session window, so what the operator's own list shows, the other
            # machines' lists show too. No key and no identity: not a session.
            if not issue and scratch != "1" and not extra.get("identity"):
                continue
            number = int(issue) if issue.isdigit() and int(issue) > 0 else None
            # repo: the window's own repo, which its key carries (issue #1018;
            # every fleet since #1939 — empty only from an older adapter).
            key = worker_key(number, scratch == "1", worktree, repo)
            # worker_id is the durable identity (issue #834); window_id and handle
            # are observations of where it lives right now.
            workers.append(dict(worker_id=worker_identity(fleet["fleet_id"], key or extra.get("identity")), key=key,
                                window_id=window, issue=number,
                                repo=repo if repo and repo != "?" else (None if repo else fleet.get("repo")),
                                scratch=scratch == "1", worktree=worktree, state=state or "unknown",
                                # Column 8 carried hibernation's stamp until T548 (C8);
                                # kept on the wire, always awake now.
                                lifecycle="awake",
                                agent=agent or fleet["agent"], handle=handle, **extra))
        if whole:
            seen = {w.get("identity") for w in workers}
            workers += [w for w in cold_workers(fleet) if w["identity"] not in seen]
        result = {"state": "running", "workers": workers, "park_metrics": park_summary(workers),
                  "observed_at": float(borrowed[0]) if borrowed else now()}
        if whole and result["park_metrics"] is not None and os.environ.get("FLEET_USER_POD") == "1":
            # A person's pod sleeps only while nobody looks at it (issue #5794),
            # and switches release only when nobody has given it input lately
            # (the hub's fleet.pod_active_input_minutes): unknown stays unknown.
            # A person at a plain ssh shell is somebody there as well
            # (pod_shells): counted into viewers, on ONE fleet of the login —
            # the hub sums the fleets' censuses. Never into last_input: a
            # release switch keeps every process and need not wait for a shell.
            people = pod_people(fleet["name"])
            shells = pod_shells(self.conf_dir) if people is not None and self.shells_counted_on(fleet) else 0
            if people is not None and shells is not None:
                result["park_metrics"]["viewers"] = people[0] + shells
                if people[1] is not None:
                    result["park_metrics"]["last_input"] = people[1]
        if whole and borrow:
            # the heartbeat's read also carries what this login runs at its shell,
            # outside any window (bin/fleet_direct_sessions.py) — never an operation's
            result = direct_census(result, self.conf_dir, fleet["name"])
        return Borrowed(result) if borrowed else result

    def shells_counted_on(self, fleet):
        """Is <fleet> the one this login's ssh shells are counted on? They are the
        login's, not a fleet's, and the node agent adds up every fleet's census
        (ParkMetrics.Add): the first fleet of the inventory carries them. An
        inventory that cannot be read: this one — a shell counted twice still
        only keeps the pod awake."""
        try:
            first = self.inventory(cache=True)[0]
        except (Fault, IndexError, OSError, ValueError):
            return True
        return first.get("fleet_id") == fleet.get("fleet_id")

    def id_presence(self):
        """Every fleet's windows and their @fleet_id, read now (EPIC T497 C6): the
        one question the ID migration asks this machine. A fleet whose tmux is not
        up says so (state down) — the hub never reads that as «no window»."""
        out = []
        for fleet in self.inventory():
            entry = dict(fleet_id=fleet["fleet_id"], name=fleet["name"])
            try:
                snap = self.workers(fleet)
            except Fault as exc:
                entry.update(state="unknown", error=exc.as_dict().get("message", exc.code)[:200])
            else:
                entry.update(state=snap["state"], observed_at=snap["observed_at"],
                             windows=[dict(identity=w.get("identity") or "", key=w.get("key") or "",
                                           window_id=w.get("window_id") or "") for w in snap["workers"]
                                      if not w.get("cold")])
            out.append(entry)
        return {"fleets": out, "observed_at": now()}

    def find_workers(self, fleet, key):
        """Windows holding `key`. A bare key in a multi-repo fleet matches every
        repo's (issue #1018) — so two of them resolve as AMBIGUOUS, never a pick.
        An identity (issue #1646, a worker_id's `<fleet_id>` half) matches the
        window whose @fleet_id it is, whatever key that window answers to now."""
        snapshot = self.workers(fleet)
        if key.startswith("fid:") and is_identity(key[4:]):
            key = key[4:]            # a keyless session's address, as fleet-worker-stop.sh takes it
        live = [w for w in snapshot["workers"] if not w.get("cold")]   # a cold park has no window to act on
        if is_identity(key):
            return [w for w in live if w.get("identity") == key], snapshot
        return [w for w in live if w["key"] == key
                or (":" not in key and (w["key"] or "").endswith(":" + key))], snapshot

    def target(self, fleet, key, action):
        """Resolve a durable key to exactly one live window, or raise. The
        window is re-resolved here, at action time; a caller never names one."""
        matches, snapshot = self.find_workers(fleet, key)
        if not matches and action == 'worker_message' and is_identity(key):
            import fleet_park_cold
            record = fleet_park_cold.read(key)
            if record and record.get('session') == fleet['name']:
                if not fleet_park_cold.warm(key):
                    raise Fault('UNAVAILABLE', 'Cold session could not wake; use Restore on its session page and inspect fleet doctor --park')
                matches, snapshot = self.find_workers(fleet, key)
        if not matches:
            raise Fault("NOT_FOUND", "No live worker holds this identity on the fleet")
        if len(matches) > 1 and action != "worker_message":
            raise Fault("AMBIGUOUS", "Several live windows hold this identity; resolve them on the fleet first")
        return matches, snapshot

    def config(self, fleet):
        path = Path(fleet["config_path"])
        # Do not pair a new revision with values read from an older file.
        before = revision(path)
        code, output, _ = self.adapter("config", fleet["name"])
        after = revision(path)
        if before != after:
            raise Fault("REVISION_CONFLICT", "Configuration changed while reading; retry")
        parts = output.decode("utf-8").split("\0")
        if code or len(parts) != len(CONFIG_KEYS) + 1 or parts[-1] or not all(x.isdigit() for x in parts[:-1]):
            raise Fault("INVALID_STATE", "Managed configuration values must be integers")
        return dict(values=dict(zip(CONFIG_KEYS, map(int, parts[:-1]))), revision=after,
                    revision_scope="fleet_overlay", observed_at=now())

    def gh_read(self, fleet, kind, params):
        """One issue / PR / PR's checks: one plain gh read on this machine — the
        gh --json object, `_source` / `_age` included (issues #1274, #4899)."""
        code, output, err = self.adapter("gh", fleet["name"], kind, str(params["number"]),
                                         params.get("repo", ""), params.get("fields", ""))
        if code == 6:
            raise Fault("INVALID_ARGUMENT", "Name a repo this fleet hosts (owner/name)")
        if code == 2:
            raise Fault("INVALID_ARGUMENT", "GitHub read refused: " + last_line(err))
        if code:
            raise Fault("UNAVAILABLE", "GitHub read failed: " + last_line(err))
        try:
            result = json.loads(output)
        except (ValueError, UnicodeError) as exc:
            raise Fault("PROTOCOL_ERROR", "GitHub read returned no JSON object") from exc
        if not isinstance(result, dict):
            raise Fault("PROTOCOL_ERROR", "GitHub read returned no JSON object")
        return result

    def oplog(self, op_id, action, line):
        """One line per step of an operation in control/ops.log (claude-fleet#1606):
        accepted, running, and how it finished — so a start the hub says it
        sent and this machine never opened leaves a trace either way. Never
        fails the operation; kept to one rotated megabyte."""
        try:
            path = self.store.root / "ops.log"
            if path.exists() and path.stat().st_size > OPS_LOG_MAX:
                os.replace(path, path.with_suffix(".log.1"))
            stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
            with open(path, "a", encoding="utf-8") as out:
                out.write("%s %s %s %s\n" % (stamp, action, op_id, " ".join(str(line).split())[:300]))
        except OSError:
            pass

    def get_operation(self, op_id):
        with self.store.connect() as db:
            row = db.execute("SELECT * FROM operations WHERE id=?", (identifier(op_id),)).fetchone()
        if row is None:
            raise Fault("NOT_FOUND", "Operation has not been accepted by this machine")
        result = operation(row)
        if row["status"] in ("accepted", "running") and now() - row["updated"] > 240:
            result["status"] = "unknown"
        return result

    def submit(self, request):
        fields(request, ("operation_id", "fleet_id", "action", "params", "actor"), ("control_version", "task_execution"))
        op_id, fleet_id = identifier(request["operation_id"]), identifier(request["fleet_id"])
        from fleet_task_execution import validate_request, FenceRefused
        try:
            execution = validate_request(request)
        except FenceRefused as exc:
            raise Fault("INVALID_ARGUMENT", str(exc)) from exc
        validate_write(request["action"], request["params"], task_execution=execution)
        if not isinstance(request["actor"], str) or not 1 <= len(request["actor"]) <= 200:
            raise Fault("INVALID_ARGUMENT", "Invalid audit actor")
        encoded = canonical(request)
        controlled_stop = execution is not None and request["action"] == "worker_stop"
        if not controlled_stop:
            self.fleet(fleet_id)
        with self.store.connect() as db:
            db.execute("BEGIN IMMEDIATE")
            old = db.execute("SELECT * FROM operations WHERE id=?", (op_id,)).fetchone()
            if old:
                if old["request"] != encoded:
                    raise Fault("IDEMPOTENCY_CONFLICT", "Operation ID was used for a different request")
                if controlled_stop:
                    self.execution.apply_stop_in_transaction(db, execution)
                    # A receipt confirms durable intent, not successful cleanup.
                    # Re-delivery schedules the SAME stop again, including after
                    # executor death or a failed close. execute() serializes its
                    # cleanup across processes without blocking stop persistence.
                    previous = json.loads(old["result"]) if old["result"] else {}
                    if "payload" not in previous.get(RECEIPT, {}):
                        db.execute("UPDATE operations SET status='accepted',updated=? WHERE id=?",
                                   (now(), op_id))
                    # Once exit evidence exists, replay only that immutable
                    # packet. Preserve cleanup status and its original clock:
                    # an interrupted accepted/running cleanup still ages to
                    # unknown through get_operation's existing recovery rule.
                else:
                    return operation(old)
            else:
                timestamp = now()
                db.execute("INSERT INTO operations VALUES (?,?,?,?,?,?,?,?,NULL)",
                           (op_id, fleet_id, request["action"], encoded, request["actor"], "accepted", timestamp, timestamp))
                if controlled_stop:
                    self.execution.apply_stop_in_transaction(db, execution)
        self.oplog(op_id, request["action"], "accepted from %s %s" % (request["actor"], describe(request)))
        # Commit acceptance BEFORE launching. The detached executor survives an
        # SSH disconnect. A crash in this gap stays accepted/unknown. Only an
        # explicit canonical stop replay retries cleanup; starts are never replayed.
        try:
            with open(os.devnull, "wb") as sink:
                process = subprocess.Popen([sys.executable, str(self.bin / "fleet-control.py"),
                                            "--conf-dir", str(self.conf_dir), "execute", op_id],
                                           stdin=subprocess.DEVNULL, stdout=sink, stderr=sink,
                                           env=self.environment(), start_new_session=True, close_fds=True)
                # Reap while this process lives; the detached child is adopted
                # normally if an SSH request process exits first.
                threading.Thread(target=process.wait, daemon=True).start()
        except OSError:
            # Another replay may already be cleaning this stop. Do not overwrite
            # its result; accepted intent survives until a later delivery retries.
            if not controlled_stop:
                self.finish(op_id, "failed", {"error": {"code": "UNAVAILABLE", "message": "Cannot start executor"}})
        return self.get_operation(op_id)

    def finish(self, op_id, state, result):
        with self.store.connect() as db:
            db.execute("BEGIN IMMEDIATE")
            old = db.execute("SELECT result FROM operations WHERE id=?", (op_id,)).fetchone()
            previous = json.loads(old[0]) if old and old[0] else {}
            result = dict(result)
            result.pop(RECEIPT, None)
            if RECEIPT in previous:
                result[RECEIPT] = previous[RECEIPT]
                result["execution_exit"] = "confirmed" if previous[RECEIPT].get("confirmed") is True else "unproven"
            if isinstance(previous.get("timing"), dict):
                result["timing"] = dict(previous["timing"], **result.get("timing", {}))
            db.execute("UPDATE operations SET status=?,result=?,updated=? WHERE id=?",
                       (state, canonical(result), now(), op_id))
            row = db.execute("SELECT action FROM operations WHERE id=?", (op_id,)).fetchone()
        error = result.get("error") or {}
        if error:
            said = "%s exit=%s %s" % (error.get("code", ""), error.get("exit", "-"),
                                      error.get("stderr1") or error.get("message", ""))
        else:
            said = "window=%s" % (result.get("window") or "-")
            timing = result.get("timing") if isinstance(result.get("timing"), dict) else {}
            if timing:
                # The start's clock, one line (issue #2234): what the batch reads.
                said += " timing " + " ".join("%s=%s" % (k, timing[k]) for k in sorted(timing))
        self.oplog(op_id, row["action"] if row else "?", "%s %s" % (state, said))

    def stamp_timing(self, op_id, **points):
        """Merge timing points (epoch ms) into a finished operation's result
        (issue #2238) — its status and every other field untouched. False when
        the operation is unknown or has no result yet (still running)."""
        with self.store.connect() as db:
            db.execute("BEGIN IMMEDIATE")
            row = db.execute("SELECT result FROM operations WHERE id=?", (op_id,)).fetchone()
            if row is None or not row["result"]:
                return False
            result = json.loads(row["result"])
            timing = result.get("timing") if isinstance(result.get("timing"), dict) else {}
            timing.update(points)
            result["timing"] = timing
            db.execute("UPDATE operations SET result=? WHERE id=?", (canonical(result), op_id))
        return True

    def watch_ready(self, op_id, fleet, window, seeded):
        """After a start has finished: watch its window until the person can type
        (issue #2238) and stamp `t_ready` — @claude_state idle (READY_STATES), or
        for an unseeded start, its agent up (SessionStart's @cc_session_id) with no
        turn running. A seeded start also gets `t_prompt`: the first `working`, the
        first sentence on its way. Bounded by READY_WATCH_SECS; a window that is
        gone or unreadable ends the watch — a timing point is never worth more."""
        try:
            limit = float(os.environ.get("FLEET_TIMING_READY_SECS", READY_WATCH_SECS))
        except ValueError:
            limit = READY_WATCH_SECS
        start = time.monotonic()
        deadline = start + limit
        prompt = False
        while time.monotonic() < deadline:
            code, output, err = self.adapter("wstate", fleet["name"], window, timeout=10)
            if code:
                return
            state, _, sid = output.decode("utf-8", "replace").strip("\n").partition("\t")
            state, sid = state.strip(), sid.strip()
            if seeded and not prompt and state == "working":
                prompt = True
                self.stamp_timing(op_id, t_prompt=ms(now()))
            if state in READY_STATES or (not seeded and not state and sid):
                self.stamp_timing(op_id, t_ready=ms(now()))
                return
            # Fine-grained while it matters (the batch's bar is 3 s), coarse after.
            time.sleep(0.25 if time.monotonic() - start < 15 else 1.0)

    def execute_worker(self, fleet, action, params, actor=""):
        """Lifecycle tools on a durable worker identity. Every refusal before the
        adapter runs raises Unattempted (a clean `failed`); anything after it
        is `unknown` unless the post-condition was observed. `actor` is the
        journal's actor — who decided — handed to the one tool whose effect is a
        human's call (worker_answer)."""
        fleet_id, key = parse_worker_id(params["worker_id"])
        if fleet_id != fleet["fleet_id"]:
            raise Unattempted("INVALID_ARGUMENT", "worker_id belongs to a different fleet")
        if action == "worker_switch":
            # By identity or key alike: a no-repo session (the pinned guide) has
            # no key at all, only its @fleet_id (issue #2102).
            return self.execute_switch(fleet, key, params.get("account", ""))
        if action == "worker_rename":
            # By identity or key alike, as a switch (issue #2358).
            return self.execute_rename(fleet, key, params["name"])
        if action == "worker_reap_policy":
            # By identity or key alike, as a rename (issue #2368).
            return self.execute_reap_policy(fleet, key, params["policy"])
        if action == "worker_pin":
            # By identity or key alike, as a rename (issue #3517).
            return self.execute_pin(fleet, key, params["pin"])
        if action == "worker_transfer":
            # By identity or key alike, as a switch (issue #4184).
            return self.execute_transfer(fleet, key, params["to"])
        if action == "worker_reap":
            return self.execute_reap(fleet, key)
        if action == "worker_message":
            matches, _ = self.target(fleet, key, action)
            return self.execute_inject(fleet, matches, params["text"])
        if is_identity(key):
            # An identity-form worker_id (issue #1646): the session it names, under
            # the key it answers to NOW — every adapter below speaks keys.
            if action == "worker_resume":
                matches, _ = self.find_workers(fleet, key)
                if matches:
                    raise Unattempted("ALREADY_RUNNING", "A live window already holds this identity")
                code, output, err = self.adapter("resume", fleet["name"], "fid:" + key, timeout=180)
                if code in (4, 5):
                    # refused before anything opened (fleet-control-read.sh's
                    # `resume fid:` gates, the reopen's own --check, and the
                    # spawner's --strict-resume finding no exact transcript): its line
                    raise Unattempted({4: "RESOURCE_GATE", 5: "NOT_RESUMABLE"}[code], last_line(err))
                if code and spawner_refused(err):
                    # the spawner's own refusal (at capacity, no session to open in):
                    # no window was made — said as it is, not as an unknown
                    raise Unattempted({2: "AT_CAPACITY"}.get(code, "EXECUTION_FAILED"), last_line(err))
                if code:
                    raise Fault("UNKNOWN_OUTCOME", err.decode("utf-8", errors="replace")[-1000:] or "Exact history could not be resumed; inspect the session before retrying")
                matches, snapshot = self.find_workers(fleet, key)
                if len(matches) != 1:
                    raise Fault("UNKNOWN_OUTCOME", "Restore did not confirm exactly one window with this FID")
                return {"resumed": matches[0], "observed_at": snapshot["observed_at"]}
            matches, _ = self.target(fleet, key, action)
            # a no-repo session has no key (YASF: a web-opened one stuck at its start
            # could not be stopped — "" matched every keyless window, AMBIGUOUS): its
            # identity is its address, fid:<identity>, which the stop adapter takes
            key = matches[0]["key"] or "fid:" + key
        if action == "worker_answer":
            return self.execute_answer(fleet, key, params["answer"], actor)
        if action == "worker_stop":
            matches, _ = self.target(fleet, key, action)
            code, output, err = self.adapter("stop", fleet["name"], key, timeout=120)
            token = output.decode("utf-8").strip().splitlines()[-1:] or [""]
            if code in (5, 6, 8):
                raise Unattempted({5: "NOT_FOUND", 6: "AMBIGUOUS", 8: "INVALID_STATE"}[code],
                                  "Stop refused on the fleet: " + token[0])
            if code:
                raise Fault("UNKNOWN_OUTCOME", "Worker did not confirm its exit: " + token[0])
            remaining, snapshot = self.find_workers(fleet, key)
            if remaining:
                raise Fault("UNKNOWN_OUTCOME", "A window still holds this identity after the stop")
            return {"stopped": matches[0], "how": token[0],
                    "kept": "worktree, branch and issue are untouched; the session is resumable",
                    "observed_at": snapshot["observed_at"]}
        # worker_resume
        matches, _ = self.find_workers(fleet, key)
        if matches:
            raise Unattempted("ALREADY_RUNNING", "A live window already holds this identity")
        code, output, err = self.adapter("resume", fleet["name"], key, timeout=180)
        if code in (2, 4, 5):
            raise Unattempted({2: "AT_CAPACITY", 4: "RESOURCE_GATE", 5: "NOT_RESUMABLE"}[code],
                              "Fleet refused to resume the worker; inspect local Fleet logs")
        if code:
            raise Fault("UNKNOWN_OUTCOME", "Restore returned an error after starting; inspect the fleet")
        matches, snapshot = self.find_workers(fleet, key)
        if not matches:
            raise Fault("UNKNOWN_OUTCOME", "Restore returned but no matching worker is visible")
        return {"workers": matches, "observed_at": snapshot["observed_at"]}

    def attached_body(self, params):
        """The start's text with every attachment's client path replaced by
        where this node's agent downloaded it (issue #2393):
        $FLEET_CONF_DIR/attachments/<id>/<name> — the dir `fleet-hub-node.sh
        paths` names. A file the text does not mention is listed under it; one
        that is not here (never on a working agent: it refuses the start
        first) is listed as not carried, never as a path that cannot be read."""
        body = params.get("body", "")
        listed = []
        for a in params.get("attachments") or ():
            path = self.conf_dir / "attachments" / a["id"] / a["name"]
            if not path.is_file():
                if a["from"] in body:
                    body = body.replace(a["from"], a["from"] + "（附件没带过去）")
                else:
                    listed.append("- %s（附件没带过去）" % a["name"])
                continue
            for form in (a["from"].replace(" ", "\\ "), a["from"]):   # a drop's own quoting first
                body = body.replace(form, str(path))
            if str(path) not in body:
                listed.append("- " + str(path))
        if listed:
            body = (body + "\n\n" if body else "") + "附件:\n" + "\n".join(listed)
        return body

    def execute_inject(self, fleet, matches, text):
        """worker_message (issue #1554; the only road since #4898): this node IS
        the worker's machine, so the text goes to the live session directly —
        fleet-peer-send.sh, the local inbox channel SendMessage uses, never
        keystrokes. It needs exactly ONE live window: a direct send picks none of
        several on a guess."""
        if len(matches) > 1:
            raise Unattempted("AMBIGUOUS", "Several live windows hold this identity; resolve them on the fleet first")
        # A no-repo session has an identity but no issue/scratch key. Its
        # window was resolved above on this fleet; never pass None to argv.
        key = matches[0]["key"] or ""
        target = key if key.rsplit(":", 1)[-1].startswith("issue-") else matches[0]["window_id"]
        code, output, err = self.adapter("inject", fleet["name"], target,
                                         payload=text.encode("utf-8"), timeout=60)
        if code:
            raise Unattempted("EXECUTION_FAILED", "Direct delivery was refused: " + last_line(err))
        return {"channel": "direct", "how": last_line(output),
                "delivery": "straight to the live session",
                "workers": matches, "observed_at": now()}

    # The two answer scripts' exit codes, both the same shape (fleet-answer.sh /
    # fleet-permission.sh headers): 1 nothing pending or no usable pane, 2 a
    # malformed pick, 3 refused at a screen gate with nothing sent, 5 a Yes/No
    # without a named human. Every one of them left the pane untouched, so each
    # is a clean `failed`; 4 = keys were sent but the transcript never confirmed.
    ANSWER_REFUSALS = {1: "INVALID_STATE", 2: "INVALID_ARGUMENT", 3: "INVALID_STATE", 5: "FORBIDDEN"}

    def execute_answer(self, fleet, key, answer, actor):
        """worker_answer (issue #1487): answer the open prompt of the one live
        window holding `key` — `yes` / `no` on a permission prompt through
        fleet-permission.sh (--allow / --deny, in the name of `actor`), option
        numbers on an AskUserQuestion through fleet-answer.sh. The scripts' own
        gates decide: the transcript must show a pending prompt, the screen must
        show the row, and the verdict is the transcript's tool_result. A refusal
        comes back verbatim — its last stderr line is the reason."""
        matches, _ = self.target(fleet, key, "worker_answer")
        code, output, err = self.adapter("answer", fleet["name"], key, answer, actor or "hub", timeout=120)
        if code in self.ANSWER_REFUSALS:
            raise Unattempted(self.ANSWER_REFUSALS[code], "Answer refused on the fleet: " + last_line(err))
        if code:
            raise Fault("UNKNOWN_OUTCOME", "Keys were sent but the answer was not confirmed: " + last_line(err))
        return {"answered": answer, "how": last_line(output) if output.strip() else "confirmed",
                "worker": matches[0], "by": actor or "hub", "observed_at": now()}

    def execute_switch(self, fleet, key, account=""):
        """worker_switch (issue #2102), retired with the account pick (T550, EPIC
        T542 C4): a session's subscription is the pool's to pick behind the
        credential proxy, so there is nothing here to switch it to. The worker
        still resolves (an unknown one is NOT_FOUND, as before); the write is
        refused with one line and nothing touches the window. compat-1v: 下一批删"""
        self.target(fleet, key, "worker_switch")
        raise Unattempted("INVALID_STATE", "Switch refused on the fleet: 已不用：订阅由池子挑 · "
                                           "no longer used: the pool picks the subscription")

    def execute_rename(self, fleet, key, new_name):
        """worker_rename (issue #2358): the sidebar's 「改名…」 on a row here — the
        window's display name only. The adapter renames the one window resolved
        now and checks it still carries the worker's @fleet_id first, so a window
        id tmux recycled meanwhile is never renamed; the key, the issue and the
        reap policy are untouched (a window is told by @fleet_role / @fleet_id,
        never its name)."""
        matches, _ = self.target(fleet, key, "worker_rename")
        window = matches[0].get("window_id", "")
        code, output, err = self.adapter("rename", fleet["name"], window,
                                         matches[0].get("identity") or "", new_name)
        said = last_line(output if (output or b"").strip() else err)
        if code == 2:
            raise Unattempted("INVALID_ARGUMENT", "Rename refused on the fleet: " + said)
        if code:
            raise Unattempted("INVALID_STATE", "Rename refused on the fleet: " + said)
        return {"renamed": matches[0], "name": new_name, "window": window,
                "how": "renamed", "observed_at": now()}

    def execute_reap_policy(self, fleet, key, policy):
        """worker_reap_policy (issue #2368): the sidebar's 「改回收方式…」 on a row
        here — `@reap_policy`, written by fleet-reap-policy.sh set, the one setter
        the session's own `set_reap` tool runs too. As a rename, the adapter
        first checks the window resolved now still carries the worker's
        @fleet_id, so a window id tmux recycled meanwhile is never stamped."""
        matches, _ = self.target(fleet, key, "worker_reap_policy")
        window = matches[0].get("window_id", "")
        code, output, err = self.adapter("reappol", fleet["name"], window,
                                         matches[0].get("identity") or "", policy)
        said = last_line(output if (output or b"").strip() else err)
        if code == 2:
            raise Unattempted("INVALID_ARGUMENT", "Reap policy refused on the fleet: " + said)
        if code:
            raise Unattempted("INVALID_STATE", "Reap policy refused on the fleet: " + said)
        # `reap_policy=<canonical> · <label>` — the canonical spelling (an `at:`
        # resolved to its ISO moment) is what the window now holds
        canon = said.split(" ", 1)[0].partition("=")[2] if said.startswith("reap_policy=") else policy
        return {"stamped": matches[0], "policy": canon, "window": window,
                "how": said or "stamped", "observed_at": now()}

    def execute_pin(self, fleet, key, pin):
        """worker_pin (issue #3517): 置顶 / 取消置顶 on a row here, from another
        machine's list — @pin on the one window holding the worker's @fleet_id,
        checked by the adapter as for a rename. Set, never toggled: a retry lands
        the same way. The inventory's `pin=` column carries it back."""
        matches, _ = self.target(fleet, key, "worker_pin")
        window = matches[0].get("window_id", "")
        code, output, err = self.adapter("pin", fleet["name"], window, matches[0].get("identity") or "", pin)
        said = last_line(output if (output or b"").strip() else err)
        if code == 2:
            raise Unattempted("INVALID_ARGUMENT", "Pin refused on the fleet: " + said)
        if code:
            raise Unattempted("INVALID_STATE", "Pin refused on the fleet: " + said)
        return {"pinned": matches[0], "pin": pin, "window": window, "how": said or pin, "observed_at": now()}

    def execute_transfer(self, fleet, key, to):
        """worker_transfer (issue #4184): 换 Codex / 换 Claude on a row here, from
        another machine's menu — the same fleet-transfer.sh the menu runs on a
        row of this machine. The adapter checks the window still carries the
        worker's @fleet_id, then the transfer's own --dry-run (the agent it
        already runs, a mid-turn source, a panel or hub window, the target's
        login) refuses with ONE line, touching nothing: a clean `failed`. A
        plan that goes is dispatched detached (an /exit and a cold start take
        tens of seconds); a rollback or failure after that raises the transfer's
        own ▲ alert on this machine and its @transfer_note on the row."""
        matches, _ = self.target(fleet, key, "worker_transfer")
        window = matches[0].get("window_id", "")
        code, output, err = self.adapter("transfer", fleet["name"], window, matches[0].get("identity") or "", to,
                                         timeout=120)
        said = last_line(output if (output or b"").strip() else err)
        if code == 2:
            raise Unattempted("INVALID_ARGUMENT", "Transfer refused on the fleet: " + said)
        if code:
            raise Unattempted("INVALID_STATE", "Transfer refused on the fleet: " + said)
        return {"transferring": matches[0], "to": to, "window": window,
                "how": "dispatched: the session exits and its task continues in " + to + " in the same pane; "
                       "a rollback shows on the row and in that machine's alerts",
                "observed_at": now()}

    def execute_reap(self, fleet, key):
        """worker_reap (issue #1487): dash-reap.sh --yes on the one live window
        holding `key` — the confirmed ⌃x branch, so a dirty worktree is still
        KEPT. The result token on stdout is the verdict (issue #869), never the
        exit code: `reaped:*` landed, `skip:*` / `refused:*` touched nothing and
        is a clean `failed` carrying the token and dash-reap's own reason,
        `failed:*` means the gate passed but a disposal did not — unknown.
        Either way the record carries #1586's terminal fields (issue #1589):
        `exit` (dash-reap's own status) + `stderr1` (its reason) + `token`, so
        the machine that asked (dash-reap.sh's hub branch, fleet_hub_reap)
        answers with exactly what a reap there would have."""
        matches, _ = self.target(fleet, key, "worker_reap")
        target = "fid:" + key if is_identity(key) else key
        code, output, err = self.adapter("reap", fleet["name"], target, timeout=300)
        tokens = [l for l in output.decode("utf-8", "replace").splitlines()
                  if re.match(r"(reaped|skip|refused|failed|dispatched):", l)]
        token = tokens[-1].strip() if tokens else ""
        window = matches[0].get("window_id", "")
        if code == 5 and not token:
            raise Refused("NOT_FOUND", "Reap refused on the fleet: " + last_line(err), 4, last_line(err),
                          token="refused:no-target", window=window)
        if token.startswith("skip:") or token.startswith("refused:"):
            raise Refused("INVALID_STATE", "Reap refused on the fleet: %s — %s" % (token, last_line(err)),
                          code, last_line(err), token=token, window=window)
        if not token.startswith("reaped:"):
            raise Refused("UNKNOWN_OUTCOME", "Reap did not confirm: %s" % (token or last_line(err)),
                          code or 5, last_line(err), token=token or "failed:unconfirmed", window=window)
        remaining, snapshot = self.find_workers(fleet, key)
        if remaining:
            raise Refused("UNKNOWN_OUTCOME", "A window still holds this identity after the reap",
                          5, "a window still holds %s after the reap" % key, token="failed:window", window=window)
        return {"reaped": matches[0], "how": token, "token": token, "exit": 0, "window": window,
                "kept": "the worktree stays on disk when it was dirty (reaped:keep)" if token == "reaped:keep"
                else "worktree, branch and issue disposed; the window is closed",
                "observed_at": snapshot["observed_at"]}

    def execute_move_in(self, fleet, params):
        """A session moved here through the hub (issue #1426): land its branch
        in a fresh worktree, unpack the transcript the agent downloaded, open a
        window resuming it and see a live agent appear. Everything up to the
        unpack is undone on failure, so those refusals are a clean `failed`;
        a window that opened without an agent is `unknown` — the source keeps
        its own window until someone looks."""
        key = params["worker_key"]
        bundle = self.conf_dir / "control" / "move-in" / (params["move_id"] + ".tar")
        if "issue-" in key and self.find_workers(fleet, key)[0]:
            bundle.unlink(missing_ok=True)
            raise Unattempted("ALREADY_RUNNING", "A live window already holds this identity here")
        argv = ["--repo", params["repo"], "--branch", params["branch"], "--sid", params["sid"],
                "--name", params["name"], "--raw", str(params.get("raw", 0)), "--state", params.get("state") or "done"]
        if params.get("pushed"):
            argv.append("--pushed")
        for opt, k in (("--issue", "issue"), ("--origin", "origin"), ("--origin-wid", "origin_wid"), ("--wid", "handle")):
            if params.get(k) not in (None, ""):
                argv += [opt, str(params[k])]
        code, output, err = self.adapter("movein", fleet["name"], params["move_id"], *argv, timeout=180)
        if code in (1, 4, 6, 7, 8):
            reasons = {4: "RESOURCE_GATE", 6: "INVALID_ARGUMENT", 7: "EXECUTION_FAILED", 8: "EXECUTION_FAILED"}
            raise Unattempted(reasons.get(code, "EXECUTION_FAILED"),
                              "Fleet refused the moved session: " + last_line(err))
        parts = (output.decode("utf-8", "replace").strip().splitlines() or [""])[-1].split("\t")
        window, pid, worktree = (parts + ["", "", ""])[:3]
        if code or not pid:
            raise Fault("UNKNOWN_OUTCOME", "The window opened (%s) but no agent appeared under it" % (window or "?"))
        return {"window": window, "pid": pid, "worktree": worktree, "worker_key": key, "observed_at": now()}

    def execute(self, op_id):
        op_id = identifier(op_id)
        with self.store.connect() as db:
            row = db.execute("SELECT action,request FROM operations WHERE id=?", (op_id,)).fetchone()
        if row is None:
            return
        request = json.loads(row["request"])
        controlled_stop = row["action"] == "worker_stop" and request.get("control_version") == 1
        if not controlled_stop:
            return self._execute_once(op_id)
        with self.store.connect() as db:
            _, _, receipt = self._exit_row(db, op_id)
        if "payload" in receipt:
            self.submit_native_exit(op_id)
            return
        # Only cleanup takes this lock. submit() commits the stop first and never
        # waits for it. A crashed executor releases the kernel lock automatically;
        # duplicate deliveries cannot concurrently stop a target or revoke work.
        directory = private_dir(self.store.root / "stop-execution")
        fd = os.open(directory / (op_id + ".lock"), os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise Fault("UNAVAILABLE", "Stop execution lock is not a regular file")
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return
            self._execute_once(op_id)
        finally:
            os.close(fd)

        # A missing window/failed close can still have a proved native exit.
        # Cleanup, admission, FID and SQLite locks are all released before send.
        self.submit_native_exit(op_id)

    def _execute_once(self, op_id):
        with self.store.connect() as db:
            db.execute("BEGIN IMMEDIATE")
            row = db.execute("SELECT * FROM operations WHERE id=?", (identifier(op_id),)).fetchone()
            if row is None or row["status"] != "accepted":
                return
            stale = row["action"] == "worker_start" and now() - row["created"] > START_STALE_SECS
            db.execute("UPDATE operations SET status='running',updated=? WHERE id=?", (now(), op_id))
        req = json.loads(row["request"])
        if stale:
            self.finish(op_id, "failed", {"error": Unattempted(
                "EXPIRED", "Start reached its executor %ds after it was accepted; the hub already "
                "gave its lease back — not opening it" % int(now() - row["created"])).as_dict()})
            return
        self.oplog(op_id, row["action"], "running")
        attempted = False
        try:
            params = req["params"]
            from fleet_task_execution import validate_request, claim_execution, terminate_registered
            execution = validate_request(req)
            if execution is not None and req["action"] == "worker_stop":
                # Durability comes first, before a FID gate, transfer, inventory
                # or process wait. Replay also keeps the same stop barrier.
                self.execution.apply_stop(execution)
                worker = execution["execution_owner"]
                terminate_registered(self.execution, execution["task_ref"])
                if worker:
                    from fleet_session_gate import revoke_task_work
                    revoke_task_work(worker.split("/")[1])
                if not worker:
                    self.finish(op_id, "succeeded", {"stop_requested": execution["cancel_request"],
                                                     "execution_exit": "unproven"})
                    return
            fleet = self.fleet(req["fleet_id"])
            if req["action"] in WORKER_ACTIONS:
                result = self.execute_worker(fleet, req["action"], params, req.get("actor", ""))
                if execution is not None and req["action"] == "worker_stop":
                    result["execution_exit"] = "unproven"
            elif req["action"] == "gh_comment":
                # The fleet writes no GitHub issue or comment any more (issue
                # #4898): the hub task record is the only ticket. An older hub
                # may still send it — refused, nothing done.
                raise Unattempted("INVALID_ARGUMENT", "%s was removed (claude-fleet#4898): the hub task record is "
                                  "the ticket; reach a worker with worker_message" % req["action"])
            elif req["action"] == "worker_start":
                # No --force, arbitrary argv, paths, environment or shell input.
                from fleet_dispatch import check_current
                continuation = params.get("continuation")
                plan = None
                try:
                    authority = check_current(params.get("dispatch"), execution=execution, continuation=continuation)
                    if continuation:
                        from fleet_task_continuation import continuation_plan
                        plan = continuation_plan(execution, continuation, authority, conf_dir=self.conf_dir)
                        if plan['repo'] != params.get('repo', '') or plan['no_repo'] != params.get('no_repo', False):
                            raise ValueError('continuation workspace differs from accepted start')
                except (ValueError, OSError, KeyError, TypeError, subprocess.SubprocessError) as exc:
                    raise Unattempted("TASK_START_REFUSED", str(exc)) from exc
                if execution is not None:
                    try:
                        if continuation:
                            from fleet_task_execution import continue_execution, continue_unclaimed_execution
                            if 'stop_operation_id' in continuation:
                                execution = continue_unclaimed_execution(execution, req['fleet_id'], continuation,
                                    params.get('dispatch'), conf_dir=self.conf_dir)
                            else:
                                execution = continue_execution(execution, req["fleet_id"], continuation['exit_operation_id'], conf_dir=self.conf_dir)
                        else:
                            execution = claim_execution(execution, req["fleet_id"], conf_dir=self.conf_dir)
                    except ValueError as exc:
                        raise Unattempted("TASK_START_REFUSED", str(exc)) from exc
                attempted = True
                scratch = params.get("kind") == "scratch"
                filed = params.get("kind") == "new"
                # The reap policy (issue #1902) as the adapter's $9, only when one
                # was chosen — with none the argv is exactly what it was.
                reap_arg = [params["reap"]] if params.get("reap") else []
                # issue #2393: the files the writing area sent are on THIS machine
                # now (the agent downloaded them) — the text names them here.
                body = plan['seed'] if plan and plan['seed'] is not None else self.attached_body(params)
                if "draft" in params:
                    body = params["draft"]
                if scratch:
                    # issue #1541: a raw scratch session the hub placed here — the
                    # adapter's start with `scratch` for the issue, the account class
                    # in its usual slot and the name (validated above) as one more
                    # argv word; dash-raw-session.sh opens it and prints its receipt
                    # (`<window_id>\t<name>\t<worktree>\t<fleet_id>`).
                    # issue #1956: a no-repo scratch says `-` for its repo (the
                    # adapter opens it with --no-repo), and the writing area's
                    # text rides stdin as its seed — never an argv.
                    # issue #2505: a scratch the test identity placed — `test` as
                    # the adapter's $10 (its $9, the policy, said or empty); with
                    # none the argv is exactly what it was.
                    test_arg = [(reap_arg or [""])[0], "test"] if params.get("test") is True else reap_arg
                    code, output, err = self.adapter("start", fleet["name"], "scratch", params.get("agent", ""),
                                                     "-" if params.get("no_repo") else params.get("repo", ""),
                                                     params.get("origin_wid", ""),
                                                     params.get("account_class", ""), params.get("name", "").strip(),
                                                     *test_arg, payload=body.encode("utf-8") if body else None,
                                                     timeout=180, dispatch=params.get("dispatch"), task=params.get("task"), draft="draft" in params,
                                                     as_file=params.get("as"), model=params.get("model"), t0=row["created"], execution=execution, continuation=continuation)
                elif filed:
                    # issue #1953: the client's writing area — the adapter's start
                    # with `new` and the title (validated above) where a scratch
                    # has its name; the body rides stdin, never an argv. Since
                    # issue #4898 nothing is filed: the session opens bound to the
                    # hub's task record (dash-raw-session.sh --repo --task) and its
                    # receipt reads like a scratch's.
                    code, output, err = self.adapter("start", fleet["name"], "new", params.get("agent", ""),
                                                     params.get("repo", ""), params.get("origin_wid", ""),
                                                     params.get("account_class", ""), params["title"].strip(),
                                                     *reap_arg, payload=body.encode("utf-8"),
                                                     timeout=240, op_id=op_id, task=params.get("task"), dispatch=params.get("dispatch"),
                                                     as_file=params.get("as"), model=params.get("model"), t0=row["created"], execution=execution, continuation=continuation)
                else:
                    code, output, err = self.adapter("start", fleet["name"], str(params["issue"]), params.get("agent", ""),
                                                     params.get("repo", ""), params.get("origin_wid", ""),
                                                     params.get("account_class", ""), *([""] + reap_arg if reap_arg else []),
                                                     timeout=180, task=params.get("task"), dispatch=params.get("dispatch"),
                                                     as_file=params.get("as"), model=params.get("model"), t0=row["created"], execution=execution)
                if code:
                    # 6 = no repo named in a fleet hosting several, or one it does not host (#984).
                    # 7 = a new start with no task record (issue #4898): nothing was opened.
                    # 8 = the fleet's tmux server is not running (issue #2477): nothing was opened.
                    reasons = {2: "AT_CAPACITY", 3: "ALREADY_CLAIMED", 4: "RESOURCE_GATE", 6: "INVALID_ARGUMENT",
                               7: "EXECUTION_FAILED", 8: "UNAVAILABLE"}
                    # Any other exit is the spawner's own refusal when its LAST
                    # stderr line is its `dash-*-session:` refuse() line: every
                    # such exit takes down what it opened first (issue #4864) —
                    # failed, not unknown. A crash (no such last line) stays
                    # attempted: a window may have opened.
                    attempted = code not in reasons and not spawner_refused(err)
                    # The spawn's own exit code and refusal line ride back to
                    # whoever placed it (issue #1586): a refusal there prints
                    # what a refusal here would.
                    raise Refused(reasons.get(code, "EXECUTION_FAILED"),
                                  "Fleet refused to start the worker: " + refusal_line(err), code, refusal_line(err))
                # The window the spawn opened (issue #2237): an issue start prints it
                # last (dash-issue-session.sh --print), a scratch first — its row
                # alone is read. No id (an older spawn), or the window it names is
                # not the worker: the whole fleet, as before.
                lines = output.decode("utf-8", "replace").split("\n")
                receipt = (lines[0] if scratch or filed else ([l for l in lines if l.strip()] or [""])[-1]).split("\t")
                window = receipt[0].strip()
                # Its 4th field is the window's @fleet_id (issue #1873): identity
                # first (issue #2339) — a no-repo session (`fleet claude`) has no
                # @raw and no key, so the `scratch` test never matched one and every
                # HOME start came back UNKNOWN with its window left open.
                fid = receipt[3].strip() if len(receipt) > 3 else ""
                fid = fid if is_identity(fid) else ""
                if execution is not None and fid != execution["execution_owner"].split("/")[1]:
                    # A malformed receipt is not authority to adopt or close a
                    # different worker, even if its window is visible.
                    raise Fault("UNKNOWN_OUTCOME", "Spawn receipt does not name the authorized execution owner")

                def windowed(snapshot):
                    # a cold park (PV5W) has no window: never the start's proof
                    return [w for w in snapshot["workers"] if not w.get("cold")]

                def started(snapshot):
                    if execution is not None:
                        return [w for w in windowed(snapshot) if w.get("identity") == fid]
                    if scratch or filed:
                        if fid:
                            return [w for w in windowed(snapshot) if w.get("identity") == fid]
                        # The receipt names the window: that row, and only that row.
                        return [w for w in windowed(snapshot) if window and w["window_id"] == window and w["scratch"]]
                    # Match the spawned repo too (issue #1018): another repo's issue-N
                    # is a different worker.
                    return [w for w in windowed(snapshot) if w["issue"] == params["issue"]
                            and (not params.get("repo") or repo_named(w["repo"], params["repo"]))]
                snapshot = self.workers(fleet, window if re.fullmatch(r"@[0-9]+", window) else "")
                matches = started(snapshot)
                if not matches and re.fullmatch(r"@[0-9]+", window):
                    snapshot = self.workers(fleet)
                    matches = started(snapshot)
                if not matches and fid:
                    # Opened, but not the session it should be: never leave it as an
                    # orphan nobody was told about (issue #2339) — the stop by its
                    # identity, the one address a no-repo session has. Still unknown:
                    # what the window holds is not this start's to vouch for.
                    stop, _, _ = self.adapter("stop", fleet["name"], "fid:" + fid, timeout=120)
                    # The message names the window it looked for (`fid:`, issue
                    # #4945): the hub settles such a start on its own books.
                    raise Fault("UNKNOWN_OUTCOME", "Spawn returned but no matching worker is visible; "
                                + ("its window was closed" if not stop else "closing its window failed") + " (fid:%s)" % fid)
                if not matches:
                    raise Fault("UNKNOWN_OUTCOME", "Spawn returned but no matching worker is visible")
                # The session runs the agent asked for, or the start failed (issue
                # #2403): `fleet codex` that opened a Claude is closed — by its
                # identity, else its window — never handed over as the answer.
                asked = params.get("agent", "")
                got = matches[0].get("agent") or fleet.get("agent") or "claude"
                if asked and got != asked:
                    ident = fid or (matches[0].get("identity") if is_identity(matches[0].get("identity") or "") else "")
                    target = ("fid:" + ident) if ident else (matches[0].get("key") or "")
                    stop, _, _ = self.adapter("stop", fleet["name"], target, timeout=120) if target else (1, b"", b"")
                    if stop:
                        raise Fault("UNKNOWN_OUTCOME", "The session opened runs %s, not %s; closing it failed (%s)"
                                    % (got, asked, target or "?"))
                    attempted = False   # closed again: nothing of this start is left open
                    raise Fault("EXECUTION_FAILED", "The session opened runs %s, not %s; it was closed" % (got, asked))
                result = {"workers": matches, "observed_at": snapshot["observed_at"],
                          "exit": 0, "window": matches[0].get("window_id", ""),
                          # Where the client switches at once (issue #2236): every
                          # start; a no-repo session has no key.
                          "window_id": matches[0].get("window_id", ""),
                          **({"key": matches[0]["key"]} if matches[0].get("key") else {}),
                          # This machine's half of the send's clock (issue #2238,
                          # EPIC #2230 共同约定 3): epoch ms, the names fixed there.
                          "timing": {"t_accepted": ms(row["created"]), "t_window": ms(now())}}
            elif req["action"] == "worker_move_in":
                result = self.execute_move_in(fleet, params)
                attempted = True
            else:
                try:
                    attempted = True
                    write(fleet["config_path"], params["key"], str(params["value"]), "int", params["expected_revision"])
                except ValueError as exc:
                    attempted = False
                    raise Fault("REVISION_CONFLICT", str(exc)) from exc
                result = self.config(fleet)
                result["effect"] = "Future scheduling decisions; existing workers are not stopped"
            self.finish(op_id, "succeeded", result)
            if req["action"] == "worker_start" and result.get("window"):
                # A start without a seed is ready the moment its agent is up; a
                # seeded one (an issue's words, a scratch's text) first
                # runs that turn — its `t_prompt` is when the turn began.
                # Never the start's outcome: it is already written, and an error
                # here must not reach the `unknown` below.
                seeded = not (params.get("kind") == "scratch" and not params.get("body"))
                try:
                    self.watch_ready(op_id, fleet, result["window"], seeded)
                except Exception:
                    pass
        except Unattempted as exc:
            self.finish(op_id, "failed", {"error": exc.as_dict()})
        except Fault as exc:
            state = "unknown" if attempted or exc.code in ("TIMEOUT", "UNKNOWN_OUTCOME") else "failed"
            self.finish(op_id, state, {"error": exc.as_dict()})
        except Exception:
            self.finish(op_id, "unknown", {"error": {"code": "UNKNOWN_OUTCOME", "message": "Executor could not confirm the result"}})

    def dispatch(self, request):
        fields(request, ("protocol", "method", "params"), ("machine_id",))
        if type(request["protocol"]) is not int or request["protocol"] != PROTOCOL:
            raise Fault("PROTOCOL_ERROR", "Unsupported control protocol")
        method, params = request["method"], request["params"]
        # discover and ready (issue #1475) are machine-wide reads that name no
        # fleet: the identity check guards a fleet's operations, not these.
        if method not in ("discover", "ready") and request.get("machine_id") != self.machine_id:
            raise Fault("IDENTITY_MISMATCH", "Registered machine identity does not match")
        if method == "discover":
            fields(params, ())
            fleets = [{k: v for k, v in f.items() if k != "config_path"} for f in self.inventory(True)]
            out = {"machine_id": self.machine_id, "hostname": socket.gethostname(),
                   "protocol": PROTOCOL, "fleets": fleets, "observed_at": now()}
            capacity = self.capacity(True)
            if capacity is not None:
                out["capacity"] = capacity
            return out
        if method == "ready":
            fields(params, ())
            return self.ready()
        if method in ("fleet_status", "config_get"):
            fields(params, ("fleet_id",))
            if method == "fleet_status":
                return self.workers(self.fleet(params["fleet_id"], True), cache=True)
            return self.config(self.fleet(params["fleet_id"]))
        if method in GH_READS:
            validate_gh_read(params)
            return self.gh_read(self.fleet(params["fleet_id"]), GH_READS[method], params)
        if method == "id_presence":
            fields(params, ())
            return self.id_presence()
        if method == "operation_get":
            fields(params, ("operation_id",))
            return self.get_operation(params["operation_id"])
        if method == "submit":
            return self.submit(params)
        raise Fault("INVALID_ARGUMENT", "Unsupported control method")


def ms(seconds):
    """Epoch seconds → the integer epoch milliseconds a timing point is (issue #2238)."""
    return int(round(seconds * 1000))


def describe(request):
    """The few params worth a log line: which issue, repo and parent."""
    params = request.get("params") or {}
    words = ["%s=%s" % (k, params[k]) for k in ("issue", "kind", "repo", "worker_id", "origin_wid") if params.get(k)]
    return " ".join(words) or "-"


def last_line(err):
    lines = (err or b"").decode("utf-8", "replace").strip().splitlines()
    return lines[-1][:200] if lines else "no detail"


def spawner_refused(err):
    """True when the spawn's last stderr line is its own refusal (issue #4864)."""
    lines = [l.strip() for l in (err or b"").decode("utf-8", "replace").splitlines() if l.strip()]
    return bool(lines) and lines[-1].startswith(("dash-issue-session:", "dash-raw-session:"))


def refusal_line(err):
    """The spawn's refusal: its last `dash-issue-session:` / `dash-raw-session:`
    line (a lease note can come first), else its last stderr line."""
    lines = [l.strip() for l in (err or b"").decode("utf-8", "replace").splitlines() if l.strip()]
    said = [l for l in lines if l.startswith(("dash-issue-session:", "dash-raw-session:"))]
    return (said or lines or ["no detail"])[-1][:200]


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--conf-dir")
    parser.add_argument("command", choices=("rpc", "execute", "retry-native-exits"))
    parser.add_argument("operation_id", nargs="?")
    args = parser.parse_args(argv)
    os.umask(0o077)
    try:
        if args.command == "retry-native-exits":
            conf = Path(args.conf_dir or os.environ.get("FLEET_CONF_DIR", Path.home() / ".config/claude-fleet"))
            if not (conf / "control/state.sqlite3").is_file():
                return 0
        controller = Control(args.conf_dir)
        if args.command == "retry-native-exits":
            controller.retry_native_exits()
            return 0
        if args.command == "execute":
            controller.execute(args.operation_id)
            return 0
        result = controller.dispatch(read_request(sys.stdin.buffer))
        print(canonical({"protocol": PROTOCOL, "machine_id": controller.machine_id, "result": result}))
    except Fault as exc:
        print(canonical({"error": exc.as_dict()}))
        return 1
    except Exception as exc:
        # The reason rides along (issue #2471): «Local controller failed» alone
        # was all the hub read from mac-a for a day, while the cause was one
        # PermissionError on a conf dir the login could not open.
        traceback.print_exc()
        why = ("%s: %s" % (type(exc).__name__, exc)).strip().splitlines()[0][:200]
        print(canonical({"error": {"code": "INTERNAL", "message": "Local controller failed: " + why}}))
        return 1
    return 0
