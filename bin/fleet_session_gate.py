#!/usr/bin/env python3
"""fleet_session_gate.py — the session gate (task HHV0, 会话合一 ①).

A person talks to a SESSION from the web: a window on this login (any of its
fleets) named by its `@fleet_id`. The web never holds the conversation and never
takes it over — the session runs in its own window, and the web and the terminal
are two mouths saying one sentence into it, first come first in. This file is the
gate's whole logic; extras/web-chat/server.mjs (the login's chat service) calls it
and the idle reaper / memguard call its park.

    fleet_session_gate.py say    --fid F [--text-file P|-] [--image PATH]… [--delivery UUID]
    fleet_session_gate.py tick   [--fid F]
    fleet_session_gate.py status --fid F
    fleet_session_gate.py ack    --fid F --delivery UUID       (the page took a returned one back)
    fleet_session_gate.py stop   --fid F
    fleet_session_gate.py answer --fid F --fp FP --pick LABEL…
    fleet_session_gate.py park   --fid F [--why idle|memory] [--force]
    fleet_session_gate.py heal   --fid F   (roll back a park that died half-way)
    fleet_session_gate.py wake   --fid F [--seed-file P]
    fleet_session_gate.py pending                                (fids with words waiting)
    fleet_session_gate.py watched --fid F                        (exit 0 = a person looks at it)
    fleet_session_gate.py name   --fid F --name N                (the title every list shows)

Every command prints one JSON line.

Saying (`say`): each sentence is a record with its own id (`delivery`), written
to disk BEFORE anything is handed over — $FLEET_CONF_DIR/session-gate/<fid>/ — so
a restart of the chat service loses nothing and never sends twice. The answer is
`{delivery, state: sent|queued|refused, reason}`:

  * Claude — the fleet mod's conditional accept (`idle.v2`, mod/fleet/hooks/accept.ts,
    mod ≥ 0.7.0): posted to the pane's inbox slot and checked AGAIN at the engine's
    entry boundary — no turn running, no draft in the box, no /clear since. Accepted
    = a turn of its own (sent); refused = it stays queued and the next tick tries
    again once the session is idle (a person typing, an answer running, a question
    open); unanswered = settled by its receipt (the mod's receipt file, else the
    delivery id in the turn's hidden context) — never a second post of the same id.
  * Codex — its own queue (`thread/queue/add` with clientUserMessageId = delivery,
    then `thread/queue/start`, Codex ≥ 0.162): idle ⇒ started (sent); answering ⇒ it
    sits in Codex's queue and starts when the turn ends (queued, settled by the
    receipt scan).
  * A parked session (below) is woken with the sentence as its first turn.
  * One sentence at a time a session, oldest first: two sentences are two turns.
  * Returned to the page (state `returned`, its `why`): queued over
    FLEET_GATE_QUEUE_SECS (1800; never a timer's round — it waits for idle) ·
    the conversation changed (a /clear, another id) ·
    the window gone · a wake that did not come up in FLEET_GATE_WAKE_SECS (20).

can_talk: a Claude pane whose mod says `@mod_accept idle.v2` (a fresh window or
one parked — its next start loads the current mod), a Codex pane whose app-server
is ≥ 0.162. Anything else is read-only (an older Claude Code / mod / Codex).

Parking (`park`): the agent's process ends IN ITS OWN WINDOW — the window, its
@fleet_id, its conversation id, its session credential (never revoked: minting one
again is the slow part of a start) and its row in every list stay; the window says
`done` (idle), so nobody can tell. bin/fleet-session-wrap.sh holds the parked
window; `wake` (or a person submitting a sentence with ↵ in it) resumes the SAME
conversation there, the first sentence riding the start (no inbox round). Never
while it answers, has a native choice dialog or progressing background job, or while a person looks at it
(`watched`: a terminal client showing the window).

Seams (selftest): FLEET_GATE_DIR (the records' root), FLEET_GATE_WIN_CMD (argv
printing `<socket>\\t<window>` for a fid, else locate_native — fleet_id_window's
rule in this process; FLEET_GATE_LOCATE_NATIVE=0 asks bash fleet_id_window again),
FLEET_GATE_TMUX (the tmux binary), FLEET_GATE_ACCEPT_CMD (argv run with the inbox
request on stdin, printing the mod's answer — instead of the inbox slot),
FLEET_GATE_CODEX (a python file defining identity / client for the Codex road),
FLEET_GATE_EXIT_CMD (argv + the pane, instead of the mod's /exit — its exit code
read as fleet_session_command's), FLEET_GATE_NOW (epoch).
"""
import argparse
import fcntl
import socket
import glob
import hashlib
import json
import os
import re
import shlex
import subprocess
import sys
import time
import uuid
from pathlib import Path
from types import SimpleNamespace

import fleet_session_fallback as fallback

BIN = Path(__file__).absolute().parent
FID_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
UUID_RE = FID_RE
ACCEPT = "idle.v2"
ACCEPT_WINDOW = 5.0        # the request's deadline, seconds from the post
ACCEPT_GRACE = 3.0         # the mod's ACCEPT_GRACE_S
ACCEPT_POLL = 2.0          # the inbox poll (INBOX_MS) and one tmux round
RECEIPT_PREFIX = "fleet idle-accept receipt delivery_id="
CODEX_MIN = (0, 162)
CODEX_RECEIPT_GRACE = 20.0  # native UI may consume a queue entry before its turn is readable
CODEX_NOT_IDLE = "thread already has an active or pending turn"
TEXT_MAX = 65536
IMAGES_MAX = 4
KEEP_SENT = 86400          # a sent record is kept a day (the page's ✓), then pruned
KEEP_RETURNED = 3600       # a returned one an hour (the page puts it back in the box)


def fallback_api():
    # Some native-engine probes load this file with runpy rather than import.
    return SimpleNamespace(BIN=BIN, read_json=read_json, write_json=write_json, fid_dir=fid_dir,
                           claude_transcript=claude_transcript, busy_of=busy_of, now=now,
                           ret=ret, lock=lock, window=window)

# the window's options one read gets (tab-separated, in this order)
WIN_FMT = "\t".join(["#{pane_id}", "#{@cc_agent}", "#{@mod_accept}", "#{@parked}", "#{@claude_state}",
                     "#{@claude_needs}", "#{@agent_status}", "#{@cc_session_id}", "#{@codex_session_id}",
                     "#{@mod_alive}", "#{@session_origin}", "#{window_activity}", "#{@park_wake}",
                     "#{@claude_state_ts}", "#{@loop}", "#{socket_path}",
                     "#{@park_wrap_ver}", "#{@park_relay}", "#{pane_pid}",
                     "#{@park_presence}", "#{@park_watched_at}", "#{@park_start}", "#{@task}", "#{@task_execution}",
                     "#{@born}", "#{window_created}", "#{@park_held}", "#{@bg_stale}"])
WIN_KEYS = ["pane", "agent", "mod_accept", "parked", "state", "needs", "agent_status", "cc_sid", "codex_sid",
            "mod_alive", "origin", "activity", "park_wake", "state_ts", "loop", "socket_path",
            "wrap_ver", "relay", "pane_pid", "presence", "watched_at", "park_start", "task", "task_execution",
            "born", "created", "park_held", "bg_stale"]


def now():
    v = os.environ.get("FLEET_GATE_NOW", "")
    return float(v) if re.fullmatch(r"\d+(\.\d+)?", v) else time.time()


def num_env(name, default):
    v = os.environ.get(name, "")
    return int(v) if re.fullmatch(r"\d{1,7}", v) else default


