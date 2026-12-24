#!/usr/bin/env python3
"""fleet_direct_sessions.py — the sessions a person runs DIRECTLY at a managed
login's shell, as rows of the session list.

A fleet session is a tmux window: the node's inventory lists it, the hub knows
it, `fleet ls` on any machine shows it. A person who ssh'es into a managed login
and types `claude` / `codex` (shell/fleet-pool.zsh → bin/fleet-pool-run.sh), or
starts Claude Code background sessions (`claude --bg`, bin/fleet-pool-launch.sh),
runs sessions that are no window — and were on no list. This module reads them:

  background   Claude Code's own background sessions, off `claude agents --json
               --all` (running, blocked, done, stopped, failed);
  interactive  a live `claude` in someone's terminal, off the same list — LESS
               the fleet's own windows, which are `claude` processes too and are
               listed there as interactive;
  shell        a `codex` typed at the shell: Codex has no lister, so
               bin/fleet-pool-run.sh leaves one small record per run in
               $FLEET_CONF_DIR/direct/ (tool, pid, start, cwd) and takes it away at
               the agent's exit; a record whose runner is gone is removed here.

Which interactive sessions are the fleet's: by PROCESS ANCESTRY. A fleet session's
agent descends from its window's pane process, so a pid with a fleet session
pane among its ancestors is that window's — whatever its session id is now (a
/clear, a resume and a fork each mint a new one), with no cooperation from the
session and no reading of another process's environment. The panes are every
pane of every fleet server of this login except its home / panel windows (a
`claude` typed in the home shell is a person's own). When the process table or a
fleet server cannot be read, NO interactive session is listed: a fleet window is
never listed twice.

The rows ride the inventory the node already reports (bin/fleet_control.py
`workers` → the node agent → the hub's fleet_sessions), marked `kind: direct`
and carrying NO worker_id and NO identity: the hub has nothing to address, so it
can neither message, park, reap, wake nor stop one, and its session list (the
console, ⌘P's panel) leaves a row with no id out. `fleet ls` prints them in a
group of their own; `fleet open <key>` goes into one (bin/fleet-direct-attach.sh).

Of the ended background sessions only the newest ENDED_KEEP (10) are carried; the
whole list is at most MAX_ROWS (50).

Cost: `claude agents` is asked at most every TTL seconds (45), with a hard
TIMEOUT (2 s — its whole process group is killed), and only on the heartbeat's
read; whatever it answered — nothing, garbage, nothing in time — is kept for the
TTL, so a census tick never waits on it twice.

OFF unless the login turns it on: FLEET_DIRECT_SESSIONS=1 (the environment, else
fleet.conf — `fleet-conf.sh set-line FLEET_DIRECT_SESSIONS FLEET_DIRECT_SESSIONS=1`).
Off, this login lists none, asks nothing and reports nothing: a hub older than
these rows counts one as a session of the machine. The switch is this side's
only — the rows other machines report are listed whatever it says here.

    fleet_direct_sessions.py list [--fresh]   this login's rows, JSON
    fleet_direct_sessions.py plan <id>        how to go into one, for
                                              bin/fleet-direct-attach.sh: one line
        attach<TAB><cwd><TAB><id>             a background session that is up
        resume<TAB><cwd><TAB><session id>     one that has ended
        elsewhere<TAB><cwd><TAB><pid><TAB><tty>   live in someone's terminal
      (an empty field is `-`) · rc 0 · 3 no such session · 6 switched off here · 2 usage
"""
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import time

KIND = "direct"
TTL = 45
TIMEOUT = 2.0
MAX_ROWS = 50
ENDED_KEEP = 10   # of the ended background sessions Claude Code still lists, the newest
ID_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,63}")
SID_RE = re.compile(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}")
PANEL_NAMES = ("home", "dash", "plan", "backlog")
# Claude Code's word for a background session that has ended (no process, its
# conversation kept): `claude --resume` continues it. Anything else is up.
ENDED = ("done", "stopped", "failed", "exited", "completed", "cancelled", "killed")


def conf_dir():
    return Path(os.environ.get("FLEET_CONF_DIR") or Path.home() / ".config/claude-fleet")


def conf_val(key, conf=None):
    """The environment, else fleet.conf's last `KEY=value` line (a daemon's read:
    the node agent sources no shell file)."""
    v = os.environ.get(key)
    if v is not None:
        return v
    try:
        lines = (Path(conf or conf_dir()) / "fleet.conf").read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return None
    found = None
    for line in lines:
        m = re.match(r"\s*(?:export\s+)?%s\s*=\s*['\"]?([^'\"#\s]*)" % re.escape(key), line)
        if m:
            found = m.group(1)
    return found


