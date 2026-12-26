#!/usr/bin/env python3
"""fleet-session-cli.py — the client's sessions from the command line (issue
#2365): whatever the row menu and ⌘P can do, a command can do.

    fleet ls [--all] [--json]            every live session: 名称 · 单号 · 机器 · Agent ·
                                         剩余 · 模型 · Effort · 状态 · 在问 · PR ·
                                         回收方式 (the same rows ⌘P lists; 在问 only
                                         when one asks — issue #2538); --all adds the
                                         已结束 ones (done / exited, no issue — #2565)
                                         under 「已结束 · 还开着 N」, the sidebar's and
                                         ⌘P's group (issue #3731: a window still up;
                                         the closed ones are /fleet-history's)
    fleet ls --services [--json]         every background service and scheduled
                                         task registered on your machines: 机器 ·
                                         登录 · 名称 · 类型 · 状态 · 上次 · 下次 ·
                                         最近日志, a failed one red (fleet-services.py,
                                         issue #2526)
    fleet archive [--yes] <会话>         归档：停止会话并从列表隐藏；还在运行的先问（--yes 不问）
    fleet unarchive <会话>               取消归档；fleet ls --archived 查看归档
    fleet show <会话>                    one session, every field
    fleet open <会话>                    the client onto it (as ↵ on its ⌘P line)
    fleet rename <会话> <新名…>          its display name (the hub's worker_rename,
                                         issue #2358 — the key never changes)
    fleet continue <Task或会话> [--agent claude|codex]  explicitly continue the same stopped Task
    fleet close <会话> [--yes]           persist a controlled Task stop; legacy worker_stop;
                                         pending task-only rows cancel their start;
                                         no confirmation; history remains resumable
    fleet close --test [--yes]           stop every test row; one confirmation unless --yes
    fleet reap <会话> <方式>             its reap policy — merged[:<dur>] ·
                                         done[:<dur>] · loop-end · at:<time> · keep
                                         (the hub's worker_reap_policy, issue #2368)
    fleet answer [<会话>] [<回答>]        answer a session that asks you — the first
                                         one waiting when none is named; the answer
                                         asked on the terminal when none is given,
                                         under the question's own words (#2538)
    fleet notices [--n 50] [--json]      ✦ 消息: the newest notices the 看台's top
                                         line drew (or would have) — the same list
                                         ⌘P's ✦ 消息 opens (bin/fleet_notice.py, T675)
    fleet service stop|start|restart <名称>
    fleet task stop|start|restart <名称>
    fleet task run <名称> --now
    fleet task schedule <名称> (--at HH:MM | --cron '…') [--tz Z]
                                         your background service / scheduled task on
                                         whichever managed machine holds it (the
                                         hub's service_control, issue #2527;
                                         --machine M / --login L when the name is
                                         on more than one). The rest of fleet
                                         service|task (add · rm · ls · logs · cred)
                                         runs on that machine itself

直连会话 (direct sessions, bin/fleet_direct_sessions.py): what a managed login runs
at its own shell, outside any fleet window — Claude Code's background sessions, a
`claude` or `codex` open in someone's terminal. `fleet ls` prints them in a group
of their own under the sessions (名称 · 机器 · Agent · 类型 · 状态 · 目录 · key), every
machine's as the hub relays them and this machine's read here (a login's own are
read and reported only where it turned them on — FLEET_DIRECT_SESSIONS=1, off by
default; the other machines' are listed either way); `--json` carries
them after the sessions, each marked `kind: "direct"` with a `direct` object
(type · id · state · cwd · session_id · pid · tty) and its `login`. They are no
fleet window and the hub cannot address one: `show` and `open` take one — by its
key `direct:<机器>/<id>`, `direct:<id>`, or a name no session answers to — and
every other verb refuses it. `fleet open` goes INTO a background one, on the
machine that holds it (bin/fleet-direct-attach.sh: `claude attach`, or `claude
--resume` once it has ended) — on this terminal, over that machine's link when it
is another; one open in a terminal is said where, never taken over.

<会话> is a name (a part of it is enough), `#<单号>` / `<单号>`, its task / code,
its whole ID, or the row's key (`wid:<fleet>/<name>`). Matching is ONE resolver
that refuses rather than guesses (CLAUDE.md, issue #1537): the row's key, its
task or code, its ID, its issue number, its whole name or title, else the rows
whose name or title holds it — two or more is AMBIGUOUS: the candidates on
stderr and exit 4, never the first of them.

`fleet open <url | :port[/path] | file>` and `fleet show <file>` are what they
were (fleet-open.sh / fleet-show.sh): an argument that is a URL, a `:port` or an
existing file goes there, unchanged.

The rows are a fleet machine's own — `tmux-dashboard-rows.sh --rows`, every
folded row too (fleet-quickopen.py `full_rows`): this machine's windows off
tmux, the other machines' sessions off the hub's cache (`wid:` rows), and — a
session with no window is on neither — this machine's own cold parks
(parked, no window, no process) off the cache's local rows, as the `wid:` rows every other
machine lists them by (FLEET_ROWS_COLD=1; BREAK-IT ls-own-cold-missing). The
hub's list then joins each by its ID (pending_rows: code, task, archived) and
adds the records with no session row. Every write is a hub write by
the session's worker_id (fleet-hub-write.sh, the one write client): this
computer never acts on a window it does not have.

THE CLIENT HAS NO TMUX (issue #3004, EPIC #2999 C7 — the thin client): the same
verbs run ON THE HOME MACHINE — `fleet-thin.py
--run -- python3 <bin>/fleet-session-cli.py --home <verb> …`, one ssh over the
line a connection takes. `--home` (also what a person on a fleet machine gets
when no client runs there) reads this machine's fleet: its session (the first
live one), the fleet server's environment, the same row producer — so the rows
are every machine's, as the hub's cache has them — a cache that is missing (a
fresh login whose hub loop never ran) or older than FLEET_HUB_SESSIONS_STALE is
refreshed once first (issue #3478: the machine the hub picked to enter is not
always where the sessions are), and a silent hub is said. `open` there switches the
newest thin 看台 with a client attached (fleet_view.go — the one switch road).
The road, in order: a fleet live on this machine → --home here; else → the home
over --run (the old client's own road went with it, issue #3008).

Exit: 0 done · 1 the action failed, or no client running · 2 usage · 3 no such
session · 4 more than one session matches.
剩余 · 模型 · Effort (issue #2431) are each session's measurement bus as its own
header shows it (conf/statusline.sh stamps it): another machine's off the hub's
session cache (global/remote_<fleet>, the node's inventory columns 24-28), this
machine's off its window when the cache has none. 剩余 is coloured on a terminal
— >50 green, 20–50 amber, <20 or at the handoff line red — and a reading older
than 5 minutes is grey with 「(N 分钟前)」; a node too old to report it shows —.

A session the TEST identity's client placed (`fleet --test-identity`, issue
#2505: the node's @test_identity, field 26 of the cache) is no row on the list;
here it is listed with 「（测试）」 after its name, and `close --test` stops them all.

Seams (tests): FLEET_SESSION_CLI_ROWS (a switch-rows.tsv to read instead of the
producer), FLEET_SESSION_CLI_CACHE (a remote_<fleet> cache to read instead of the
client's; "" = none), FLEET_SESSION_CLI_NOW (the clock), FLEET_SESSION_CLI_WRITE (a script run in fleet-hub-write.sh's place,
same argv), FLEET_SESSION_CLI_REFRESH (a command run in `fleet-hub-sessions.sh
--refresh`'s place on the --home road), FLEET_SESSION_CLI_DIRECT (a direct_rows.json
to read as the whole list of direct sessions; with FLEET_SESSION_CLI_ROWS and
without it there are none), FLEET_SESSION_CLI_ATTACH (a program run in
bin/fleet-direct-attach.sh's place, and in the link's for another machine — its
argv then starts `--far <machine> <login>`).
"""
import importlib.util
import json
import os
import re
import shlex
import socket
import subprocess
import sys
import time
import unicodedata

from pathlib import Path

BIN = Path(__file__).absolute().parent
sys.path.insert(0, str(BIN))
from fleet_ticket_url import ticket_url  # noqa: E402 — where a ticket reads (issue #3596)
VERBS = ("ls", "show", "open", "rename", "archive", "unarchive", "close", "continue", "reap", "answer", "service", "task", "notices")
STATE_SAY = {"needs": "在问你", "failed": "失败", "working": "在干活", "looping": "循环中",
             "done": "完成", "idle": "空闲", "exited": "已退出", "sleeping": "睡着", "landed": "已落地", "starting": "待启动"}


def lib(name, file):
    spec = importlib.util.spec_from_file_location(name, str(BIN / file))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def say(text):
    print("fleet · " + text, file=sys.stderr)


