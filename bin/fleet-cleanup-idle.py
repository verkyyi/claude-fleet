#!/usr/bin/env python3
"""Reclaim idle raw windows only after recording and verifying a resumable history."""
import argparse
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import threading
import time

from fleet_reap_notice import clear, notice, option, reap_state, tmux
import fleet_reap_policy


def retired_dir():
    """fleet_retired_dir (fleet-lib.sh, issue #1840): the fleet's own closes."""
    seam = os.environ.get("FLEET_PULLBACK_RETIRED_DIR")
    if seam:
        return Path(seam)
    conf = os.environ.get("FLEET_CONF_DIR") or str(Path.home() / ".config/claude-fleet")
    return Path(conf) / "global" / "retired"

BIN = Path(__file__).absolute().parent


# The park gate waits FLEET_GATE_PARK_SECS for the wrapper's hold AFTER its own
# proof, snapshot and export (task PMGT): killed first, it never rolls back its
# @parked stamp and a live session reads parked. Leave it its whole budget.
_park_secs = os.environ.get("FLEET_GATE_PARK_SECS", "")
PARK_TIMEOUT = (int(_park_secs) if re.fullmatch(r"\d{1,7}", _park_secs) else 15) + 45


class RateLimited(Exception):
    pass


def beside(name):
    """The module <name> — only when it IS bin/<name>.py beside this script, the
    file the command it stands in for would have run (a sandbox bin/ may carry its
    own). Anything else raises ImportError: the caller asks the command."""
    import importlib
    mod = importlib.import_module(name)
    if not os.path.samefile(mod.__file__, BIN / (name + ".py")):
        raise ImportError(name + " is not the one beside this script")
    return mod


def beside_file(file, name):
    """beside() for a script whose file name is no module name (fleet-reap-live.py):
    bin/<file> beside this script, loaded once as a module of this process's own —
    nothing else imports it under <name>, so what a caller swaps in it is seen here
    only. Anything that stops the load raises ImportError: the caller asks the command."""
    import importlib.util
    got = beside_file.loaded.get(file)
    if got is None:
        path = BIN / file
        try:
            spec = importlib.util.spec_from_file_location(name, str(path))
            got = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(got)
        except Exception as exc:      # noqa: BLE001 — whatever stops the load, the command is asked
            raise ImportError(file) from exc
        beside_file.loaded[file] = got
    return got


beside_file.loaded = {}


class _Deadline(BaseException):
    """bounded()'s alarm. Not an Exception: nothing between the alarm and bounded()
    may take it for one of its own errors and carry on."""


_ALARM = {"on": False}


def _alarm(_signum, _frame):
    if _ALARM["on"]:
        raise _Deadline()


class bounded:
    """`with bounded(secs, cmd):` — what the command <cmd> answered within its
    subprocess timeout, asked in this process within the same seconds: past them
    the body is interrupted and subprocess.TimeoutExpired(cmd, secs) raised, the
    error the command's caller already handles (the window is kept). The alarm
    repeats every second until the body is left, so one swallowed interrupt is not
    the end of the bound. usable() is False where no alarm can be set (not the main
    thread, somebody else's SIGALRM handler or timer): the caller asks the command.
    The handler stays installed, inert outside a `with`."""

    def __init__(self, secs, cmd):
        self.secs, self.cmd = secs, cmd

    @staticmethod
    def usable():
        try:
            return (threading.current_thread() is threading.main_thread()
                    and not _ALARM["on"]
                    and signal.getsignal(signal.SIGALRM) in (signal.SIG_DFL, None, _alarm)
                    and signal.getitimer(signal.ITIMER_REAL) == (0.0, 0.0))
        except (OSError, ValueError, AttributeError):
            return False

    def __enter__(self):
        signal.signal(signal.SIGALRM, _alarm)
        _ALARM["on"] = True
        signal.setitimer(signal.ITIMER_REAL, self.secs, 1.0)
        return self

    def __exit__(self, kind, exc, _tb):
        try:
            _ALARM["on"] = False
        except _Deadline:              # fired between the body's end and this line
            _ALARM["on"] = False
        signal.setitimer(signal.ITIMER_REAL, 0)
        if kind is not None and issubclass(kind, _Deadline):
            raise subprocess.TimeoutExpired(self.cmd, self.secs) from exc
        return False


def run(*args, cwd=None):
    gh = args[:1] == ("gh",)
    # the session gate's park gets its whole budget (PARK_TIMEOUT, task PMGT)
    timeout = PARK_TIMEOUT if "park" in args else 15
    try:
        return subprocess.check_output(args, cwd=cwd, text=True, stderr=subprocess.PIPE,
                                       timeout=timeout).strip()
    except subprocess.TimeoutExpired as exc:
        if gh:
            # GitHub not answering in 15 s — the same stop as a limit
            raise RateLimited("GitHub unavailable; stopping this tick") from exc
        raise
    except subprocess.CalledProcessError as exc:
        if gh and re.search(r"rate.?limit|HTTP 429", exc.stderr, re.I):
            # gh's own words (issue #4822): a secondary limit and an exhausted
            # quota read alike here, and only the line says which it was.
            said = next((l.strip() for l in exc.stderr.splitlines() if l.strip()), "")
            raise RateLimited("GitHub rate limit; stopping this tick" + (": " + said[:200] if said else "")) from exc
        raise


MERGED_GRACE_DEFAULT = 60       # T680: 做完约 1 分钟收起 (was 600)


def merged_grace_default():
    """FLEET_CLEANUP_MERGED_GRACE — fleet-cleanup.sh's grace after a merge, the
    same seconds for a task session whose work is over (issue #4897, T680)."""
    v = os.environ.get("FLEET_CLEANUP_MERGED_GRACE", str(MERGED_GRACE_DEFAULT))
    return int(v) if v.isdigit() and len(v) <= 8 else MERGED_GRACE_DEFAULT


def minutes():
    value = os.environ.get("FLEET_REAP_IDLE_DONE_MIN", "30")
    return int(value) if re.fullmatch(r"\d{1,6}", value) else 30


# fleet-history.sh resume's verdicts that reopen a conversation in place, one per
# place a transcript lives (the adapter table's `transcript` column): RESUME = the
# login's project dir, CODEX-RESUME = the agent's own home (T631, EPIC T580 C8).
RESUMABLE = ("RESUME", "CODEX-RESUME")
DONE_NO_PR_DEFAULT = 2 * 3600    # 发起人拍板 3


def done_no_pr_secs():
    """How long a finished session with no PR sits before it is closed (issue
    #1832; 发起人拍板 3: two hours). Its own number since issue #3352: the
    scratch default (`done`, fleet_reap_policy.DONE_DEFAULT) went to 15 minutes,
    a finished ticket's session did not."""
    value = os.environ.get("FLEET_REAP_DONE_NO_PR_SECS", "")
    return int(value) if re.fullmatch(r"\d{1,7}", value) else DONE_NO_PR_DEFAULT


# An ID's newest result that waits on its person (E101).
WAIT_RESULTS = ("waiting", "blocked")

FID_RE = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
# seconds between two park attempts on a Codex window refused for a background
# job (BREAK-IT codex-park-probe-churn)
PARK_BG_RETRY = int(os.environ.get("FLEET_PARK_BG_RETRY_SECS", "900") or 900)


def norm_repo(value):
    """owner/name from a remote URL or owner/name (fleet_norm_repo's rules)."""
    value = re.sub(r"^git@[^:]*:", "", value or "")
    value = re.sub(r"^https?://[^/]*/", "", value)
    return re.sub(r"/+$", "", re.sub(r"\.git$", "", value))