def conf_dir():
    return Path(os.environ.get("FLEET_CONF_DIR") or Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config") / "claude-fleet")


def gate_root():
    return Path(os.environ.get("FLEET_GATE_DIR") or conf_dir() / "session-gate")


def fid_dir(fid):
    d = gate_root() / fid
    d.mkdir(parents=True, exist_ok=True, mode=0o700)
    return d


def write_json(path, record):
    path = Path(path)
    tmp = path.with_name("." + path.name + ".tmp")
    with tmp.open("w") as f:
        json.dump(record, f, ensure_ascii=False, separators=(",", ":"))
        f.flush()
        os.fsync(f.fileno())
    tmp.replace(path)
    fd = os.open(str(path.parent), os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def read_json(path):
    try:
        return json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return None


def out(obj, rc=0):
    print(json.dumps(obj, ensure_ascii=False, separators=(",", ":")))
    return rc


# ---- the window -----------------------------------------------------------------
def tmux(sock, *args):
    tm = os.environ.get("FLEET_GATE_TMUX", "tmux")
    argv = [tm] + (["-L", sock] if sock else []) + list(args)
    try:
        p = subprocess.run(argv, capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return None
    return p.stdout if p.returncode == 0 else None


LW_ROW = re.compile(r"^@[0-9]+:\$[0-9]+:[^ ]+ ")
LW_FMT = "#{window_id}:#{session_id}:#{session_name} #{window_id}|#{@fleet_id}"
MACHINE_CONF = "# claude-fleet — this machine's ONE config file".encode()


def fleet_labels():
    """fleet_each_conf (bin/fleet-client-core.sh) without a shell: the socket
    label of every fleet configured on this login, in its order — fleets/<s>/conf
    first (a name with a `.` and the machine's own config stranded there are not
    fleets), then a legacy flat <s>.conf no new-layout conf replaces. KEEP IN
    SYNC with that function; fleet-gate-locate-selftest.py holds the two together."""
    root = Path(os.environ.get("FLEET_CONF_DIR") or Path.home() / ".config/claude-fleet")
    if not root.is_dir():
        return []
    names = []
    try:
        for d in sorted(p for p in (root / "fleets").iterdir() if not p.name.startswith(".")) if (root / "fleets").is_dir() else []:
            conf = d / "conf"
            if not d.is_dir() or not conf.is_file() or "." in d.name:
                continue
            try:
                with conf.open("rb") as f:
                    if f.readline().startswith(MACHINE_CONF):
                        continue
            except OSError:
                pass  # the shell's `read … || true`: an unreadable conf is still a fleet
            names.append(d.name)
        for conf in sorted(p for p in root.iterdir() if p.name.endswith(".conf") and not p.name.startswith(".")):
            name = conf.name[:-5]
            if (conf.is_file() and name not in ("fleet", "shell", "hub-defaults")
                    and not (root / "fleets" / name / "conf").is_file()):
                names.append(name)
    except OSError:
        pass
    return names


def locate_native(fid):
    """fleet_id_window (bin/fleet-lib.sh) in this process: one tmux per fleet
    instead of a bash that sources the whole library (≈19 processes on an empty
    login, ≈44 on a busy one — the timer sweep asked it once per contract).
    The same answer: fleet_sockets' own liveness test and the scan in ONE tmux
    command list (a failed `has-session` runs nothing after it), fleet_lw's
    rule (a view session's rows dropped, a window once), fleet_win_for_fid's
    refusal of an identity two windows carry. Reads only."""
    if not FID_RE.fullmatch(fid):
        return None
    for label in fleet_labels():
        try:
            p = subprocess.run(["tmux", "-L", label, "has-session", "-t", label, ";",
                                "list-windows", "-a", "-F", LW_FMT],
                               capture_output=True, encoding="utf-8", errors="replace", timeout=10)
        except (OSError, subprocess.SubprocessError):
            continue
        if p.returncode != 0:
            continue
        hits, seen = [], set()
        for line in p.stdout.split("\n"):
            if LW_ROW.match(line):
                head, _, line = line.partition(" ")
                wid, _, session = head.split(":", 2)
                if "@view-" in session or wid in seen:
                    continue
                seen.add(wid)
            wid, bar, carried = line.partition("|")
            if line and (carried if bar else line) == fid:
                hits.append(wid)
        if len(hits) == 1:
            return label, hits[0]
    return None


def locate(fid):
    """(socket, window) for a fleet_id on this login, or None."""
    seam = os.environ.get("FLEET_GATE_WIN_CMD")
    if not seam and os.environ.get("FLEET_GATE_LOCATE_NATIVE", "1") != "0":
        return locate_native(fid)
    argv = shlex.split(seam) + [fid] if seam else [
        "bash", "-c", '. "$1/fleet-lib.sh" >/dev/null 2>&1; fleet_id_window "$2"', "gate", str(BIN), fid]
    try:
        p = subprocess.run(argv, capture_output=True, text=True, timeout=20)
    except (OSError, subprocess.SubprocessError):
        return None
    line = p.stdout.strip().splitlines()[0] if p.returncode == 0 and p.stdout.strip() else ""
    if "\t" not in line:
        return None
    sock, win = line.split("\t", 1)
    return sock, win.strip()


def window(fid):
    """The window's facts as a dict, or None (no such window)."""
    loc = locate(fid)
    if loc is None:
        return None
    sock, win = loc
    raw = tmux(sock, "display-message", "-p", "-t", win, WIN_FMT)
    if raw is None:
        return None
    vals = raw.rstrip("\n").split("\t")
    vals += [""] * (len(WIN_KEYS) - len(vals))
    w = dict(zip(WIN_KEYS, vals))
    w.update(sock=sock, win=win, fid=fid)
    w["agent"] = w["agent"] or "claude"
    w["sid"] = w["codex_sid"] if w["agent"] == "codex" else w["cc_sid"]
    try:
        st = json.loads(w["agent_status"]) if w["agent_status"].startswith("{") else {}
    except ValueError:
        st = {}
    w["word"] = st.get("state", "") if isinstance(st, dict) else ""
    w["word_ts"] = st.get("ts") if isinstance(st, dict) and isinstance(st.get("ts"), (int, float)) else 0
    return w


def busy_of(w):
    """'' when the session can take a sentence now, else why not (busy · asking)."""
    if w["parked"]:
        return ""
    if w["state"] == "needs" or w["word"] == "blocked":
        return "asking"
    if (w["state"] == "working" or w["word"] == "working"
            or (w["state"] == "looping" and w["word"] not in ("idle", "done"))):
        return "busy"
    return ""


def codex_api():
    """The Codex road's two calls: identity(pane, socket) and client(remote)."""
    seam = os.environ.get("FLEET_GATE_CODEX")
    if seam:
        import runpy
        g = runpy.run_path(seam)
        return g["identity"], g["client"]
    import runpy
    sess = runpy.run_path(str(BIN / "fleet-codex-session.py"))
    rpc = runpy.run_path(str(BIN / "fleet-codex-rpc.py"))
    return sess["identity"], (lambda remote: rpc["Client"](remote, timeout=5))


def codex_version(client):
    m = re.search(r"/(\d+)\.(\d+)\.(\d+)", str((getattr(client, "initialized", None) or {}).get("userAgent", "")))
    return tuple(int(x) for x in m.groups()) if m else None


def execution_reason(w=None, fid=None, *, fresh=False):
    """Local stop admission, including sessions whose window has disappeared.

    Old sessions do not gain a Hub dependency. An explicit protocol marker
    cannot fall back to legacy behavior when its local binding is missing.
    """
    from fleet_task_execution import check_session, refresh_session, FenceRefused
    raw = (w or {}).get("task_execution")
    try:
        expected = json.loads(raw) if raw else None
        if raw and not isinstance(expected, dict):
            return "task_execution_refused"
        check = refresh_session if fresh else check_session
        check(fid or (w or {}).get("fid", ""), conf_dir=conf_dir(),
              expected=expected, controlled=bool(raw))
        return ""
    except (FenceRefused, OSError, ValueError):
        return "task_execution_refused"


def start_blocked(w):
    """A window the web opened whose agent never came up (task YASF): no
    conversation id, no status word, past FLEET_GATE_START_SECS (60) since it
    was made. The web's start always carries its first sentence, so a healthy
    one has its conversation within seconds; nobody sits at its terminal to
    press the prompt it waits on instead (an upgrade picker, a trust question,
    a login page) — so it is said as that, never as "checking" forever or
    "your machine is unreachable". A terminal's own session (no seed, a person
    at it) is never judged."""
    if w is None or w["origin"] != "web" or w["parked"] or w["state"] == "exited" or w["sid"] or w["word"]:
        return False
    if w["agent"] == "claude" and w["mod_alive"]:
        return False
    born = next((int(v) for v in (w.get("born", ""), w.get("created", "")) if v.isdigit()), 0)
    return bool(born) and now() - born >= num_env("FLEET_GATE_START_SECS", 60)


SCREEN_MAX = 600


def screen_of(w):
    """What the window shows, for the person and the operator: its visible
    text, blank lines dropped, at most SCREEN_MAX characters."""
    raw = tmux(w["sock"], "capture-pane", "-p", "-t", w["pane"] or w["win"]) or ""
    lines = [re.sub(r"[\x00-\x08\x0b-\x1f\x7f]", "", l).rstrip() for l in raw.splitlines()]
    text = "\n".join(l for l in lines if l.strip())
    return text[:SCREEN_MAX]


def start_alert(w, screen):
    """One alert per window on its login's fleet (the hub carries it on the
    rows' notices): a prompt nobody answers is a way to break the fleet the
    operator has to hear about, the first time."""
    mark = fid_dir(w["fid"]) / "start-blocked"
    if mark.exists():
        return
    try:
        mark.write_text(str(int(now())))
    except OSError:
        return
    first = next((l.strip() for l in screen.splitlines() if l.strip()), "")
    msg = "%s 会话没能启动：停在「%s」上，网页里按不了" % (w["agent"], first[:80] or "一个提示")
    try:
        subprocess.run(["bash", os.environ.get("FLEET_GATE_ALERTS") or str(BIN / "fleet-alerts.sh"),
                        "event", "-L", w["sock"], "breakage", msg],
                       capture_output=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        pass


def can_talk(w):
    """(True, '') or (False, why): may the web say a sentence into this session?"""
    if w is None:
        return False, "no_session"
    why = execution_reason(w)
    if why:
        return False, why
    continuation = fallback.view(fallback_api(), w)
    if continuation and continuation["state"] != "continued":
        return False, "quota_continuation"
    if w["agent"] not in ("claude", "codex"):
        return False, "agent"
    if w["parked"]:
        return True, ""          # its next start is the current agent with the current mod
    if w["state"] == "exited":
        return False, "exited"
    if start_blocked(w):
        return False, "start_blocked"
    if w["agent"] == "claude":
        if w["mod_accept"] != ACCEPT and not w["sid"] and not w["word"]:
            return False, "checking"     # not up yet: start_blocked once it has had its minute
        return (True, "") if w["mod_accept"] == ACCEPT else (False, "old_version")
    try:
        identity, client = codex_api()
        data = identity(w["pane"], w["sock"])
        # A newly launched app-server publishes its identity after the window
        # exists. Absence is not evidence of an old binary; keep sends refused
        # while the view allows the person to draft through discovery.
        if not data or not data.get("remote"):
            return False, "checking"
        if not str(data["remote"]).startswith("unix://"):
            return False, "unreachable"
        c = client(data["remote"])
        try:
            v = codex_version(c)
        finally:
            c.close()
        if v is None:
            return False, "checking"
        return (True, "") if v[:2] >= CODEX_MIN else (False, "old_version")
    except Exception:  # noqa: BLE001 — an unreachable server is read-only for now
        return False, "unreachable"


# ---- watched: a person looking at the window --------------------------------------
def watched(w):
    """A terminal client (not control mode) whose current window is this one."""
    raw = tmux(w["sock"], "list-clients", "-F", "#{client_control_mode}\t#{window_id}")
    if not raw:
        return False
    for line in raw.splitlines():
        ctl, _, wid = line.partition("\t")
        if ctl != "1" and wid.strip() == w["win"]:
            return True
    return False


# ---- records ---------------------------------------------------------------------
def records(fid):
    d = gate_root() / fid
    rows = []
    for p in sorted(d.glob("*.json")) if d.is_dir() else []:
        r = read_json(p)
        if isinstance(r, dict) and r.get("delivery"):
            r["_path"] = str(p)
            rows.append(r)
    rows.sort(key=lambda r: (r.get("at", 0), r.get("delivery", "")))
    return rows


def save(r):
    path = r.pop("_path", None) or str(fid_dir(r["fid"]) / ("%d-%s.json" % (int(r["at"] * 1000), r["delivery"])))
    write_json(path, r)
    r["_path"] = path


def lock(fid, *, timeout=None):
    f = (fid_dir(fid) / ".lock").open("a")
    try:
        if timeout is None:
            fcntl.flock(f, fcntl.LOCK_EX)
        else:
            until = time.monotonic() + timeout
            while True:
                try:
                    fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    if time.monotonic() >= until:
                        raise TimeoutError("session input cleanup is still busy")
                    time.sleep(.02)
    except BaseException:
        f.close()
        raise
    return f


def close_hold(fid):
    """Read under lock(fid), shared by all automatic closing roads."""
    from fleet_reap_policy import report_hold
    if report_hold(fid):
        return "report-pending"
    reason = pending_words_reason(fid)
    if reason:
        return reason
    draft = fid_dir(fid) / "park-input.txt"
    if draft.exists() and draft.stat().st_size:
        return "draft"
    return ""


def pending_words_reason(fid):
    for r in records(fid):
        if r.get("state") not in ("queued", "trying", "native", "waking"):
            continue
        # An interrupted legacy send has no receipt. It is neither a proven
        # queued message nor a composer draft; retain it without blind replay.
        if r.get("legacy") and r.get("state") == "native":
            return "delivery_uncertain:" + r["delivery"]
        return "words_waiting"
    return ""


def legacy_deliver(a):
    """Admit legacy inbox/app-server words without requiring a newer native API.

    The existing delivery adapters still send them. The gate receipt orders
    admission against closing; an uncertain send stays visible for inspection.
    """
    text = sys.stdin.read()
    # Peer/report envelopes predate UUID gate deliveries (e.g. local:peer#...).
    # Derive a stable filename-safe receipt without changing the sender's ID.
    delivery = str(uuid.uuid5(uuid.NAMESPACE_URL, "fleet:legacy:" + a.delivery)) if a.delivery else str(uuid.uuid4())
    if not text:
        return 1
    why = execution_reason(window(a.fid), a.fid, fresh=True)
    if why:
        print(why)
        return 1
    with lock(a.fid):
        w = window(a.fid)
        why = execution_reason(w, a.fid)
        if why:
            print(why)
            return 1
        if w is None:
            print("session closed before message admission")
            return 3
        if w.get("parked") or w.get("park_start"):
            print("session parked before message admission")
            return 3  # the caller's durable queue retries through fleet_park_wake
        known = find(records(a.fid), delivery)
        if known and known.get("state") != "returned":
            print(known.get("why") or "previous admission")
            return 0 if known.get("state") == "sent" else 3
        from fleet_reap_policy import work_changed_locked
        work_changed_locked(a.fid, w.get("task", ""))
        r = dict(fid=a.fid, delivery=delivery, at=now(), state="native", legacy=True,
                 sid=w["sid"], agent=w["agent"], text=text, images=[], why="legacy-admission")
        if known:
            # A returned admission retries the same receipt. A second file
            # would leave find() reading the earlier returned state forever,
            # causing every replay after success to inject the words again.
            r["_path"] = known["_path"]
            r["at"] = known["at"]
            text = r["text"] = known["text"]
        save(r)
        p = subprocess.run(["bash", "-c", '. "$1/fleet-lib.sh"; words=$(cat); '
                            '_fleet_agent_deliver_native "$2" "$3" "$words" "$4"; rc=$?; '
                            'printf "%s\\n" "$FLEET_DELIVER_NOTE"; exit "$rc"',
                            "gate-delivery", str(BIN), w["win"], w["sock"], a.sender],
                           input=text, text=True, capture_output=True, timeout=60)
        r.update(state="sent" if p.returncode == 0 else "returned", why=p.stdout.strip(),
                 sent_at=now(), returned_at=now())
        save(r)
        print(r["why"])
        return p.returncode


def prompt_input(payload):
    """The installed UserPromptSubmit road, shared by both agent engines."""
    if not isinstance(payload, dict) or payload.get("hook_event_name") != "UserPromptSubmit":
        return
    # A lifecycle /exit is not new work. In particular it must never wait for
    # the park holder which is waiting for that same native exit.
    if str(payload.get("prompt", "")).strip() in ("/exit", "/quit"):
        return
    pane = os.environ.get("TMUX_PANE", "")
    if not pane or not os.environ.get("TMUX"):
        return
    fid = (tmux("", "display-message", "-p", "-t", pane, "#{@fleet_id}") or "").strip()
    if not FID_RE.fullmatch(fid):
        return
    # Memory stamp first: failed persistence is never terminal completion.
    tmux("", "set-option", "-w", "-t", pane, "@reap_work_pending", "1")
    with lock(fid):
        w = window(fid)
        if not w or (w.get("pane") != pane):
            return
        from fleet_reap_policy import work_changed_locked
        work_changed_locked(fid, w.get("task", ""))
        tmux("", "set-option", "-wu", "-t", pane, "@reap_work_pending")


def compose(r):
    text = r["text"]
    pics = [p for p in r.get("images") or [] if p]
    if pics:
        text += "\n\n" + "\n".join("[附图] " + p for p in pics)
    return text


def ret(r, why):
    r.update(state="returned", why=why, returned_at=now())
    save(r)
    log("returned", r, why)


def log(ev, r, why=""):
    try:
        d = conf_dir() / "logs"
        if d.is_dir():
            with (d / "session-gate.log").open("a") as f:
                f.write("%s %s fid=%s delivery=%s agent=%s state=%s why=%s\n" % (
                    time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now())), ev, r.get("fid", "-"),
                    r.get("delivery", "-"), r.get("agent", "-"), r.get("state", "-"), why or "-"))
    except OSError:
        pass


# ---- Claude: the mod's inbox slot --------------------------------------------------
def claude_inbox(w):
    label = Path(w["socket_path"]).name if w["socket_path"] else w["sock"]
    if not label or not re.fullmatch(r"%[0-9]+", w["pane"] or ""):
        return None
    d = conf_dir() / "global/mod-inbox" / label / w["pane"][1:]
    d.mkdir(parents=True, exist_ok=True, mode=0o700)
    return d


def claude_post(directory, request, wait):
    """One idle.v2 request in the pane's fixed slot; the mod's answer (a dict)."""
    seam = os.environ.get("FLEET_GATE_ACCEPT_CMD")
    if seam:
        p = subprocess.run(shlex.split(seam), input=json.dumps(request), capture_output=True, text=True, timeout=60)
        try:
            return json.loads(p.stdout)
        except ValueError:
            return dict(state="unknown", reason="seam")
    base = Path(directory) / "idle-accept"
    with base.with_suffix(".lock").open("a") as lk:
        try:
            fcntl.flock(lk, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return dict(state="rejected", reason="accept_slot_busy")
        tmp = Path(directory) / ".idle-accept.tmp"
        paths = [base.with_suffix(x) for x in (".json", ".taken", ".done")]
        try:
            for path in paths:
                path.unlink(missing_ok=True)
            tmp.write_text(json.dumps(request))
            tmp.replace(paths[0])
            deadline = time.monotonic() + wait
            while time.monotonic() < deadline:
                done = read_json(paths[2])
                if done is not None:
                    if done.get("ok") is not True:
                        return dict(state="rejected", reason="mod_refused:" + str(done.get("error", ""))[:80])
                    if done.get("nonce") != request["nonce"] or done.get("delivery_id") != request["delivery_id"]:
                        return dict(state="unknown", reason="mod_answer_mismatch")
                    return done
                time.sleep(.05)
            try:
                # never taken: the same rename the mod claims with, so one side wins
                paths[0].rename(base.with_suffix(".cancelled"))
                return dict(state="rejected", reason="not_taken")
            except FileNotFoundError:
                return dict(state="unknown", reason="entry_unanswered")
        finally:
            for path in [tmp, *paths, base.with_suffix(".cancelled")]:
                path.unlink(missing_ok=True)


def claude_transcript(sid):
    root = Path(os.environ.get("FLEET_CC_PROJECTS_DIR") or os.environ.get("CLAUDE_PROJECTS_DIR")
                or Path.home() / ".claude/projects")
    hits = list(root.glob("*/" + sid + ".jsonl")) if sid else []
    return hits[0] if len(hits) == 1 else None


def claude_receipt(directory, delivery, sid):
    """True (delivered) · False (not in the conversation) · None (cannot tell)."""
    if directory is not None:
        r = read_json(Path(directory) / ("idle-accept-%s.receipt" % delivery))
        if isinstance(r, dict) and r.get("delivery_id") == delivery and r.get("state") == "accepted":
            return True
    t = claude_transcript(sid)
    if t is None:
        return None
    try:
        with open(t, "rb") as f:
            return (RECEIPT_PREFIX + delivery).encode() in f.read()
    except OSError:
        return None


REFUSAL_WHY = {"draft_present": "typing", "precheck_not_idle": "busy", "not_idle_at_entry": "busy",
               "session_changed": "busy", "accept_slot_busy": "busy", "not_taken": "busy",
               "not_submitted": "busy", "deadline_passed": "busy", "dropped_beneath": "busy"}


def claude_try(r, w):
    directory = claude_inbox(w)
    if directory is None:
        return "queued", "no_inbox"
    if r.get("state") == "trying":
        # settle the earlier attempt before anything new: never a blind resend
        got = claude_receipt(directory, r["delivery"], w["sid"] or r.get("sid", ""))
        if got:
            return "sent", "receipt"
        if now() < r.get("deadline", 0) + ACCEPT_GRACE + ACCEPT_POLL:
            return "trying", "unsettled"
        if got is None and w["sid"]:
            return "trying", "receipt_unreadable"
        # past its deadline the mod drops it at entry: it never ran
    request = dict(accept=ACCEPT, nonce=uuid.uuid4().hex, delivery_id=r["delivery"], text=compose(r),
                   deadline=now() + ACCEPT_WINDOW)
    r.update(state="trying", nonce=request["nonce"], deadline=request["deadline"], tries=r.get("tries", 0) + 1,
             method="mod/idle.v2", last=now())
    save(r)
    refused = execution_reason(w, r["fid"])
    if refused:
        return "returned", refused
    done = claude_post(directory, request, ACCEPT_WINDOW + ACCEPT_GRACE + ACCEPT_POLL)
    st, why = done.get("state"), str(done.get("reason") or "")
    if st == "accepted" and done.get("turn_id"):
        r["turn"] = done["turn_id"]
        return "sent", why
    if st == "rejected":
        return "queued", REFUSAL_WHY.get(why, why or "busy")
    return "trying", why or "unknown"


# ---- Codex: its own queue -------------------------------------------------------------
def codex_receipt(client, sid, delivery, pages=20):
    cursor = None
    for _ in range(pages):
        params = dict(threadId=sid, limit=50, sortDirection="desc", itemsView="summary")
        if cursor:
            params["cursor"] = cursor
        try:
            page = client.call("thread/turns/list", params)
        except ValueError as e:
            if "not supported" not in str(e) or cursor:
                raise
            turns = client.call("thread/read", dict(threadId=sid, includeTurns=True))["thread"].get("turns") or []
            return any(i.get("type") == "userMessage" and i.get("clientId") == delivery
                       for t in turns for i in t.get("items") or [])
        for t in page.get("data") or []:
            if any(i.get("type") == "userMessage" and i.get("clientId") == delivery for i in t.get("items") or []):
                return True
        cursor = page.get("nextCursor")
        if not page.get("data") or not cursor:
            return False
    return None


def codex_queued(client, sid, delivery):
    cursor = None
    for _ in range(20):
        params = dict(threadId=sid, limit=50)
        if cursor:
            params["cursor"] = cursor
        page = client.call("thread/queue/list", params)
        for q in page.get("data") or []:
            if q.get("clientUserMessageId") == delivery:
                return q.get("id")
        cursor = page.get("nextCursor")
        if not cursor:
            return None
    return None


def codex_try(r, w):
    identity, mkclient = codex_api()
    data = identity(w["pane"], w["sock"])
    if not data or not str(data.get("remote", "")).startswith("unix://"):
        return "queued", "unreachable"
    sid = data.get("session_id") or w["sid"]
    client = mkclient(data["remote"])
    try:
        v = codex_version(client)
        if v is None or v[:2] < CODEX_MIN:
            return "returned", "old_version"
        if r.get("state") in ("trying", "native"):
            receipt = codex_receipt(client, sid, r["delivery"])
            if receipt:
                return "sent", "receipt"
            qid = codex_queued(client, sid, r["delivery"])
            if qid is not None:
                if r.pop("codex_receipt_pending_since", None) is not None:
                    save(r)
                return start_queued(client, sid, qid, r, w)
            if r.get("state") == "native":
                # The native client can take the queue entry between these two
                # reads, before thread/turns/list exposes its clientId. Absence
                # alone does not prove it was dropped. Observe the same delivery
                # for a bounded interval; never add an uncertain one again.
                missing_since = r.setdefault("codex_receipt_pending_since", now())
                if receipt is False and now() - missing_since >= CODEX_RECEIPT_GRACE:
                    return "returned", "dropped"
                save(r)
                return "native", "busy"
        r.update(state="trying", tries=r.get("tries", 0) + 1, method="thread/queue", last=now(), sid=r.get("sid") or sid)
        save(r)
        refused = execution_reason(w, r["fid"])
        if refused:
            return "returned", refused
        try:
            q = client.call("thread/queue/add", dict(threadId=sid, clientUserMessageId=r["delivery"],
                                                     input=[dict(type="text", text=compose(r))]))["queuedSubmission"]
        except ValueError:
            return "queued", "native_add_refused"
        return start_queued(client, sid, q.get("id"), r, w)
    finally:
        client.close()


def start_queued(client, sid, qid, r, w=None):
    refused = execution_reason(w or window(r["fid"]), r["fid"])
    if refused:
        # This exact entry belongs to this delivery. A stop during queue/add
        # must not leave it waiting for the native UI's next automatic start.
        try:
            client.call("thread/queue/delete", dict(threadId=sid, queuedSubmissionId=qid))
        except (OSError, ValueError, TimeoutError):
            pass  # runtime termination still owns cleanup; never claim exit
        return "returned", refused
    try:
        turn = client.call("thread/queue/start", dict(threadId=sid, queuedSubmissionId=qid))["turn"]
    except ValueError as e:
        # answering: it waits in Codex's own queue and starts when the turn ends
        return ("native", "busy") if CODEX_NOT_IDLE in str(e) else ("native", "start_refused")
    r["turn"] = (turn or {}).get("id")
    return "sent", "native_started"


# ---- one session's tick ------------------------------------------------------------
def settle(fid, wait_new=None):
    """Deliver what is due for one session: the oldest live record only. Returns the
    record that was `wait_new` (by delivery id) after the pass, if given."""
    queue_secs = num_env("FLEET_GATE_QUEUE_SECS", 1800)
    # Network refresh precedes the FID lock; stop never waits behind it. Idle
    # status reads with no pending input do not need an authority round trip.
    pending = any(r.get("state") in ("queued", "trying", "native", "waking") for r in records(fid))
    refresh_error = execution_reason(window(fid), fid, fresh=True) if pending else ""
    with lock(fid):
        rows = records(fid)
        t = now()
        for r in rows:          # prune what the page no longer needs
            if (r.get("state") == "sent" and t - r.get("sent_at", t) > KEEP_SENT) or \
               (r.get("state") == "returned" and t - r.get("returned_at", t) > KEEP_RETURNED):
                Path(r["_path"]).unlink(missing_ok=True)
        live = [r for r in rows if r.get("state") in ("queued", "trying", "native", "waking")]
        w = window(fid)
        why = execution_reason(w, fid)
        if why:
            for r in live:
                ret(r, why)
            return find(rows, wait_new)
        if refresh_error:
            return find(rows, wait_new)  # offline is not delivery or cancellation
        if w is None:
            for r in live:
                ret(r, "no_session")
            return find(rows, wait_new)
        fallback.maybe_start(fallback_api(), w, rows)
        continuation = fallback.view(fallback_api(), w)
        if continuation and continuation["state"] != "continued":
            return find(rows, wait_new)
        for r in live:
            if r.get('wake_why') == '定时':
                import fleet_park_wake
                if fleet_park_wake.retire_cancelled(r, w):
                    continue
            if r.get("sid") and w["sid"] and r["sid"] != w["sid"] and not w["parked"]:
                fresh = read_json(str(wake_path(fid, r['delivery'])) + '.fresh') or {}
                if (r['state'] == 'waking' and fresh.get('old_sid') == r['sid']
                        and fresh.get('new_sid', w['sid']) == w['sid']):
                    if fresh.get('new_sid'):
                        r['sid'] = w['sid']
                        save(r)
                else:
                    ret(r, "session_changed")  # an unrelated /clear never gets the queued words
            elif (r.get("state") == "queued" and t - r.get("at", t) > queue_secs
                  and r.get('wake_why') != '定时'):
                # A timer's round has no page to go back to: returned, the loop
                # simply stops (BREAK-IT park-early-wake-loses-loop). It waits
                # for idle, as Claude Code's own timer does; a /clear (above) or a
                # stop (retire_cancelled) still takes it back.
                ret(r, "expired")
        live = [r for r in live if r.get("state") in ("queued", "trying", "native", "waking")]
        if not live:
            return find(rows, wait_new)
        r = live[0]
        if r.get("legacy"):
            return find(rows, wait_new)  # uncertain old-adapter send: never replay blindly
        # A starting engine may have cleared parked but has no native identity
        # yet (or has already fallen back to the ordinary recovery page). Its
        # owned seed is settled only by this launch's receipt/failure/deadline,
        # not by the live-message admission check or a retained conversation ID.
        ok, why = (True, "") if r.get("state") == "waking" else can_talk(w)
        if not ok:
            for x in live:
                ret(x, why)
            return find(rows, wait_new)
        st, why = deliver(r, w)
        if st == "sent":
            r.update(state="sent", why="", sent_at=now(), how=why)
            save(r)
            log("sent", r, why)
        elif st == "returned":
            ret(r, why)
        else:
            if r.get("state") != st or r.get("why") != why:
                r.update(state=st, why=why)
                save(r)
        return find(rows, wait_new)


def find(rows, delivery):
    if not delivery:
        return None
    return next((r for r in rows if r.get("delivery") == delivery), None)


def deliver(r, w):
    """(state, why) after one attempt: sent · queued · trying · native · waking · returned."""
    why = execution_reason(w, r["fid"])
    if why:
        return "returned", why
    if r.get("state") == "waking" or w["parked"] or r.get("wake_retry_at"):
        return wake_try(r, w)
    b = busy_of(w)
    if b == "asking" and r.get("state") == "queued":
        return "queued", b                     # the question first: the page shows its card
    if w["agent"] == "codex":
        return codex_try(r, w)                 # answering: it waits in Codex's own queue
    if b == "busy" and timer_after_turn(r, w):
        b = ""
    if b and r.get("state") == "queued":
        return "queued", b
    return claude_try(r, w)


TIMER_ASK_EVERY = 60   # a timer round asks the mod at most this often while it reads busy


def timer_after_turn(r, w):
    """A timer's round, the window's main turn ended (the Stop hook wrote done /
    looping) and 7501's `working` has stood still past FLEET_STATE_PRIMARY_SECS
    (120) — a Bash-tool job or a background subagent going on behind an idle
    prompt («1 shell still running»), not a turn: a running turn re-reports on
    every step. Claude Code's own timer fires on main-turn idle whatever runs
    behind it, so the Fleet copy asks the mod's idle.v2 (no main turn running, no
    draft — checked again at the engine's entry) instead of waiting for the job;
    a refusal stays queued and is asked again at most every TIMER_ASK_EVERY s
    (BREAK-IT park-early-wake-loses-loop: a loop sat 30 h behind one shell)."""
    t = now()
    return (r.get("wake_why") == "定时" and w["state"] in ("done", "looping")
            and t - (w.get("word_ts") or 0) >= num_env("FLEET_STATE_PRIMARY_SECS", 120)
            and t - r.get("last", 0) >= TIMER_ASK_EVERY)


# ---- park / wake ----------------------------------------------------------------------
def wake_path(fid, delivery):
    return fid_dir(fid) / ("wake-%s.txt" % (delivery or "bare"))


def wake_try(r, w):
    wake_secs = num_env("FLEET_GATE_WAKE_SECS", 20)
    seed = wake_path(r["fid"], r["delivery"])
    if r.get("state") == "waking":
        deferred = read_json(str(seed) + ".deferred")
        if deferred:
            r['wake_retry_at'] = deferred['retry_at']
            if deferred.get('queued_at'):
                r['wake_queued_at'] = deferred['queued_at']
            return "queued", deferred['deferred']
        failed = read_json(str(seed) + ".meta.failed")
        if failed:
            return "returned", failed.get('failure', 'launch_failed')
        if Path(str(seed) + ".launched").exists():
            return "sent", "woken"
        # New wrappers queue for at most 60s BEFORE the native start deadline.
        admitted = Path(str(seed) + '.admitted')
        if admitted.exists():
            age = now() - (read_json(admitted) or {}).get('at', now())
        else:
            age = now() - r.get('wake_at', now()) - (60 if (read_json(str(seed) + '.meta') or {}).get('guarded') else 0)
        if age <= wake_secs:
            return "waking", "waking"
        # not up in time: take the seed back (the wrapper claims it by the same
        # rename, so one side wins) — taken = it is starting, wait for it
        try:
            seed.rename(str(seed) + ".cancelled")
        except FileNotFoundError:
            if Path(str(seed) + ".taken").exists() and age <= wake_secs * 3:
                return "waking", "starting"
            if Path(str(seed) + ".launched").exists():
                return "sent", "woken"
        else:
            tmux(w["sock"], "set-option", "-wu", "-t", w["win"], "@park_wake")
        park_log(r["fid"], "fail", r.get("wake_why", "网页"), now() - r.get("wake_at", now()),
                 "wake_timeout", r.get("wake_next", 0))
        r['wake_failure_logged'] = True
        return "returned", "wake_timeout"
    if now() < r.get('wake_retry_at', 0):
        return "queued", r.get('why', 'deferred')
    if r.get('wake_retry_at') and not w['parked']:
        return 'queued', 'wake_pending'
    for suffix in ('.deferred', '.meta.failed', '.error', '.admitted', '.fresh'):
        Path(str(seed) + suffix).unlink(missing_ok=True)
    r.pop('wake_retry_at', None)
    seed.write_text(compose(r))
    r.update(state="waking", wake_at=now(), method="wake", tries=r.get("tries", 0) + 1)
    save(r)
    log("wake", r, "seed")
    requested = wake_request(w, seed, r.get("wake_why", "网页"), r.get("wake_next"), r.get('wake_queued_at'))
    if not requested.get("ok"):
        seed.unlink(missing_ok=True)
        return "queued", requested["why"]
    # the wrapper polls; give it a moment so a quick start answers `sent` at once
    end = time.monotonic() + min(wake_secs, float(os.environ.get("FLEET_GATE_WAKE_WAIT", "3")))
    while time.monotonic() < end:
        if Path(str(seed) + ".launched").exists():
            return "sent", "woken"
        time.sleep(.1)
    return "waking", "waking"


def park_log(fid, act, why, secs=0, result="ok", next_at=0, started=0, *, rss_mb=None):
    """Only actions, never a polling skip. One append ≤ PIPE_BUF."""
    row = dict(ts=int(now()), fid=fid, act=act, why=why, secs=round(secs, 3),
               result=result, next=next_at, started=started)
    if act == "park":
        row["rss_mb"] = rss_mb  # MiB; unknown remains JSON null, never zero.
    try:
        directory = conf_dir() / "logs"
        directory.mkdir(parents=True, exist_ok=True)
        fd = os.open(directory / "park.ndjson", os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        try:
            os.write(fd, (json.dumps(row, ensure_ascii=False) + "\n").encode())
        finally:
            os.close(fd)
    except OSError:
        pass


def presence(w):
    """Recent first-person input / an open web page; missing evidence is conservative.

    @park_presence is an epoch: the web / keyboard reader refreshes it, peer
    messages never do. Browser-owned human work already holds the bg gate.
    """
    import fleet_reap_policy
    stamp = w.get("presence", "")
    return not stamp.isdigit() or now() - int(stamp) < fleet_reap_policy.park_presence_secs()


def park_background(w):
    seam = os.environ.get("FLEET_GATE_BG_CMD")
    if w["agent"] == "codex" and not seam:
        from fleet_worker_life import child_busy
        try:
            return "bg" if child_busy(w["sock"], w["win"], reap=True) else ""
        except (TimeoutError, subprocess.TimeoutExpired):
            return "bg_probe_timeout"
        except (OSError, ValueError, KeyError, EOFError, subprocess.SubprocessError):
            return "bg_probe_unknown"
    argv = shlex.split(seam) if seam else [
        "bash", "-c", '. "$1/fleet-lib.sh" >/dev/null 2>&1; '
        'fleet_window_bg_busy "$2" "$3" "" 1', "park-bg", str(BIN), w["sock"], w["win"]]
    env = dict(os.environ)
    # These helpers inherit the window's server, never the caller's socket.
    if w.get("socket_path"):
        env["TMUX"] = w["socket_path"] + ",0,0"
    try:
        p = subprocess.run(argv, capture_output=True, timeout=15, env=env)
        return "" if p.returncode == 1 and not p.stdout and not p.stderr else "bg" if p.returncode == 0 else "bg_probe_unknown"
    except subprocess.TimeoutExpired:
        return "probe_timeout:claude_background"
    except (OSError, subprocess.SubprocessError):
        return "bg_probe_unknown"


TASK_ID_RE = re.compile(r"<task-id>([^<\s]+)</task-id>")


def park_bg_agents(w):
    """The background subagents (Agent run_in_background) of this conversation
    that have not ended — they run INSIDE the agent's process, so the Bash probe
    (park_background) never sees them, park.v1 proves only the main turn idle,
    and a pending /loop waives 7501's `working`: an /exit would end them half-way
    (BREAK-IT park-kills-bg-agent). Read from the conversation's own transcript:
    a launch (toolUseResult.status async_launched) with no <task-notification>
    naming its id since, whose subagent transcript (<sid>/subagents/agent-<id>.jsonl)
    moved within FLEET_BG_STALE_SECS (21600, the Bash probe's knob) — one that
    went quiet that long is a dead process's leftover, as background_stale says
    of a shell. An agent whose adapter has no such transcript (bg_agent_probe
    empty: Codex asks its own inventory) is never held here. Unreadable ⇒ []."""
    import fleet_agent_adapter
    if fleet_agent_adapter.ADAPTERS.get(w["agent"], {}).get("bg_agent_probe") != "transcript":
        return []
    t = claude_transcript(w["sid"])
    if t is None:
        return []
    launched, ended = {}, set()
    try:
        with open(t, "rb") as f:
            for raw in f:
                if b"async_launched" not in raw and b"<task-id>" not in raw:
                    continue
                try:
                    row = json.loads(raw)
                except ValueError:
                    continue
                res = row.get("toolUseResult") if isinstance(row, dict) else None
                if isinstance(res, dict) and res.get("status") == "async_launched" and res.get("agentId"):
                    launched[str(res["agentId"])] = row.get("timestamp")
                    continue
                if row.get("type") != "user":
                    continue
                content = (row.get("message") or {}).get("content")
                texts = [content] if isinstance(content, str) else [
                    c.get("text") or c.get("content") for c in content or [] if isinstance(c, dict)]
                for text in texts:
                    if isinstance(text, str) and "<task-notification>" in text:
                        ended.update(TASK_ID_RE.findall(text))
    except OSError:
        return []
    stale = num_env("FLEET_BG_STALE_SECS", 21600)
    running = []
    for ident in launched:
        if ident in ended:
            continue
        side = t.parent / t.stem / "subagents" / ("agent-%s.jsonl" % ident)
        try:
            moved = side.stat().st_mtime
        except OSError:
            moved = t.stat().st_mtime if t.exists() else 0
        if not stale or now() - moved <= stale:
            running.append(ident)
    return running


def relay_request(w, request):
    """The 7501 relay owns the pty. No tmux keys and no Escape fallback."""
    path = w.get("relay", "")
    if not path:
        return dict(ok=False, why="no_relay")
    try:
        with socket.socket(socket.AF_UNIX) as c:
            c.settimeout(3)
            c.connect(path)
            c.sendall((json.dumps(request) + "\n").encode())
            raw = c.recv(4096)
        return json.loads(raw)
    except (TimeoutError, socket.timeout):
        return dict(ok=False, why="probe_timeout:relay_" + request.get("op", "unknown"))
    except (OSError, ValueError):
        return dict(ok=False, why="relay_unavailable")


def park_proof(w):
    seam = os.environ.get("FLEET_GATE_PARK_PROBE_CMD")
    if seam:
        try:
            p = subprocess.run(shlex.split(seam), capture_output=True, text=True, timeout=5)
            return json.loads(p.stdout) if p.returncode == 0 else dict(ok=False, why="probe_failed")
        except (OSError, ValueError, subprocess.SubprocessError):
            return dict(ok=False, why="probe_failed")
    import fleet_agent_adapter
    probe = fleet_agent_adapter.get(w["agent"], "park_probe")
    if probe == "native-input":
        return park_native_input(w)
    if probe != "inbox":
        return dict(ok=False, why="no_probe")
    directory = claude_inbox(w)
    if directory is None:
        return dict(ok=False, why="no_probe")
    for attempt in range(1, 3):
        answer = park_inbox_probe(directory)
        if not str(answer.get("why", "")).startswith("probe_timeout:"):
            return answer
        answer["attempts"] = attempt
    return answer


def park_inbox_probe(directory):
    """Bounded read-only probe; distinguish polling failure from a stuck handler."""
    nonce = uuid.uuid4().hex
    base = directory / ("%d-park-%s" % (int(now()), nonce))
    pending = Path(str(base) + ".json")
    write_json(pending, dict(query="park.v1", nonce=nonce, deadline=now() + 5))
    end = time.monotonic() + 5
    while time.monotonic() < end:
        answer = read_json(str(base) + ".done")
        if isinstance(answer, dict):
            for suffix in (".done", ".taken"):
                Path(str(base) + suffix).unlink(missing_ok=True)
            return answer
        time.sleep(.05)
    # Late probes are read-only; cancel when still unclaimed.
    pending.unlink(missing_ok=True)
    stage = "handler" if Path(str(base) + ".taken").exists() else "unclaimed"
    return dict(ok=False, why="probe_timeout:claude_inbox_" + stage)


def park_dialog(w):
    """Choice/permission dialogs never receive /exit, even with a stale done
    stamp or a loop. Claude treats it as a choice submission (C4), not an exit.
    Reuse the answerer's pending-question reader so the original words stay put.
    """
    if w["needs"] in ("ask", "question", "perm", "permission"):
        return True
    transcript = claude_transcript(w["sid"]) if w["agent"] == "claude" else None
    if transcript is None:
        return False  # the native idle proof below is still mandatory
    from fleet_needs_detail import pending_dialog
    return pending_dialog(str(transcript)) is not None


def park_native_input(w):
    # Retry a transient native deadline once. Every attempt reads identity,
    # thread, queue and composer afresh; a previous idle result is never reused.
    for _ in range(2):
        result = _park_native_input(w)
        if result.get("why") != "probe_timeout":
            return result
    return result


def _park_native_input(w):
    """The native background inventory already vetoed tools / goals / subagents.

    Re-read the current thread and queue, then the TUI's empty composer. The
    relay generation taken BEFORE this proof vetoes any intervening keystroke.
    Unknown input, a stale identity or an unreachable server always holds.
    """
    try:
        identity, mkclient = codex_api()
        data = identity(w["pane"], w["sock"])
        if not data or data.get("session_id") != w["sid"] or not str(data.get("remote", "")).startswith("unix://"):
            return dict(ok=False, why="changed")
        client = mkclient(data["remote"])
        try:
            thread = client.call("thread/read", dict(threadId=w["sid"]))["thread"]
            if thread.get("id") != w["sid"] or thread.get("status", {}).get("type") not in ("idle", "systemError"):
                return dict(ok=False, why="not_idle")
            if thread.get("status", {}).get("type") == "systemError":
                from fleet_worker_life import codex_idle_turn
                codex_idle_turn(client, dict(session_id=w["sid"], worktree=data["cwd"], transcript=data["transcript"]))
            queue = client.call("thread/queue/list", dict(threadId=w["sid"], limit=1))
            if queue.get("data") != [] or queue.get("nextCursor"):
                return dict(ok=False, why="words_waiting")
        finally:
            client.close()
        import runpy
        snap = runpy.run_path(str(BIN / "fleet-input.py"))["snapshot"](w["sock"], w["pane"], w["agent"])
        if snap.get("state") != "empty":
            return dict(ok=False, why="draft" if snap.get("state") == "draft" else "unknown_input")
        return dict(ok=True)
    except (TimeoutError, subprocess.TimeoutExpired):
        return dict(ok=False, why="probe_timeout")
    except Exception:  # noqa: BLE001 — a failed native read must never authorize exit
        return dict(ok=False, why="probe_failed")


def park_saved_mb(w):
    """C8's pane process-tree RSS in MiB; an unreadable sample stays unknown."""
    from fleet_park_metrics import process_trees
    try:
        from fleet_ps import rows
        rss, _, known = process_trees(rows("pid,ppid,rss,time"))(int(w.get("pane_pid") or 0))
        return round(rss, 1) if known else None
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def park(fid, why="idle", force=False):
    with lock(fid):
        result = park_locked(fid, why, force)
        w = window(fid)
        if w:
            tmux(w["sock"], "set-option", "-w", "-t", w["win"], "@park_refusal",
                 "" if result.get("ok") else str(result.get("why") or "unknown"))
            # when it was refused: the idle sweep backs off a Codex background
            # refusal on it (fleet-cleanup-idle.py PARK_BG_RETRY)
            tmux(w["sock"], "set-option", "-w", "-t", w["win"], "@park_refused_at",
                 "" if result.get("ok") else str(int(now())))
        return result


def stale_park(w):
    """A park that died half-way (task PMGT): @parked stamped, never held by the
    wrapper, and the native agent has spoken since. Only meaningful under the fid
    lock — a park in flight holds it, so a free lock means nobody is parking."""
    stamp = w.get("parked", "")
    if not stamp.isdigit() or w.get("park_held") or w.get("park_start") or w.get("park_wake"):
        return False
    return w["word"] in ("working", "blocked", "done", "idle") and w["word_ts"] > int(stamp)


def heal_locked(fid, w):
    for option in ("@parked", "@park_since", "@park_why", "@park_saved_mb"):
        tmux(w["sock"], "set-option", "-wu", "-t", w["win"], option)
    import fleet_park_wake
    try:
        fleet_park_wake.abort(fid)
    except (OSError, ValueError, KeyError, TypeError):
        pass
    park_log(fid, "fail", "heal", 0, "stale_parked")


def heal(fid):
    """Roll back a dead park's stamps; the session reads as what it is again."""
    with lock(fid):
        w = window(fid)
        if w is None or not stale_park(w):
            return dict(ok=True, healed=False)
        heal_locked(fid, w)
        return dict(ok=True, healed=True)


def park_locked(fid, why, force):
    import fleet_agent_adapter
    w = window(fid)
    if w is None:
        return dict(ok=False, why="no_session")
    if w["parked"] and stale_park(w):
        heal_locked(fid, w)
        w = window(fid)
        if w is None:
            return dict(ok=False, why="no_session")
    if w["parked"]:
        return dict(ok=True, already=True)
    if not w.get("wrap_ver", "").isdigit() or int(w["wrap_ver"]) < 1:
        return dict(ok=False, why="old_wrapper")
    health = read_json(fid_dir(fid) / 'park-health.json') or {}
    if health.get('disabled') and not force:
        return dict(ok=False, why='wake_failures')
    adapter = fleet_agent_adapter.ADAPTERS.get(w["agent"], {})
    if adapter.get("park_resume") != "1" or not w["sid"]:
        return dict(ok=False, why="not_resumable")
    if park_dialog(w):
        return dict(ok=False, why="asking")
    waiting = w["state"] in ("needs", "blocked", "asking") or w["word"] == "blocked"
    if w["state"] not in ("done", "looping", "needs", "blocked", "asking"):
        return dict(ok=False, why=busy_of(w) or "not_idle")
    # A native Fleet loop has no Claude mod status/mark. Its looping label
    # alone says nothing about the current turn; the native proof below does.
    native_loop = (w["state"] == "looping" and not w["word"]
                   and adapter.get("park_probe") == "native-input")
    if busy_of(w) and not w["loop"] and not native_loop and not waiting:
        return dict(ok=False, why=busy_of(w))
    if watched(w):
        tmux(w["sock"], "set-option", "-w", "-t", w["win"], "@park_watched_at", str(int(now())))
        return dict(ok=False, why="watched")
    background = park_background(w)
    if background:
        return dict(ok=False, why=background if isinstance(background, str) else "bg")
    if park_bg_agents(w):
        return dict(ok=False, why="bg_agent")
    pending = pending_words_reason(fid)
    if pending:
        return dict(ok=False, why=pending)
    generation = relay_request(w, dict(op="status"))
    seam = os.environ.get("FLEET_GATE_EXIT_CMD")
    if not generation.get("ok") and not seam:
        return generation
    exit_mode = adapter.get("park_exit")
    # A running relay keeps its launch-time implementation after a release.
    # The old one can only type /exit; never feed that into a paste-aware TUI.
    if not seam and exit_mode not in generation.get("park_exit", ["typed"]):
        return dict(ok=False, why="old_relay")
    proof = park_proof(w)
    if not proof.get("ok"):
        return dict(ok=False, why=proof.get("why") or proof.get("error") or "not_idle")
    # Save physical rows with their SGR colours BEFORE /exit tears down the UI.
    # Refuse if capture failed: a blank holding page cannot preserve the screen.
    screen = tmux(w["sock"], "capture-pane", "-p", "-e", "-t", w["pane"])
    if screen is None:
        return dict(ok=False, why="screen_unavailable")
    screen_path = fid_dir(fid) / "park-screen.txt"
    fd = os.open(screen_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(screen)
    tmux(w["sock"], "set-option", "-w", "-t", w["win"], "@park_screen", str(screen_path))
    # Read durable tasks even without @loop. Export never enables delivery while
    # the native process can still run its timers; held below commits ownership.
    import fleet_park_wake
    try:
        fleet_park_wake.export(fid)
    except (OSError, ValueError, KeyError, TypeError) as error:
        return dict(ok=False, why="wake_contract", detail=str(error))
    started = time.monotonic()
    since = str(int(now()))
    saved_mb = park_saved_mb(w)
    # Snapshot, timer export and RSS sampling can take time. Recheck AFTER all
    # of them, before marking parked or sending exit: a question/turn may have
    # appeared since the native proof. Export alone has not handed off timers.
    current = window(fid)
    if current is not None and park_dialog(current):
        fleet_park_wake.abort(fid)
        return dict(ok=False, why="asking")
    waiting_changed = (current is not None
                       and (waiting or current["state"] in ("needs", "blocked", "asking") or current["word"] == "blocked")
                       and (current["state"], current["word"], current["needs"]) != (w["state"], w["word"], w["needs"]))
    if (current is None or current["sid"] != w["sid"] or current["word"] == "working"
            or current["state"] in ("working", "exited")
            or waiting_changed or watched(current)):
        # Export has already paused the original dispatcher. A normal refusal
        # rolls back now, under the fid lock, not at a later due-timer sweep.
        fleet_park_wake.abort(fid)
        return dict(ok=False, why="changed")
    if current.get("bg_stale"):
        why = "bg-stale"
    # Do not retain the previous park's RSS when this sample is unavailable.
    if saved_mb is None:
        tmux(w["sock"], "set-option", "-wu", "-t", w["win"], "@park_saved_mb")
    else:
        tmux(w["sock"], "set-option", "-w", "-t", w["win"], "@park_saved_mb", str(saved_mb))
    tmux(w["sock"], "set-option", "-w", "-t", w["win"], "@park_waiting", "1" if waiting else "0")
    if waiting and not w["needs"]:
        tmux(w["sock"], "set-option", "-w", "-t", w["win"], "@claude_needs", "blocked")
    for option, value in (("@parked", since), ("@park_since", since), ("@park_why", why)):
        tmux(w["sock"], "set-option", "-w", "-t", w["win"], option, value)
    if seam:
        rc = subprocess.run(shlex.split(seam) + [w["pane"]], capture_output=True, timeout=5).returncode
        sent = dict(ok=rc in (0, 6))
    else:
        sent = relay_request(w, dict(op="exit", generation=generation.get("generation"), park_exit=exit_mode))
    if sent.get("ok"):
        end = time.monotonic() + num_env("FLEET_GATE_PARK_SECS", 15)
        confirmed = False
        while time.monotonic() < end:
            held = tmux(w["sock"], "display-message", "-p", "-t", w["win"], "#{@park_held}")
            if held and held.strip():
                try:
                    fleet_park_wake.activate(fid)
                except (OSError, ValueError, KeyError, TypeError) as error:
                    park_log(fid, "fail", why, time.monotonic() - started, "wake_contract:" + str(error))
                    return dict(ok=False, why="wake_contract", parked=True)
                if waiting:
                    # Wrappers launched before this release clear needs on entry
                    # to their holding page. Restore the saved question marker
                    # after their acknowledgement as well as in the new wrapper.
                    tmux(w['sock'], 'set-option', '-w', '-t', w['win'], '@claude_needs', w['needs'] or 'blocked')
                    tmux(w['sock'], 'set-option', '-w', '-t', w['win'], '@claude_state', 'needs')
                park_log(fid, "park", why, time.monotonic() - started, rss_mb=saved_mb,
                         next_at=(read_json(conf_dir() / "wake" / (fid + ".json")) or {}).get("next") or 0)
                return dict(ok=True, why=why)
            if w['loop'] and not confirmed:
                screen = tmux(w['sock'], 'capture-pane', '-p', '-t', w['pane']) or ''
                if fleet_park_wake.exit_confirmation(fid, screen):
                    confirmation = relay_request(w, dict(op='confirm-exit', generation=generation.get('generation'),
                                                         screen=hashlib.sha256(screen.encode()).hexdigest()))
                    confirmed = bool(confirmation.get('ok'))
            time.sleep(.1)
        if not seam:
            # Never leave Claude's exit dialog open on a session that stays
            # (T1385): Esc it on the screen judged here, then roll back.
            import fleet_exit_dialog
            screen = tmux(w['sock'], 'capture-pane', '-p', '-t', w['pane']) or ''
            if fleet_exit_dialog.open_dialog(screen):
                relay_request(w, dict(op='cancel-exit', generation=generation.get('generation'),
                                      screen=hashlib.sha256(screen.encode()).hexdigest()))
    for option in ("@parked", "@park_since", "@park_why", "@park_saved_mb"):
        tmux(w["sock"], "set-option", "-wu", "-t", w["win"], option)
    fleet_park_wake.abort(fid)
    park_log(fid, "fail", why, time.monotonic() - started, sent.get("why") or "exit_failed")
    return dict(ok=False, why=sent.get("why") or "exit_failed")


def wake_request(w, seed, why, next_at=None, queued_at=None):
    """Called under the fid lock: one owned seed, never replace another wake."""
    refused = execution_reason(w)
    if refused:
        return dict(ok=False, why=refused)
    # An unsubmitted terminal draft is not a message to send with a peer wake.
    # Callers keep their words queued; the keyboard's own Enter submits its draft.
    draft = fid_dir(w["fid"]) / "park-input.txt"
    if why != "键盘" and draft.exists() and draft.stat().st_size:
        return dict(ok=False, why="draft")
    active = w.get("park_wake") or w.get("park_start")
    if active:
        return dict(ok=False, why="wake_pending")
    if seed.read_text().strip():
        from fleet_reap_policy import work_changed_locked
        work_changed_locked(w["fid"], w.get("task", ""))
    meta = dict(fid=w["fid"], why=why, started=now(), seed=str(seed), queued_at=queued_at or now(),
                guarded=w.get("wrap_ver") == "3",
                next=next_at if next_at is not None else
                (read_json(conf_dir() / "wake" / (w["fid"] + ".json")) or {}).get("next", 0))
    if why == "键盘":
        meta["draft"] = str(fid_dir(w["fid"]) / "park-input.txt")
    write_json(str(seed) + ".meta", meta)
    tmux(w["sock"], "set-option", "-w", "-t", w["win"], "@park_wake", str(seed))
    wake_poke(w["fid"])
    return dict(ok=True, seed=str(seed))


def wake_poke(fid):
    """Tell a parked window's hold page to read @park_wake NOW: the page watches
    its fid directory's mtime (a stat, no fork) and asks tmux only when it moved.
    The seed's write moved it BEFORE the stamp; this moves it AFTER, so a stamp
    that landed late (a loaded tmux server) is still seen at once and the page
    needs no periodic tmux client of its own (BREAK-IT `park-wake-unseen`)."""
    try:
        os.utime(fid_dir(fid))
    except OSError:
        pass


def wake_ready(pane):
    """7501's first native report: the resumed engine is up, not merely forked."""
    raw = tmux("", "display-message", "-p", "-t", pane, "#{@park_start}")
    if not raw or not raw.strip():
        return
    path = Path(raw.strip())
    try:
        path.rename(str(path) + ".claimed")
    except OSError:
        return
    meta = read_json(str(path) + ".claimed") or {}
    fresh = meta.get('fresh')
    if meta.get("fid"):
        import fleet_park_wake
        w = window(meta['fid']) if fresh else None
        if fresh and w and w['sid']:
            fresh['new_sid'] = w['sid']
            fleet_park_wake.resumed(meta['fid'], fresh['old_sid'], w['sid'])
            write_json(meta['seed'] + '.fresh', fresh)
            park_log(meta['fid'], 'fresh', meta.get('why', ''), result=fresh['reason'])
        else:
            fleet_park_wake.resumed(meta['fid'])
    seed = meta.get("seed", "")
    if seed:
        Path(seed + ".launched").touch()
        Path(seed + ".taken").unlink(missing_ok=True)
    # Publish the receipt before taking the delivery lock: settle waits for
    # that receipt while holding it. Health bookkeeping cannot delay readiness.
    if meta.get('fid'):
        with lock(meta['fid']):
            health_path = fid_dir(meta['fid']) / 'park-health.json'
            health = read_json(health_path) or {}
            health['failures'] = 0
            if fresh:
                health['fresh_reason'] = fresh['reason']
                for row in records(meta['fid']):
                    if (str(wake_path(meta['fid'], row['delivery'])) == seed
                            and row.get('sid') == fresh['old_sid'] and fresh.get('new_sid')):
                        row['sid'] = fresh['new_sid']
                        save(row)
            write_json(health_path, health)
    if meta.get("draft"):
        Path(meta["draft"]).unlink(missing_ok=True)
    park_log(meta.get("fid", ""), "wake", meta.get("why", ""),
             max(0, now() - meta.get("started", now())), "resumed", meta.get("next", 0), meta.get("started", 0))
    # Also clear for a wrapper already running the previous release's hold page.
    tmux("", "set-option", "-wu", "-t", pane, "@park_since")
    tmux("", "set-option", "-wu", "-t", pane, "@park_start")
    Path(str(path) + ".claimed").unlink(missing_ok=True)


def cold_warm(fid):
    """A cold park (fleet_park_cold.py) gets its window back before anything
    looks for it; no cold record ⇒ nothing is asked, byte for byte as before."""
    try:
        import fleet_park_cold
        if fleet_park_cold.read(fid) and window(fid) is None:
            fleet_park_cold.warm(fid)
    except (ImportError, OSError, ValueError):
        pass


def wake(fid, seed_file=None, why="网页", request_only=False, delivery=None):
    # The sender and peer queue carry the same id. A slow native startup owns
    # its seed after .taken: a retry observes that receipt, never posts it again
    # to the now-live inbox. Bare / keyboard wakes retain their existing path.
    cold_warm(fid)
    refused = execution_reason(window(fid), fid, fresh=True)
    if refused:
        return dict(ok=False, why=refused)
    token = 'peer-' + hashlib.sha256(delivery.encode()).hexdigest() if delivery else uuid.uuid4().hex
    seed = wake_path(fid, token)
    with lock(fid):
        w = window(fid)
        refused = execution_reason(w, fid)
        if refused:
            return dict(ok=False, why=refused)
        if delivery and Path(str(seed) + '.launched').exists():
            return dict(ok=True)
        failed = read_json(str(seed) + '.meta.failed') if delivery else None
        if failed and not failed.get('deferred'):
            return dict(ok=False, why=failed.get('failure', 'launch_failed'), seed=str(seed))
        if w is None:
            return dict(ok=False, why="no_session")
        owned = delivery and not Path(str(seed) + '.meta.failed').exists() and not Path(str(seed) + '.deferred').exists() and (Path(str(seed) + '.taken').exists() or
                              w.get('park_wake') == str(seed) or w.get('park_start') == str(seed) + '.meta')
        if owned:
            result = dict(ok=True, seed=str(seed))
        else:
            if w.get('park_wake') or w.get('park_start'):
                return dict(ok=False, why="wake_pending")
            if not w["parked"]:
                ok, reason = can_talk(w)
                return dict(ok=True, already=True) if ok else dict(ok=False, why=reason)
            previous = read_json(str(seed) + '.deferred') or {}
            for suffix in ('.deferred', '.meta.failed', '.error', '.admitted', '.fresh'):
                Path(str(seed) + suffix).unlink(missing_ok=True)
            seed.write_text(Path(seed_file).read_text() if seed_file else "")
            result = wake_request(w, seed, why, queued_at=previous.get('queued_at'))
            if not result.get("ok"):
                seed.unlink(missing_ok=True)
                return result
    if request_only:
        return result
    end = time.monotonic() + (60 if w.get("wrap_ver") == "3" else 0) + num_env("FLEET_GATE_WAKE_SECS", 20)
    while time.monotonic() < end:
        deferred = read_json(str(seed) + '.deferred')
        failed = read_json(str(seed) + '.meta.failed')
        if deferred or failed:
            return dict(ok=False, why=(deferred or failed).get('deferred') or failed.get('failure', 'launch_failed'), seed=str(seed))
        if Path(str(seed) + ".launched").exists():
            return dict(ok=True)
        time.sleep(.1)
    # Reclaim only an unclaimed seed. A launch in progress owns its first words.
    try:
        seed.rename(str(seed) + ".cancelled")
        tmux(w["sock"], "set-option", "-wu", "-t", w["win"], "@park_wake")
    except FileNotFoundError:
        pass
    park_log(fid, "fail", why, num_env("FLEET_GATE_WAKE_SECS", 20), "wake_timeout")
    return dict(ok=False, why="wake_timeout", seed=str(seed))


# ---- stop -------------------------------------------------------------------------------
def revoke_task_work(fid, *, timeout=2):
    """After durable Task stop, return inputs and revoke local wake contracts.

    This is cleanup, not exit proof. Native queues/engines remain the runtime's
    responsibility. Preserve words and all existing sent receipts.
    """
    try:
        held = lock(fid, timeout=timeout)
    except TimeoutError:
        return False  # the durable fence remains; the next tick retries cleanup
    with held:
        for row in records(fid):
            if row.get("state") in ("queued", "trying", "native", "waking"):
                ret(row, "task_execution_refused")
        for seed in fid_dir(fid).glob("wake-*.txt"):
            try:
                seed.rename(str(seed) + ".cancelled")
            except FileNotFoundError:
                pass  # the launcher owns it; its fence still forbids execution
        w = window(fid)
        if w:
            tmux(w["sock"], "set-option", "-wu", "-t", w["win"], "@park_wake")
        import fleet_park_wake
        return fleet_park_wake.cancel_all(fid)


def stop(fid):
    w = window(fid)
    if w is None:
        return dict(ok=False, why="no_session")
    if w["parked"] or not busy_of(w) == "busy":
        return dict(ok=True, how="idle")
    if w["agent"] == "codex":
        identity, mkclient = codex_api()
        data = identity(w["pane"], w["sock"])
        if not data:
            return dict(ok=False, why="unreachable")
        c = mkclient(data["remote"])
        try:
            page = c.call("thread/turns/list", dict(threadId=data["session_id"], limit=1, sortDirection="desc",
                                                    itemsView="summary"))
            t = (page.get("data") or [{}])[0]
            if t.get("status") not in ("inProgress", "in_progress", "running"):
                return dict(ok=True, how="idle")
            c.call("turn/interrupt", dict(threadId=data["session_id"], turnId=t.get("id")))
        finally:
            c.close()
        return dict(ok=True, how="turn/interrupt")
    # Claude: Esc stops a running turn (0.34 s measured); only when its own report
    # says it is working — never on a question or an idle prompt (Esc clears a draft)
    if w["word"] and w["word"] != "working":
        return dict(ok=True, how="idle")
    sk = os.environ.get("FLEET_GATE_TMUX", "tmux")
    p = subprocess.run([sk, "-L", w["sock"], "send-keys", "-t", w["pane"], "Escape"],
                       env=dict(os.environ, FLEET_ALLOW_SENDKEYS="1"), capture_output=True, timeout=10)
    return dict(ok=p.returncode == 0, how="escape")


# ---- what the session asks (the page's card) ---------------------------------------------
def needs_detail():
    import runpy
    return runpy.run_path(str(BIN / "fleet_needs_detail.py"))


def permission_view(w):
    seam = os.environ.get("FLEET_GATE_PERMISSION_CMD")
    argv = (shlex.split(seam) if seam else ["bash", str(BIN / "fleet-permission.sh")]) + \
        ["-L", w["sock"], "--show", "--json", w["win"]]
    try:
        p = subprocess.run(argv, capture_output=True, text=True, timeout=30)
        return json.loads(p.stdout) if p.returncode == 0 and p.stdout.strip().startswith("{") else None
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def ask_card(w):
    """The open question as the page draws it, or None: an AskUserQuestion
    ({fp, kind: question, questions: [{question, header, multiSelect, options:
    [{label}]}]}) or a permission prompt ({fp, kind: permission, tool, summary})."""
    import hashlib
    if w is None or busy_of(w) != "asking":
        return None
    if w["needs"] in ("perm", "permission") or '"kind":"permission"' in w["agent_status"].replace(" ", ""):
        v = permission_view(w)
        if not isinstance(v, dict):
            return None
        fp = hashlib.sha1(json.dumps(v, sort_keys=True, ensure_ascii=False).encode()).hexdigest()[:16]
        summary = str(v.get("command") or v.get("summary") or v.get("input") or "")[:400]
        return dict(fp=fp, kind="permission", tool=str(v.get("tool") or v.get("name") or ""), summary=summary)
    t = claude_transcript(w["sid"]) if w["agent"] == "claude" else None
    if t is None:
        return None
    nd = needs_detail()
    d = nd["pending_dialog"](str(t))
    if not d:
        return None
    return dict(fp=nd["dialog_fp"](d), kind="question",
                questions=[dict(question=q["question"], header=q.get("header", ""), multiSelect=bool(q.get("multiSelect")),
                                options=[dict(label=o) for o in q["options"]]) for q in d["questions"]])


def answer(fid, fp, picks=None, answers=None, allow=None):
    loc = locate(fid)
    if loc is None:
        return dict(ok=False, why="no_session")
    w = window(fid)
    why = execution_reason(w, fid, fresh=True)
    if why:
        return dict(ok=False, why=why)
    card = ask_card(w)
    if card is None or card["fp"] != fp:
        return dict(ok=False, why="changed")       # answered meanwhile, or another question now
    if card["kind"] == "permission":
        if allow is None:
            return dict(ok=False, why="allow_or_deny")
        seam = os.environ.get("FLEET_GATE_PERMISSION_CMD")
        argv = (shlex.split(seam) if seam else ["bash", str(BIN / "fleet-permission.sh")]) + \
            ["-L", w["sock"], "--by", "网页", "--allow" if allow else "--deny", w["win"]]
        p = subprocess.run(argv, capture_output=True, text=True, timeout=120)
        return dict(ok=p.returncode == 0, why={0: "", 3: "changed", 4: "unconfirmed"}.get(p.returncode, "failed"))
    picks = list(picks or [])
    if answers:
        qs = card["questions"]
        for i, q in enumerate(qs):
            got = answers.get(q["question"])
            if got is None:
                continue
            for label in (got if isinstance(got, list) else [got]):
                picks.append(str(label) if len(qs) == 1 else "%d=%s" % (i + 1, label))
    if not picks:
        return dict(ok=False, why="no_pick")
    seam = os.environ.get("FLEET_GATE_DIALOG_CMD")
    argv = (shlex.split(seam) if seam else ["bash", str(BIN / "fleet-dialog-answer.sh")]) + \
        [loc[1], "-L", loc[0], "--fp", fp, "--by", "person", "--basis", "网页上点选"] + sum((["--pick", x] for x in picks), [])
    p = subprocess.run(argv, capture_output=True, text=True, timeout=120)
    why = {0: "", 3: "changed", 4: "unconfirmed", 5: "typing"}.get(p.returncode, "failed")
    return dict(ok=p.returncode == 0, why=why, said=(p.stderr or p.stdout).strip()[-300:])


# ---- the CLI ------------------------------------------------------------------------------
def status(fid):
    w = window(fid)
    if w:
        # The web keeps this call open while its conversation page is present.
        tmux(w["sock"], "set-option", "-w", "-t", w["win"], "@park_presence", str(int(now())))
    ok, why = can_talk(w)
    q = [dict(delivery=r["delivery"], text=r["text"], why=r.get("why") or r.get("state"), state=r.get("state"))
         for r in records(fid) if r.get("state") in ("queued", "trying", "native", "waking", "returned")]
    try:
        ask = ask_card(w)
    except Exception:  # noqa: BLE001 — a card that cannot be read is no card
        ask = None
    screen = ""
    if why == "start_blocked":
        screen = screen_of(w)
        start_alert(w, screen)
    return dict(can_talk=ok, why=why, agent=(w or {}).get("agent", ""), session=(w or {}).get("sid", ""),
                busy=bool(w and busy_of(w)), queue=q, ask=ask, continuation=fallback.view(fallback_api(), w),
                **({"screen": screen} if why == "start_blocked" else {}))


def say(args):
    fid = args.fid
    text = getattr(args, "text", None)
    if text is None:
        text = sys.stdin.read() if args.text_file in (None, "-") else Path(args.text_file).read_text()
        text = text.strip()
    images = [str(Path(p)) for p in args.image or []]
    if not text and not images:
        return out(dict(state="refused", reason="empty"), 2)
    if len(text) > TEXT_MAX or len(images) > IMAGES_MAX:
        return out(dict(state="refused", reason="too_large"), 2)
    delivery = args.delivery or str(uuid.uuid4())
    if not UUID_RE.match(delivery):
        return out(dict(state="refused", reason="bad_delivery"), 2)
    cold_warm(fid)
    with lock(fid):
        known = find(records(fid), delivery)
        refused = execution_reason(window(fid), fid)
        if refused and (known is None or known.get("state") != "sent"):
            if known is not None:
                ret(known, refused)
            return out(dict(delivery=delivery, state="refused", reason=refused))
    if known is not None:
        # the same sentence again (a retry after a dropped answer): never twice
        return out(dict(delivery=delivery, state=public(known), reason=known.get("why", "")))
    w = window(fid)
    refused = execution_reason(w, fid, fresh=True)
    if refused:
        return out(dict(delivery=delivery, state="refused", reason=refused))
    ok, why = can_talk(w)
    if not ok:
        return out(dict(delivery=delivery, state="refused", reason=why))
    r = dict(v=1, delivery=delivery, fid=fid, text=text or "（图片）", images=images, at=now(), sid=w["sid"],
             agent=w["agent"], state="queued", why="", tries=0)
    if getattr(args, "why", None):
        r.update(wake_why=args.why, wake_next=getattr(args, "next_at", 0))
    with lock(fid):
        known = find(records(fid), delivery)
        if known is not None:
            return out(dict(delivery=delivery, state=public(known), reason=known.get("why", "")))
        current = window(fid)
        ok, why = can_talk(current)
        if not ok or current is None or (current["sid"], current["win"], current["sock"]) != (w["sid"], w["win"], w["sock"]):
            return out(dict(delivery=delivery, state="refused", reason=why or "changed"))
        from fleet_reap_policy import work_changed_locked
        work_changed_locked(fid, current.get("task", ""))
        save(r)
    w = window(fid)
    if w and not getattr(args, "why", None):
        tmux(w["sock"], "set-option", "-w", "-t", w["win"], "@park_presence", str(int(now())))
        # a person's input (never a wake's): the pod's census reads it as
        # last_input (fleet_control.pod_people), the hub as work for a while
        tmux(w["sock"], "set-option", "-w", "-t", w["win"], "@park_input_at", str(int(now())))
    log("say", r)
    got = settle(fid, delivery) or r
    return out(dict(delivery=delivery, state=public(got), reason=got.get("why", "")))


def public(r):
    st = r.get("state")
    return "sent" if st == "sent" else "refused" if st == "returned" else "queued"


def main(argv=None):
    ap = argparse.ArgumentParser(prog="fleet_session_gate.py")
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name in ("say", "tick", "status", "ack", "stop", "answer", "park", "wake", "pending", "watched", "name", "quota-transfer", "quota-recover", "legacy-deliver", "prompt-input", "lock-fd", "close-ready", "wake-known", "heal"):
        p = sub.add_parser(name)
        if name not in ("pending", "prompt-input"):
            p.add_argument("--fid", required=name != "tick")
        if name == "legacy-deliver":
            p.add_argument("--sender", default="fleet")
            p.add_argument("--delivery")
        if name == "wake-known":
            p.add_argument("--delivery", required=True)
        if name == "lock-fd":
            p.add_argument("--fd", type=int, required=True)
        if name == "say":
            p.add_argument("--text-file")
            p.add_argument("--image", action="append")
            p.add_argument("--delivery")
        if name == "ack":
            p.add_argument("--delivery", required=True)
        if name == "answer":
            p.add_argument("--fp", required=True)
            p.add_argument("--pick", action="append")
            p.add_argument("--answers-json")
            p.add_argument("--allow", choices=["0", "1"])
        if name == "park":
            p.add_argument("--why", default="idle", choices=["idle", "memory"])
            p.add_argument("--force", action="store_true")
        if name == "wake":
            p.add_argument("--seed-file")
            p.add_argument("--why", default="网页")
            p.add_argument("--request-only", action="store_true")
            p.add_argument("--delivery")
        if name == "name":
            p.add_argument("--name", required=True)
        if name in ("quota-transfer", "quota-recover"):
            p.add_argument("--source-session", required=True)
            p.add_argument("--request-id", required=name == "quota-recover")
    a = ap.parse_args(argv)
    if getattr(a, "fid", None) and not FID_RE.match(a.fid):
        return out(dict(ok=False, why="bad_fid"), 2)
    if a.cmd == "lock-fd":
        # Bash opened this descriptor; flock belongs to that inherited open file
        # description, so it stays held until the closing shell drops the fd.
        path = fid_dir(a.fid) / ".lock"
        if a.fd < 3 or not os.path.samestat(os.fstat(a.fd), path.stat()):
            return 1
        fcntl.flock(a.fd, fcntl.LOCK_EX)
        return 0
    if a.cmd == "close-ready":
        why = close_hold(a.fid)
        if why:
            print(why)
        return 1 if why else 0
    if a.cmd == "wake-known":
        seed = wake_path(a.fid, "peer-" + hashlib.sha256(a.delivery.encode()).hexdigest())
        return 0 if any(seed.parent.glob(seed.name + ".*")) else 1
    if a.cmd == "legacy-deliver":
        return legacy_deliver(a)
    if a.cmd == "prompt-input":
        prompt_input(json.load(sys.stdin))
        return 0
    if a.cmd == "say":
        return say(a)
    if a.cmd == "quota-transfer":
        fallback.run(fallback_api(), a.fid, a.source_session, a.request_id)
        return 0
    if a.cmd == "quota-recover":
        result = fallback.recover(fallback_api(), a.fid, a.source_session, a.request_id)
        return out(result, 0 if result["ok"] else 1)
    if a.cmd == "tick":
        fids = [a.fid] if a.fid else pending_fids()
        for f in fids:
            settle(f)
        return out(dict(ok=True, ticked=len(fids)))
    if a.cmd == "status":
        settle(a.fid)
        return out(status(a.fid))
    if a.cmd == "ack":
        with lock(a.fid):
            for r in records(a.fid):
                if r["delivery"] == a.delivery and r.get("state") == "returned":
                    Path(r["_path"]).unlink(missing_ok=True)
        return out(dict(ok=True))
    if a.cmd == "stop":
        return out(stop(a.fid))
    if a.cmd == "answer":
        try:
            answers = json.loads(a.answers_json) if a.answers_json else None
        except ValueError:
            return out(dict(ok=False, why="bad_answers"), 2)
        if answers is not None and not isinstance(answers, dict):
            return out(dict(ok=False, why="bad_answers"), 2)
        return out(answer(a.fid, a.fp, a.pick, answers, None if a.allow is None else a.allow == "1"))
    if a.cmd == "park":
        return out(park(a.fid, a.why, a.force))
    if a.cmd == "heal":
        return out(heal(a.fid))
    if a.cmd == "wake":
        return out(wake(a.fid, a.seed_file, a.why, a.request_only, a.delivery))
    if a.cmd == "name":
        # a name the person gave it (@name_manual, issue #3317): every list's title
        loc = locate(a.fid)
        if loc is None or not a.name.strip() or len(a.name) > 80:
            return out(dict(ok=False, why="no_session" if loc is None else "bad_name"), 1)
        import fleet_id
        try:
            fleet_id.name_window(loc[1], a.name, socket=loc[0], fid=a.fid,
                                 binary=os.environ.get("FLEET_GATE_TMUX", "tmux"))
        except (OSError, ValueError, subprocess.SubprocessError):
            return out(dict(ok=False, why="rename_failed"), 1)
        return out(dict(ok=True))
    if a.cmd == "pending":
        return out(dict(fids=pending_fids()))
    if a.cmd == "watched":
        w = window(a.fid)
        on = bool(w and watched(w))
        out(dict(watched=on))
        return 0 if on else 1
    return 2


def pending_fids():
    root = gate_root()
    fids = []
    for d in sorted(root.iterdir()) if root.is_dir() else []:
        if not FID_RE.match(d.name):
            continue
        for p in d.glob("*.json"):
            r = read_json(p)
            if isinstance(r, dict) and r.get("state") in ("queued", "trying", "native", "waking"):
                fids.append(d.name)
                break
    return fids


if __name__ == "__main__":
    sys.exit(main())