def pending_start_task(row):
    # Task control lives on the home machine, outside the thin client package.
    # Keep import-time/help/services and forwarding free of server dependencies.
    from fleet_task_control import pending_start_task as resolve
    return resolve(row)


def cancel_pending_start(task):
    from fleet_task_control import cancel_pending_start as cancel
    return cancel(task)


# --- the rows ------------------------------------------------------------------------

def rows(gone=False):
    """The list's rows; gone=True adds the hub's ended sessions too (archive's
    choice — a session already stopped is still one you may archive, task M6WH)."""
    qo = lib("fleet_quickopen", "fleet-quickopen.py")
    seam = os.environ.get("FLEET_SESSION_CLI_ROWS")
    if seam:
        try:
            return own_ids(own_node(qo.parse_rows(Path(seam).read_text())))
        except OSError:
            return []
    if HOME[0]:
        hub_freshen()
    # cold=True: this machine's cold parks are rows here as on every other
    # machine — they have no window, so no row of the producer's without it
    got = qo.full_rows(os.environ.get("FLEET_SESSION", ""), timeout=15, cold=True)
    return pending_rows(own_ids(own_node(got or [])), gone)


def pending_rows(rs, gone_too=False):
    """Home-only row expansion, after main() has forwarded a thin client."""
    import fleet_view
    board = fleet_view.board_read()
    if not board:
        return rs
    groups, gone = fleet_view.board_apply(board, {g: [] for g in fleet_view.GROUPS}, [], [], "", "")
    known = {r.get("fleet_id") for r in rs if r.get("fleet_id")}
    entries = [r for group in [*groups.values(), gone] for r in group]
    # By key first (task T1669): an entry's ID / worker_id names its row; the title
    # (alias_match) only for an entry no key joined, and never a row a key took.
    joined = {}
    for r in entries:
        x = next((x for x in rs if (r.get('fid') and x.get('fleet_id') == r['fid'])
                  or (r.get('worker_id') and x.get('worker_id') == r['worker_id'])), None)
        if x is not None:
            joined[id(r)] = x
    taken = {id(x) for x in joined.values()}
    for r in entries:
        if id(r) not in joined:
            x = alias_match(rs, r, entries, taken)
            if x is not None:
                joined[id(r)] = x
    for r in entries:
        matched = joined.get(id(r))
        if matched is not None:
            if r.get('fid') and not is_fid(matched.get('fleet_id')):
                matched['fleet_id'] = r['fid']
            matched.update(archived=r.get("archived", False), board=r.get("board"), code=r.get("code") or matched.get("code") or "", cancel_request=r.get('cancel_request') or '', generation=r.get('generation'),
                           task=r.get('task') or matched.get('task') or '',
                           # the record's conclusion / PR (task T9AQ)
                           note=r.get('note') or matched.get('note') or '',
                           pr=matched.get('pr') or r.get('pr') or '',
                           execution_endpoint=r.get('execution_endpoint') or matched.get('execution_endpoint') or '')
            continue
        ended = gone_too and r.get("gone") and not r.get("archived")
        if not (ended or r.get("archived") or pending_start_task(r) or fleet_view.controlled_stop_task(r)) or r.get("fid") in known:
            continue
        rs.append(dict(key="id:" + r["board"], name=r["name"], title=r["text"],
                       state=r.get("state") or "starting", node=r.get("machine") or "", issue="", pr=r.get("pr") or "", reap="",
                       note=r.get("note") or "",
                       group="", repo=r.get("repo") or "", ended="gone" if ended else "", task=r["task"],
                       archived=r.get("archived", False), board=r.get("board"),
                       record_only=True, pending_start=r.get('pending_start',False),
                       pending_start_explicit=r.get('pending_start_explicit',False),
                       execution_endpoint=r.get('execution_endpoint') or '', lost=r.get('lost',False),
                       cancel_request=r.get('cancel_request') or '', generation=r.get('generation'),
                       fleet_id=r.get("fid") or "",
                       code=r.get("code") or ""))
    return rs


def alias_match(rs, entry, entries=(), taken=()):
    """Another machine's keyed session whose ID no key joined (task M6WH): the hub
    cache names it by its worker_id's key alias (`<fleet UUID>/<slug>:scratch-N`),
    the hub's list by its identity (`<fleet UUID>/<fid>`). own_ids already turned
    every alias the hub paired (`wid_ids`) into its ID, so this is the LAST resort
    (task T1669): the one row of the same fleet, not joined yet and carrying no ID
    of its own, whose title the list's title begins with (the cache clips it with
    «…») — and only when no other entry of the list could claim that row by the
    same rule. None, several rows, or several entries ⇒ None, never a guess."""
    wid = str(entry.get("worker_id") or "")
    if "/" not in wid or not entry.get("fid"):
        return None
    fleet = wid.split("/", 1)[0] + "/"

    def words(e):
        return str(e.get("text") or e.get("name") or "").strip()

    def fits(x, full):
        xw = str(x.get("worker_id") or "")
        if not xw.startswith(fleet) or is_fid(xw[len(fleet):]) or x.get("board") or id(x) in taken:
            return False
        if is_fid(x.get("fleet_id")):
            return False   # a row that knows its ID is joined by it, or by nothing
        t = str(x.get("title") or x.get("name") or "").strip().rstrip("…").rstrip()
        return bool(t) and full.startswith(t)

    full = words(entry)
    if not full:
        return None
    hits = [x for x in rs if fits(x, full)]
    if len(hits) != 1:
        return None
    rivals = [e for e in entries if e is not entry and e.get("fid") and e.get("fid") != entry.get("fid")
              and str(e.get("worker_id") or "").startswith(fleet) and words(e) and fits(hits[0], words(e))]
    return None if rivals else hits[0]


def hub_ok_age():
    """Seconds since the hub cache last stood (global/hub_ok, written by
    fleet-hub-sessions.sh and nowhere else) — None when it never has."""
    path = cache_path()
    if not path:
        return None
    try:
        ok = int(Path(os.path.dirname(path), "hub_ok").read_text().split()[0])
    except (OSError, ValueError, IndexError):
        return None
    return max(0, now() - ok)