class Cleaner:
    def __init__(self, args):
        self.args = args
        self._tmux = tmux(args.socket_name)
        self.tm = self._tm
        self.now = int(time.time())
        self.idle = minutes() * 60
        self.why = ""          # why the window in hand is still open (E101: @reap_why)
        self.records = {}      # one record read a tick per task
        self._mem = None       # HHV0: (tight, the longest-idle web window) once a pass
        self._bulk = {}        # scan(): the first look at each window, while it is fresh
        self._side = {}        # …and its @reap_key, until this pass writes anything
        self._bulk_at = 0.0
        self._skips = {}       # …and its @reap_skip, under the same rule
        self._bulk_live = False

    # No scan yet (and a Cleaner made without __init__ — a test's, a drill's): every
    # window is read by itself, as it always was.
    _bulk = None
    _side = None
    _bulk_at = 0.0
    _skips = None
    _bulk_live = False     # main() scanned, and this pass has not acted since
    _bg_view = None        # bg_quiet(): (agents, kids, owners, pids) of one read
    _bg_at = 0.0
    _bg_asked = None
    _live_asked = None     # live(): the windows whose first liveness look this pass took
    _lease_asked = None    # lease_free(): the worktrees whose first lease look this pass took
    _here_ok = None        # here(): what the per-call shell would read is what this process reads

    @staticmethod
    def quiet():
        """FLEET_REAP_QUIET=0: every question below is asked the way it was — a
        process a window (the rollback, and the old side of the differential test)."""
        return os.environ.get("FLEET_REAP_QUIET", "1") != "0"

    def drop_scan(self):
        """From here on this pass reads every window fresh."""
        self._bulk, self._side, self._skips = {}, {}, {}
        self._bulk_live = False

    # tmux commands that only read: anything else this pass sends is a write
    TM_READS = ("display-message", "list-windows", "list-clients", "list-panes", "show-options",  # notice-ok: verbs, not a call
                "show-option", "has-session", "capture-pane")

    def _tm(self, *args):
        if (self._side or self._skips) and args[:1] and args[0] not in self.TM_READS:
            self._side.clear()     # this pass wrote: a kept @reap_key is no longer the window's
            if self._skips:
                self._skips.clear()
        return self._tmux(*args)

    def retire(self, window):
        """An idle reap is the fleet's close, never a kill to pull back (#1840)."""
        try:
            fid = option(self.tm, window, "@fleet_id")
            if re.fullmatch(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", fid or ""):
                d = retired_dir()
                d.mkdir(parents=True, exist_ok=True)
                (d / fid).touch()
        except (OSError, subprocess.SubprocessError):
            pass

    def end_id(self, fid, why="reaped"):
        """A window this reaper killed ends its ID (EPIC T497 C4) — the ledger's
        `closed`, pushed to the hub. Without it the hub kept every reaped session
        open for good (BCYB). worker-stop's road closes its own (`stopped`)."""
        if not re.fullmatch(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", fid or ""):
            return
        try:
            subprocess.run(["python3", str(BIN / "fleet_id.py"), "close", fid, "--reason", why],
                           stdin=subprocess.DEVNULL, capture_output=True, timeout=20)
        except (OSError, subprocess.SubprocessError):
            pass

    def shared(self, window, fid):
        """Another window still carrying this ID (T847) — `<socket>\t<window>`, else
        "": its reap then closes this window only, never the ID (or the record it
        carries). fleet_fid_shared is the one reader."""
        if not re.fullmatch(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", fid or ""):
            return ""
        try:
            r = subprocess.run(["bash", "-c", '. "$1/fleet-lib.sh" && fleet_fid_shared "$2" "$3" "$4"', "_",
                                str(BIN), fid, self.args.socket_name or "", window],
                               stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=20)
        except (OSError, subprocess.SubprocessError):
            return ""
        return r.stdout.strip() if r.returncode == 0 else ""

    SNAP_NAMES = ("@raw", "@issue", "@repo", "@norepo", "@worktree", "@claude_state", "@claude_state_ts",
             "@handoff_manifest", "@agent_transfer_until", "window_name",
             "@reap_policy", "@loop", "@wrap_gone", "pane_dead",
             "@fleet_role", "@reap_skip", "@test_identity", "@born", "@fleet_id",
             "@origin", "@origin_fid", "@epic", "@prompt_track", "@prompted", "@agent_status",
             "@task", "@task_flow", "@task_execution", "@migrating", "@claude_needs", "@pin", "@agent_def", "pane_pid",
             # PV5W: who opened it — a cold park's row keeps it on the lists
             "@from_fid", "@session_source",
             # T694 (回收 B): where it came from, and what keeps it
             "@reap_keep_by", "@reap_origin", "@origin_wid", "@reap_unreported",
             # T810: handed to WebChat — the window is the way back (↵), kept
             "@handoff_web",
             # E101: the wrapper's one automatic retry of a temporary error
             "@auto_resume_at", "@auto_resumed", "@reap_why",
             # HHV0: a session the web opened, and whether it is parked
             "@session_origin", "@parked", "@park_wrap_ver", "@park_presence", "@park_watched_at",
             "@park_held", "@park_since", "@park_wake", "@park_start", "@park_waiting", "@reap_report_pending", "@reap_work_pending")

    def snapshot(self, window):
        names = self.SNAP_NAMES
        # ONE tmux call for the lot (issue #4261): a call per name was 28 execs a
        # window, every window, every tick — ~600 a minute on a busy login. A
        # TAB survives display-message on older tmux, which escapes C0 separators.
        # A value carrying TAB falls back to a call per name; never unescape values.
        out = self.tm("display-message", "-p", "-t", window, "\t".join("#{" + n + "}" for n in names))
        vals = out.split("\t")
        if len(vals) != len(names):
            snap = {n: option(self.tm, window, n) for n in names}
        else:
            snap = {n: v.strip() for n, v in zip(names, vals)}
        return self.with_work(snap)

    @staticmethod
    def with_work(snap):
        work = fleet_reap_policy.current_work(snap["@fleet_id"])
        snap["work_token"] = work.get("token", "")
        snap["work_at"] = str(work.get("at", ""))
        return snap

    # The pass's FIRST look at each window comes off one scan. snapshot() above
    # is a tmux process a window, and a login's tick is one pass per hosted repo
    # plus the parking pass: 26 windows × 10 passes were 260 `display-message` a
    # minute on the busy machine (2026-11-29) to learn, almost always, that nothing
    # is due. scan() asks the session for its window ids — the very call the pass
    # always made — and, in the same tmux process, for every window's snapshot
    # line (the same format, evaluated by the same tmux against the same window
    # and its active pane). A row is used only when it is provably that window's
    # whole snapshot: it starts and ends with a nonce minted for this scan (a
    # value carrying a newline or a forged line cannot), has exactly one field a
    # name (a value carrying a TAB cannot), and its window id appears once. Any
    # other window is read the old way.
    #
    # What a row may be used for is only that first look, and only while the pass
    # has done nothing: after the first window this pass closed or parked, and
    # once the scan is FLEET_REAP_BULK_MAX_AGE (2 s) old, every window is read
    # fresh again — so a decision is never taken on a reading older than that
    # where it used to be taken on a fresh one, and every close still re-reads
    # the window first (moved(), notice(), the gates' own proofs: unchanged).
    # FLEET_REAP_BULK=0 is the old pass, a process a window.
    #
    # The same scan carries each window's @reap_key — the countdown's key, which a
    # window that is not due is asked for once a pass («clear a countdown it no
    # longer earns») — beside its row, never in it (moved() must not see it). It
    # answers that ONE question (reap_key()), under the row's rules and a stricter
    # one: any tmux write this pass makes (a countdown started, a note stamped)
    # drops every kept key, so a key this pass set is never answered from before it.
    BULK_MAX_AGE = 2.0

    def bulk_max_age(self):
        max_age = os.environ.get("FLEET_REAP_BULK_MAX_AGE", "")
        return float(max_age) if re.fullmatch(r"\d{1,4}(\.\d{1,3})?", max_age) else self.BULK_MAX_AGE

    def bulk_fresh(self):
        return time.monotonic() - self._bulk_at <= self.bulk_max_age()

    def reap_key(self, window):
        """The window's @reap_key: option(), or the scan's while that is as good."""
        kept = self._side.pop(window, None) if self._side else None
        if kept is not None and self.bulk_fresh():
            return kept
        return option(self.tm, window, "@reap_key")

    def reap_skip(self, window):
        """The window's @reap_skip — say()'s «did I say this already?»: option(),
        or the scan's under reap_key()'s rules (once, fresh, nothing written since)."""
        kept = self._skips.pop(window, None) if self._skips and self.quiet() else None
        if kept is not None and self.bulk_fresh():
            return kept
        return option(self.tm, window, "@reap_skip")

    def scan(self):
        """(the session's window ids, {window id: its snapshot row})."""
        session = self.args.session
        if os.environ.get("FLEET_REAP_BULK", "1") == "0":
            return self.tm("list-windows", "-t", session, "-F", "#{window_id}").split(), {}
        names = self.SNAP_NAMES
        nonce = os.urandom(12).hex()
        fmt = "\t".join([nonce, "#{window_id}"] + ["#{" + n + "}" for n in names] + ["#{@reap_key}", nonce])
        try:
            out = self.tm("list-windows", "-t", session, "-F", "#{window_id}", ";",
                          "list-windows", "-t", session, "-F", fmt)
        except subprocess.CalledProcessError:
            # a tmux that will not take the pair: the old call, its own errors
            return self.tm("list-windows", "-t", session, "-F", "#{window_id}").split(), {}
        lines = out.split("\n")
        first = next((i for i, line in enumerate(lines) if line.startswith(nonce + "\t")), len(lines))
        windows = "\n".join(lines[:first]).split()
        rows, twice = {}, set()
        self._side, self._skips = {}, {}
        skip_at = 2 + names.index("@reap_skip")
        for line in lines[first:]:
            f = line.split("\t")
            if len(f) != len(names) + 4 or f[0] != nonce or f[-1] != nonce or not re.fullmatch(r"@\d+", f[1]):
                continue
            if f[1] in rows:
                twice.add(f[1])
            rows[f[1]] = {n: v.strip() for n, v in zip(names, f[2:-2])}
            self._side[f[1]] = f[-2]
            self._skips[f[1]] = f[skip_at]
        for window in twice:
            del rows[window]
            del self._side[window]
            del self._skips[window]
        self._bulk_at = time.monotonic()
        return windows, rows

    def first_snapshot(self, window):
        """snapshot(window) — off the pass's scan while that is as good as a read."""
        row = self._bulk.pop(window, None) if self._bulk else None
        # A scan past its age is taken AGAIN — one tmux process for every window
        # still to look at, as fresh as a read of each (load round 5): one slow
        # window (a gate, a git, a record) used to turn every window after it into
        # a process of its own. Only main()'s scan, only while the pass has not
        # acted (drop_scan), and a window the scan has no row for is read by
        # itself without costing the others theirs.
        again = self._bulk_live and self.quiet()
        if again and not self.bulk_fresh():
            try:
                _, self._bulk = self.scan()
                row = self._bulk.pop(window, None)
            except (OSError, subprocess.SubprocessError):
                again, row = False, None      # no scan to be had: every window by itself, as before
        if row is None or not self.bulk_fresh():
            if not again:
                self.drop_scan()
            return self.snapshot(window)
        return self.with_work(row)

    def moved(self, window, snap):
        """The window changed since <snap> was read (it came back, was renamed,
        re-stamped) — every close re-reads first. @reap_why is not a change: it is
        this reaper's own note (E101), and another pass of it (the --now watcher
        beside the tick) writes it at its end."""
        now = self.snapshot(window)
        return {k: v for k, v in now.items() if k != "@reap_why"} != \
            {k: v for k, v in snap.items() if k != "@reap_why"}

    @staticmethod
    def finished(snap):
        """done | exited | the stamp — the agent's own finished 7501 word first
        (fleet_reap_notice.reap_state, issue #4822): a `looping` stamp its Stop
        hook left for a child that has since ended is not «still working»; what
        is really pending is busy()'s and fleet-reap-live.py's to say."""
        return reap_state(snap["@claude_state"], snap["@agent_status"], snap.get("@claude_needs", ""))

    def theirs(self, snap):
        """Another hosted repo's window, in a multi-repo fleet's per-repo pass
        (--window-repo): that repo's pass decides it — this one neither closes it
        nor CLEARS the countdown that pass set (issue #4822: every other repo's
        pass wiped it, so a `done:10m` window's notice never came due). A window
        whose repo is unknown is no pass's: skipped, never guessed."""
        return bool(self.args.window_repo) and norm_repo(snap["@repo"]) != norm_repo(self.args.repo)

    def ticket(self, snap):
        """The ticket a session is bound to: its @issue, else — for a batch
        driver — the EPIC its @epic names (`[owner/name]#N`, this repo's only).
        Empty for a plain scratch."""
        if re.fullmatch(r"\d{1,9}", snap["@issue"]):
            return snap["@issue"]
        m = re.fullmatch(r"(?:([\w.-]+/[\w.-]+))?#(\d{1,9})", snap["@epic"])
        if m and (not m[1] or norm_repo(m[1]) == norm_repo(self.args.repo)):
            return m[2]
        return ""

    def policy(self, snap):
        """Read an existing policy without role or PIN overrides.
        A window without a policy keeps its legacy route.
        """
        if snap.get("@handoff_web") == "1":
            return fleet_reap_policy.parse("keep")
        raw = snap["@reap_policy"]
        eff = fleet_reap_policy.effective(raw, snap.get("@pin", ""), snap.get("@agent_def", ""),
                                          snap.get("@reap_keep_by", ""))
        return fleet_reap_policy.parse(eff) if eff else None

    def origin(self, snap):
        """Where the session came from (T694): its @reap_origin, else read off it."""
        return fleet_reap_policy.snapshot_origin(snap)

    @staticmethod
    def automatic_close_held(snap):
        from fleet_task_execution import automatic_close_held
        return automatic_close_held(snap.get("@fleet_id", ""), snap.get("@task_execution", ""),
                                    snap.get("@task", ""))

    def work_over(self, snap):
        """«做完» (T680's one rule): its ID's newest result is final, or its task
        record is closed."""
        if snap.get("@reap_work_pending") or fleet_reap_policy.report_hold(snap.get("@fleet_id", ""), snap.get("@reap_report_pending", "")):
            return False
        if fleet_reap_policy.completion_hold(snap.get("@fleet_id", ""), snap.get("@task", "")):
            return False
        if self.id_over(snap["@fleet_id"]):
            return True
        return bool(re.fullmatch(r"T[1-9][0-9]{0,9}", snap["@task"])) and self.task_closed(snap["@task"]) == 0

    def route(self, snap):
        """Which rule may close this window: 'idle' — the historic raw rule, or
        the window's own done / loop-end / at policy (issue #1902); 'no-pr' — a
        finished session no PR will ever close (issue #1832): an issue window
        with no policy or `merged`, a spawned scratch with none; None — never
        this pass (keep, merged on a scratch). No policy is not «never» (issue
        #2970): a window bound to a ticket — its @issue, or the EPIC its @epic
        drives — goes the no-pr road, which closes it only once that ticket is
        closed."""
        pol = self.policy(snap)
        if pol is not None:
            if pol[0] in ("done", "idle", "loop-end", "at"):
                return "idle"
            return "no-pr" if pol[0] == "merged" and snap["@issue"] else None
        if snap["@raw"] == "1" and not snap["@issue"]:
            return "no-pr" if self.ticket(snap) else "idle"
        return "no-pr"

    def say(self, window, token, detail=""):
        """One result token per window (issue #1832: a road with no token is a
        road nobody sees). A skip is printed when it CHANGES (@reap_skip), so a
        window waiting out its two hours is one log line, not 120."""
        line = token + " " + window + ((" " + detail) if detail else "")
        if token.startswith("skip:") and not self.args.dry_run:
            try:
                if self.reap_skip(window) == token:
                    return
                self.tm("set-option", "-w", "-t", window, "@reap_skip", token)
            except (OSError, subprocess.SubprocessError):
                pass
        print(line)

    def busy(self, window, snap):
        """A /loop still pending, or the agent still owning a background job:
        its turn is over but its work is not (fleet-control-read.sh workers_busy)."""
        if snap["@loop"]:
            args = ["python3", str(BIN / "fleet_loop_mark.py"), "status", "--value", snap["@loop"]]
            if snap["@handoff_manifest"]:
                args += ["--manifest", snap["@handoff_manifest"]]
            if subprocess.run(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15).returncode == 0:
                return True
        first = self._bg_asked is None or window not in self._bg_asked
        if self.bg_quiet(window):
            return False
        cmd = ("bash", "-c", '. "$1/fleet-lib.sh"; if fleet_window_bg_busy "$2" "$3" 1; then echo bg; fi',
               "idle-reap", str(BIN), self.args.session, window)
        if first and self.here():
            with bounded(15, cmd):
                got = self.bg_here(window)
            if got is not None:
                return got
        held = run(*cmd)
        return bool(held)

    # What bg_quiet() cannot answer — an agent that DOES hold a Bash-tool shell, an
    # agent asked through its own inventory (Codex) — went to the command: a bash
    # that sources the whole library to run one function, which starts a tmux, a
    # python + ps for the agent's pid, a python + awk for the process table and a
    # python for the walk. A window that keeps a job (a PR-gate waiter, a dev server)
    # paid that every pass for as long as the job lived, and a result's watcher
    # (--now) paid it every ten seconds. The first look of a pass is now asked HERE,
    # by the very functions that command ends in (load round 6):
    #
    #   busy()    fleet_window_bg_busy <session> <window> 1   → bg_here()
    #   live()    fleet-reap-live.py <window> --socket-name … → live_here(), its
    #             `waiting` shell (bg … 1 1, then fleet_window_tool_busy) → wait_here()
    #   the worktree's rotation lease (fleet_rotate_lease_held) → lease_free(): only
    #             «there is no lease file», the answer of every tick but a move's
    #
    # Rules, all of them:
    #   * the FIRST look at a window (a worktree, for its lease) in a pass only.
    #     Every re-check at a close — close()'s recheck, stop_norepo(),
    #     final_live() — is the command, as it was: no window is closed on a job
    #     or liveness answer taken here alone. (The lease is asked once on the
    #     task and no-PR roads, as it always was: there «no lease file» taken here
    #     is the answer — a file test on the path the function itself spells.)
    #   * only where this process provably reads what the command's shell would
    #     (here(): no file that shell sources names one of the settings these
    #     functions read), on the pass's own fleet socket, outside tmux.
    #   * what cannot be answered exactly — a native agent's reap proof, a lease
    #     file that exists, a table or a module that cannot be read — is None: the
    #     command is asked.
    #   * within the command's own timeout (bounded): past it the same
    #     TimeoutExpired, so the window is deferred as it was.
    # FLEET_REAP_HERE=0 (or FLEET_REAP_QUIET=0) asks the command every time.
    # fleet-cleanup-idle-here-selftest.sh pins what the functions read (A), holds
    # each answer to its function on live fixtures (B) and a whole tick to the old
    # one (C).
    HERE_KNOBS = ("FLEET_BG_STALE_SECS", "FLEET_TOOL_WAIT", "FLEET_CLAUDE_COMM", "FLEET_CC_SESSIONS_DIR",
                  "FLEET_ACCOUNTS_DIR", "CLAUDE_CONFIG_DIR", "CLAUDE_PROJECTS_DIR", "FLEET_PS_CACHE_DIR",
                  "FLEET_PS_COMMAND", "FLEET_CONF_DIR", "FLEET_ROTATE_LEASE_TTL", "FLEET_SKIP_GLOBAL_CONF",
                  "FLEET_SKIP_HUB_POOL", "TMUX", "TMUX_PANE", "TMPDIR", "PATH", "HOME")
    HERE_INCLUDE = ('_fcs="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/secrets.env"; '
                    '[ -f "$_fcs" ] && . "$_fcs"; unset _fcs')

    @staticmethod
    def conf_home():
        return os.environ.get("FLEET_CONF_DIR") or str(Path.home() / ".config/claude-fleet")

    def here(self):
        if not self.quiet() or os.environ.get("FLEET_REAP_HERE", "1") == "0" or not self.bg_ok():
            return False
        if not bounded.usable():
            return False
        if self._here_ok is None:
            self._here_ok = self.conf_silent()
        return self._here_ok

    def conf_silent(self):
        """A shell that sources fleet-lib.sh reads the login's setting files again
        (the library's preamble: hub-defaults.conf, hub-pool.env, the install's
        fleet.conf, fleet.settings, the machine's fleet.conf and its secrets.env).
        True when none of them names a setting the functions asked here read — then
        that shell, and every command it starts, sees exactly this process's
        environment for them. A file that cannot be read, or one that sources
        anything but the standard secrets.env line, is «cannot tell»: False."""
        if os.environ.get("FLEET_SKIP_GLOBAL_CONF"):
            return True                 # that shell sources none of them
        conf = Path(self.conf_home())
        files = [conf / "hub-defaults.conf", conf / "hub-pool.env", BIN.parent / "fleet.conf",
                 conf / "fleet.settings", conf / "fleet.conf", conf / "secrets.env"]
        names = re.compile(r"(?<![A-Za-z0-9_${])(?:%s)(?![A-Za-z0-9_])" % "|".join(self.HERE_KNOBS))
        sourced = re.compile(r"(?m)(?:^|[;&|({]|\s)(?:\.|source)\s+\S")
        for path in files:
            try:
                if not path.exists():
                    continue
                text = path.read_text(encoding="utf-8", errors="surrogateescape")
            except OSError:
                return False
            text = re.sub(r"(?m)^[ \t]*#.*$", "", text.replace(self.HERE_INCLUDE, ""))   # a comment line sets nothing
            if names.search(text) or sourced.search(text):
                return False
        return True

    def bg_ok(self):
        """bg_quiet()'s ground: the pass's own fleet socket, from outside tmux."""
        return not os.environ.get("TMUX") and getattr(self.args, "socket_name", None) == self.args.session

    def bg_here(self, window, reap=False):
        """fleet_window_bg_busy <session> <window> 1 [<reap>] asked in this process:
        True busy · False not · None = ask the function. Its steps, in its order —
        the agent's probe (the adapter table's bg_probe); for `pid` the agent's pid
        under the pane (fleet_pane_claude_pid: fleet_pending_tool's live walk; none
        ⇒ not busy), the quick check (a Bash-tool shell whose parent is that pid;
        none ⇒ not busy), then fleet_worker_life.py busy's own function
        (child_busy: a list ⇒ busy, nothing or an error ⇒ not). A native probe
        with <reap> reads that command's output as well as its exit: never here —
        except the function's acknowledged park (@parked + @park_held, no
        @park_wake / @park_start, no agent pid under the pane), which is «not
        busy» before any native read."""
        import contextlib
        import io
        try:
            adapter = beside("fleet_agent_adapter")
            life = beside("fleet_worker_life")
            pending = beside("fleet_pending_tool")
            agents, _kids, owners, _pids = self.bg_view()
            agent, pane = agents[window]
            probe = adapter.ADAPTERS[agent if agent in adapter.ADAPTERS else "claude"]["bg_probe"]
        except (OSError, ValueError, KeyError, ImportError, subprocess.SubprocessError):
            return None
        if probe == "native":
            if reap:
                # The function's acknowledged-park rule: @parked + @park_held, no
                # wake or start in flight, and no agent pid under the pane ⇒ not
                # busy. Anything else is the native reap proof: the command's.
                try:
                    park = self.tm("display-message", "-p", "-t", window,
                                   "#{@parked}|#{@park_held}|#{@park_wake}|#{@park_start}")
                except (OSError, subprocess.SubprocessError):
                    return None
                f = park.split("|")
                if len(f) != 4 or not f[0] or not f[1] or f[2] or f[3] or not pane.isdigit():
                    return None
                try:
                    back = pending.Processes.collect(live=True).claude(pane)
                except pending.ERRORS:
                    back = None        # the function's lookup printed nothing: no agent
                except Exception:      # noqa: BLE001 — not an error that lookup names: its to answer
                    return None
                return None if back else False
            pid = 0
        elif probe == "pid":
            if not pane.isdigit():
                return None
            try:
                pid = pending.Processes.collect(live=True).claude(pane)
            except pending.ERRORS:
                pid = None             # the command printed nothing: no agent, not busy
            except Exception:      # noqa: BLE001 — not an error that command names: its to answer
                return None
            if not pid or str(pid) not in owners:
                return False
        else:
            return None
        said = io.StringIO()
        try:
            with contextlib.redirect_stdout(said), contextlib.redirect_stderr(said):
                return bool(life.child_busy(self.args.session, window, pid, reap=reap))
        except Exception:      # noqa: BLE001 — the command's own `except Exception`: exit 2, «not busy» here
            return False

    def tool_here(self, window):
        """fleet_window_tool_busy <session> <window> in this process: True · False ·
        None = ask the function (its process table cannot be read — the function
        answers «busy» then, and that is its to say)."""
        if os.environ.get("FLEET_TOOL_WAIT", "1") == "0":
            return False
        try:
            root = self.tm("display-message", "-p", "-t", window, "#{pane_pid}")
        except (OSError, subprocess.SubprocessError):
            root = ""
        if not re.fullmatch(r"[0-9]+", root):
            return False
        try:
            table = beside("fleet_ps").rows("pid,ppid,stat,command")
        except Exception:      # noqa: BLE001 — unreadable: the function's answer, not ours
            return None
        return self.tool_walk(table, root)

    TOOL_SCRIPT = re.compile(r"(?:^|/)fleet-mcp\.py$")
    TOOL_PYTHON = re.compile(r"(?:^|/)[Pp]ython[0-9.]*$")

    @classmethod
    def tool_walk(cls, table, root):
        """fleet_window_tool_busy's awk program, line for line: a fleet-mcp.py
        server (or the mod's one-shot `--call`; never --probe / --cred / --spec)
        under the pane pid <root> with a live child that is not its own `--probe`.
        Zombies are no process; 64 hops bound a cycle."""
        def words(text):           # awk's default fields: runs of blanks and tabs
            return [w for w in re.split(r"[ \t\n]+", text) if w]

        par, cmd, kids = {}, {}, {}
        for line in table.rstrip("\n").split("\n"):
            f = words(line)
            pid, ppid, st = (f + ["", "", ""])[:3]
            if "Z" in st:
                continue
            par[pid] = ppid
            cmd[pid] = " ".join(f[3:])
            kids.setdefault(ppid, []).append(pid)

        def under(p):
            n = 0
            while p != root and p in par and n < 64:
                n += 1
                p = par[p]
            return p == root

        def mcpw(w):
            if len(w) >= 1 and cls.TOOL_SCRIPT.search(w[0]):
                return 1
            if len(w) >= 2 and cls.TOOL_SCRIPT.search(w[1]) and cls.TOOL_PYTHON.search(w[0]):
                return 2
            return 0

        def server(c):
            w = words(c)
            s = mcpw(w)
            return bool(s) and not any(x in ("--probe", "--cred", "--spec") for x in w[s:])

        def probe(c):
            w = words(c)
            s = mcpw(w)
            return bool(s) and "--probe" in w[s:]

        for p, c in cmd.items():
            if p == root or not server(c) or not under(p):
                continue
            for k in kids.get(p, ()):
                if k == "" or k not in cmd or probe(cmd[k]):
                    continue
                return True
        return False

    def wait_here(self, window, socket_name):
        """fleet-reap-live.py's waiting(<window>, <socket>) — `bg`, `tool` or '' —
        from bg_here(reap) and tool_here(); None = its own shell. The session is
        read as that shell reads it (a view session's group is the fleet)."""
        if not socket_name or socket_name != self.args.session:
            return None
        try:
            sess = self.tm("display-message", "-p", "-t", window,
                           "#{?#{session_group},#{session_group},#{session_name}}")
        except (OSError, subprocess.SubprocessError):
            return None
        if sess != self.args.session:
            return None
        bg = self.bg_here(window, reap=True)
        if bg is None:
            return None
        if bg:
            return "bg"
        tool = self.tool_here(window)
        if tool is None:
            return None
        return "tool" if tool else ""

    def live_cmd(self, window):
        return ("python3", str(BIN / "fleet-reap-live.py"), window, "--socket-name", self.args.socket_name)

    def live_here(self, window):
        """`fleet-reap-live.py <window> --socket-name <socket>` → (exit, stdout),
        from its own live_reason() loaded in this process — its main()'s wrapping,
        to the letter: the young-agent age off FLEET_REAP_MIN_AGE, a read that
        fails ⇒ `unknown:liveness-probe`, anything else that would have ended the
        command on a traceback ⇒ exit 1 with nothing said. None = ask the command."""
        import contextlib
        import io
        try:
            mod = beside_file("fleet-reap-live.py", "fleet_reap_live_here")
        except ImportError:
            return None
        raw = os.environ.get("FLEET_REAP_MIN_AGE", str(mod.DEFAULT_MIN_AGE))
        minimum = int(raw) if re.fullmatch(r"\d+", raw) else mod.DEFAULT_MIN_AGE
        asked = mod.waiting

        def waiting(target, socket_name=None):
            got = self.wait_here(target, socket_name)
            return asked(target, socket_name) if got is None else got

        waived, said = [], io.StringIO()
        mod.waiting = waiting
        try:
            with contextlib.redirect_stdout(said), contextlib.redirect_stderr(said):
                try:
                    reason = mod.live_reason(window, minimum, self.args.socket_name, None, waived, None, False, False)
                except (OSError, ValueError, subprocess.SubprocessError):
                    reason = "unknown:liveness-probe"
        except Exception:      # noqa: BLE001 — the command's traceback: exit 1, nothing on stdout
            return 1, ""
        finally:
            mod.waiting = asked
        if reason:
            return 1, reason + "\n"
        if waived:
            return 0, "waived:" + ",".join(w if w in ("looping", "loop", "bg") else "young-agent:" + w
                                           for w in waived) + "\n"
        return 0, ""

    def live(self, window, timeout=15, cmd=None):
        """(exit, stdout) of the liveness gate for a look that is NOT the close's
        last one (final_live() is, and stays the command): in this process for a
        window's first look of the pass, else the command <cmd>. A timeout raises
        as the command's did."""
        cmd = cmd or self.live_cmd(window)
        if self.here():
            if self._live_asked is None:
                self._live_asked = set()
            if window not in self._live_asked:
                self._live_asked.add(window)
                with bounded(timeout, cmd):
                    got = self.live_here(window)
                if got is not None:
                    return got
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=timeout)
        return p.returncode, p.stdout

    LEASE_SAFE = re.compile(r"/[A-Za-z0-9._/-]*")

    @staticmethod
    def kernel_dir(path):
        """The kernel's own spelling of the directory <path> (what getcwd says
        inside it), or None where it will not say."""
        import fcntl
        fd = os.open(path, os.O_RDONLY)
        try:
            if hasattr(fcntl, "F_GETPATH"):
                return os.fsdecode(fcntl.fcntl(fd, fcntl.F_GETPATH, bytes(1024)).split(b"\0", 1)[0])
            link = "/proc/self/fd/%d" % fd
            return os.readlink(link) if os.path.islink(link) else None
        finally:
            os.close(fd)

    def lease_free(self, wt, make=True):
        """fleet_rotate_lease_held <wt> answers «no lease» for want of a lease
        file: True. Anything else — a file is there, a path this cannot spell the
        way the function's `cd … && pwd -P | tr` does (not an existing directory,
        a byte outside [A-Za-z0-9._/-]), a state dir that cannot be made — is
        None: the function is asked. The state dir is made as the function makes
        it (make=False only looks: retire_hold()'s «is the shell needed anyway?»)."""
        if not self.here() or not wt or not self.LEASE_SAFE.fullmatch(wt):
            return None
        if make:
            if self._lease_asked is None:
                self._lease_asked = set()
            if wt in self._lease_asked:
                return None                # a re-check (eligible() at a close): the function, as it was
            self._lease_asked.add(wt)
        one = wt[:-1] if wt.endswith("/") else wt
        try:
            if not one or not os.path.isdir(one) or not os.access(one, os.X_OK):
                return None
            phys = os.path.realpath(one)
            if not self.LEASE_SAFE.fullmatch(phys) or phys != self.kernel_dir(one):
                return None                # two spellings of one directory: the shell's own is asked
            state = self.conf_home() + "/rotating"
            if make:
                os.makedirs(state, exist_ok=True)
            return None if os.path.lexists(state + "/" + phys.replace("/", "_")) else True
        except OSError:
            return None

    # busy()'s question is `fleet_window_bg_busy <session> <window> 1` (fleet-lib.sh):
    # a bash that sources the whole library, a tmux, a python + ps for the agent's
    # pid, a python for the process table — some thirty processes to learn, almost
    # always, «no job». For an agent whose leftover work is asked by pid (the
    # adapter table's bg_probe), that function answers «busy» only when the process
    # table holds a Bash-tool shell (BG_MARK in its argv) whose PARENT is the
    # agent's pid — a descendant of the window's pane pid. So when ONE process
    # table (fleet_ps: the same machine snapshot the function's quick check reads)
    # shows no such shell anywhere under the pane, its answer is «no», and that is
    # all bg_quiet() ever says. Anything else — a marked shell under the pane, an
    # agent asked through its own inventory (native), an unknown pane pid, a table
    # or a tmux that cannot be read, a caller inside tmux — is the old call,
    # unchanged. It serves a window's FIRST busy() of a pass only: every re-check
    # at a close (close()'s recheck, stop_norepo) is a later call, so no window is
    # ever closed on this answer alone. The read is taken once a pass and again
    # once it is FLEET_REAP_BULK_MAX_AGE old. fleet-cleanup-idle-quiet-selftest.sh
    # A pins what the function reads; B holds this to the function itself.
    # The function's acknowledged-park rule (@parked · @park_held · @park_wake ·
    # @park_start) is taken only with its <reap> argument, for a native probe:
    # busy() asks without it and bg_quiet() answers no native agent, so that rule
    # cannot change an answer here (bg_here() mirrors it for the reap look).
    BG_MARK = "/shell-snapshots/snapshot-"

    def bg_quiet(self, window):
        if not self.quiet() or not self.bg_ok():
            return False
        if self._bg_asked is None:
            self._bg_asked = set()
        if window in self._bg_asked:
            return False
        self._bg_asked.add(window)
        try:
            fleet_agent_adapter = beside("fleet_agent_adapter")
            agents, kids, owners, pids = self.bg_view()
            agent, pane = agents[window]
            row = fleet_agent_adapter.ADAPTERS[agent if agent in fleet_agent_adapter.ADAPTERS else "claude"]
            if row["bg_probe"] != "pid" or not pane.isdigit() or pane not in pids:
                return False
        except (OSError, ValueError, KeyError, ImportError, subprocess.SubprocessError):
            return False
        todo, seen = [pane], set()
        while todo:
            pid = todo.pop()
            if pid in seen:
                continue
            seen.add(pid)
            if pid in owners:
                return False
            todo.extend(kids.get(pid, ()))
        return True

    def bg_view(self):
        """({window: (@cc_agent, pane pid)}, {pid: [children]}, {the parents of a
        Bash-tool shell}, {every pid}) — one tmux read and one process table."""
        if self._bg_view is not None and time.monotonic() - self._bg_at <= self.bulk_max_age():
            return self._bg_view
        rows = beside("fleet_ps").rows
        nonce = os.urandom(12).hex()
        out = self.tm("list-windows", "-t", self.args.session, "-F",
                      "\t".join([nonce, "#{window_id}", "#{@cc_agent}", "#{pane_pid}", nonce]))
        agents, twice = {}, set()
        for line in out.split("\n"):
            f = line.split("\t")
            if len(f) != 5 or f[0] != nonce or f[4] != nonce or not re.fullmatch(r"@\d+", f[1]):
                continue
            if f[1] in agents:
                twice.add(f[1])
            agents[f[1]] = (f[2], f[3])
        for window in twice:
            del agents[window]
        kids, owners, pids = {}, set(), set()
        for line in rows("pid,ppid,command").splitlines():
            f = line.split(None, 2)
            if len(f) < 2 or not f[0].isdigit() or not f[1].isdigit():
                raise ValueError("process table")
            pids.add(f[0])
            kids.setdefault(f[1], []).append(f[0])
            if len(f) == 3 and self.BG_MARK in f[2]:
                owners.add(f[1])
        self._bg_view, self._bg_at = (agents, kids, owners, pids), time.monotonic()
        return self._bg_view

    def held(self, window, snap, over):
        """Completion never overrides a real background job or pending loop.

        Keep the caller's `over` argument compatible; it is evidence about the
        result, not permission to terminate work (C6 / T965).
        """
        if not self.busy(window, snap):
            return False
        self.why = "bg"
        self.say(window, "skip:bg-job")
        return True

    # A countdown is confirmed every tick (fleet_reap_notice.notice: it expires
    # without one), and each confirmation was eight `display-message` and four
    # `set-option` — twelve tmux processes a counting window a pass. notice() is
    # called as it was, on a tmux that answers its eight reads from ONE read of
    # that window and sends its writes as ONE command sequence: the same values
    # (a value carrying a TAB or a newline, or a read tmux refuses, is read the
    # old way), the same options written in the same order, an error raised where
    # the first failing write would have raised.
    NOTICE_READS = ("@claude_state", "@agent_status", "@claude_needs", "@claude_state_ts",
                    "@reap_key", "@reap_due", "@reap_seen", "@reap_state_ts")

    def notice(self, window, key, deadline, now=None, dry=False, tick=60):
        if not self.quiet():
            return notice(self.tm, window, key, deadline, now, dry, tick=tick)
        nonce = os.urandom(12).hex()
        have, queue = {}, []
        try:
            out = self.tm("display-message", "-p", "-t", window,
                          "\t".join([nonce] + ["#{" + n + "}" for n in self.NOTICE_READS] + [nonce]))
            f = out.split("\t")
            if len(f) == len(self.NOTICE_READS) + 2 and f[0] == nonce and f[-1] == nonce and "\n" not in out:
                have = dict(zip(self.NOTICE_READS, f[1:-1]))
        except (OSError, subprocess.SubprocessError):
            have = {}

        def flush():
            if not queue:
                return
            args = []
            for one in queue:
                args += (";",) + one if args else one
            del queue[:]
            self.tm(*args)

        def tm(*args):
            if (len(args) == 5 and args[:4] == ("display-message", "-p", "-t", window)
                    and args[4][:2] == "#{" and args[4][-1:] == "}" and args[4][2:-1] in have and not queue):
                return have[args[4][2:-1]]
            if (args[:1] == ("set-option",) and "-t" in args and args[args.index("-t") + 1:][:1] == (window,)
                    and not any(a == ";" or a.endswith(";") for a in args)):
                have.clear()             # written: nothing read before it answers again
                queue.append(args)
                return ""
            flush()
            return self.tm(*args)

        try:
            due = notice(tm, window, key, deadline, now, dry, tick=tick)
        except BaseException:
            flush()                      # notice() cleared a countdown, then raised
            raise
        flush()
        return due

    def retire_hold(self, wt):
        """no_pr()'s one shell — fleet_worktree_retire_metadata <wt>'s refusal, else
        `held` under a rotation lease, else '' — where both halves can be answered
        here: the function's own git read and its two file tests, then lease_free().
        None = ask the shell (a lease file exists, or a path lease_free() leaves)."""
        if not self.here() or not self.lease_free(wt, make=False):
            return None                    # the shell is needed for the lease: all of it is the shell's
        try:
            p = subprocess.run(["git", "-C", wt, "rev-parse", "--absolute-git-dir"], stdin=subprocess.DEVNULL,
                               stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=15)
            metadata = os.fsdecode(p.stdout).rstrip("\n")
        except (OSError, ValueError, subprocess.SubprocessError):
            return None
        if p.returncode != 0 or not metadata:
            return "error:not-a-worktree"
        if "\n" in metadata:
            return None
        if os.path.lexists(metadata + "/CLAUDE_BASE"):
            return "error:native-owned"
        if os.path.lexists(metadata + "/locked"):
            return "error:locked"
        return "" if self.lease_free(wt) else None

    def deadline(self, snap, pol):
        """When this window's own policy lets it go (issue #1902)."""
        kind, val = pol
        stamp = max(int(snap["@claude_state_ts"]), int(snap.get("work_at") or 0))
        if kind in ("done", "idle"):
            return stamp + val
        if kind == "loop-end":
            return stamp + fleet_reap_policy.LOOP_END_GRACE
        return val  # at

    def transition(self, wt):
        """Take the worktree's transition lock (fleet_transition_lock_take's
        mkdir, claude-fleet T569): a reopen (fleet-migrate.sh holds it from its
        pick to its new window) and this close never run at once — T477's old
        window was closed here mid-reopen, and the window the reopen then opened
        was nobody's. The lock dir on success (drop with untransition), None
        when another transition owns it."""
        if not wt:
            return ""
        try:
            base = run("bash", "-c", '. "$1/fleet-lib.sh"; fleet_rotate_lease_file "$2"',
                       "idle-lock", str(BIN), wt)
        except (OSError, subprocess.SubprocessError):
            return ""
        if not base:
            return ""
        lock = Path(base + ".transfer-lock")
        try:
            lock.mkdir()
        except FileExistsError:
            return None
        except OSError:
            return ""
        (lock / "pid").write_text("%d\n" % os.getpid())
        return str(lock)

    @staticmethod
    def untransition(lock):
        if not lock:
            return
        try:
            if (Path(lock) / "pid").read_text().strip() == str(os.getpid()) and not (Path(lock) / "request").exists():
                (Path(lock) / "pid").unlink()
                Path(lock).rmdir()
        except OSError:
            pass

    def close(self, window, snap, recheck, why="reaped", end=True):
        """The one kill-window of a worktree session: under its transition lock,
        never while a reopen marks it (@migrating), and only once <recheck>()
        still holds — rc False when any of them says no (nothing closed). <why> is
        its ID's close reason (`parked` for a park, E101); end=False (a cold park)
        retires the window but leaves its ID open, as a move does."""
        if not getattr(self, "_closing_identity", False):
            import fleet_session_gate
            fid = snap.get("@fleet_id", "")
            if not FID_RE.fullmatch(fid):
                self.why = "no-identity"
                return False
            with fleet_session_gate.lock(fid):
                current = self.snapshot(window)
                if (self.automatic_close_held(current) or self.moved(window, snap) or current.get("@reap_work_pending")
                        or (snap.get("@parked") and not current.get("@park_held"))
                        or current.get("@park_wake") or current.get("@park_start")
                        or fleet_session_gate.close_hold(fid)):
                    self.why = "live"
                    return False
                self._closing_identity = True
                try:
                    return self.close(window, snap, recheck, why, end)
                finally:
                    self._closing_identity = False
        if snap["@migrating"]:
            self.why = "moving"
            self.say(window, "skip:migrating", snap["@migrating"])
            return False
        lock = self.transition(snap["@worktree"])
        if lock is None:
            self.say(window, "skip:transition")
            return False
        try:
            if (fleet_reap_policy.report_hold(snap.get("@fleet_id", ""))
                    or self.moved(window, snap) or not recheck() or not self.final_live(window)
                    or self.moved(window, snap) or self.automatic_close_held(self.snapshot(window))):
                return False
            other = self.shared(window, snap["@fleet_id"])
            if other:
                self.say(window, "id-shared", other.split("\t")[-1])
            else:
                self.retire(window)
            self.tm("kill-window", "-t", window)
            if not other and end:
                self.end_id(snap["@fleet_id"], why)
            return True
        finally:
            self.untransition(lock)

    def final_live(self, window):
        """Re-read native input/jobs at the close boundary, while ID is locked."""
        try:
            run("python3", str(BIN / "fleet-reap-live.py"), window,
                "--socket-name", self.args.socket_name or "", "--automatic")
            return True
        except subprocess.CalledProcessError as exc:
            self.why = "live"
            self.say(window, "skip:live", (exc.output or "").strip())
            return False
        except (OSError, subprocess.SubprocessError):
            self.why = "live"
            return False

    def eligible(self, window, snap, task=False):
        pol = self.policy(snap)
        # A task session's `merged` is this pass's (issue #4897): the record
        # closed is what task_session() checked; every gate below still applies.
        if task:
            pass
        elif pol is not None:
            # An explicit policy decides which windows this pass may close: done /
            # loop-end / at, an issue session as well as a scratch. keep and merged
            # are never this pass's (merged is fleet-cleanup.sh's). Every gate
            # below still applies.
            if pol[0] not in ("done", "idle", "loop-end", "at"):
                if pol[0] == "keep":
                    self.why = "keep"
                return False
        elif snap["@raw"] != "1" or snap["@issue"]:
            return False
        # An exited session on its recovery page (issue #1784) is as idle as a
        # finished turn: the same grace, the same resumable record — and so is a
        # window with no agent at all (the wrapper gone, the pane dead:
        # fleet_window_has_agent, issue #2404).
        if ((self.finished(snap) not in ("done", "exited")
                    and snap["@wrap_gone"] != "1" and snap["pane_dead"] != "1")
                or snap["window_name"] in ("dash", "plan", "backlog", "home")):
            return False
        # A no-repo session is never closed automatically (issue #791), and in a
        # multi-repo fleet (--window-repo) a pass only closes its OWN repo's windows.
        if snap["@norepo"] == "1":
            return False
        if self.args.window_repo and norm_repo(snap["@repo"]) != norm_repo(self.args.repo):
            return False
        # An issue session with a policy: only this repo's (a one-repo fleet's
        # issue windows carry no @repo, the conf's repo is theirs).
        if pol is not None and snap["@repo"] and norm_repo(snap["@repo"]) != norm_repo(self.args.repo):
            return False
        stamp = snap["@claude_state_ts"]
        if not stamp.isdigit() or not 0 < int(stamp) <= self.now:
            return False
        transfer = snap["@agent_transfer_until"]
        if transfer and (not transfer.isdigit() or int(transfer) > self.now):
            self.why = "moving"
            return False
        manifest = snap["@handoff_manifest"]
        if manifest:
            loop = Path(manifest).parent / "loop/state.json"
            if loop.exists() and json.loads(loop.read_text()).get("status") not in ("stopped", "complete", "cancelled"):
                return False
        wt = snap["@worktree"]
        if not wt or Path(wt).resolve() == Path(self.args.main).resolve():
            return False
        if Path.cwd() == Path(wt).resolve() or Path(wt).resolve() in Path.cwd().parents:
            return False
        if os.environ.get("TMUX_PANE") and os.environ.get("TMUX"):
            if self.tm("display-message", "-p", "-t", os.environ["TMUX_PANE"], "#{window_id}") == window:
                return False
        # Require an actual linked checkout registered to this repo, not a cwd
        # guess or a path from another fleet. Keep all of its bytes on disposal.
        records = run("git", "-C", self.args.main, "worktree", "list", "--porcelain").split("\n\n")
        if not any("worktree " + wt in record.splitlines() for record in records):
            return False
        # A task session whose work is over (its record closed / its ID's final
        # result — task=True) is closed even with UNTRACKED files only (T859): the
        # close keeps the worktree byte for byte, and what an agent leaves there is
        # tool output (.playwright-mcp/, screenshots, a page draft) — it held seven
        # finished windows open for days. A tracked change still keeps it.
        status = run("git", "-C", wt, "status", "--porcelain")
        if status and not (task and all(l.startswith("?? ") for l in status.splitlines())):
            self.why = "dirty"
            return False
        # Reuse the transfer lease's PID/TTL semantics rather than only trusting
        # window metadata during a migration gap.
        held = "" if self.lease_free(wt) else run(
            "bash", "-c", '. "$1/fleet-lib.sh"; if fleet_rotate_lease_held "$2"; then echo held; fi',
            "idle-reap", str(BIN), wt)
        if held:
            self.why = "moving"
            return False
        rc, said = self.live(window)
        if rc != 0:
            self.why = "live"      # someone looks at it, or a draft in its box
            raise subprocess.CalledProcessError(rc, self.live_cmd(window), output=said, stderr="")
        return True

    def test_session(self, window, snap):
        """A no-repo session the TEST identity's client placed (issue #2505,
        @test_identity): a placement check, never anyone's work — so, unlike every
        other no-repo session (#791), its own policy closes it (done:10m unless it
        asked for another). Its clock is its last turn, or its birth when it never
        took one; working / asking / holding a job is never closed. No
        worktree, so nothing to record: stopped the graceful way, by identity
        (fleet-worker-stop.sh fid:, as dash-reap.sh's no-repo row)."""
        pol = self.policy(snap)
        if pol is None or pol[0] not in ("done", "idle", "at"):
            return False
        if (snap["@claude_state"] not in ("", "done", "exited", "idle")
                and snap["@wrap_gone"] != "1" and snap["pane_dead"] != "1"):
            return False
        stamp = snap["@claude_state_ts"] if snap["@claude_state_ts"].isdigit() else snap["@born"]
        if stamp.isdigit():
            stamp = str(max(int(stamp), int(snap.get("work_at") or 0)))
        if pol[0] in ("done", "idle") and (not stamp.isdigit() or int(stamp) + pol[1] > self.now):
            return False
        if pol[0] == "at" and pol[1] > self.now:
            return False
        fid = snap["@fleet_id"]
        if not re.fullmatch(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", fid or ""):
            return False
        if self.busy(window, snap):
            return False
        if self.args.dry_run:
            print("would-reap-test:" + window)
            return False
        if self.moved(window, snap):
            return False
        out = self.stop_norepo(window, snap)
        print("reaped-test:" + window + " policy=" + snap["@reap_policy"] + " " + (out or "no answer"))
        return out.startswith("stopped:")

    def norepo(self, window, snap):
        """No-repo sessions use their explicit policy without ancestry rules.
        Legacy done waits for exit; idle/loop-end/at accept a finished turn.
        Explicit probes retain their test policy. UI panels never enter this road.
        """
        pol = self.policy(snap)
        probe = self.origin(snap) == "probe"
        if probe and not self.work_over(snap):
            self.why = "unreported"
            return False
        kinds = ("done", "idle", "loop-end", "at")
        ended = (("done", "exited") if probe or (pol and pol[0] != "done") else ("exited",))
        if (pol is None or pol[0] not in kinds
                or snap["@fleet_role"] not in ("", "worker")
                or snap["window_name"] in ("dash", "plan", "backlog", "home")
                or (snap["@claude_state"] not in ended
                    and not (probe and (snap["@wrap_gone"] == "1" or snap["pane_dead"] == "1")))):
            if not self.args.dry_run and self.reap_key(window).startswith("idle:"):
                clear(self.tm, window)
            return False
        stamp = snap["@claude_state_ts"]
        if not stamp.isdigit() or not 0 < int(stamp) <= self.now:
            return False
        transfer = snap["@agent_transfer_until"]
        if transfer and (not transfer.isdigit() or int(transfer) > self.now):
            return False
        if os.environ.get("TMUX_PANE") and os.environ.get("TMUX"):
            if self.tm("display-message", "-p", "-t", os.environ["TMUX_PANE"], "#{window_id}") == window:
                return False
        if self.busy(window, snap):
            return False
        due = self.notice(window, "idle:norepo", self.deadline(snap, pol),
                     self.now, self.args.dry_run)
        if due > self.now:
            return False
        print("reap-due:%s policy=%s" % (window, snap["@reap_policy"]), file=__import__("sys").stderr)
        if self.args.dry_run:
            print("would-reap-idle:" + window)
            return False
        if self.moved(window, snap):
            return False  # it came back (resumed, renamed, re-stamped) since the read
        fid = snap["@fleet_id"]
        if not re.fullmatch(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", fid or ""):
            return False
        # stopped the graceful way, by identity — test_session's road (#2505)
        out = self.stop_norepo(window, snap)
        print("reaped-idle:" + window + " policy=" + snap["@reap_policy"] + " norepo " + (out or "no answer"))
        return out.startswith("stopped:")

    def empty(self, window, snap):
        """A no-repo session nobody ever typed into (issue #4000): opened with no
        words (⌘N, a plain `fleet` whose last session was gone — dash-raw-session.sh
        stamps @prompt_track) and never a turn since (no @prompted, set-claude-state.sh's
        `working`). Its `done` policy's grace counted from its birth or its last state
        stamp, whichever is later; never while working or asking, while a client
        looks at it, with a draft in its input box or a job running. Nothing in it to
        keep, so no history row — stopped by identity, test_session's road."""
        pol = self.policy(snap)
        if (pol is None or pol[0] not in ("done", "idle")
                or snap["@fleet_role"] not in ("", "worker")
                or snap["window_name"] in ("dash", "plan", "backlog", "home")
                or (snap["@claude_state"] not in ("", "done", "idle", "exited")
                    and snap["@wrap_gone"] != "1" and snap["pane_dead"] != "1")):
            return False
        stamps = [int(v) for v in (snap["@born"], snap["@claude_state_ts"], snap.get("work_at", "")) if v.isdigit()]
        # an `idle:2h` never typed into goes on the old 15 minutes (T694)
        grace = min(pol[1], fleet_reap_policy.DONE_DEFAULT) if pol[0] == "idle" else pol[1]
        if not stamps or max(stamps) + grace > self.now:
            return False
        fid = snap["@fleet_id"]
        if not re.fullmatch(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", fid or ""):
            return False
        if os.environ.get("TMUX_PANE") and os.environ.get("TMUX"):
            if self.tm("display-message", "-p", "-t", os.environ["TMUX_PANE"], "#{window_id}") == window:
                return False
        try:
            shown = self.tm("list-clients", "-F", "#{window_id}").split()
        except (OSError, subprocess.SubprocessError):
            return False
        if window in shown:
            return False                      # someone is looking at it right now
        if snap["@wrap_gone"] != "1" and snap["pane_dead"] != "1":
            try:
                box = json.loads(subprocess.run(
                    ["python3", str(BIN / "fleet-input.py"), "--socket", self.args.socket_name or "",
                     "--pane", window], capture_output=True, text=True, timeout=15).stdout or "{}")
            except (ValueError, OSError, subprocess.SubprocessError):
                box = {}
            if box.get("state") != "empty":
                return False                  # a draft (or it cannot be read): someone typed
        if self.busy(window, snap):
            return False
        print("reap-due:%s policy=%s empty" % (window, snap["@reap_policy"]), file=__import__("sys").stderr)
        if self.args.dry_run:
            print("would-reap-empty:" + window)
            return False
        if self.moved(window, snap):
            return False
        out = self.stop_norepo(window, snap)
        print("reaped-empty:" + window + " policy=" + snap["@reap_policy"] + " " + (out or "no answer"))
        return out.startswith("stopped:")

    def stop_norepo(self, window, snap):
        """The existing graceful stop, ordered with message admission by ID."""
        import fleet_session_gate
        fid = snap.get("@fleet_id", "")
        if not FID_RE.fullmatch(fid):
            return ""
        with fleet_session_gate.lock(fid):
            if (self.automatic_close_held(self.snapshot(window)) or snap.get("@reap_work_pending") or fleet_session_gate.close_hold(fid) or self.moved(window, snap)
                    or self.busy(window, snap)):
                return ""
            pol = self.policy(snap)
            if pol and pol[0] in ("done", "merged", "loop-end") and fleet_reap_policy.completion_hold(fid, snap.get("@task", "")):
                return ""
            if (not self.final_live(window) or self.moved(window, snap)
                    or self.automatic_close_held(self.snapshot(window))):
                return ""
            self.retire(window)
            return subprocess.run(["bash", str(BIN / "fleet-worker-stop.sh"), self.args.session, "fid:" + fid],
                                  env=dict(os.environ, FLEET_SESSION=self.args.session), stdin=subprocess.DEVNULL,
                                  capture_output=True, text=True, timeout=120).stdout.strip()

    def completed_session(self, window, snap):
        """Honor an existing legacy merged policy without role privileges.

        Controlled sessions cannot reach this archive path. A missing historical
        result neither marks an unanswered question nor starts a closing timer.
        """
        if snap["@issue"] or self.task_ref(snap) or not FID_RE.fullmatch(snap["@fleet_id"] or ""):
            return None
        pol = self.policy(snap)
        if pol is None or pol[0] != "merged":
            return None
        norepo = snap["@norepo"] == "1"
        if not norepo and (snap["@raw"] != "1" or self.theirs(snap)):
            return None
        if (snap["@fleet_role"] in ("home", "panel")
                or snap["window_name"] in ("dash", "plan", "backlog", "home")):
            return None
        finished = (self.finished(snap) in ("done", "exited")
                    or snap["@wrap_gone"] == "1" or snap["pane_dead"] == "1")
        over = finished and self.work_over(snap)
        if not over:
            return None
        stamp = snap["@claude_state_ts"]
        if not stamp.isdigit() or not 0 < int(stamp) <= self.now:
            return False
        stamp = str(max(int(stamp), int(snap.get("work_at") or 0)))
        transfer = snap["@agent_transfer_until"]
        if transfer and (not transfer.isdigit() or int(transfer) > self.now):
            return False
        if os.environ.get("TMUX_PANE") and os.environ.get("TMUX"):
            if self.tm("display-message", "-p", "-t", os.environ["TMUX_PANE"], "#{window_id}") == window:
                return False
        held = lambda: self.held(window, snap, over)
        if held():
            return False
        grace = self.args.grace if self.args.grace is not None else (pol[1] or merged_grace_default())
        deadline, why = int(stamp) + grace, "over"
        summary = "Automatically closed by its merged policy; its work is over"
        due = self.notice(window, why + ":" + snap["@fleet_id"][:8], deadline, self.now,
                     self.args.dry_run, tick=max(1, min(deadline - int(stamp), 60)))
        if due > self.now:
            self.why = "timer:%d" % due
            return False
        print("reap-due:%s policy=%s %s" % (window, snap["@reap_policy"] or "merged", why),
              file=__import__("sys").stderr)
        if self.args.dry_run:
            print("would-reap-%s:%s" % (why, window))
            return False
        if norepo:
            if self.moved(window, snap):
                return False
            out = self.stop_norepo(window, snap)
            print("reaped-%s:%s norepo %s" % (why, window, out or "no answer"))
            return out.startswith("stopped:")
        wt = snap["@worktree"]
        key = re.search(r"(?:^|-)(scratch)-(\d+)$", Path(wt).name) if wt else None
        if not key or not self.eligible(window, snap, task=True):
            return False
        key = key[1] + "-" + key[2]
        run("bash", str(BIN / "fleet-history.sh"), "record-closed", "--repo", self.args.repo,
            "--session", self.args.session, "--key", key, "--worktree", wt, "--win", window,
            "--title", snap["window_name"], "--summary", summary)
        if not self.reopens(window, key, wt):
            return False
        if not self.close(window, snap, lambda: not held()):
            return False
        print("reaped-%s:%s %s" % (why, window, key))
        return True

    def candidate(self, window):
        """One window's pass — and, whatever the road decided, why it is still open
        (E101): @reap_why, one code the node's inventory carries (`reapwhy=`) and the
        hub turns into the list card's 「为什么还没收」 line. Written when it changes,
        cleared when there is none (a working window says none); a closed window
        has no window left to carry it."""
        self.why = ""
        snap = self.first_snapshot(window)
        if getattr(self.args, "skip_norepo", False) and snap["@norepo"] == "1":
            # A no-repo session is no repo's: every per-repo pass of a tick used to
            # judge it again (once a hosted repo). The tick's first pass that ran
            # did; this later one leaves it (fleet-cleanup-idle.sh passes the flag).
            return False
        # Retire the old missing-result mark; it no longer denotes a question or
        # grants permission to close. Do not rewrite any chosen retention policy.
        if snap.get("@reap_unreported") and not self.args.dry_run and not self.theirs(snap):
            self.tm("set-option", "-wu", "-t", window, "@reap_unreported")
            snap["@reap_unreported"] = ""
        closed = False
        try:
            closed = self.road(window, snap)
            return closed
        finally:
            if closed:
                self.drop_scan()     # the pass acted: every later window is read fresh
                self.why_later("own", window)
            if not closed:
                self.stamp_why(window, snap)

    # The parking pass and a window's own repo pass each stamp @reap_why, and they
    # disagree about most windows (the parking pass knows «waiting to park», the
    # repo pass «keep», «timer», «dirty», or nothing): every tick one wrote its
    # answer and the other wrote it back — two tmux a window a minute, for a note
    # whose value after the tick is the repo pass's either way. The tick now hands
    # its passes one file (FLEET_REAP_WHY_FILE, fleet-cleanup-idle.sh): the parking
    # pass writes what it WOULD stamp there, a repo pass names every window it
    # stamps (or closed), and the tick applies the parking pass's note to the
    # windows no repo pass named — the value each window is left with is the one it
    # was left with before. No file (a --now watcher, FLEET_REAP_QUIET=0) = stamped
    # at once, as it was.
    #
    # The same file carries one more word, `full`: this repo pass looked at every
    # window as a whole pass — it did not stop at its --limit, and it was not cut
    # down to parking only (no idle grace, a main checkout that is not a git
    # directory). Only after such a pass does the tick skip a repo without a
    # window and tell later passes to leave the no-repo sessions; until one has
    # run, every pass is started the way it always was. (Said in a dry tick too:
    # it is the tick's own bookkeeping, emptied when the tick ends.)
    def why_later(self, kind, window, why=""):
        """Append one line for the tick; False = no file, the caller stamps itself."""
        later = os.environ.get("FLEET_REAP_WHY_FILE", "") if self.quiet() else ""
        if not later or self.args.only or (self.args.dry_run and kind != "full"):
            return False
        if kind in ("set", "unset") and not getattr(self.args, "park_only", False):
            return False
        if kind in ("own", "full") and not getattr(self.args, "skip_park", False):
            return False
        try:
            with open(later, "a", encoding="utf-8") as fh:
                fh.write("%s\t%s\t%s\n" % (kind, window, why))
        except OSError:
            return False
        return True

    def stamp_why(self, window, snap):
        if self.args.dry_run or self.theirs(snap):
            return
        self.why_later("own", window)
        # A held park may retain `needs` so its unanswered question stays visible.
        # Its retention reason still belongs on the parked row.
        fin = (self.finished(snap) in ("done", "exited") or snap["@wrap_gone"] == "1" or snap["pane_dead"] == "1"
               or bool(snap.get("@parked") and snap.get("@park_held")))
        why = self.why if fin and re.fullmatch(r"[a-z-]{1,16}(?::\d{1,11})?", self.why or "") else ""
        if why == snap.get("@reap_why", ""):
            return
        if self.why_later("set" if why else "unset", window, why):
            return
        try:
            if why:
                self.tm("set-option", "-w", "-t", window, "@reap_why", why)
            else:
                self.tm("set-option", "-wu", "-t", window, "@reap_why")
        except (OSError, subprocess.SubprocessError):
            pass

    def error_stop(self, window, snap):
        """A session its agent's error stopped (E101): @claude_state exited with a
        7501 `error` report — FQBW's 502 sat 16 hours in 已结束. Never closed by a
        reaper: it waits for the wrapper's one automatic retry of a temporary error
        (fleet-session-wrap.sh @auto_resume_at), else for its person. None = not one."""
        if snap["@claude_state"] != "exited" or snap["@wrap_gone"] == "1" or snap["pane_dead"] == "1":
            return None
        try:
            rec = json.loads(snap["@agent_status"]) if snap["@agent_status"] else None
        except ValueError:
            rec = None
        if not isinstance(rec, dict) or rec.get("state") != "error":
            return None
        at = snap.get("@auto_resume_at", "")
        if at.isdigit():
            self.why = "error-retry:%s" % at
        elif snap.get("@auto_resumed") == "1":
            self.why = "error-retried"
        else:
            self.why = "error"
        self.say(window, "skip:error-stop", self.why)
        return False

    def id_status(self, fid):
        """fleet_id.py status of the window's ID ({} unreadable)."""
        if not FID_RE.fullmatch(fid or ""):
            return {}
        got = self.id_status_here(fid)
        if got is not None:
            return got
        env = dict(os.environ)
        env.pop("FLEET_ID_LIVE", None)
        try:
            out = subprocess.run(["python3", str(BIN / "fleet_id.py"), "status", fid], env=env,
                                 capture_output=True, text=True, timeout=15).stdout
            got = json.loads(out or "{}")
        except (OSError, ValueError, subprocess.SubprocessError):
            return {}
        return got if isinstance(got, dict) else {}

    def is_waiting(self, snap):
        try:
            status = json.loads(snap.get('@agent_status') or '{}')
        except ValueError:
            status = {}
        if (isinstance(status, dict) and status.get('state') == 'blocked'):
            return True
        if (snap.get("@claude_state") in ("needs", "blocked", "asking")
                or snap.get("@claude_needs") in ("blocked", "ask", "question", "perm", "permission")
                or (snap.get("@parked") and snap.get("@park_waiting") == "1")):
            return True
        task = snap.get("@task", "")
        rc, asked, _ = self.record(task) if task else (3, False, False)
        if rc != 0 and asked:
            return True
        st = self.id_status(snap.get("@fleet_id", ""))
        if st.get("state") in ("done", "failed"):
            return False
        result = st.get("result") or {}
        return rc != 0 and isinstance(result, dict) and result.get("state") in WAIT_RESULTS

    def waiting(self, window, snap):
        """E101 no longer closes a window to park it. Legacy wrappers wait for
        a safe reopen; new wrappers use the same HHV0 park as every origin."""
        if self.finished(snap) != "done" or self.theirs(snap) or not self.is_waiting(snap):
            return None
        pol = self.policy(snap)
        if pol and pol[0] == "keep":
            self.why = "keep"
            return False
        if snap.get("@reap_unreported") and not self.args.dry_run:
            self.tm("set-option", "-wu", "-t", window, "@reap_unreported")
        self.why = "waiting"
        self.say(window, "skip:waiting", "old-wrapper" if not snap.get("@park_wrap_ver") else "park-gate")
        return False

    @staticmethod
    def dead_park(snap):
        """@parked stamped, never held, and the agent reported after the stamp —
        fleet_session_gate.stale_park's test, read off the snapshot first."""
        stamp = snap.get("@parked", "")
        if (not stamp.isdigit() or snap.get("@park_held") or snap.get("@park_start") or snap.get("@park_wake")
                or not FID_RE.fullmatch(snap.get("@fleet_id", ""))):
            return False
        try:
            st = json.loads(snap.get("@agent_status") or "{}")
        except ValueError:
            return False
        ts = st.get("ts") if isinstance(st, dict) else None
        return (st.get("state") in ("working", "blocked", "done", "idle")
                and isinstance(ts, (int, float)) and ts > int(stamp))

    def parked(self, window, snap):
        """Retire only acknowledged, inactive parks, under the wake lock. History
        and resume verification precede the close; data/worktree stays in place."""
        if not snap.get("@parked"):
            return None
        self.why = "parked"
        if self.automatic_close_held(snap):
            return False
        if self.dead_park(snap) and not self.args.dry_run:
            # a park that died half-way (task PMGT): the gate rolls it back,
            # under the fid lock, after the same check
            command = os.environ.get("FLEET_SESSION_GATE_CMD")
            try:
                run(*(command.split() if command else ["python3", str(BIN / "fleet_session_gate.py")]),
                    "heal", "--fid", snap["@fleet_id"])
            except (subprocess.SubprocessError, OSError):
                pass
        if not snap.get("@park_held") or not snap.get("@park_wrap_ver") or self.theirs(snap):
            return False
        if snap.get("@fleet_id", "") in self.cold_due():
            return self.cool(window, snap)
        due = fleet_reap_policy.parked_deadline(snap)
        if due is None:
            pol = self.policy(snap)
            if not fleet_reap_policy.uses_park_retention(snap) and (not pol or pol[0] != "keep"):
                return None
            self.why = "keep"
            return False
        self.why = "timer:%d" % due
        if self.now < due or getattr(self, "_park_only", False):
            return False
        if self.park_live(window, snap):
            return False
        wt = snap.get("@worktree", "")
        m = re.search(r"(?:^|-)(scratch|issue)-(\d+)$", Path(wt).name) if wt else None
        if not m or not self.args.repo or not Path(wt).is_dir() or Path(wt).resolve() == Path(self.args.main).resolve():
            self.why = "no-history"
            return False
        key = m[1] + "-" + m[2]
        if self.args.dry_run:
            print("would-reap-parked:" + window)
            return False
        run("bash", str(BIN / "fleet-history.sh"), "record-closed", "--repo", self.args.repo,
            "--session", self.args.session, "--key", key, "--worktree", wt, "--win", window,
            "--title", snap["window_name"], "--summary", "Reaped after parked retention; conversation and worktree kept")
        if not self.reopens(window, key, wt):
            self.why = "no-history"
            return False
        if not self.close(window, snap, lambda: not self.busy(window, snap)):
            return False
        print("reaped-parked:%s %s" % (window, key))
        return True

    def park_live(self, window, snap):
        """A parked window something still holds — words waiting, a wake on its
        way, a move, work, a queued sentence, a person looking — is never closed."""
        import fleet_session_gate
        fid = snap.get("@fleet_id", "")
        if not FID_RE.fullmatch(fid):
            return True
        draft = fleet_session_gate.fid_dir(fid) / "park-input.txt"
        if (draft.exists() and draft.stat().st_size) or (self.moved(window, snap) or snap.get("@park_wake") or snap.get("@park_start")
                or snap.get("@migrating") or self.busy(window, snap)
                or any(r.get("state") in ("queued", "trying", "native", "waking")
                       for r in fleet_session_gate.records(fid))):
            self.why = "live"
            return True
        clients = self.tm("list-clients", "-F", "#{client_control_mode}\t#{window_id}")
        if any(line.split("\t") == ["0", window] for line in clients.splitlines()):
            self.why = "live"
            return True
        return False

    def cold_due(self):
        """The fids of this fleet's held parks to cool this pass (FLEET_PARK_COLD=1):
        all but the FLEET_PARK_WARM newest, parked past FLEET_PARK_COLD_AFTER."""
        if getattr(self, "_cold", None) is None:
            import fleet_park_cold
            self._cold = set()
            if fleet_park_cold.enabled():
                rows = self.tm("list-windows", "-t", self.args.session, "-F",
                               "#{@fleet_id}\t#{@parked}\t#{@park_held}\t#{@park_since}")
                parks = []
                for line in sorted(set(rows.splitlines())):
                    f = line.split("\t")
                    if len(f) == 4 and f[1] and f[2]:
                        since = f[3] if f[3].isdigit() else f[1]
                        parks.append((f[0], int(since) if since.isdigit() else 0))
                self._cold = set(fleet_park_cold.due(parks, self.now))
        return self._cold

    def cool(self, window, snap):
        """Cold park: the window and its processes go, the ID and conversation stay
        (no `closed`); cold.json is written first and taken back on any refusal."""
        import fleet_park_cold
        import fleet_session_gate
        self.why = "cold"
        if self.park_live(window, snap):
            return False
        fid = snap["@fleet_id"]
        if (fleet_session_gate.conf_dir() / "wake" / (fid + ".json")).exists():
            # a park holding a timer contract stays warm: its tick needs the window
            # (fleet_park_wake.py tick) — step 2 hands timers to the cold record
            self.why = "timer"
            return False
        wt = snap.get("@worktree", "")
        if wt and not Path(wt).is_dir():
            # its reopen would refuse (fleet-id: «Recorded worktree is gone»): the
            # wake answers no_session and the conversation is lost — keep it warm
            self.why = "no-worktree"
            return False
        if self.args.dry_run:
            print("would-cool-parked:" + window)
            return False
        import fleet_agent_adapter
        agent = (fleet_session_gate.window(fid) or {}).get("agent") or "claude"
        try:
            sid = option(self.tm, window, fleet_agent_adapter.get(agent, "sid_window"))
        except KeyError:
            sid = ""
        try:
            fleet_park_cold.write(fid, dict(session=self.args.session, agent=agent, sid=sid or "",
                                            name=snap.get("window_name", ""), worktree=snap.get("@worktree", ""),
                                            name_manual=option(self.tm, window, "@name_manual"),
                                            task_line=option(self.tm, window, "@task_line"),
                                            since=snap.get("@park_since", ""),
                                            # what the node's inventory lists it by while it has no
                                            # window (PV5W): its key, birth, task and who opened it
                                            repo=snap.get("@repo", ""), issue=snap.get("@issue", ""),
                                            raw=snap.get("@raw", ""), born=snap.get("@born", ""),
                                            task=snap.get("@task", ""), pin=snap.get("@pin", ""),
                                            reap=snap.get("@reap_policy", ""), from_fid=snap.get("@from_fid", ""),
                                            source=snap.get("@session_source", ""),
                                            # the same retention clock a warm park keeps (None = never: keep, …)
                                            due=fleet_reap_policy.parked_deadline(snap)))
        except (OSError, ValueError):
            return False
        if not self.close(window, snap, lambda: not self.busy(window, snap), end=False):
            fleet_park_cold.clear(fid)
            return False
        print("cooled-parked:%s %s" % (window, fid))
        return True

    @property
    def mem_tight(self):
        return self.mem_state()[0]

    def mem_state(self):
        """Free memory pressure, once a pass. Oldest eligible is tried first;
        a watched / busy oldest window must never starve the following ones."""
        if self._mem is not None:
            return self._mem
        free = os.environ.get("FLEET_PARK_MEM_FREE")
        if free is None:
            free = run("bash", "-c", '. "$1/fleet-lib.sh" >/dev/null 2>&1; fleet_mem_probe | awk \'NF{print $2; exit}\'',
                       "park-mem", str(BIN))
        pct = os.environ.get("FLEET_PARK_MEM_PCT", "15")
        tight = bool((free or "").strip().isdigit() and pct.isdigit() and int(free.strip()) < int(pct))
        trial = os.environ.get("FLEET_TRIAL_DIR") or os.path.join(
            os.environ.get("FLEET_NODE_STATE", "/var/db/fleet-node"), "trial")
        try:
            for line in Path(trial, "mem.tsv").read_text().splitlines():
                f = line.split("\t")
                if len(f) >= 2 and f[0] == str(os.getuid()) and f[1].isdigit() and int(f[1]) > 0:
                    rss = sum(int(x) for x in run("ps", "-U", str(os.getuid()), "-o", "rss=").split() if x.isdigit())
                    if rss // 1024 >= int(f[1]) * 80 // 100:
                        tight = True
        except OSError:
            pass
        self._mem = (tight, "")
        return self._mem

    def web_park(self, window, snap):
        """HHV0's one parker, extended to every origin (C1).

        Name retained for callers from the previous release. Old wrappers keep
        their original close policies. A new wrapper parks without changing its
        identity or credential. No timers are lost: the gate exports C3's wake
        contract before exiting, or holds when it cannot.
        """
        if self.theirs(snap) and snap.get("@norepo") != "1":
            return False
        if not snap.get("@park_wrap_ver"):
            return False if snap.get("@session_origin") == "web" else None
        if snap.get("@parked"):
            self.why = "parked"
            return False
        if snap.get("@wrap_gone") == "1" or snap.get("pane_dead") == "1" or self.finished(snap) not in ("done", "needs", "blocked", "asking", "looping"):
            return None if snap.get("@session_origin") != "web" else False
        controlled = self.automatic_close_held(snap)
        # Only legacy work may bypass safe parking for its old completion policy.
        if (not controlled and not fleet_reap_policy.uses_park_retention(snap)
                and "@task" in snap and self.work_over(snap) and not self.is_waiting(snap)):
            return None
        stamp = snap.get("@claude_state_ts", "")
        if not stamp.isdigit():
            return False
        # A completed probe's one-minute policy precedes the five-minute park
        # tier. Return to the existing reaper; its live/history checks still
        # decide whether it may close. Explicit waiting reports park instead.
        pol = self.policy(snap) if not controlled and fleet_reap_policy.ORIGINS[self.origin(snap)]["reap"] == "done" else None
        # Only when that reaper may close it: a probe whose work is not over is
        # held there as `unreported`, and deferring would leave it neither closed
        # nor parked, its agent alive for good.
        if (pol and pol[0] == "done" and self.deadline(snap, pol) <= self.now
                and not self.is_waiting(snap)
                and (self.origin(snap) != "probe" or self.work_over(snap))):
            return None
        if not hasattr(self, "_park_watched"):
            clients = self.tm("list-clients", "-F", "#{client_control_mode}\t#{window_id}")
            self._park_watched = {f[1] for line in clients.splitlines()
                                  if len(f := line.split("\t")) == 2 and f[0] != "1"}
        if window in self._park_watched:
            self.tm("set-option", "-w", "-t", window, "@park_watched_at", str(self.now))
            self.why = "watched"
            return False
        due = fleet_reap_policy.park_after(snap, self.now)
        self.why = "waiting:%d" % (max(int(stamp), int(snap.get("@park_watched_at") or 0)) + due)
        idle = self.now - max(int(stamp), int(snap.get("@park_watched_at") or 0))
        early = self.mem_tight and not getattr(self, "_park_memory_done", False)
        if (due == 0 and not early) or (idle < due and not early):
            return False
        # A Codex window the gate just refused for a background job is not asked
        # again every sweep: proving it (fleet_worker_life.quiet_processes) asks
        # Codex for its MCP status, which starts every MCP server once more — a
        # CPU burst every minute or two that read the session (and its pod) as
        # working while nobody was there (BREAK-IT codex-park-probe-churn).
        try:
            held = self.tm("display-message", "-p", "-t", window,
                           "#{@cc_agent}\t#{@park_refusal}\t#{@park_refused_at}").strip().split("\t")
        except (OSError, subprocess.SubprocessError):
            held = []  # unread: no back-off, the gate decides as before
        if (len(held) == 3 and held[0] == "codex" and held[1].startswith("bg")
                and held[2].isdigit() and 0 <= self.now - int(held[2]) < PARK_BG_RETRY):
            self.why = "park-held:" + held[1]
            return False
        # The session gate proves native idle/background state and exports its
        # timers. busy() is the CLOSE gate: its Loop hold must not veto parking.
        fid = snap.get("@fleet_id", "")
        if not FID_RE.fullmatch(fid):
            return False
        if self.args.dry_run:
            print("would-park-web:" + window)
            return False
        why = "memory" if early else "idle"
        command = os.environ.get("FLEET_SESSION_GATE_CMD")
        out = run(*(command.split() if command else ["python3", str(BIN / "fleet_session_gate.py")]),
                  "park", "--fid", fid, "--why", why)
        try:
            got = json.loads(out or "{}")
        except ValueError:
            got = {}
        if got.get("ok"):
            if early:
                self._park_memory_done = True
            waiting = self.is_waiting(snap)
            self.tm("set-option", "-w", "-t", window, "@park_waiting", "1" if waiting else "0")
            if waiting:
                self.tm("set-option", "-w", "-t", window, "@claude_needs", snap.get("@claude_needs") or "blocked")
                self.tm("set-option", "-w", "-t", window, "@claude_state", "needs")
            if snap.get("@reap_unreported"):
                self.tm("set-option", "-wu", "-t", window, "@reap_unreported")
            self.why = "bg-stale" if got.get("why") == "bg-stale" else "parked"
            print("parked-web:%s %s" % (window, got.get("why") or why))
            return True
        self.why = fleet_reap_policy.PARK_HOLDS.get(got.get("why"), "park-gate")
        return False

    def road(self, window, snap):
        # Existing automatic archive does not obtain a controlled stop/exit
        # receipt. Retain the binding/history; the same safe park releases native
        # resources and capacity. Unknown control metadata cannot become legacy.
        if self.automatic_close_held(snap):
            self.why = "parked" if snap.get("@parked") else "keep"
            if not snap.get("@parked") and not getattr(self.args, "skip_park", False):
                return bool(self.web_park(window, snap))
            return False
        hold = ("input-pending" if snap.get("@reap_work_pending") else
                fleet_reap_policy.report_hold(snap.get("@fleet_id", ""), snap.get("@reap_report_pending", "")))
        if hold:
            # Holding completion still permits the existing safe park gate.
            if not snap.get("@parked") and not getattr(self.args, "skip_park", False):
                self.web_park(window, snap)
            self.why = hold
            return False
        road = self.parked(window, snap)
        if road is not None:
            return road
        if not snap.get("@parked") and not getattr(self.args, "skip_park", False):
            road = self.web_park(window, snap)
            if road is not None:
                return road
        if getattr(self, "_park_only", False):
            return False
        if self.origin(snap) == "probe" and not self.work_over(snap):
            self.why = "unreported"
            return False
        if snap.get("@park_wrap_ver") and fleet_reap_policy.uses_park_retention(snap):
            # Its old stamped idle policy cannot bypass the new park retention.
            return False
        road = self.error_stop(window, snap)
        if road is not None:
            return road
        road = self.waiting(window, snap)
        if road is not None:
            return road
        road = self.completed_session(window, snap)
        if road is not None:
            return road
        if snap["@test_identity"] == "1" and snap["@norepo"] == "1":
            return self.test_session(window, snap)
        if snap["@norepo"] == "1" and snap["@prompt_track"] == "1" and snap["@prompted"] != "1":
            return self.empty(window, snap)
        if snap["@norepo"] == "1":
            return self.norepo(window, snap)
        if self.theirs(snap):
            return False
        if self.task_ref(snap):
            return self.task_session(window, snap)
        if self.route(snap) == "no-pr":
            return self.no_pr(window, snap)
        if not self.eligible(window, snap):
            if not self.args.dry_run and self.reap_key(window).startswith("idle:"):
                clear(self.tm, window)
            return False
        pol = self.policy(snap)
        wt = snap["@worktree"]
        key = re.search(r"(?:^|-)(scratch|issue)-(\d+)$", Path(wt).name)
        if not key or (key[1] == "issue" and pol is None):
            return False  # No stable ledger/restore key: never close blindly.
        key = key[1] + "-" + key[2]
        if pol is not None and self.busy(window, snap):
            if not self.args.dry_run and self.reap_key(window).startswith("idle:"):
                clear(self.tm, window)
            return False
        head = run("git", "-C", wt, "rev-parse", "HEAD")
        branch = run("git", "-C", wt, "symbolic-ref", "--short", "HEAD")
        prs = self.branch_prs(branch, head)
        if not isinstance(prs, list) or any(not isinstance(p, dict) or p.get("state") not in ("OPEN", "CLOSED", "MERGED") for p in prs):
            return False
        if pol is None and any(p["state"] == "MERGED" for p in prs):
            return False  # Merged heads use the merged policy, including grace.
        if prs and not any(p["state"] == "MERGED" for p in prs):
            base = run("git", "-C", wt, "rev-parse", "--verify", "origin/" + self.args.base)
            if head == base:
                return False
            run("git", "-C", wt, "merge-base", "--is-ancestor", head, base)
        if pol is None:
            deadline = int(snap["@claude_state_ts"]) + self.idle
        else:
            deadline = self.deadline(snap, pol)
        due = self.notice(window, "idle:" + head, deadline, self.now, self.args.dry_run)
        if due > self.now:
            self.why = "timer:%d" % due
            return False
        if pol is not None:
            # The metric's numerator (EPIC #1906): due by its own policy now.
            print("reap-due:%s policy=%s" % (window, snap["@reap_policy"]), file=__import__("sys").stderr)
        if self.args.dry_run:
            print("would-reap-idle:" + window)
            return False
        history = str(BIN / "fleet-history.sh")
        run("bash", history, "record-closed", "--repo", self.args.repo, "--session", self.args.session,
            "--key", key, "--worktree", wt, "--win", window,
            "--title", snap["window_name"],
            "--summary", ("Automatically closed after idle done grace" if pol is None else
                          "Automatically closed by its reap policy " + snap["@reap_policy"]))
        if not self.reopens(window, key, wt):
            return False
        # A stopped turn that restarted, changed account/session or moved to a
        # different checkout must not inherit the old permission to close.
        if not self.close(window, snap, lambda: self.eligible(window, snap)
                          and not (pol is not None and self.busy(window, snap))  # re-checked right before the close
                          and run("git", "-C", wt, "rev-parse", "HEAD") == head):
            return False
        print("reaped-idle:" + window + ("" if pol is None else " policy=" + snap["@reap_policy"]))
        return True

    def reopens(self, window, key, wt):
        """The history row just recorded reopens its conversation in this worktree —
        whichever agent ran it (T631, EPIC T580 C8): fleet-history.sh resume's
        verdict is one of RESUMABLE and names `wt`. A transcript-less / review-only
        row cannot authorize a reap — said, not swallowed (issue #1832: it was why a
        done scratch sat for days)."""
        resume = run("bash", str(BIN / "fleet-history.sh"), "resume", "--repo", self.args.repo,
                     "--main", self.args.main, key).split("\t")
        if len(resume) < 4 or resume[0] not in RESUMABLE or resume[1] != wt:
            self.say(window, "skip:no-resume", key + " " + (resume[0] if resume else "?"))
            return False
        return True

    def task_ref(self, snap):
        """A development task's session (issue #4897, EPIC #4895 批 0): a repo
        scratch bound to the hub's record (@task T<n> + @task_flow 1, no issue)
        whose policy is `merged` (or none — a task's default). Its end is the
        RECORD closed, never a PR or an issue. Any other policy (done / loop-end /
        at / keep) goes the ordinary roads."""
        if (snap["@task_flow"] != "1" or snap["@issue"] or snap["@raw"] != "1"
                or not re.fullmatch(r"T[1-9][0-9]{0,9}", snap["@task"])):
            return ""
        pol = self.policy(snap) or ("merged", 0)
        return snap["@task"] if pol[0] == "merged" else ""

    @classmethod
    def id_status_here(cls, fid):
        """`fleet_id.py status <fid>` with no FLEET_ID_LIVE, asked in this process:
        the same function on the same ledger files, read at the moment it is asked
        (nothing is kept between two asks) — without a python started for every
        finished window of every pass. Its answer as the command's JSON reads; {}
        where the command would have printed nothing; None = ask the command
        (FLEET_REAP_QUIET=0, or the module cannot be imported)."""
        if not cls.quiet():
            return None
        try:
            fleet_id = beside("fleet_id")
        except Exception:      # noqa: BLE001 — whatever stops the import, the command is asked
            return None
        try:
            got = json.loads(json.dumps(fleet_id.status(fid, None), ensure_ascii=False))
        except Exception:      # noqa: BLE001 — the command would have died printing nothing
            return {}
        return got if isinstance(got, dict) else {}

    @classmethod
    def id_over(cls, fid):
        """The window's ID says its work is over (T680, fleet_cfg_work_over's
        first half): the newest result on its ledger here is merged / succeeded /
        failed (fleet_id.py status → done | failed). A report often lands on the ID
        while the record still reads 已接受 — that is «做完» too."""
        if not re.fullmatch(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", fid or ""):
            return False
        got = cls.id_status_here(fid)
        if got is not None:
            return got.get("state") in ("done", "failed")
        env = dict(os.environ)
        env.pop("FLEET_ID_LIVE", None)
        try:
            out = subprocess.run(["python3", str(BIN / "fleet_id.py"), "status", fid], env=env,
                                 capture_output=True, text=True, timeout=15).stdout
            return json.loads(out or "{}").get("state") in ("done", "failed")
        except (OSError, ValueError, AttributeError, subprocess.SubprocessError):
            return False

    def task_closed(self, task):
        """0 closed (收口) · 1 open · 3 unknown — fleet_task_control.py closed,
        or the FLEET_TASK_CLOSED_CMD seam (same contract)."""
        return self.record(task)[0]

    def record(self, task):
        """(rc, asked, parked) of one read of <task>'s record: rc as task_closed;
        asked / parked — its 「问过你」 / 「停放」 hold words (E101: the `asked: 1` /
        `parked: 1` lines fleet_task_control.py closed prints; a seam printing none
        reads as neither). Read once per pass: one window asks it up to three times
        (work_over, the hold words, task_session) and each read is a python + a
        task-record.sh fork chain; this process is one pass, so nothing goes stale."""
        cache = self.__dict__.setdefault("_records", {})
        if task not in cache:
            cache[task] = self._read_record(task)
        return cache[task]

    @staticmethod
    def _read_record(task):
        cmd = os.environ.get("FLEET_TASK_CLOSED_CMD")
        argv = [cmd, task] if cmd else ["python3", str(BIN / "fleet_task_control.py"), "closed", "--task", task]
        try:
            p = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=30)
        except (OSError, subprocess.SubprocessError):
            return 3, False, False
        lines = (p.stdout or "").splitlines()
        return (p.returncode if p.returncode in (0, 1) else 3), "asked: 1" in lines, "parked: 1" in lines

    def task_session(self, window, snap):
        """Close a task session once its work is over (issue #4897; T680: its ID
        has a final result, or its record is closed): its turn over, nothing
        pending, the grace (--grace, else `merged:<dur>`, else
        FLEET_CLEANUP_MERGED_GRACE, 60 s) past its last turn — history first and
        resumable, the worktree left for worktree-autoclean.sh (which asks the
        record too). An open or unreadable record keeps it."""
        task = self.task_ref(snap)
        wt = snap["@worktree"]
        key = re.search(r"(?:^|-)(scratch)-(\d+)$", Path(wt).name)
        if not key:
            return False
        key = key[1] + "-" + key[2]
        if self.finished(snap) not in ("done", "exited") and snap["@wrap_gone"] != "1" and snap["pane_dead"] != "1":
            return False
        rc = 0 if self.work_over(snap) else (3 if self.task_closed(task) == 3 else 1)
        if rc != 0:
            if not self.args.dry_run and self.reap_key(window).startswith("task:"):
                clear(self.tm, window)
            self.why = "task-open"
            self.say(window, "skip:task-open" if rc == 1 else "skip:task-unknown", task)
            return False
        if self.held(window, snap, True) or not self.eligible(window, snap, task=True):
            return False
        pol = self.policy(snap)
        if self.args.grace is not None:
            grace = self.args.grace
        else:
            grace = pol[1] if pol and pol[1] else merged_grace_default()
        due = self.notice(window, "task:" + task, int(snap["@claude_state_ts"]) + grace,
                     self.now, self.args.dry_run, tick=min(grace, 60))
        if due > self.now:
            self.why = "timer:%d" % due
            return False
        print("reap-due:%s policy=%s task=%s" % (window, snap["@reap_policy"] or "merged", task),
              file=__import__("sys").stderr)
        if self.args.dry_run:
            print("would-reap-task:" + window + " " + task)
            return False
        history = str(BIN / "fleet-history.sh")
        run("bash", history, "record-closed", "--repo", self.args.repo, "--session", self.args.session,
            "--key", key, "--worktree", wt, "--win", window, "--title", snap["window_name"],
            "--summary", "Automatically closed: task " + task + " is closed")
        if not self.reopens(window, key, wt):
            return False
        if not self.close(window, snap, lambda: self.work_over(snap) and not self.held(window, snap, True)):
            return False  # re-checked right before the close
        print("reaped-task:" + window + " " + task)
        return True

    def branch_prs(self, branch, head):
        """The PRs on <branch> as `[{"state": …}]`. A repo with no GitHub (issue
        #3601, FLEET_FORGE=none) has none — git stands in: one MERGED when the
        branch's work is on the base (fleet_land_check), else none; gh is never run."""
        if self.args.forge == "none":
            return [{"state": "MERGED"}] if self.landed(head or branch) else []
        return json.loads(run("gh", "pr", "list", "--repo", self.args.repo, "--head", branch,
                                 "--state", "all", "--limit", "100", "--json", "state"))

    def landed(self, tip, cwd=None):
        """git's word on whether <tip>'s work is on origin/<base> (fleet_land_check:
        an ancestor, or its whole change squashed / rebased in) — no fetch, no gh."""
        if not tip:
            return False
        return subprocess.run(["bash", "-c", '. "$1/fleet-lib.sh"; fleet_land_check "$2" "$3" "$4" >/dev/null',
                               "idle-land", str(BIN), cwd or self.args.main, tip, "origin/" + self.args.base],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30).returncode == 0

    def on_base(self, tip, cwd):
        """Nothing of <tip>'s is missing from origin/<base>: it IS the base or an
        ancestor of it (issue #3677). fleet_land_check says `open` for a tip that
        never moved off the base — right for "did it land", wrong for "is there
        anything to lose", so the drop asks both."""
        return bool(tip) and subprocess.run(["git", "-C", cwd, "merge-base", "--is-ancestor", tip,
                                             "origin/" + self.args.base], stdout=subprocess.DEVNULL,
                                            stderr=subprocess.DEVNULL, timeout=15).returncode == 0

    def no_pr(self, window, snap):
        """A finished session that no PR will close (issue #1832): done (or
        exited, or its agent gone) for done_no_pr_secs(), its issue CLOSED (a
        scratch has none), no PR on its branch, nothing running for it. Recorded
        in the history first, then its window closed; its worktree is dropped
        only when clean with nothing that is not on the base already — dirty or
        unpushed, it stays on disk (发起人拍板 3: 不干净只关窗口)."""
        if (# an old role's window is an ordinary session (issue #4341)
                snap["@fleet_role"] in ("home", "panel")
                or snap["window_name"] in ("dash", "plan", "backlog", "home")
                or (self.finished(snap) not in ("done", "exited")
                    and snap["@wrap_gone"] != "1" and snap["pane_dead"] != "1")):
            if snap["@reap_skip"] and not self.args.dry_run:
                self.tm("set-option", "-wu", "-t", window, "@reap_skip")
            return False                      # not a finished session: not a candidate
        # A no-repo session is never closed automatically (issue #791); a pass
        # closes only its OWN repo's windows.
        if snap["@norepo"] == "1":
            return False
        if snap["@repo"] and norm_repo(snap["@repo"]) != norm_repo(self.args.repo):
            return False
        if self.args.window_repo and not snap["@repo"]:
            return False                      # repo unknown: skipped, never guessed
        wt = snap["@worktree"]
        issue = self.ticket(snap)
        if wt and Path(wt).resolve() == Path(self.args.main).resolve():
            return False
        m = re.search(r"(?:^|-)(scratch|issue)-(\d+)$", Path(wt).name) if wt else None
        own = snap["@issue"] if re.fullmatch(r"\d{1,9}", snap["@issue"]) else ""
        key = (m[1] + "-" + m[2]) if m else ("issue-" + own if own else "")
        if not key:
            self.say(window, "skip:no-key")
            return False
        stamp = snap["@claude_state_ts"]
        if not stamp.isdigit() or not 0 < int(stamp) <= self.now:
            self.say(window, "skip:state-unknown", key)
            return False
        deadline = int(stamp) + done_no_pr_secs()
        if deadline > self.now:
            self.why = "timer:%d" % deadline
            self.say(window, "skip:done-recent", "%s due=%d" % (key, deadline))
            return False
        transfer = snap["@agent_transfer_until"]
        if transfer and (not transfer.isdigit() or int(transfer) > self.now):
            self.why = "moving"
            self.say(window, "skip:busy", key + " transfer")
            return False
        manifest = snap["@handoff_manifest"]
        if manifest:
            loop = Path(manifest).parent / "loop/state.json"
            if loop.exists() and json.loads(loop.read_text()).get("status") not in ("stopped", "complete", "cancelled"):
                self.say(window, "skip:busy", key + " loop")
                return False
        here = Path.cwd()
        if wt and (here == Path(wt).resolve() or Path(wt).resolve() in here.parents):
            return False
        if os.environ.get("TMUX_PANE") and os.environ.get("TMUX"):
            if self.tm("display-message", "-p", "-t", os.environ["TMUX_PANE"], "#{window_id}") == window:
                return False
        present = bool(wt) and Path(wt).is_dir()
        if present:
            records = run("git", "-C", self.args.main, "worktree", "list", "--porcelain").split("\n\n")
            if not any("worktree " + wt in record.splitlines() for record in records):
                self.say(window, "skip:foreign-worktree", key)
                return False
            held = self.retire_hold(wt)
            if held is None:
                held = run("bash", "-c", '. "$1/fleet-lib.sh"; '
                           'metadata=$(fleet_worktree_retire_metadata "$2") || { printf "%s" "$metadata"; exit 0; }; '
                           'if fleet_rotate_lease_held "$2"; then echo held; fi',
                           "idle-reap", str(BIN), wt)
            if held:
                self.why = "moving" if held == "held" else ""
                self.say(window, "skip:busy", key + " " + ("rotation" if held == "held" else held))
                return False
            try:
                branch = run("git", "-C", wt, "symbolic-ref", "-q", "--short", "HEAD")
            except subprocess.CalledProcessError:
                branch = ""                   # detached: no branch, so no PR
            head = run("git", "-C", wt, "rev-parse", "HEAD")
        elif m or own:
            branch, head = key, ""
        else:
            self.say(window, "skip:no-worktree", key)
            return False
        if self.busy(window, snap):
            self.say(window, "skip:busy", key)
            return False
        if self.live(window, timeout=30, cmd=list(self.live_cmd(window)))[0] != 0:
            self.why = "live"
            self.say(window, "skip:live", key)
            return False
        if issue:
            if self.args.forge == "none":
                # No GitHub, no issue to ask (issue #3601): its branch landing is the
                # stand-in until the ticket door answers (EPIC #3570 C2).
                state = "CLOSED" if branch and self.landed(head or branch) else "OPEN"
            else:
                try:
                    got = json.loads(run("gh", "issue", "view", issue,
                                         "--repo", self.args.repo, "--json", "state"))
                    state = got.get("state", "")
                except (ValueError, AttributeError, subprocess.CalledProcessError):
                    state = ""
            if state != "CLOSED":
                self.why = "task-open"
                self.say(window, "skip:issue-open" if state == "OPEN" else "skip:issue-unknown",
                         "%s #%s" % (key, issue))
                return False
        prs = []
        if branch:
            prs = self.branch_prs(branch, head)
            if not isinstance(prs, list):
                return False
            # A PR's head is fleet-cleanup.sh's (merged / closed) or still open —
            # unless its ticket is closed and every PR on it final, with no policy
            # or `merged` (issue #2970): the PR's own reap was missed (a migrate
            # restarted the agent under it), and nothing will come back for it.
            final = (issue and (self.policy(snap) or ("merged",))[0] == "merged"
                     and all(isinstance(p, dict) and p.get("state") in ("MERGED", "CLOSED") for p in prs))
            if prs and not final:
                self.say(window, "skip:has-pr", key + " " + branch)
                return False
        if self.args.dry_run:                 # past its two hours: the one visible tick is all that is left
            print("would-clean:done-no-pr " + window + " " + key)
            return False
        due = self.notice(window, "no-pr:" + (head or key), deadline, self.now)
        if due > self.now:
            return False
        dirty = present and bool(run("git", "-C", wt, "status", "--porcelain"))
        history = str(BIN / "fleet-history.sh")
        run("bash", history, "record-closed", "--repo", self.args.repo, "--session", self.args.session,
            "--key", key, "--worktree", wt or "", "--win", window, "--title", snap["window_name"],
            "--summary", ("Automatically closed: finished, its ticket closed, every PR final (done-no-pr)" if prs
                          else "Automatically closed: finished with no PR (done-no-pr)"))
        if present and not self.reopens(window, key, wt):
            return False
        # Re-checked right before the close: a turn that restarted, moved or
        # committed since the first look has not earned this close.
        if not self.close(window, snap, lambda: not self.busy(window, snap)
                          and not (present and run("git", "-C", wt, "rev-parse", "HEAD") != head)):
            return False
        if not present:
            fate = "worktree=gone"
        elif dirty or run("git", "-C", wt, "status", "--porcelain"):
            fate = "worktree=kept:dirty"
        elif not (self.on_base(head, wt) or self.landed(head, wt)):
            fate = "worktree=kept:unpushed"
        else:
            out = subprocess.run(["bash", "-c", '. "$1/fleet-lib.sh"; fleet_worktree_drop "$2" "$3"',
                                  "idle-reap", str(BIN), self.args.main, wt],
                                 capture_output=True, text=True, timeout=60).stdout.strip()
            fate = "worktree=" + (out.split(":", 1)[0] if out else "kept")
        print("cleaned:done-no-pr " + window + " " + key + " " + fate)
        return True

    # Memory pressure only parks through the native gate. All eligible sessions
    # share one tier ordered by last native activity; history, roles and PIN do
    # not affect this order. Parking preserves identity, history and worktrees.
    def room_idle_secs(self):
        v = os.environ.get("FLEET_ADMIT_MAKE_ROOM_IDLE_SECS", "600")
        return int(v) if re.fullmatch(r"\d{1,7}", v) else 600

    def room_tier(self, window, snap, shown, here):
        """1 safely parkable · None held.

        Ordering only: memory pressure never grants permission to archive.
        Old/unknown wrappers wait for the ordinary lifecycle or a safe upgrade.
        """
        if not re.fullmatch(r"[1-9][0-9]*", snap.get("@park_wrap_ver", "")):
            return None
        stamp = snap.get("@claude_state_ts", "")
        transfer = snap.get("@agent_transfer_until", "")
        if (snap.get("@parked") or snap.get("@park_wake") or snap.get("@park_start")
                or snap.get("@wrap_gone") == "1" or snap.get("pane_dead") == "1"
                or snap.get("@fleet_role") in ("home", "panel") or snap.get("@handoff_web") == "1"
                or snap.get("@migrating") or window in shown or window == here
                or (transfer and (not transfer.isdigit() or int(transfer) > self.now))
                or not stamp.isdigit() or not 0 < int(stamp) <= self.now
                or self.finished(snap) not in ("done", "looping")):
            return None
        # Retention protects identity/history, not an idle native process. The
        # single park gate rechecks native input, questions, timers and work.
        return 1  # one tier; plan_room orders by observed native idle age

    @staticmethod
    def tree_rss():
        """{pid: (ppid, rss KB)} for every process — one ps."""
        out = {}
        try:
            from fleet_ps import rows
            text = rows("pid,ppid,rss")
        except (OSError, subprocess.SubprocessError):
            return out
        for line in text.splitlines():
            f = line.split()
            if len(f) == 3 and all(x.isdigit() for x in f):
                out[int(f[0])] = (int(f[1]), int(f[2]))
        return out

    @staticmethod
    def pane_mb(procs, pid):
        """The resident MB of <pid> and everything under it (0 unreadable)."""
        if not pid.isdigit():
            return 0
        kids = {}
        for p, (pp, _) in procs.items():
            kids.setdefault(pp, []).append(p)
        todo, kb, seen = [int(pid)], 0, set()
        while todo:
            p = todo.pop()
            if p in seen:
                continue
            seen.add(p)
            kb += procs.get(p, (0, 0))[1]
            todo.extend(kids.get(p, []))
        return kb // 1024

    def plan_room(self):
        """One line a window that may be safely parked: `<tier>\t<last turn>\t<MB>\t<window>`."""
        try:
            shown = set(self.tm("list-clients", "-F", "#{window_id}").split())
        except (OSError, subprocess.SubprocessError):
            return 0                          # cannot tell who looks: fold nothing
        here = ""
        if os.environ.get("TMUX_PANE") and os.environ.get("TMUX"):
            try:
                here = self.tm("display-message", "-p", "-t", os.environ["TMUX_PANE"], "#{window_id}")
            except (OSError, subprocess.SubprocessError):
                here = ""
        procs = self.tree_rss()
        for window in self.tm("list-windows", "-t", self.args.session, "-F", "#{window_id}").split():
            if not re.fullmatch(r"@\d+", window):
                continue
            try:
                snap = self.snapshot(window)
                tier = self.room_tier(window, snap, shown, here)
            except (OSError, ValueError, subprocess.SubprocessError):
                continue
            if tier is not None:
                print("%d\t%s\t%d\t%s" % (tier, snap["@claude_state_ts"], self.pane_mb(procs, snap["pane_pid"]), window))
        return 0

    def fold(self, window):
        """Keep the --fold argument, but memory make-room only safely parks.

        Completion/archive belongs to the ordinary reaper, never this request.
        """
        snap = self.snapshot(window)
        here = ""
        if os.environ.get("TMUX_PANE") and os.environ.get("TMUX"):
            here = self.tm("display-message", "-p", "-t", os.environ["TMUX_PANE"], "#{window_id}")
        shown = set(self.tm("list-clients", "-F", "#{window_id}").split())
        if self.room_tier(window, snap, shown, here) is None:
            self.say(window, "skip:fold-gate")
            return False
        if snap["@norepo"] != "1" and (not snap["@repo"] or norm_repo(snap["@repo"]) != norm_repo(self.args.repo)):
            return False
        if self.args.dry_run:
            print("would-park-room:" + window)
            return False
        before = self.tree_rss()
        pid = snap["pane_pid"]
        command = os.environ.get("FLEET_SESSION_GATE_CMD")
        out = run(*(command.split() if command else ["python3", str(BIN / "fleet_session_gate.py")]),
                  "park", "--fid", snap["@fleet_id"], "--why", "memory")
        result = json.loads(out or "{}")
        current = self.snapshot(window)
        if (not result.get("ok") or current["@fleet_id"] != snap["@fleet_id"]
                or not current.get("@parked") or not current.get("@park_held")
                or current.get("@park_wake") or current.get("@park_start")
                or option(self.tm, window, "@park_relay")):
            return False
        self.tm("set-option", "-w", "-t", window, "@park_waiting", "1" if self.is_waiting(snap) else "0")
        after = self.tree_rss()
        known = pid.isdigit() and int(pid) in before and int(pid) in after
        saved = str(max(0, self.pane_mb(before, pid) - self.pane_mb(after, pid))) if known else "unknown"
        print("parked-room:%s mb=%s" % (window, saved))
        return True

    def main(self):
        if self.args.plan_room:
            return self.plan_room()
        if self.args.fold:
            if not re.fullmatch(r"@\d+", self.args.only):
                return 2
            modern = self.snapshot(self.args.only).get("@park_wrap_ver")
            if not modern and (not self.args.repo or not (Path(self.args.main) / ".git").exists()):
                return 2
            try:
                return 0 if self.fold(self.args.only) else 1
            except (OSError, ValueError, subprocess.SubprocessError) as exc:
                print(f"fold deferred {self.args.only}: {exc}", file=__import__("sys").stderr)
                return 1
        self._park_only = (getattr(self.args, "park_only", False) or not self.idle or not self.args.repo
                           or not (Path(self.args.main) / ".git").is_dir())
        count = 0
        windows, self._bulk = self.scan()
        self._bulk_live = bool(self._bulk)
        if self.args.only:
            windows = [w for w in windows if w == self.args.only]
        if self.mem_tight:
            ages = self.tm("list-windows", "-t", self.args.session, "-F", "#{window_id}\t#{@claude_state_ts}")
            stamps = {f[0]: int(f[1]) for line in ages.splitlines()
                      if len(f := line.split("\t")) == 2 and f[1].isdigit()}
            windows.sort(key=lambda w: stamps.get(w, self.now))
        full = not self._park_only
        for window in windows:
            if count >= self.args.limit:
                full = False
                break
            try:
                if re.fullmatch(r"@\d+", window) and self.candidate(window):
                    count += 1
            except RateLimited as exc:
                print(str(exc), file=__import__("sys").stderr)
                return 75
            except (OSError, ValueError, subprocess.SubprocessError) as exc:
                print(f"idle reap deferred {window}: {exc}", file=__import__("sys").stderr)
        if full:
            self.why_later("full", "-")
        if not self.args.only:
            self.cold_expire()
            self.cold_release()
        return 0

    def cold_release(self):
        """A cold park parked past FLEET_PARK_COLD_RELEASE_AFTER (3 days) gives its
        worktree back when nothing in it can be lost — clean, build output only,
        every commit on a remote ref, nothing running inside (fleet_park_cold.release);
        its branch stays and a wake makes the worktree again. At most
        FLEET_PARK_COLD_RELEASE_MAX (3) a pass, oldest first."""
        import fleet_park_cold
        try:
            limit = max(0, int(os.environ.get("FLEET_PARK_COLD_RELEASE_MAX", "") or 3))
        except ValueError:
            limit = 3
        if not limit:
            return
        try:
            rows = fleet_park_cold.release_due(self.args.session, limit=limit, dry=self.args.dry_run)
        except (OSError, ValueError, subprocess.SubprocessError) as exc:
            print("cold release deferred: %s" % exc, file=__import__("sys").stderr)
            return
        for fid, ok, why in rows:
            if ok:
                print("released-cold:%s %s" % (fid, why))
            elif why == "would-release":
                print("would-release-cold:" + fid)

    def cold_expire(self):
        """A cold park past its retention (cold.json's `due`, the warm park's own
        parked_deadline) ends as a reaped park does: a history row, its ID closed
        `parked`, the record gone. No `due` (keep, …) never expires."""
        import fleet_park_cold
        import fleet_session_gate
        try:
            records = sorted(fleet_session_gate.gate_root().glob("*/" + fleet_park_cold.NAME))
        except OSError:
            return
        for path in records:
            fid = path.parent.name
            rec = fleet_park_cold.read(fid)
            if not rec or rec.get("session") != self.args.session:
                continue
            due = rec.get("due")
            if not isinstance(due, int) or self.now < due or fleet_session_gate.window(fid) is not None:
                continue
            if self.args.dry_run:
                print("would-expire-cold:" + fid)
                continue
            wt = rec.get("worktree") or ""
            m = re.search(r"(?:^|-)(scratch|issue)-(\d+)$", Path(wt).name) if wt else None
            if m and self.args.repo:
                try:
                    run("bash", str(BIN / "fleet-history.sh"), "record-closed", "--repo", self.args.repo,
                        "--session", self.args.session, "--key", m[1] + "-" + m[2], "--worktree", wt,
                        "--title", rec.get("name") or "",
                        "--summary", "Cold park past its parked retention; conversation and worktree kept")
                except (OSError, subprocess.SubprocessError):
                    continue
            self.end_id(fid, "parked")
            fleet_park_cold.clear(fid)
            print("expired-cold:" + fid)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for name in ("session", "socket-name"):
        p.add_argument("--" + name, required=True)
    for name in ("main", "repo", "base"):          # not needed by --plan-room
        p.add_argument("--" + name, default="")
    p.add_argument("--limit", type=int, default=4)
    p.add_argument("--park-only", action="store_true", help="one login-wide parking pass, including zero-repo logins")
    p.add_argument("--skip-park", action="store_true", help="ordinary repo reaping after the login-wide parking pass")
    p.add_argument("--skip-norepo", action="store_true",
                   help="an earlier per-repo pass of this tick already judged the no-repo sessions")
    p.add_argument("--forge", default="github", choices=("github", "none"),
                   help="none = the repo is not on GitHub: no gh, git says what landed (issue #3601)")
    p.add_argument("--window-repo", action="store_true",
                   help="only windows whose @repo is --repo (multi-repo fleet)")
    p.add_argument("--only", default="", help="this one window (@id) — the --now watcher's pass (T680)")
    p.add_argument("--grace", type=int, default=None,
                   help="a task session's grace in seconds, over its policy's (T680: --now --after)")
    p.add_argument("--plan-room", action="store_true",
                   help="list the windows --make-room may park (T695): tier, last turn, MB, window")
    p.add_argument("--fold", action="store_true", help="safely park the --only window to make room (T695)")
    p.add_argument("--dry-run", action="store_true")
    return Cleaner(p.parse_args()).main()


if __name__ == "__main__":
    raise SystemExit(main())