def enabled(conf=None):
    """Does this login list its direct sessions? Only when it said so
    (FLEET_DIRECT_SESSIONS=1): off, nothing is read, asked or reported here —
    what other machines report is still listed (from_hub)."""
    return (conf_val("FLEET_DIRECT_SESSIONS", conf) or "0").strip() == "1"


def tool_dirs():
    home = os.environ.get("HOME") or str(Path.home())
    more = (os.environ.get("FLEET_TOOL_DIRS") or "").split() or [home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
    # …and the static tmux the install line puts on a managed login (fleet_find_tool)
    return [d for d in (os.environ.get("PATH") or "").split(os.pathsep) if d] + more + \
        [home + "/.local/share/claude-fleet-vendor/bin", "/usr/bin", "/bin"]


def find_tool(name, pin=""):
    """The program itself — the pin, else the first on PATH, else the dirs a bare
    PATH lacks (fleet_find_tool's rule): never the zsh function of the same name."""
    if pin and os.access(pin, os.X_OK) and not os.path.isdir(pin):
        return pin
    return shutil.which(name, path=os.pathsep.join(tool_dirs()))


def ask_claude(timeout=TIMEOUT):
    """`claude agents --json --all` → its list, or None when it cannot be asked,
    does not answer in time, or answers anything but a JSON array. Bounded: the
    call runs in a process group of its own, killed whole at the deadline."""
    exe = find_tool("claude", os.environ.get("FLEET_CLAUDE_BIN") or "")
    if not exe:
        return None
    try:
        p = subprocess.Popen([exe, "agents", "--json", "--all"], stdin=subprocess.DEVNULL,
                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, start_new_session=True)
    except OSError:
        return None
    try:
        out, _ = p.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except OSError:
            pass
        try:
            p.communicate(timeout=1)
        except (subprocess.SubprocessError, OSError):
            pass
        return None
    except OSError:
        return None
    if p.returncode != 0:
        return None
    try:
        data = json.loads(out.decode("utf-8", "replace"))
    except ValueError:
        return None
    return data if isinstance(data, list) else None


def process_table():
    """{pid: (ppid, tty, command)} of this machine off the fleet's one shared
    process snapshot (bin/fleet_ps.py — never a ps scan of its own), or None
    when there is none to read right now."""
    try:
        import fleet_ps
        text = fleet_ps.rows("pid,ppid,tty,command")
    except Exception:  # noqa: BLE001 — busy, cold, failed: unknown, and said so
        return None
    table = {}
    for line in text.splitlines():
        cols = line.split(None, 3)
        if len(cols) < 3 or not cols[0].isdigit() or not cols[1].isdigit():
            continue
        table[int(cols[0])] = (int(cols[1]), cols[2], cols[3] if len(cols) > 3 else "")
    return table or None


def fleet_panes(sockets):
    """The pane pids of every fleet session window on this login's fleet servers
    (home / panel windows left out), or None when a server could not be asked. A
    server that is not up — tmux's own two words for it — has no pane; any other
    refusal (a tmux of another version, a socket it may not open) is «could not
    be asked»: its windows' agents would be listed as a person's own."""
    tmux = find_tool("tmux", os.environ.get("FLEET_TMUX_BIN") or "")
    pids = set()
    for sock in sockets:
        if not tmux:
            return None
        try:
            p = subprocess.run([tmux, "-L", sock, "list-panes", "-a", "-F",
                                "#{pane_pid}\t#{@fleet_role}\t#{window_name}"], stdin=subprocess.DEVNULL,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True, timeout=5)
        except (OSError, subprocess.SubprocessError):
            return None
        if p.returncode != 0:
            if "no server running" in p.stderr or "No such file or directory" in p.stderr:
                continue   # no server on that socket: no window, no pane
            return None
        for line in p.stdout.splitlines():
            pid, _, rest = line.partition("\t")
            role, _, name = rest.partition("\t")
            if not pid.isdigit():
                continue
            if role in ("home", "panel") or (not role and name in PANEL_NAMES):
                continue
            pids.add(int(pid))
    return pids


def under(pid, roots, table):
    """Is pid one of roots, or a descendant of one?"""
    seen = 0
    while pid and pid > 1 and seen < 64:
        if pid in roots:
            return True
        if pid not in table:
            return False
        pid = table[pid][0]
        seen += 1
    return False


def text(v, limit):
    return re.sub(r"[\x00-\x1f\x7f]+", " ", v).strip()[:limit] if isinstance(v, str) else ""


def born(raw):
    v = raw.get("startedAt")
    if isinstance(v, bool) or not isinstance(v, (int, float)) or v <= 0:
        return 0
    v = int(v // 1000) if v > 10 ** 11 else int(v)   # Claude Code says milliseconds
    return v if 0 < v <= int(time.time()) + 60 else 0


def claude_rows(data, panes, table):
    """`claude agents`'s list → rows. panes / table None: the fleet's own windows
    cannot be told apart, so no interactive session is listed."""
    out = []
    for raw in data if isinstance(data, list) else []:
        if not isinstance(raw, dict):
            continue
        kind = raw.get("kind")
        pid = raw.get("pid") if type(raw.get("pid")) is int and raw.get("pid") > 1 else 0
        sid = raw["sessionId"].lower() if isinstance(raw.get("sessionId"), str) and SID_RE.fullmatch(raw["sessionId"]) else ""
        status = raw.get("status") if raw.get("status") in ("busy", "idle") else ""
        native = text(raw.get("state"), 24)
        d = dict(cwd=text(raw.get("cwd"), 400))
        if kind == "background":
            ident = raw.get("id") if isinstance(raw.get("id"), str) and ID_RE.fullmatch(raw["id"]) else ""
            if not ident:
                continue
            ended = not pid and (native in ENDED or not status)
            busy = status == "busy" or (not status and bool(pid) and native in ("running", "working"))
            d.update(type="background", id=ident, state=native or ("ended" if ended else "up"))
            state = "working" if busy else ("done" if ended and native != "failed" else "exited" if ended else "idle")
        elif kind == "interactive":
            if not pid or panes is None or table is None or pid not in table or under(pid, panes, table):
                continue   # a fleet window's own agent — or one that cannot be told from it
            ident = sid[:8] if sid else "p%d" % pid
            tty = table[pid][1]
            d.update(type="interactive", id=ident, state=status or "live")
            if tty and tty not in ("?", "??"):
                d["tty"] = text(tty, 24)
            state = "working" if status == "busy" else "idle"
        else:
            continue
        if sid:
            d["session_id"] = sid
        if pid:
            d["pid"] = pid
        row = dict(kind=KIND, name=text(raw.get("name"), 80) or d["id"], state=state, agent="claude",
                   park_na=True, direct=d)
        if born(raw):
            row["born"] = born(raw)
        out.append(row)
    return out


def record_dir(conf=None):
    return Path(conf or conf_dir()) / "direct"


def record_rows(conf, table):
    """bin/fleet-pool-run.sh's records → rows (codex: it has no lister of its
    own). A record whose runner is gone — it was killed before it could take its
    record away, or the pid is another program's now — is removed."""
    out = []
    try:
        names = sorted(os.listdir(str(record_dir(conf))))
    except OSError:
        return out
    for n in names:
        path = record_dir(conf) / n
        if not re.fullmatch(r"run-[0-9]{1,10}", n):
            continue
        try:
            cols = path.read_text(encoding="utf-8", errors="replace").split("\n", 1)[0].split("\t")
        except OSError:
            continue
        pid = int(n[4:])
        alive = True
        try:
            os.kill(pid, 0)
        except OSError:
            alive = False
        if alive and table is not None:
            alive = pid in table and "fleet-pool-run" in table[pid][2]
        if not alive or len(cols) < 4:
            try:
                path.unlink()
            except OSError:
                pass
            continue
        tool, started, cwd = cols[0], cols[2], cols[3]
        if tool != "codex":
            continue
        d = dict(type="shell", id="x%d" % pid, state="live", cwd=text(cwd, 400), pid=pid)
        if table is not None and table[pid][1] not in ("", "?", "??"):
            d["tty"] = text(table[pid][1], 24)
        row = dict(kind=KIND, name="codex", state="unknown", agent="codex", park_na=True, direct=d)
        if started.isdigit() and 0 < int(started) <= int(time.time()) + 60:
            row["born"] = int(started)
        out.append(row)
    return out


def collect(conf=None, sockets=()):
    """This login's direct sessions, read now."""
    table = process_table()
    data = ask_claude()
    rows = []
    if data is not None:
        rows += claude_rows(data, fleet_panes(list(sockets)) if table is not None else None, table)
    rows += record_rows(conf, table)
    seen, out, ended = set(), [], 0
    for r in sorted(rows, key=lambda r: (-(r.get("born") or 0), r["direct"]["id"])):
        if r["direct"]["id"] in seen:
            continue
        seen.add(r["direct"]["id"])
        if r["state"] in ("done", "exited"):
            # the list rides every heartbeat: an old finished session is Claude
            # Code's own history (`claude agents --all`), not a row to carry
            ended += 1
            if ended > ENDED_KEEP:
                continue
        out.append(r)
    return out[:MAX_ROWS]


def poke(conf=None):
    try:
        return record_dir(conf).stat().st_mtime_ns
    except OSError:
        return 0


def rows(conf=None, sockets=(), fresh=False):
    """collect() through its cache: the last answer while it is younger than TTL
    and no runner record came or went since. FLEET_CONTROL_READ_CACHE=0 (the
    inventory's own switch) or fresh reads now. Off ⇒ no row, nothing asked."""
    conf = Path(conf or conf_dir())
    if not enabled(conf):
        return []
    sockets = sorted(set(sockets))
    path = conf / "control" / "read-cache" / "direct.json"
    mark = poke(conf)
    if not fresh and os.environ.get("FLEET_CONTROL_READ_CACHE", "1") != "0":
        try:
            kept = json.loads(path.read_text())
            if 0 <= time.time() - kept["at"] < TTL and kept.get("poke") == mark and kept.get("sockets") == sockets \
                    and isinstance(kept["rows"], list):
                return kept["rows"]
        except (OSError, ValueError, KeyError, TypeError):
            pass
    at, got = time.time(), collect(conf, sockets)
    try:
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        tmp = path.with_name(".%s.%d" % (path.name, os.getpid()))
        fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            # poke as it is NOW: collect() may have removed a dead record
            json.dump({"at": at, "poke": poke(conf), "sockets": sockets, "rows": got}, f)
        os.replace(str(tmp), str(path))
    except OSError:
        pass
    return got


def census(result, conf, fleet):
    """Put this login's direct sessions into one fleet's inventory answer
    (bin/fleet_control.py `workers`, the heartbeat's read): `direct`, a list of
    its own — the node agent adds it to the rows it reports WITHOUT counting it
    as a session, and one older than that simply drops it. They are the login's,
    not a fleet's, so only its first fleet (by name) carries them. A working one
    counts in the park census: a person's pod with a background session running
    is not idle. Never raises; never touches `workers`."""
    try:
        names = fleet_sockets(conf)
        if not names or fleet != names[0] or result.get("state") not in ("running", "down"):
            return result
        got = rows(conf, names)
        if not got:
            return result
        result["direct"] = got
        pm = result.get("park_metrics")
        busy = sum(1 for r in got if r.get("state") == "working")
        if busy and isinstance(pm, dict) and type(pm.get("sessions_working")) is int:
            pm["sessions_working"] += busy
    except Exception:  # noqa: BLE001 — the census stands without them
        pass
    return result


# --- the list's side (bin/fleet-hub-sessions.sh, bin/fleet-session-cli.py) ------------

def list_row(w, node, login="", fleet_id="", lost=False):
    """One inventory row → the row `fleet ls` prints, or None when it is not one."""
    d = w.get("direct") if isinstance(w, dict) else None
    if not isinstance(d, dict) or w.get("kind") != KIND:
        return None
    ident = d.get("id") if isinstance(d.get("id"), str) and ID_RE.fullmatch(d["id"]) else ""
    if not ident or d.get("type") not in ("background", "interactive", "shell"):
        return None
    node = text(node, 64) or "?"
    out = dict(key="%s:%s/%s" % (KIND, node, ident), kind=KIND, name=text(w.get("name"), 80) or ident, title="",
               state=w.get("state") if w.get("state") in ("working", "idle", "done", "exited", "unknown") else "unknown",
               node=node, login=text(login, 64), agent=w.get("agent") if w.get("agent") in ("claude", "codex") else "",
               issue="", pr="", reap="", group="", repo="", record_only=True, lost=bool(lost), fleet_id="",
               worker_id="", host_fleet=text(fleet_id, 64),
               direct=dict(type=d["type"], id=ident, state=text(d.get("state"), 24), cwd=text(d.get("cwd"), 400)))
    if isinstance(d.get("session_id"), str) and SID_RE.fullmatch(d["session_id"]):
        out["direct"]["session_id"] = d["session_id"].lower()
    if type(d.get("pid")) is int and d["pid"] > 1:
        out["direct"]["pid"] = d["pid"]
    if d.get("tty"):
        out["direct"]["tty"] = text(d.get("tty"), 24)
    if type(w.get("born")) is int and w["born"] > 0:
        out["born"] = w["born"]
    return out


def from_hub(sessions, user, label):
    """The hub's fleet_sessions rows → this person's direct sessions on every
    machine, as list rows. user: the login whose rows are kept (`*` = every login
    the hub showed); label: machine name → the list's machine label."""
    out = []
    for s in sessions if isinstance(sessions, list) else []:
        if not isinstance(s, dict) or s.get("worker_id"):
            continue
        if user != "*" and s.get("os_user") != user:
            continue
        r = list_row(s.get("worker"), label(s.get("machine_name")), s.get("os_user") or "",
                     s.get("fleet_id") or "", s.get("availability") == "lost")
        if r is not None:
            out.append(r)
    return sorted(out, key=lambda r: (r["node"], -(r.get("born") or 0), r["key"]))


def local_rows(node, login, sockets=()):
    """This machine's own, for a login with no hub to ask."""
    return [r for r in (list_row(w, node, login) for w in rows(sockets=sockets)) if r is not None]


TYPE_SAY = {"background": "后台", "interactive": "终端", "shell": "终端"}
STATE_SAY = {"working": "在干活", "idle": "空闲", "done": "完成", "exited": "已停", "unknown": "开着"}
NATIVE_SAY = {"blocked": "等你", "failed": "失败", "stopped": "已停"}


def state_say(r):
    d = r.get("direct") or {}
    if r.get("lost"):
        return "失联"
    if r.get("state") != "working" and d.get("state") in NATIVE_SAY:
        return NATIVE_SAY[d["state"]]
    if d.get("type") != "background" and r.get("state") in ("idle", "unknown"):
        return "终端里开着"
    return STATE_SAY.get(r.get("state"), r.get("state") or "")


def cells(r):
    """The columns `fleet ls` prints for a direct session, in order."""
    d = r.get("direct") or {}
    return [("名称", r.get("name") or ""), ("机器", r.get("node") or ""), ("Agent", {"claude": "Claude", "codex": "Codex"}.get(r.get("agent"), "—")),
            ("类型", TYPE_SAY.get(d.get("type"), "")), ("状态", state_say(r)), ("目录", d.get("cwd") or ""), ("key", r.get("key") or "")]


# --- going into one (bin/fleet-direct-attach.sh) ---------------------------------------

def plan(ident, got):
    """(how, cwd, word, extra…) for `fleet open` of session <ident> among this
    login's rows, or None when it is not there."""
    for r in got:
        d = r.get("direct") or {}
        if d.get("id") != ident:
            continue
        cwd = d.get("cwd") or ""
        if d.get("type") == "background":
            if r.get("state") in ("done", "exited") and d.get("session_id"):
                return ("resume", cwd, d["session_id"])
            return ("attach", cwd, ident)
        return ("elsewhere", cwd, str(d.get("pid") or ""), d.get("tty") or "")
    return None


def main(argv):
    if argv[:1] == ["list"] and argv[1:] in ([], ["--fresh"]):
        json.dump(rows(sockets=fleet_sockets(conf_dir()), fresh=bool(argv[1:])), sys.stdout, ensure_ascii=False)
        sys.stdout.write("\n")
        return 0
    if len(argv) == 2 and argv[0] == "plan":
        if not ID_RE.fullmatch(argv[1]):
            return 3
        if not enabled():
            return 6
        # read now: an attach acts on what is there, never on a minute-old answer
        got = plan(argv[1], collect(conf_dir(), fleet_sockets(conf_dir())))
        if got is None:
            return 3
        # `-` for an empty field: a shell's `read` folds two tabs into one
        sys.stdout.write("\t".join(re.sub(r"[\t\n\r]", " ", f) or "-" for f in got) + "\n")
        return 0
    sys.stderr.write(__doc__.split("\n\n")[-1] + "\n")
    return 2


def fleet_sockets(conf):
    """This login's fleets, by name (a fleet's tmux socket label is its name)."""
    root = Path(conf) / "fleets"
    try:
        return sorted(n for n in os.listdir(str(root)) if (root / n / "conf").is_file())
    except OSError:
        return []


if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    sys.exit(main(sys.argv[1:]))