def hub_freshen(force=False):
    """--home (issue #3478): the list is the person's sessions on EVERY machine, as
    the hub sees them — this fleet's hub cache, the one the sidebar reads. A thin
    client's `fleet ls` runs on whichever machine the hub picks to enter, and there
    the cache may never have been written (drill 35: a fresh login on mac-a, «the
    machine you used last», listed nothing while the session ran on mac-a) or have
    gone stale. Then ONE round of the loop's own `fleet-hub-sessions.sh --refresh`
    runs here before the rows are read — the same reader, no second one. The hub
    silent ⇒ the rows this machine has, and stderr says so. No hub here ⇒ the
    refresh is a no-op (rc 0): nothing said, byte for byte."""
    try:
        stale = int(os.environ.get("FLEET_HUB_SESSIONS_STALE") or 60)
    except ValueError:
        stale = 60
    age = hub_ok_age()
    if not force and age is not None and age <= stale:
        return
    seam = os.environ.get("FLEET_SESSION_CLI_REFRESH")
    cmd = shlex.split(seam) if seam else ["bash", str(BIN / "fleet-hub-sessions.sh"), "--refresh"]
    try:
        rc = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL, timeout=20).returncode
    except (OSError, subprocess.SubprocessError):
        rc = 1
    if rc != 0:
        me = me_label() or host_label() or "这台机器"
        say("入口没答，列表只有 %s 知道的会话（%s）" % (
            me, "入口上次的记录在 %d 分钟前" % (age // 60) if age is not None else "它还没拿到过入口的列表"))


def own_node(rs):
    """A row of THIS machine's own (no `wid:` key) carries no node in the list —
    the list draws it in this machine's group. `fleet ls` names it anyway: the
    hub cache's `#me` (issue #3464 — a thin client's `fleet ls` runs on its home,
    where the session it just opened is local, and the drill read its machine as
    «-»). No hub cache — a fresh login on its home, whose cache the hub loop never
    wrote (issue #3470) — ⇒ the name the node registers under: this host's short
    name through FLEET_NODE_ALIASES (host_label), the hub's machine_name rule."""
    me = me_label() or host_label()
    if me:
        for r in rs:
            if not r.get("node") and not str(r.get("key", "")).startswith("wid:"):
                r["node"] = me
    return rs


def own_ids(rs):
    """Every row's hub identity (issue #3467): `worker_id` + `fleet_id`. A `wid:`
    row's is its key; a row of THIS machine's own (`@7`, a window id — what a
    thin client's `fleet ls` gets back from its home, #3454) is the hub cache's
    local=1 row for that window, else — no hub — only the window's own
    @fleet_id. So every road that takes a key from `fleet ls` (locate in the
    drill, rename / reap / answer) reaches the same session by either key."""
    local = {}
    idents = wid_idents()
    for f in cache_lines():
        f += [""] * (12 - len(f))
        if f[0].startswith("wid:") and f[10] == "1" and f[11].startswith("@"):
            local[f[11]] = f[0][4:]
    fids = None
    for r in rs:
        k = str(r.get("key", ""))
        wid = k[4:] if k.startswith("wid:") else local.get(k, "")
        if not wid and k.startswith("@"):
            # no hub cache row (a fresh login, issue #3470): the id the inventory
            # sends the hub — `<fleet UUID>/<@fleet_id>` (fleet_worker_id)
            if fids is None:
                fids = window_fids()
            if fids.get(k) and fleet_uuid():
                wid = fleet_uuid() + "/" + fids[k]
        if wid:
            r["worker_id"] = wid
            r["fleet_id"] = wid.split("/", 1)[1] if "/" in wid else ""
            if k.startswith("wid:") and not is_fid(r["fleet_id"]) and is_fid(idents.get(wid)):
                # another machine's keyed session (task T1669): its worker_id is
                # the key alias; the hub paired it with its identity (wid_ids)
                r["fleet_id"] = idents[wid]
            if k.startswith("@") and not is_fid(r["fleet_id"]):
                # a keyed window's hub row carries its worker_id's key alias
                # (`<fleet UUID>/<slug>:scratch-N`), not an identity (task M6WH):
                # its fleet_id is the window's own @fleet_id (none: the alias
                # stays, and archive refuses it as no identity)
                if fids is None:
                    fids = window_fids()
                r["fleet_id"] = fids.get(k) or r["fleet_id"]
        elif k.startswith("@"):
            if fids is None:
                fids = window_fids()
            r["fleet_id"] = fids.get(k, "")
    return rs


def wid_idents():
    """{key-form worker_id: its ID} — the hub's pair (`wid_ids`, written beside the
    session cache by fleet-hub-sessions.sh; fleet_view.far_fid reads the same file)."""
    path = cache_path()
    out = {}
    if not path:
        return out
    try:
        text = Path(os.path.dirname(path), "wid_ids").read_text(encoding="utf-8", errors="replace")
    except OSError:
        return out
    for line in text.splitlines():
        w, _, fid = line.partition("\t")
        if w and is_fid(fid.strip()):
            out[w] = fid.strip().lower()
    return out


FID_RE = re.compile(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}")


def is_fid(s):
    """A session identity (a UUID, the hub's store.IsFleetID) — not a key alias."""
    return bool(FID_RE.fullmatch(str(s or "").lower()))


FLEET_UUID = []


def fleet_uuid():
    """This machine's fleet UUID, the one its inventory reports to the hub ('' =
    none): the fleet's frozen identity file, else the fleet library's fleet_uuid."""
    if not FLEET_UUID:
        sess = os.environ.get("FLEET_SESSION", "")
        u = ""
        if sess:
            d = os.environ.get("FLEET_CONF_DIR") or os.path.expanduser("~/.config/claude-fleet")
            try:
                u = Path(d, "fleets", sess, "identity").read_text().split("\n", 1)[0].strip().lower()
            except OSError:
                u = ""
            if not re.fullmatch(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", u):
                u = sh_lib('fleet_uuid "$2"', sess).lower() if not os.environ.get("FLEET_SESSION_CLI_ROWS") else ""
                if not re.fullmatch(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", u):
                    u = ""
        FLEET_UUID.append(u)
    return FLEET_UUID[0]


def host_label():
    """This machine as the hub names it with no cache to ask (issue #3470): the
    host's short name, renamed through FLEET_NODE_ALIASES (`mac-a.local=mac-a`) — the rule
    the hub loop writes `#me` with (fleet-hub-sessions.sh label) and the node
    registers under (its hostname). ('' = no hostname)."""
    h = socket.gethostname().split(".", 1)[0]
    if not h:
        return ""
    al = os.environ.get("FLEET_NODE_ALIASES")
    if al is None and not os.environ.get("FLEET_SESSION_CLI_ROWS"):
        al = sh_lib('printf "%s" "${FLEET_NODE_ALIASES:-}"')
    alias = dict(a.split("=", 1) for a in (al or "").split() if "=" in a)
    return alias.get(socket.gethostname()) or alias.get(h) or h


def window_fids():
    """{window id: @fleet_id} of this machine's fleet session ({} = none)."""
    sess = os.environ.get("FLEET_SESSION", "")
    if not sess:
        return {}
    try:
        got = subprocess.run(["tmux", "-L", sess, "list-windows", "-t", "=" + sess,
                              "-F", "#{window_id}\t#{@fleet_id}"],
                             stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=5).stdout
    except (OSError, subprocess.TimeoutExpired):
        return {}
    return {a: b for a, _, b in (l.partition("\t") for l in got.splitlines()) if b}


# --- the measurement bus (issue #2431) ---------------------------------------------

STALE_SECS = 300
AGENT_SAY = {"claude": "Claude", "codex": "Codex"}


def now():
    try:
        return int(os.environ["FLEET_SESSION_CLI_NOW"])
    except (KeyError, ValueError):
        return int(time.time())


def agent_say(agent):
    a = (agent or "").split(":", 1)[0]
    return AGENT_SAY.get(a, a)


def cache_path():
    """The hub's session cache this machine's list reads ('' = none)."""
    seam = os.environ.get("FLEET_SESSION_CLI_CACHE")
    if seam is not None:
        return seam
    return os.path.join(os.environ.get("TMPDIR") or "/tmp/claude-fleet-%d" % os.getuid(), ".claude-dash", "global",
                        "remote_" + os.environ.get("FLEET_SESSION", ""))


def cache_lines():
    """The hub cache's lines, each split on its unit separator ([] = none)."""
    path = cache_path()
    try:
        text = Path(path).read_text(encoding="utf-8", errors="replace") if path else ""
    except OSError:
        return []
    return [line.split("\x1f") for line in text.splitlines()]


def me_label():
    """This machine's label as the hub names it: the cache's `#me` line ('' = none)."""
    for f in cache_lines():
        if f[0] == "#me":
            return (f[1] if len(f) > 1 else "").strip()
    return ""


def bus_cache():
    """{row key: {agent, left, band, ts, model, effort}} off the hub's session
    cache — a `wid:` row by its key, this machine's own (local=1) by its window id
    too. Fields 21-25 are the bus; an older node's row has only its agent."""
    path = cache_path()
    out = {}
    try:
        lines = Path(path).read_text(encoding="utf-8", errors="replace").splitlines() if path else []
    except OSError:
        lines = []
    for line in lines:
        f = line.split("\x1f")
        if not f[0].startswith("wid:"):
            continue
        f += [""] * (28 - len(f))
        m = {"agent": f[6], "test": f[25] == "1"}
        if any(f[20:25]):
            m.update(left=f[20], band=f[21], ts=f[22], model=f[23], effort=f[24])
        if f[5] == "needs" and (f[26] or f[27]):
            m.update(ask_kind=f[26], ask=f[27])
        out[f[0]] = m
        if f[10] == "1" and f[11].startswith("@"):
            out[f[11]] = m
    return out


def bus_local(keys):
    """This machine's windows the cache did not cover (no hub): their own stamps,
    read the way the node's inventory reads them."""
    sess = os.environ.get("FLEET_SESSION", "")
    if not keys or not sess:
        return {}
    fmt = ("#{window_id}\t#{@cc_agent}\t#{?#{!=:#{@ctx_left},},#{@ctx_left},#{?@ctx_pct,#{e|-:100,#{@ctx_pct}},}}"
           "\t#{?#{&&:#{@ctx_est},#{==:#{@ctx_pct},}},#{?#{!=:#{@ctx_left},},est,reset},#{@ctx_band}}\t#{@ctx_ts}\t#{?@model,#{@model},#{?#{==:#{@cc_agent},codex},#{@cc_model},}}\t#{@effort}"
           "\t#{?#{==:#{@test_identity},1},1,}"
           "\t#{?#{==:#{@claude_state},needs},#{@claude_needs},}\t#{?#{==:#{@claude_state},needs},#{@claude_needs_detail},}")
    try:
        got = subprocess.run(["tmux", "-u", "-L", sess, "list-windows", "-t", "=" + sess, "-F", fmt],
                             stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=5).stdout
    except (OSError, subprocess.TimeoutExpired):
        return {}
    out = {}
    for line in got.splitlines():
        f = (line.split("\t") + [""] * 10)[:10]
        if f[0] in keys:
            m = {"agent": f[1], "test": f[7] == "1"}
            if any(f[2:7]):
                m.update(left=f[2], band=f[3], ts=f[4], model=f[5], effort=f[6])
            if f[9].strip():
                m.update(ask_kind=ASK_KIND.get(f[8], ""), ask=f[9])
            out[f[0]] = m
    return out


# @claude_needs subtype → the kind the agent says (issue #2538)
ASK_KIND = {"perm": "permission", "ask": "question", "auth": "auth", "error": "error"}
ASK_SAY = {"permission": "权限", "question": "问题", "auth": "登录", "error": "出错"}
ASK_COL = 40


def attach_bus(rs):
    """Every row gets agent · left · band · ts · model · effort ('' = unknown),
    and — a session that waits on you — ask_kind · ask: what it asks, in its own
    words (issue #2538)."""
    bus = bus_cache()
    bus.update(bus_local({r["key"] for r in rs if r["key"].startswith("@") and r["key"] not in bus}))
    fv, lists, only = None, {}, None
    for r in rs:
        m = bus.get(r["key"], {})
        r["agent"] = agent_say(m.get("agent", ""))
        r["test"] = bool(m.get("test"))
        for k in ("left", "band", "ts", "model", "effort"):
            r[k] = m.get(k, "")
        ask = re.sub(r"[\x00-\x1f\x7f]+", " ", m.get("ask", "")).strip()[:200] if r["state"] == "needs" else ""
        kind = m.get("ask_kind", "") if ask else ""
        if not ask and r.get("issue") and not r.get("ended"):
            # an unanswered ⛔ ask on its issue (issue #4225): ⌘P's 等你, the same
            # reader (fleet_view.open_ask — the issue bridge's book, local only)
            if fv is None:
                fv = lib("fleet_view", "fleet_view.py")
                only = fv.fleet_only_slug(os.environ.get("FLEET_SESSION", ""))
            repo = r.get("repo") or ""
            ask = fv.open_ask(fv.repo_slug(repo) if "/" in repo else only, r["issue"], lists)
            kind = "question" if ask else ""
        r["ask"], r["ask_kind"] = ask, kind
    return rs


def ask_text(r, short=False):
    """在问: `权限：Bash: git push…` — the kind's word and the words, the first
    ASK_COL characters when `short` (the ls column); "" when it asks nothing."""
    text = r.get("ask") or ""
    if not text:
        return ""
    if short and len(text) > ASK_COL:
        text = text[:ASK_COL] + "…"
    word = ASK_SAY.get(r.get("ask_kind") or "", "")
    return (word + "：" if word else "") + text


def left_cell(r, colour):
    """剩余: `62%`, `47% (8 分钟前)` when stale; — when the node never said."""
    if r.get("band") == "reset":
        return "\x1b[90m已清空\x1b[0m" if colour else "已清空"
    estimated = r.get("band") == "est"
    left = r.get("left", "")
    if not re.fullmatch(r"[0-9]{1,3}", left or ""):
        return "—"
    text = ("≈" if estimated else "") + left + "%"
    age = now() - int(r["ts"]) if re.fullmatch(r"[0-9]+", r.get("ts") or "") else -1
    stale = age >= STALE_SECS
    if stale:
        text += " (%d 分钟前)" % (age // 60)
    if not colour:
        return text
    n = int(left)
    code = "90" if stale or estimated else "31" if r.get("band") == "handoff" or n < 20 else "33" if n <= 50 else "32"
    return "\x1b[%sm%s\x1b[0m" % (code, text)


def cells(text):
    text = re.sub(r"\x1b\[[0-9;]*m", "", text)
    return sum(2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in text)


def pad(text, width):
    return text + " " * max(0, width - cells(text))


def progress(r):
    """The row's badge when it is a count (issue #2544): an EPIC driver's core
    members merged / core members, a parent's sub-tasks done / total; "" else."""
    b = (r.get("badge") or "").strip()
    return b if re.fullmatch(r"[0-9]{1,4}/[0-9]{1,4}", b) else ""


def epic_link(r):
    """An EPIC driver's 总单 (issue #2544) — its row is named `<简称>·批次`,
    titled `EPIC: …`, or a scratch (no issue of its own) wearing an issue cell,
    which is the parent's — as a GitHub URL."""
    repo, issue = r.get("repo") or "", r.get("issue") or ""
    if not issue or not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo):
        return ""
    if not (r["name"].endswith("·批次") or re.search(r"(^|[:/])scratch-[0-9]+$", r["key"])
            or re.match(r"EPIC\s*[:：]", r.get("title") or "", re.I)):
        return ""
    return ticket_url(repo, issue)


def fields(r, colour=False, short=True):
    """The columns `ls` prints and `show` names, in order — 在问 (issue #2538)
    clipped for `ls`, whole for `show` (short=False)."""
    return [("名称", r["name"] + ("（测试）" if r.get("test") else "")), ("进度", progress(r)), ("单号", "#" + r["issue"] if r["issue"] else ""), ("机器", r["node"]),
            ("Agent", r.get("agent") or "—"), ("剩余", left_cell(r, colour)),
            ("模型", r.get("model") or "—"), ("Effort", r.get("effort") or "—"),
            ("状态", STATE_SAY.get(r["state"], r["state"])), ("在问", ask_text(r, short)), ("PR", r["pr"]),
            ("回收方式", r["reap"])]


# --- ONE resolver: refuses rather than guesses ---------------------------------------

def resolve(all_rows, query):
    """(rows, how) — exactly one row, or every candidate. Tried in order, the
    first step that matches anything decides: the key, the task / code, the
    session's whole ID, the issue number, the whole name / title (any case),
    then name / title holding the query."""
    q = query.strip()
    if not q:
        return [], ""
    by_key = [r for r in all_rows if r["key"] == q]
    if by_key:
        return by_key, "key"
    by_task = [r for r in all_rows if q in (r.get("task"), r.get("code"))]
    if by_task:
        return by_task, "task"
    if is_fid(q):
        # the session's whole ID (`fleet ls --json`'s fleet_id, the hub list's id)
        by_id = [r for r in all_rows if str(r.get("fleet_id") or "").lower() == q.lower()]
        if by_id:
            return by_id, "id"
    if re.fullmatch(r"#?\d+", q):
        return [r for r in all_rows if r["issue"] == q.lstrip("#")], "issue"
    low = q.casefold()
    exact = [r for r in all_rows if low in (r["name"].casefold(), (r.get("title") or "").casefold())]
    if exact:
        return exact, "name"
    return [r for r in all_rows if low in r["name"].casefold() or low in (r.get("title") or "").casefold()], "part"


def one(all_rows, query):
    """The one row `query` names, or None after saying why (rc set on it)."""
    hit, _ = resolve(all_rows, query)
    if len(hit) == 1:
        return hit[0], 0
    if not hit:
        say("没有叫「%s」的会话（fleet ls 列出全部）" % query)
        return None, 3
    say("「%s」对上了 %d 个会话，请说得更准（用 #单号 或整名）：" % (query, len(hit)))
    table(hit, sys.stderr)
    return None, 4


def table(rs, out=sys.stdout):
    colour = out.isatty() and not os.environ.get("NO_COLOR")
    # 进度 (issue #2544) only when some row has a count: a list without one
    # prints byte for byte as before
    drop = set() if any(progress(r) for r in rs) else {"进度"}
    # 在问 (issue #2538) likewise only when some row asks you something
    if not any(r.get("ask") for r in rs):
        drop.add("在问")
    cols = [[name for name, _ in fields(rs[0]) if name not in drop]] if rs else []
    body = [[v for k, v in fields(r, colour) if k not in drop] for r in rs]
    widths = [max(cells(row[i]) for row in cols + body) for i in range(len(cols[0]))] if rs else []
    for row in cols + body:
        print("  ".join(pad(v, w) for v, w in zip(row, widths)).rstrip(), file=out)


# --- direct sessions: a login's own, outside any fleet window ---------------------------

def direct_lib():
    """bin/fleet_direct_sessions.py, or None on a computer that has none (a
    client-only package: its verbs run on the home, where it is)."""
    try:
        import fleet_direct_sessions
        return fleet_direct_sessions
    except Exception:  # noqa: BLE001 — the list of sessions stands without them
        return None


def my_login():
    try:
        import pwd
        return pwd.getpwuid(os.getuid()).pw_name
    except (ImportError, KeyError):
        return os.environ.get("USER") or ""


def direct_here(r):
    """Is the direct session r this machine's and this login's?"""
    return r.get("node") == (me_label() or host_label()) and r.get("login") in ("", my_login())


def direct_rows():
    """Every machine's direct sessions as the hub relays them (direct_rows.json,
    written beside the hub's session cache by fleet-hub-sessions.sh), with THIS
    machine's own read here in their place — fresher, and there with no hub at
    all. This login's own are read only where it turned them on
    (FLEET_DIRECT_SESSIONS=1, off by default): off, there is none of its own —
    not the hub's last word of them either — and the other machines' stand."""
    ds = direct_lib()
    seam = os.environ.get("FLEET_SESSION_CLI_DIRECT")
    if ds is None or (seam is None and os.environ.get("FLEET_SESSION_CLI_ROWS")):
        return []
    path = seam if seam is not None else (os.path.join(os.path.dirname(cache_path()), "direct_rows.json") if cache_path() else "")
    try:
        got = json.loads(Path(path).read_text(encoding="utf-8")) if path else []
    except (OSError, ValueError):
        got = []
    far = [r for r in got if isinstance(r, dict) and isinstance(r.get("direct"), dict)
           and str(r.get("key", "")).startswith("direct:") and isinstance(r.get("name"), str)] if isinstance(got, list) else []
    for r in far:
        for k in ("issue", "pr", "reap", "title", "node", "login", "state"):
            if not isinstance(r.get(k), str):
                r[k] = ""
    if seam is not None:
        return far
    try:
        mine = ds.local_rows(me_label() or host_label(), my_login(), ds.fleet_sockets(ds.conf_dir())) if ds.enabled() else []
    except Exception:  # noqa: BLE001
        return far
    return mine + [r for r in far if not direct_here(r)]


def direct_table(rs, out=sys.stdout):
    ds = direct_lib()
    rows_ = [[v for _, v in ds.cells(r)] for r in rs]
    head = [[k for k, _ in ds.cells(rs[0])]] if rs else []
    widths = [max(cells(row[i]) for row in head + rows_) for i in range(len(head[0]))] if rs else []
    for row in head + rows_:
        print("  ".join(pad(v, w) for v, w in zip(row, widths)).rstrip(), file=out)


def direct_resolve(rs, query):
    """As resolve(), for direct sessions: the key, `direct:<id>` or the bare id,
    the whole name, then a name holding the query."""
    q = query.strip()
    if not q:
        return []
    for pick in (lambda r: r["key"] == q, lambda r: q in ("direct:" + r["direct"].get("id", ""), r["direct"].get("id")),
                 lambda r: r["name"].casefold() == q.casefold(), lambda r: q.casefold() in r["name"].casefold()):
        hit = [r for r in rs if pick(r)]
        if hit:
            return hit
    return []


def one_any(query):
    """one() over the sessions; a query none of them answers to is tried on the
    direct sessions — never the other way, so a name that picked a session
    yesterday picks it today."""
    rs = rows()
    if resolve(rs, query)[0] or not query.strip():
        return one(rs, query)
    hit = direct_resolve(direct_rows(), query)
    if len(hit) == 1:
        return hit[0], 0
    if not hit:
        return one(rs, query)
    say("「%s」对上了 %d 个直连会话，请用 key：" % (query, len(hit)))
    direct_table(hit, sys.stderr)
    return None, 4


def direct_show(row):
    ds = direct_lib()
    d = row["direct"]
    lines = [(k, v) for k, v in ds.cells(row) if k != "key"] + [
        ("登录", row.get("login") or ""), ("id", d.get("id") or ""), ("会话 ID", d.get("session_id") or ""),
        ("pid", str(d.get("pid") or "")), ("终端", d.get("tty") or ""), ("key", row["key"])]
    w = max(cells(k) for k, _ in lines)
    for k, v in lines:
        if v:
            print("%s  %s" % (pad(k, w), v))
    return 0


def direct_open(row):
    """`fleet open` of a direct session: into it, on the machine that holds it."""
    d = row["direct"]
    where = row.get("node") or "?"
    if d.get("type") != "background":
        say("「%s」开在 %s 的终端里（%s）— 不接管：到那个终端里用它" % (
            row["name"], where, " · ".join(x for x in (d.get("tty") or "", d.get("cwd") or "") if x) or "pid %s" % (d.get("pid") or "?")))
        return 1
    if row.get("lost"):
        say("「%s」所在的 %s 失联了，进不去" % (row["name"], where))
        return 1
    if not (sys.stdin.isatty() and sys.stdout.isatty()):
        say("进「%s」要一个终端：在终端里敲 fleet open %s" % (row["name"], row["key"]))
        return 1
    ident = d.get("id") or ""
    seam = os.environ.get("FLEET_SESSION_CLI_ATTACH")
    if direct_here(row):
        argv = [seam, ident] if seam else ["bash", str(BIN / "fleet-direct-attach.sh"), ident]
        return subprocess.call(argv)
    if seam:
        return subprocess.call([seam, "--far", where, row.get("login") or "", ident])
    rbin = os.environ.get("FLEET_REMOTE_BIN") or ".claude/fleet/bin"
    rc = subprocess.call([sys.executable or "python3", str(BIN / "fleet-peerlink.py"), "exec", where]
                         + (["--login", row["login"]] if row.get("login") else [])
                         + ["--tty", "--", "bash", rbin + "/fleet-direct-attach.sh", ident])
    if rc == 3:
        say("这里到 %s 没有连接：到 %s 上敲 fleet open %s" % (where, where, "direct:" + ident))
        return 1
    return rc


def refuse_direct(verb, args):
    """A direct session is no fleet window: a verb that acts on one is refused by
    its key, before any read (a name only a direct session has is «no such session»)."""
    key = next((a for a in args if a.startswith("direct:")), "")
    if not key or verb in ("ls", "show", "open", "notices", "service", "task"):
        return False
    say("%s：「%s」是直连会话，不是 fleet 窗口 — 只能 fleet ls / show / open；停止、改名在 Claude Code 自己那里（claude stop <id>）" % (verb, key))
    return True


# --- writes --------------------------------------------------------------------------

def worker_id(row):
    """The hub's id of the row — a `wid:` key's, or an own row's off the hub
    cache (own_ids, issue #3467); '' = not a session the hub knows."""
    return row.get("worker_id") or (row["key"][4:] if row["key"].startswith("wid:") else "")


def hub_write(tool, args, wait=30):
    """fleet-hub-write.sh <tool> → (ok, one line for a person)."""
    try:
        writer = os.environ.get("FLEET_SESSION_CLI_WRITE") or str(BIN / "fleet-hub-write.sh")
        out = subprocess.run(["bash", writer, tool, json.dumps(args, ensure_ascii=False),
                              "--wait", str(wait)], stdin=subprocess.DEVNULL,
                             capture_output=True, text=True, timeout=wait + 30)
    except (OSError, subprocess.TimeoutExpired) as e:
        return False, "没发出去 — %s" % e
    try:
        o = json.loads(out.stdout.strip().splitlines()[-1])
    except (ValueError, IndexError):
        why = (out.stderr.strip().splitlines() or ["入口没有回答"])[-1].replace("fleet-hub-write: ", "")
        return False, "没发出去 — " + why
    if "error" in o and not o.get("operation_id"):
        e = o["error"] if isinstance(o["error"], dict) else {"message": str(o["error"])}
        return False, "入口拒绝 — %s%s" % ((e.get("code") + ": ") if e.get("code") else "", e.get("message", ""))
    st = o.get("status", "?")
    res = o.get("result") if isinstance(o.get("result"), dict) else {}
    err = res.get("error") if isinstance(res.get("error"), dict) else {}
    if st == "succeeded":
        how = res.get("how") or res.get("delivery") or ""
        return True, "已完成" + (" · " + str(how) if how else "")
    if st in ("accepted", "running", "pending"):
        return True, "入口已受理，那台机器处理中"
    if st == "failed":
        return False, "被拒绝 — %s: %s" % (err.get("code", "?"), err.get("message", ""))
    return False, "未确认（%s）— %s" % (st, err.get("message", "op=" + str(o.get("operation_id", "?"))))


def remote_only(row, what):
    if worker_id(row):
        return True
    say("%s：「%s」不是入口上的会话（%s），在它所在的机器上用侧栏做" % (what, row["name"], row["key"]))
    return False


def ask(prompt):
    if not sys.stdin.isatty():
        return None
    try:
        return input(prompt)
    except (EOFError, KeyboardInterrupt):
        print(file=sys.stderr)
        return None


# --- the verbs -----------------------------------------------------------------------

def cmd_ls(args):
    if "--services" in args:
        rest = [a for a in args if a != "--services"]
        if rest not in ([], ["--json"]):
            return usage()
        return lib("fleet_services", "fleet-services.py").main(rest)
    if any(a not in ("--json", "--all", "--archived") for a in args) or len(set(args)) != len(args):
        return usage()
    rs = [r for r in rows() if bool(r.get("archived")) == ("--archived" in args)]
    if "--all" not in args and "--archived" not in args:
        # the list's own 已结束 group (issue #2565): over, so off the default list
        rs = [r for r in rs if not r.get("ended")]
        # a 「结果给你」 row (issue #3517): the report of a session already gone
        # (`<key> REAPED`), the sidebar's note to read — not a session
        rs = [r for r in rs if not r["key"].startswith("orphanrep:")]
    rs = attach_bus(rs)
    # a login's own sessions outside any fleet window — after the sessions, in a
    # group of their own; an ended one (done / stopped) only with --all, as a
    # session's is. No direct session ⇒ every byte below is what it was.
    direct = [] if "--archived" in args else direct_rows()
    if "--all" not in args:
        direct = [r for r in direct if r.get("state") not in ("done", "exited")]
    if "--json" in args:
        keep = ("key", "name", "state", "issue", "node", "pr", "reap", "title", "group", "repo", "test",
                "archived", "worker_id", "fleet_id", "ended", "task", "code", "pending_start", "record_only", "note")
        derived = (("progress", progress), ("epic_url", epic_link), ("window", row_window))
        bus = (("agent", "agent"), ("ctx_left", "left"), ("ctx_band", "band"), ("ctx_ts", "ts"),
               ("model", "model"), ("effort", "effort"), ("ask_kind", "ask_kind"), ("ask", "ask"))
        print(json.dumps([dict({k: r.get(k, False if k == "test" else "") for k in keep if k != "ended"},
                               **({"ended": True} if r.get("ended") else {}), **{k: r.get(v, "") for k, v in bus},
                               **{k: f(r) for k, f in derived})
                          for r in rs] +
                         [dict({k: r.get(k, False if k == "test" else "") for k in keep if k != "ended"},
                               **{k: agent_say(r.get("agent")) if k == "agent" else "" for k, _ in bus},
                               **{k: "" for k, _ in derived}, kind="direct", login=r.get("login") or "", direct=r["direct"])
                          for r in direct], ensure_ascii=False))
        return 0
    if not rs and not direct:
        say("没有会话（客户端还没拿到列表时也是这样：稍等再试）")
        return 0
    live = [r for r in rs if not r.get("ended")]
    over = [r for r in rs if r.get("ended")]
    if live:
        table(live)
    if over:
        # the same group, the same words as the sidebar's and ⌘P's (issue #3731)
        print(("\n" if live else "") + "已结束 · 还开着 %d 个" % len(over))
        table(over)
    if direct:
        print(("\n" if rs else "") + "直连会话 · %d 个（不在 fleet 窗口里：登录的后台会话和终端里开着的；fleet open <key> 进去）" % len(direct))
        direct_table(direct)
    return 0


_FLEET_ID = []
_INV_WINS = []


def inventory_windows():
    """{ID: window id} off the hub's last answer beside the cache (hubsess.body,
    fleet-hub-sessions.sh): each session's window as its machine reported it in
    its latest inventory — read once per run, {} when there is none."""
    if not _INV_WINS:
        out = {}
        path = cache_path()
        try:
            body = json.loads(Path(os.path.dirname(path), "hubsess.body").read_text(encoding="utf-8")) if path else {}
        except (OSError, ValueError):
            body = {}
        for s in (body.get("sessions") if isinstance(body, dict) else None) or []:
            w = s.get("worker") if isinstance(s, dict) else None
            if isinstance(w, dict) and is_fid(w.get("identity")) and re.fullmatch(r"@[0-9]{1,9}", str(w.get("window_id") or "")):
                out[w["identity"].lower()] = w["window_id"]
        _INV_WINS.append(out)
    return _INV_WINS[0]


def row_window(row):
    """The window the row's session lives in (task T1669): a row of this machine
    is its window (`@7`, its key); another machine's, its ID record's window as
    the hub mirrors it (fleet_id.py note_window keeps it current) — '' unknown."""
    k = str(row.get("key") or "")
    if k.startswith("@"):
        return k
    fid = str(row.get("fleet_id") or "")
    if not is_fid(fid):
        return ""
    live = inventory_windows().get(fid.lower())
    if live:
        return live   # the machine's own word this beat (the inventory's window_id)
    try:
        if not _FLEET_ID:
            _FLEET_ID.append(lib("fleet_id", "fleet_id.py"))
        rec = _FLEET_ID[0].cache_raw(fid)
    except Exception:  # noqa: BLE001 — a missing / broken cache never costs the list
        return ""
    w = rec.get("window") if isinstance(rec, dict) else ""
    return w if isinstance(w, str) and re.fullmatch(r"@[0-9]{1,9}", w) else ""


def archive_stops(row):
    """Archive = stop + hide (task DDBQ): a session still open is stopped first."""
    return not row.get("archived") and not row.get("ended") and (row.get("state") or "") not in ("", "exited", "gone", "unknown", "landed")


def archive_busy(row):
    """…and asked about first only while it is still doing something."""
    return bool(row.get("running")) or row.get("state") in ("working", "needs", "blocked", "looping", "starting")


def cmd_archive(args, archived=True):
    yes = "--yes" in args or "-y" in args
    args = [a for a in args if a not in ("--yes", "-y")]
    if len(args) != 1:
        return usage()
    row, rc = one(rows(gone=archived), args[0])
    if row is None:
        return rc
    fid = row.get("board") or row.get("fleet_id")
    if not is_fid(fid):
        # checked before any stop: a key alias is no identity, and the hub
        # refuses it — never stop a session that then cannot be archived
        say("入口尚未确认此会话的身份，请稍后重试")
        return 1
    if archived and archive_stops(row):
        if archive_busy(row) and not yes:
            got = ask("「%s」还在运行，归档会停止它。确定？[y/N] " % (row.get("name") or args[0]))
            if got is None:
                say("不在终端里：确认请加 --yes")
                return 2
            if got.strip().lower() not in ("y", "yes"):
                return 1
        if stop_row(row):
            say("没能停止，未归档")
            return 1
    ok, why = hub_write("session_archive", {"id": fid, "archived": archived})
    if ok and not os.environ.get("FLEET_SESSION_CLI_ROWS"):
        hub_freshen(force=True)
    say(("已归档" if archived else "已取消归档") if ok else why)
    return 0 if ok else 1


def cmd_show(args):
    if len(args) != 1:
        return usage()
    row, rc = one_any(args[0])
    if row is None:
        return rc
    if row.get("kind") == "direct":
        return direct_show(row)
    attach_bus([row])
    lines = fields(row, sys.stdout.isatty() and not os.environ.get("NO_COLOR"), short=False) + [("标题", row.get("title") or ""), ("结论", row.get("note") or ""), ("总单", epic_link(row)), ("仓库", row.get("repo") or ""),
                           ("分组", row.get("group") or ""), ("key", row["key"])]
    w = max(cells(k) for k, _ in lines)
    for k, v in lines:
        if v:
            print("%s  %s" % (pad(k, w), v))
    return 0


def cmd_open(args):
    if len(args) != 1:
        return usage()
    row, rc = one_any(args[0])
    if row is None:
        return rc
    if row.get("kind") == "direct":
        return direct_open(row)
    qo = lib("fleet_quickopen", "fleet-quickopen.py")
    if HOME[0]:
        return home_open(qo, row)
    say("这里没有客户端，切不过去（先敲 fleet 打开客户端）")
    return 1


def cmd_rename(args):
    if len(args) < 2:
        return usage()
    new = " ".join(args[1:]).strip()
    row, rc = one(rows(), args[0])
    if row is None:
        return rc
    if not new:
        return usage()
    if not remote_only(row, "改名"):
        return 1
    ok, line = hub_write("worker_rename", {"worker_id": worker_id(row), "name": new})
    print("改名 %s → %s：%s" % (row["name"], new, line), file=sys.stdout if ok else sys.stderr)
    return 0 if ok else 1


def cmd_continue(args):
    agent = None
    if len(args) == 3 and args[1] == '--agent' and args[2] in ('claude', 'codex'):
        agent = args[2]
        args = args[:1]
    if len(args) != 1:
        return usage()
    from fleet_task_control import continue_task
    if re.fullmatch(r'T[1-9][0-9]*', args[0]):
        row = {'task': args[0]}
    else:
        row, rc = one(rows(), args[0])
        if row is None:
            return rc
    rc, line = continue_task(row, agent=agent) if agent else continue_task(row)
    print(line, file=sys.stderr if rc else sys.stdout)
    return rc


def cmd_close(args):
    yes = "--yes" in args or "-y" in args
    rest = [a for a in args if a not in ("--yes", "-y")]
    if rest == ["--test"]:
        return close_tests(yes)
    if len(rest) != 1:
        return usage()
    row, rc = one(rows(), rest[0])
    if row is None:
        return rc
    # --yes / -y remain accepted for scripts written for the former reap flow.
    # A person's explicit stop does not wait for a result, loop or reap policy.
    return stop_row(row)


def close_tests(yes):
    """`fleet close --test` (issue #2505): every test row, one question for all."""
    rs = [r for r in attach_bus(rows()) if r.get("test")]
    if not rs:
        print("没有测试会话")
        return 0
    table(rs)
    if not yes:
        got = ask("停止这 %d 个测试会话？它们的窗口会关掉 [y/N] " % len(rs))
        if got is None:
            say("不在终端里：确认请加 --yes")
            return 2
        if got.strip().lower() not in ("y", "yes"):
            return 1
    rc = 0
    for r in rs:
        if stop_row(r):
            rc = 1
    return rc


def stop_row(row):
    """Task revocation first; only a verified legacy row uses worker_stop."""
    task = pending_start_task(row)
    if task:
        rc, line = cancel_pending_start(task)
        print("取消启动 %s：%s" % (row["name"], line), file=sys.stdout if rc == 0 else sys.stderr)
        return rc
    from fleet_task_control import stop_task, controlled_stop_task
    row = dict(row)
    if str(row.get('key') or '').startswith('@') and not controlled_stop_task(row):
        # Inspect the exact local window when the Hub's older cache omitted its
        # execution binding. A malformed/missing identity never falls through.
        fleet = os.environ.get('FLEET_SESSION','')
        try:
            p = subprocess.run(['tmux', '-L', fleet, 'display-message', '-p', '-t', row['key'],
                                '#{window_id}|#{@fleet_id}|#{@task}|#{@task_execution}'],
                               text=True,capture_output=True,timeout=5)
            values = p.stdout.strip().split('|')
            if not fleet or p.returncode or len(values) != 4 or values[0] != row['key'] or not values[1]:
                raise ValueError('本地会话身份不可核验，请刷新后重试')
            # A hub row of a keyed window carries its worker_id's key alias
            # (<slug>:scratch-N — fleet_hub_common.worker_identity), not a UUID:
            # only an identity can contradict the window's own.
            if (row.get('fleet_id') and re.fullmatch(r'[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}', row['fleet_id'])
                    and row['fleet_id'] != values[1]):
                raise ValueError('本地会话身份已变化，请刷新后重试')
            row.update(fleet_id=values[1],task=values[2] or row.get('task') or '',task_execution=values[3])
        except (ValueError,OSError,subprocess.SubprocessError) as exc:
            say(str(exc)); return 1
    result = stop_task(row)
    if result is not None:
        rc,line = result
        print('停止 %s：%s' % (row['name'],line),file=sys.stdout if rc == 0 else sys.stderr)
        return rc
    if not remote_only(row, "停止"):
        return 1
    ok, line = hub_write("worker_stop", {"worker_id": worker_id(row)}, wait=90)
    print("停止 %s：%s" % (row["name"], line), file=sys.stdout if ok else sys.stderr)
    return 0 if ok else 1


def cmd_reap(args):
    if len(args) != 2:
        return usage()
    try:
        pol = lib("fleet_reap_policy", "fleet_reap_policy.py").norm(args[1])
    except Exception:
        pol = None
    if not pol:
        say("不认识的回收方式「%s」：merged[:<时长>] · done[:<时长>] · loop-end · at:<时间> · keep" % args[1])
        return 2
    row, rc = one(rows(), args[0])
    if row is None:
        return rc
    if not remote_only(row, "改回收方式"):
        return 1
    ok, line = hub_write("worker_reap_policy", {"worker_id": worker_id(row), "policy": pol})
    print("回收方式 %s → %s：%s" % (row["name"], pol, line), file=sys.stdout if ok else sys.stderr)
    return 0 if ok else 1


def cmd_answer(args):
    all_rows = rows()
    if len(args) > 2:
        return usage()
    if args:
        row, rc = one(all_rows, args[0])
        if row is None:
            return rc
    else:
        waiting = [r for r in all_rows if r["state"] == "needs"]
        if not waiting:
            say("没有在问你的会话")
            return 3
        row = waiting[0]
    if not remote_only(row, "回答"):
        return 1
    ans = args[1] if len(args) == 2 else None
    if ans is None:
        attach_bus([row])
        where = ("#" + row["issue"]) if row["issue"] else row["key"]
        if row.get("ask"):
            # the question itself (issue #2538): its words are the prompt's 题干
            kind = ASK_SAY.get(row.get("ask_kind") or "", "")
            print("%s（%s）在问你%s：\n\n  %s\n" % (row["name"], row["node"] or "?",
                                              "（%s）" % kind if kind else "", row["ask"]), file=sys.stderr)
        else:
            print("%s（%s）在问你 — 到它的窗口看问题：fleet open %s" % (row["name"], row["node"] or "?", where),
                  file=sys.stderr)
        ans = ask({"permission": "回答（y 允许 / n 拒绝）：", "question": "回答（选项的编号或你的话）："}.get(
            row.get("ask_kind") or "", "回答（选项的编号，权限问题 y / n）："))
        if ans is None:
            say("不在终端里：回答写在命令里 — fleet answer <会话> <回答>")
            return 2
    ans = ans.strip()
    if not ans:
        return 1
    ans = {"y": "yes", "Y": "yes", "n": "no", "N": "no"}.get(ans, ans)
    ok, line = hub_write("worker_answer", {"worker_id": worker_id(row), "answer": ans}, wait=90)
    print("回答 %s：%s" % (row["name"], line), file=sys.stdout if ok else sys.stderr)
    return 0 if ok else 1


def usage():
    print(__doc__.split("\n\n")[1], file=sys.stderr)
    return 2


# --- with no client tmux (issue #3004) -----------------------------------------------

HOME = [False]


# The fleet's shell library for a snippet run as `bash -c LIB+snippet <bin> …` (the
# fleet's conf first, as its scripts do): the client's core (issue #4825), and the
# machine's library on a computer that has it — a client-only one reads its
# fleet.conf instead, and only the core's helpers (fleet_sockets, fleet_find_tool…)
# answer there.
LIB = ('[ -f "$1/../fleet.conf" ] && . "$1/../fleet.conf"; . "$1/fleet-client-core.sh" || exit 1; '
       'fleet_host_lib || { [ -f "$FLEET_CONF_DIR/fleet.conf" ] && . "$FLEET_CONF_DIR/fleet.conf"; }; ')


def sh_lib(snippet, *args):
    """One line out of the fleet's shell library (LIB); `args` are the snippet's $2…"""
    try:
        return subprocess.run(["bash", "-c", LIB + snippet,
                               "fleet-session-cli", str(BIN)] + list(args), stdin=subprocess.DEVNULL, capture_output=True,
                              text=True, timeout=15).stdout.strip().split("\n")[0].strip()
    except (OSError, subprocess.SubprocessError):
        return ""


TOOLS_FILLED = [False]


def tools_on_path():
    """PATH with the fleet's tmux on it, once, for this process and every child (issue
    #3454). The thin client's `--run` is a bare ssh: a managed login's tmux is the
    vendor copy fleet_find_tool picks, never on that PATH, so `fleet_sockets` saw no
    fleet and the home answered 「没有在跑的 fleet」 to a person whose sessions run there."""
    if TOOLS_FILLED[0] or not (BIN / "fleet-client-core.sh").exists():
        return
    TOOLS_FILLED[0] = True
    pth = sh_lib('p=$(fleet_path_fill); t=$(fleet_find_tool tmux 2>/dev/null); '
                 'case "$t" in /*) p="${t%/*}:$p" ;; esac; printf "%s\\n" "$p"')
    if pth:
        os.environ["PATH"] = pth


def fleet_here():
    """The first fleet live on this machine (fleet_sockets), "" on a client-only computer."""
    if not (BIN / "fleet-client-core.sh").exists():
        return ""
    tools_on_path()
    return sh_lib("fleet_sockets 2>/dev/null")


def road():
    """here (--home on this machine) · home (over --run)."""
    seam = os.environ.get("FLEET_SESSION_CLI_ROAD")
    if seam in ("here", "home"):
        return seam
    return "here" if fleet_here() else "home"


def tmux_live(sess):
    """Is the fleet server `-L <sess>` up for this login, holding its session?"""
    try:
        return subprocess.run(["tmux", "-L", sess, "has-session", "-t", "=" + sess], stdin=subprocess.DEVNULL,
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def home_setup(asked=False):
    """--home (`asked`: by name — the thin client's `--run`): this machine's fleet — FLEET_SESSION, the fleet server's environment
    (its TMPDIR is where the hub's cache lives) and TMUX at its socket."""
    HOME[0] = True
    if os.environ.get("FLEET_SESSION_CLI_ROWS"):
        return True
    tools_on_path()
    sess = os.environ.get("FLEET_SESSION") or ""
    if sess and not tmux_live(sess):
        # an inherited FLEET_SESSION this login runs no server for (issue #3470:
        # `sudo -u <login>` from a fleet pane carried the caller's — `ls` read an
        # empty `[]` while the thin client's `--run` listed the session): this
        # machine's own fleet instead, so both roads read the same rows
        sess = ""
    sess = sess or fleet_here()
    if not sess:
        # asked over --run, this machine is the person's home, not where they type
        say("家机器 %s 上没有在跑的 fleet，你还没有会话" % socket.gethostname().split(".")[0] if asked
            else "这台机器上没有在跑的 fleet")
        return False
    os.environ["FLEET_SESSION"] = sess
    try:
        envs = subprocess.run(["tmux", "-L", sess, "show-environment", "-g"], stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=5).stdout
        sock = subprocess.run(["tmux", "-L", sess, "display-message", "-p", "#{socket_path}"], stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=5).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        envs, sock = "", ""
    for line in envs.splitlines():
        k, eq, v = line.partition("=")
        if eq and re.match(r"^(FLEET_|CCQUOTA_|TMPDIR$|XDG_)", k) and k not in ("FLEET_SESSION", "FLEET_SHELL"):
            os.environ[k] = v
    if sock:
        os.environ["TMUX"] = sock + ",0,0"
    return True


def views_newest():
    """The newest thin 看台 here with a client attached: kind thin, its attach alive,
    no left= (fleet-remote-view.sh attach --thin's registry row)."""
    d = Path(os.environ.get("FLEET_CONF_DIR") or os.path.expanduser("~/.config/claude-fleet")) / "remote-views"
    best, since = "", -1
    try:
        names = os.listdir(str(d))
    except OSError:
        return ""
    for n in names:
        if "-via-" in n or n.startswith(".") or not (d / n).is_file():
            continue
        try:
            f = (d / n).read_text().split("\n", 1)[0].split("\t")
        except OSError:
            continue
        if len(f) < 5 or f[2] != "thin" or any(c.startswith("left=") for c in f[5:]):
            continue
        try:
            os.kill(int(f[4]), 0)
            t = int(f[3])
        except (ValueError, OSError):
            continue
        if t > since:
            best, since = n, t
    return best


def home_open(qo, row):
    """`fleet open` on the home: the person's newest thin 看台 goes there."""
    vid = views_newest()
    if not vid:
        say("没有连着的 fleet --thin：先敲 fleet --thin，再 fleet open")
        return 1
    fv = lib("fleet_view", "fleet_view.py")
    target = worker_id(row) or row["key"]
    rc = fv.go(qo, vid, target, "cli", "", {"machine": row.get("node") or ""})
    if rc == 0:
        print("→ %s" % row["name"])
        return 0
    if rc == 3:
        print("→ %s（%s 正在连）" % (row["name"], row.get("node") or "?"))
        return 0
    say("切不过去（%s）" % ("会话已不在" if rc == 4 else "看台不在了"))
    return 1


def over_home(verb, args):
    """No client tmux here and no fleet: the verb on the home machine."""
    rbin = os.environ.get("FLEET_REMOTE_BIN") or ".claude/fleet/bin"
    tty = sys.stdin.isatty() and sys.stdout.isatty() and (
        (verb == "answer" and len(args) < 2) or (verb == "close" and "--yes" not in args)
        # into a direct session: a program a person sits in (direct_open)
        or (verb == "open" and len(args) == 1 and args[0].startswith("direct:")))
    argv = [sys.executable or "python3", str(BIN / "fleet-thin.py"), "--run"] + (["--tty"] if tty else []) + \
        ["--", "python3", rbin + "/fleet-session-cli.py", "--home", verb] + list(args)
    os.execv(argv[0], argv)


# --- background services and scheduled tasks (issue #2527) ----------------------------

SVC_ACTIONS = {"stop": "stop", "start": "start", "restart": "restart", "run": "run_now", "schedule": "set_schedule"}
SVC_SAY = {"stop": "停", "start": "起", "restart": "重启", "run": "现在跑一次", "schedule": "改计划"}


def cmd_svc(kind, args):
    """fleet service|task <verb> <名称> …: the entry's (machine, login) off the one
    services table (fleet-services.py — the hub's, else this machine's daemon),
    then the hub's service_control down that login's lane. A hub write that never
    left this computer falls back to this machine's own fleet-<kind>.sh (sudo)."""
    verbs = ("stop", "start", "restart") + (("run", "schedule") if kind == "task" else ())
    if len(args) < 2 or args[0] not in verbs:
        say("用法：fleet %s %s <名称>%s" % (kind, "|".join(verbs),
                                            "（run 要 --now；schedule 要 --at HH:MM 或 --cron '…'，可加 --tz）"
                                            if kind == "task" else ""))
        return 2
    verb, name, rest = args[0], args[1], args[2:]
    opts, now_flag, i = {}, False, 0
    while i < len(rest):
        a = rest[i]
        if a == "--now" and verb == "run":
            now_flag, i = True, i + 1
        elif a in ("--machine", "--login") or (verb == "schedule" and a in ("--at", "--cron", "--tz")):
            if i + 1 >= len(rest):
                say("%s 要一个值" % a)
                return 2
            opts[a[2:]], i = rest[i + 1], i + 2
        else:
            say("fleet %s %s：不认识 %s" % (kind, verb, a))
            return 2
    if verb == "run" and not now_flag:
        say("fleet task run %s --now —— 不加 --now 就按计划跑" % name)
        return 2
    if verb == "schedule" and ("at" in opts) == ("cron" in opts):
        say("fleet task schedule %s --at HH:MM | --cron 'm h dom mon dow' [--tz Asia/Shanghai]" % name)
        return 2
    fs = lib("fleet_services", "fleet-services.py")
    rows, _, _ = fs.table_rows()
    hits = [(label, host, r) for label, host, r in rows if r.get("name") == name
            and (verb in ("stop", "start", "restart") or r.get("kind") == "task")
            and (not opts.get("machine") or fs.short(opts["machine"]) in (fs.short(host), label))
            and (not opts.get("login") or r.get("login") == opts["login"])]
    if not hits:
        say("没有叫「%s」的%s（fleet ls --services 列出你登记的；客户端刚开时稍等再试）"
            % (name, "定时任务" if kind == "task" else "后台服务"))
        return 3
    if len(hits) > 1:
        say("「%s」不止一个，用 --machine / --login 指定：" % name)
        for label, host, r in hits:
            say("  %s  %s" % (label, r.get("login")))
        return 4
    label, host, r = hits[0]
    req = {"machine": host, "login": r.get("login"), "name": name, "action": SVC_ACTIONS[verb]}
    req.update((k, v) for k, v in opts.items() if k in ("at", "cron", "tz"))
    ok, line = hub_write("service_control", req)
    local = BIN / ("fleet-%s.sh" % kind)
    if not ok and line.startswith("没发出去") and local.exists():
        say("%s（%s），改在本机做" % (line, label))
        os.execv("/bin/bash", ["bash", str(local), verb, name] + local_args(verb, opts, now_flag))
    print("%s %s/%s/%s：%s" % (SVC_SAY[verb], label, r.get("login"), name, line), file=sys.stdout if ok else sys.stderr)
    if ok and verb == "run":
        print("会话稍后出现在 fleet ls（%s-<日期>-now<时分>）" % name)
    return 0 if ok else 1


def local_args(verb, opts, now_flag):
    """The local fleet-<kind>.sh's options after `<verb> <name>`."""
    if verb == "run":
        return ["--now"] if now_flag else []
    if verb == "schedule":
        return [x for k in ("at", "cron", "tz") if k in opts for x in ("--" + k, opts[k])]
    return []


def passthrough(verb, args):
    """`fleet open <url|:port|file>` / `fleet show <file>`: the scripts they were."""
    if len(args) != 1:
        return None
    a = args[0]
    if verb == "open" and (re.match(r"^[a-z][a-z0-9+.-]*://", a) or re.match(r"^:\d+(/|$)", a) or os.path.exists(a)):
        return "fleet-open.sh"
    if verb == "show" and os.path.isfile(a):
        return "fleet-show.sh"
    return None


def main(argv):
    home = argv[:1] == ["--home"]
    argv = argv[1:] if home else argv
    if not argv or argv[0] not in VERBS:
        return usage()
    verb, args = argv[0], argv[1:]
    if args[:1] in (["-h"], ["--help"]):
        print(__doc__)
        return 0
    old = passthrough(verb, args)
    if old:
        os.execv(str(BIN / old), [str(BIN / old)] + args)
    if refuse_direct(verb, args):
        return 1
    if verb == "notices":
        # the record is the home's ($FLEET_CONF_DIR/logs/notices.ndjson, T675)
        if home or road() == "here":
            return subprocess.call([sys.executable or "python3", str(BIN / "fleet_notice.py"), "list"] + list(args))
        return over_home(verb, args)
    # the seam reads a file instead (`ls --services` reads a cache file: no road)
    if home:
        if not home_setup(asked=True):
            return 1
    elif not os.environ.get("FLEET_SESSION_CLI_ROWS") \
            and not (verb == "ls" and "--services" in args) and verb not in ("service", "task"):
        # this machine's fleet; else the home (#3004)
        how = road()
        if how == "home":
            return over_home(verb, args)
        if not home_setup():
            return 1
    # every verb sees the test identity's sessions the list hides (issue #2505)
    os.environ["FLEET_ROWS_TEST"] = "1"
    return {"archive": cmd_archive, "unarchive": lambda a: cmd_archive(a, False), "ls": cmd_ls, "show": cmd_show, "open": cmd_open, "rename": cmd_rename, "close": cmd_close,
            "continue": cmd_continue, "reap": cmd_reap, "answer": cmd_answer,
            "service": lambda a: cmd_svc("service", a), "task": lambda a: cmd_svc("task", a)}[verb](args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
