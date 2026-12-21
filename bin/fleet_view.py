#!/usr/bin/env python3
r"""fleet_view.py — the 看台's switcher, on the home machine (issue #3000, EPIC #2999 C2).

The thin client has no tmux and no list of its own: its ⌘ keys land in the 看台
(`<fleet>@view-<id>`, fleet-remote-view.sh attach --thin) as the `fleet-view` key
table (conf/tmux-view.conf), and every one of them comes here, through
fleet-quickopen.py (this module is its node half — the client never loads it):

    fleet-quickopen.py view-keys [--if-stale] [--socket <label>]
                                              (conf/tmux-view.conf at every load;
                                              attach --thin, if root moved since)
                                              rebuild `fleet-view` + `fleet-view-pfx`:
                                              root copied over, then the 看台's keys
    fleet-quickopen.py --view <view> [--client <c>]
                                              ⌘P / ⌘K: every session of yours, every
                                              machine, every login, grouped by what
                                              you should do (#3179, #4225: 置顶 ·
                                              等你 · 在干活 · 等合并/等发版 · 刚落地 ·
                                              其他); 已结束 under them; ↵ goes there
    fleet-quickopen.py do next|prev|back|fwd --view <view>
                                              ⌘↓ ⌘↑ (the list's order) · ⌘[ ⌘] (history)
    fleet-quickopen.py do new|quit|shell|home --view <view> [--target <session>]
                                              C7 (issue #3004): ⌘N a new session (a
                                              no-repo one on this machine, #3119) ·
                                              ⌘Q OSC 7502 quit + detach · ⌃\ the
                                              session's shell (--target: any
                                              session's, on screen or not — #3183)
    fleet-quickopen.py view-shell here|far|home <machine> <login> <target> --view <view>
                                              (the ⌃\ window's program)
    fleet-quickopen.py view-order --view <view>
                                              rewrite the order ⌘↓ ⌘↑ walk (below)
    fleet-quickopen.py view-menu --view <view> <target>
                                              a row's actions (Tab, issue #3181):
                                              id · label · what it asks
    fleet-quickopen.py view-act --view <view> <target> <id> [--text <answer>] [--yes]
                                              do one (ACTIONS, below) — the Tab
                                              menu's own road; exit = the script's
    fleet-quickopen.py view-gone --view <view>
                                              read the 已回收 list now (below), wait
                                              for it — what the popup reads cached
    fleet-quickopen.py view-rows --view <view> [<query>]
                                              the popup's lines, plain (the selftest):
                                              kind · target · word · text · right ·
                                              foot · glyph · group · tags
    fleet-quickopen.py go <view> <target>     THE way a 看台 changes session (= bin/fleet-view-go.sh)
    fleet-quickopen.py view-peers --view <view> [--socket <label>]
                                              (attach --thin, in the background) one
                                              window per other (machine, login) — C4

`<view>` is the 看台's id or its session's name (`fleet@view-<id>`, what a key's
`#{session_name}` says). `<target>` is a window here (`@12`) or a worker id
(`<fleet UUID>/<fleet_id>`, or its `<fleet UUID>/<key>` alias).

GO (共同约定 8): the one entry every 看台 switch takes — the popup's ↵, ⌘↑↓, ⌘[ ],
C4's other machines and C7's keys. A session of THIS login on this machine is a
window of the 看台's own group: `select-window` on the 看台, nothing else (no
client switch, no redraw of our own).

Another machine's — or another login's here — is a PEER WINDOW's (issue #2751,
EPIC #2999 C4): one window per (machine, login) in the 看台's group, made when the
看台 attaches (`view-peers`, so the first visit is warm too) or by the first go
that needs it — `@fleet_role panel` (no list, no restore, no cap), `@peer
<machine>@<login>` (+ `@peer_node` / `@peer_login`, C1's top line), `@peer_view
<view>`, its pane `fleet-peerlink.py pane`, an ssh
on C5's standing link attached to the far machine's 看台 `<view>-via-<home>` (bare:
no top line, no key table — this machine draws both). Going there is the window's
`select-window`, after — only when the far 看台 shows another session than
`@peer_cur` — ONE channel on the link running the far end's `fleet-remote-view.sh
select` (its pre-lib fast path: three tmux calls). The link down (no socket C5
calls up) → `@peer_want` on the window, the window selected (it says 「正在连」),
rc 3; its pane lands there when the link is back. The windows go with their 看台
(rv_prune's peer sweep).

Every go appends one line to `$FLEET_CONF_DIR/logs/view-switch.ndjson` — ts ·
view · from · to · machine · login · method (`select-window` | `peer-window` (the
far 看台 already there) | `peer-select` (+ `peer_ms`, the channel) | `peer-wait` |
`far-none` (no machine known, or your login there unknown) | `gone`) · ms (the decision and every call, until
select-window returned) · how (popup | next | back …) — C10's reading. The history (⌘[ ⌘]) lives beside the 看台's registry row,
`$FLEET_CONF_DIR/remote-views/<id>.d/history.json` (rv_prune takes it with the
row), in fleet-quickopen.py's own stack / at / mru shape; beside it `order.json`,
the list's session order as last drawn — ⌘↓ ⌘↑ read it (a press never waits
~0.2 s for the row producer) and refresh it in the background after the switch.

WORDS (#2752): no row says `merged` or `done:15m` — the reap policy is
「合并后关」 / 「空闲 2 小时关」, available in the row's actions;
ROWS — plan B (T486 v14, T493): every session line is the same columns, glyph(1)
· ID(8, bold: the window's own short code K3F9 — EPIC T497 C3/C11, id_apply; no
ID ⇒ blank, a hub task's T<n> only an alias) · Agent(7: Claude / Codex — the
ID's newest native segment, else opened, else a grey 未知) · short name (short_name: no envelope, issue prefix,
brackets or paths; cut at punctuation) · repo(13, its own, blank when none). A
state is ONE glyph (↻ running · ! needs · ✓ done · ✗ failed · ◌ exited, only
under 已结束 · ∙ idle · ? lost); only ! and ✗ are coloured — red,
bold — unless NO_COLOR / FLEET_COLOR=0; ASCII with FLEET_GLYPHS=ascii. A lost
row is grey; the selected one wears PAL_SEL behind (sel_color). Issue numbers,
PRs, machines and the other tags are off the row: the lit row's bottom line
(note_of; a broken configuration red) — an issue is still searched, exactly
(issue_hit, match_why). `?` on an empty query shows the legend. No session
is special (issues #3119, #4341): a session from any template is a row
like any other — no session is behind 「新任务」 below. All of it through
fleet-ui-lang.sh (`view_*`).

COMMANDS / PAGES (issue #4416; plan B, T486 v14 §2): the search line filters
sessions. Every second-level screen is a whole page in the list's place — its
object on top (the session line, or ⚡ 新任务), a rule, then one item a line with
the list's height, highlight, ↑↓ and ↵; no floating box anywhere. Escape steps
back a level (a question asked from the actions page returns to it) and from the
first restores the list's selection/search/scroll. The ⚡ page is the 「新会话」
box (T652, EPIC T651 C1): 仓库 ‹›, Agent ‹›, 开 — three items, nothing to type;
it opens on 开 with both chosen, so ↵ opens (bolt_argv → go_new, the one road:
under hub authority a repo's blank session is a record titled 「新会话」, renamed
by its first prompt). Tab / ↑↓ walk, ←→ change the lit value, ↵ on a value goes
to 开. Its defaults (T670, EPIC T651 C2) are fleet-quick-dispatch.py's one reader
(grid → defaults()): the repo of the session in view, else the last new
session's (不绑仓库 counts), else the only one; the agent that repo last opened
with, else the fleet's. Opening one records both (compose-state.json). ⌘N opens
the box itself, esc closes it. panel-drafts is read no more.
The footer contains keys, an optional glyph legend and transient feedback.
FLEET_PANEL_COMMANDS still controls new/quit/landed through panel_rows().

LANGUAGE (issue #3329, EPIC #3178 D7, L1–L3): the 「◐ 语言 / Language」 row sits
under ⚡, above ⏻, both scripts on it so a person who cannot read the one in use
still knows it; typing 语言 · lang · english · 中文 finds it (and lights it when no
session is hit). ↵ flips between 中文 and English, Tab adds 跟系统走 (the choice cleared) —
`fleet-config.py lang`, kept on the hub under the person and re-read here at
once; the popup redraws in it and says so on its footer for 3 s. Which language
is in use is fleet-ui-lang.sh's (the person's choice > the 看台's FLEET_VIEW_LANG >
Chinese), never decided here.

STALE (issue #3184, EPIC #3178 C6): 失联 is judged off ONE time, global/hub_ok —
the file the producer's `mac-a!` reads. A lost row is grey end to end and tagged
「? 失联 N 分钟」; hub_ok older than FLEET_HUB_SESSIONS_STALE (60 s) — or
FLEET_HUB_SESSIONS_STALE_FAIL (15 s) once global/hub_why says the last round failed
(hub_lost_after, task FQAR) — puts a red banner on top naming the machines
(banner()); ↵ on a lost row says 进不去 instead of going (lost_msg()).

UNREACHABLE (task FQAR): a row the hub shows alive on another machine whose link
from here (peerlink/state.json, fleet_view_link.py) is down / connecting /
verifying is dimmed, loses its working glyph (a question stays !), and its bottom
line says 「不可进入 · 正在重连 N 秒」 (link_overlay); this machine's own rows are
never touched. The actions page (Tab) ends with a 「连接」 block (link_page):
machine · place · route · phase · rtt · up since · fails · last error · enter
p50/p95 off view-switch.ndjson · the hub's word on the machine. An open popup reads its list again every
FLEET_VIEW_REFRESH (2 s, 0 = never) off the screen's thread (Refresh), the lit
row kept by its key — and each read runs hub_fresh, so a silent hub is retried.

TAB (issue #3181, EPIC #3178 C3; plan B, T493): the lit row's actions page —
进入 · 打开 PR #n (with a PR) · 改名… · 换成 Codex/Claude (alive; grey, unnumbered
and saying why when that agent cannot run here) · 回收… (PAGE_ACTIONS, page_of),
numbered from 1 as they appear; a reaped session's one item is 恢复. ↑↓ ↵ or a
digit pick, [ ] step to the previous / next session's page, Esc goes back. The
rest of ACTIONS (SIDEBAR_ACTIONS maps the old letters) stays for `view-act` and
the command line. A rename asks on its own page (↵ submit, Esc back to the
actions page), a reap y / n; then back on the list, read again.

GONE (issue #3286): 已结束 lists, after the rows whose windows are still open,
the sessions whose windows were reaped — the old sidebar's ⌃t landed list, the
same ledger (`fleet-history.sh rows`, issue #1532: this machine's, then the hub's
rows of the other machines), every row it gives. Each is `gone` (no window): its
one action is 恢复 (Tab, or ↵), the script the sidebar's ⌃t ran —
fleet-restore-pick.sh --select (a CLOSED-unmerged PR asks first, y reopen · r
anyway, as the sidebar's input line did). That read takes seconds on a long
ledger (~30 s here), so it never runs in a list read: it is written to
`$G/view-gone.<fleet>` in the background, single-flight, when the copy is older
than FLEET_VIEW_GONE_SECS (60 s — the sidebar's 10 s LANDED_SECS was a re-read
only while ⌃t was shown; this list is read every time the popup is), and the list
shows the copy it has.

A ROW ON ANOTHER MACHINE (issue #3182, EPIC #3178 C4): 回答 · 发一句话 · 改名 ·
改回收方式 · 停 · 回收 · 恢复 are each `far` — the hub write the old sidebar made for
that row, through the same fleet-row-remote.sh (FLEET_REMOTE_SAY=print: its
outcome line, the hub's refusal verbatim, comes back as the bottom line). Run off
the screen's thread, then one hub cache --refresh, so a reaped row leaves within
the next read. A lost row (`!`) sends nothing: 「<机器> 失联，做不了 · 正在重连」.
"""
import curses
from datetime import date
import getpass
import hashlib
import importlib.util
import shlex
import json
import os
import re
import signal
import socket
import subprocess
import sys
import termios
import threading
import time
from pathlib import Path

# a sibling, found beside this file however it was loaded (a selftest loads it by path)
if str(Path(__file__).absolute().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).absolute().parent))
import fleet_timing  # noqa: E402 — the panel's and the new session's clock (issue #3551)
import fleet_stub  # noqa: E402 — a new session's window before the session (T992)
import fleet_view_link  # noqa: E402 — this machine's link to a row's machine (FQAR)
from fleet_task_control import retry_start_task, retry_task_start, continue_task, pending_start_task, cancel_pending_start, controlled_stop_task, stop_task

US = "\x1f"
VIEW_RE = re.compile(r"^[A-Za-z0-9-]{1,64}$")
# The 看台's actions off dash-keymap.sh --panel switch: the verb each one runs.
# Only ⌘P is bound by default (T685); every other is bound only when the person
# names it (#3185) — and each has its row in ⌘P's panel (新会话 · 命令行 · 退出).
# ⌘N ⌘Q are C7's (issue #3004);
# ⌘N opens the 「新会话」 box, both values chosen (T670, EPIC T651 C2) — the panel's
# forward of `new`, for a chord the person named;
# zoom / fold stay caught by user-keys, bound to nothing (a 看台 has one pane a
# window, and no list to fold). ⌘T's 派一件事 popup has no entry since issue #3328:
# `dispatch` is the panel lit on its ⚡ row — the same send, one entry.
VIEW_ACTIONS = {"next": "do next", "prev": "do prev", "back": "do back", "fwd": "do fwd",
                "quickopen": "popup", "switcher": "popup",
                "new": "forward", "quit": "do quit", "dispatch": "forward", "home": "do home"}
PFX_KEY = "C-]"
NARROW = 100      # a client narrower than this (a phone) gets the switcher full-screen (#3006)
# ⌃\ (issue #3004; EPIC T651 C3: ⌘\'s fallback, the home shell): the terminal
# sends the byte itself; ⌃] \ is the same on a keyboard with no ⌃\.
SHELL_KEY, SHELL_LETTER = "C-\\", "\\"
HERE, ME = "here", "me"


# --- where things are ---------------------------------------------------------------

def conf_dir():
    return Path(os.environ.get("FLEET_CONF_DIR") or os.path.join(os.path.expanduser("~"), ".config", "claude-fleet"))


def views_dir():
    return conf_dir() / "remote-views"


def dash_global():
    """The collector's machine-wide cache dir (tmux-dashboard-rows.sh's $G)."""
    base = os.environ.get("TMPDIR") or "/tmp/claude-fleet-%d" % os.getuid()
    return Path(os.environ.get("FLEET_STATUS_G") or os.path.join(base.rstrip("/"), ".claude-dash", "global"))


def switch_log():
    return conf_dir() / "logs" / "view-switch.ndjson"


# Outside a tmux server ($TMUX unset — a caller over ssh, a test's shell) the
# fleet's own socket: its label is the fleet session's name (fleet_socket).
_SOCK = [""]


def tm_base():
    """The tmux argv every call here starts with (the resident panel's window
    probe starts its own with it — fleet-panel-server.py)."""
    return ["tmux"] if os.environ.get("TMUX") or not _SOCK[0] else ["tmux", "-L", _SOCK[0]]


def tm(*args, timeout=5):
    base = tm_base()
    try:
        p = subprocess.run(base + list(args), capture_output=True, text=True, timeout=timeout)
        return p.returncode, p.stdout.rstrip("\n")
    except (OSError, subprocess.TimeoutExpired):
        return 1, ""


_FLEET_HINT = {}


def view_id(arg):
    """`fleet@view-<id>` or `<id>` → `<id>`, "" when it is neither. The fleet a
    session name names is remembered for view_fleet()."""
    fleet, sep, v = (arg or "").rpartition("@view-")
    if not VIEW_RE.match(v):
        return ""
    if sep and fleet:
        _FLEET_HINT[v] = fleet
    return v


def view_row(vid):
    """The 看台's registry row: tty · session · kind · since · pid + its key=value cells."""
    try:
        line = (views_dir() / vid).read_text().split("\n", 1)[0]
    except OSError:
        return {}
    f = line.split("\t")
    if len(f) < 2:
        return {}
    row = {"tty": f[0], "session": f[1], "kind": f[2] if len(f) > 2 else ""}
    for cell in f[5:]:
        k, eq, v = cell.partition("=")
        if eq:
            row.setdefault(k, v)
    return row


def view_fleet(vid, row=None):
    """The fleet session a 看台 is grouped onto: its registry row's, else the name's."""
    row = view_row(vid) if row is None else row
    fleet = row.get("session") or _FLEET_HINT.get(vid, "")
    _SOCK[0] = _SOCK[0] or fleet
    return fleet


def here_label(row):
    """This machine as the rows name it: the registry's node= (rv_node_label), else
    the short hostname."""
    return row.get("node") or os.environ.get("FLEET_SIDEBAR_HOST") or socket.gethostname().split(".")[0]


# --- the words ------------------------------------------------------------------------

_WORDS = {}


def words_key():
    """What the language table's dump depends on (issue #3514) — fleet_notice's,
    the one definition (the panel's own words and its 消息 row's, T890)."""
    import fleet_notice
    return fleet_notice.words_key()


def say(key, *args):
    if not _WORDS:
        # The dump is a shell run (~70 ms, seconds on a throttled box) the popup paid
        # before its first frame on every ⌘P (issue #3514): kept per words_key().
        kept = dash_global() / ("view-words-" + words_key())
        try:
            raw = kept.read_text(encoding="utf-8").split("\0")
        except (OSError, ValueError):
            raw = None
        if not raw or len(raw) < 2:
            try:
                out = subprocess.run(["sh", str(Path(__file__).absolute().parent / "fleet-ui-lang.sh"), "dump", "view_", "reap_menu_"],
                                     capture_output=True, text=True, timeout=5).stdout
            except (OSError, subprocess.TimeoutExpired):
                out = ""
            raw = out.split("\0")
            if out:
                atomic_write(kept, out)
        _WORDS.update({k: v.replace("\1", "%s") for k, v in zip(raw[0::2], raw[1::2])})
        _WORDS.setdefault("_", "")
    text = _WORDS.get(key, key)
    try:
        return text % args if args else text
    except (TypeError, ValueError):
        return text


def tokens_short(n):
    """A token count short, as the hub page's fmtCompact prints it (issue #3377):
    zh 3.4 万 · 1.2 亿, en 34k · 1.2M · 2.1B; three significant digits, never
    an exponent. The style is the language table's (view_tok_style)."""
    n = int(n)

    def trim0(t):
        return t.rstrip("0").rstrip(".") if "." in t else t

    def sig3(v):
        return str(int(round(v))) if v >= 100 else "%.3g" % v   # v ≥ 1 here: never an exponent

    if say("view_tok_style") == "zh":
        if n >= 10 ** 8:
            return sig3(n / 1e8) + " 亿"
        if n >= 10 ** 4:
            return sig3(n / 1e4) + " 万"
        return str(n)
    if n >= 10 ** 9:
        return trim0("%.2f" % (n / 1e9)) + "B"
    if n >= 10 ** 6:
        return trim0("%.1f" % (n / 1e6)) + "M"
    if n >= 10 ** 3:
        return trim0("%.1f" % (n / 1e3)) + "k"
    return str(n)


def dur(secs):
    """`45 分钟` · `3 小时` · `2 天` (the 「多久前」 of a row's end)."""
    secs = max(0, int(secs))
    if secs < 3600:
        return say("view_dur_m_fmt", max(1, secs // 60))
    if secs < 2 * 86400:
        return say("view_dur_h_fmt", secs // 3600)
    return say("view_dur_d_fmt", secs // 86400)


def span(text):
    """`2h` / `90m` / `3d` → the words (a reap policy's duration)."""
    m = re.fullmatch(r"(\d+)([smhd]?)", text or "")
    if not m:
        return text or ""
    n, u = int(m.group(1)), m.group(2) or "s"
    return dur(n * {"s": 1, "m": 60, "h": 3600, "d": 86400}[u])


def reap_words(policy):
    """A reap policy (fleet_reap_policy.py's grammar) as a sentence (#2752 item 1)."""
    p = (policy or "").strip()
    kind, _, arg = p.partition(":")
    if kind == "merged":
        return say("view_reap_merged_for", span(arg)) if arg else say("view_reap_merged")
    if kind == "done":
        return say("view_reap_done_for", span(arg)) if arg else say("view_reap_done")
    if kind == "idle":
        return say("view_reap_idle_for", span(arg or "2h"))
    if kind == "loop-end":
        return say("view_reap_loop_end")
    if kind == "keep":
        return say("view_reap_keep")
    if kind == "at":
        return say("view_reap_at", arg)
    return ""


STATES = ("needs", "failed", "working", "looping", "idle", "done", "exited", "landed", "parked")


def state_words(state, needs=""):
    s = state if state in STATES else "idle"
    if s == "needs" and needs == "blocked":
        return say("view_state_blocked")
    return say("view_state_" + s)


TAG_RE = re.compile(r"\s*⇢\S*$")


# --- the rows -------------------------------------------------------------------------

def fleet_logins():
    """The hub round's fleet UUID → login map (global/fleet_logins, the session
    rows' os_user). ROUTING only — which fleet a (machine, login) is
    (far_reopen_wid); never which login to dial: that is person_login."""
    out = {}
    try:
        for line in (dash_global() / "fleet_logins").read_text().splitlines():
            u, _, lg = line.partition("\t")
            if u and lg:
                out[u] = lg
    except OSError:
        pass
    return out


def person_login(machine, here=None, doc=None):
    """Your login on `machine`: fleet-peerlink.py person_login — the hub's account
    table (peerlink/peers.json `accounts`), one login there or "" (refuse). `here`:
    this 看台's machine (a row there is another login of yours, never this one);
    `doc`: the answer already read (one read per list). Session rows' os_user are
    not read for it (BREAK-IT peer-login-not-from-accounts)."""
    try:
        pl = peerlink()
        return pl.person_login(machine, doc, home=True if here is not None and machine == here else None)
    except Exception:  # noqa: BLE001 — a broken peerlink knows no login: refuse
        return ""


def person_doc():
    """The hub's last answer for person_login (one read per list), {} when none."""
    try:
        return peerlink().accounts_doc()
    except Exception:  # noqa: BLE001
        return {}


def hub_age(now=None):
    """Seconds since global/hub_ok — the ONE time the list judges 失联 by (the
    producer's `!` reads the same file, fleet_status_hub_lost). None when there is
    no hub_ok: no hub here, or a loop older than #1483 — nothing to say."""
    try:
        ok = int((dash_global() / "hub_ok").read_text().split()[0])
    except (OSError, ValueError, IndexError):
        return None
    return max(0, (time.time() if now is None else now) - ok)


def hub_lost_after():
    """How old hub_ok may get before the list says 失联 — fleet_status_hub_lost's
    rule (fleet-status-lib.sh), the one judge: FLEET_HUB_SESSIONS_STALE (60 s)
    while the hub's last round did not fail (a held long poll or an idle loop
    is quiet that long by design); once global/hub_why says it failed,
    FLEET_HUB_SESSIONS_STALE_FAIL (15 s) — a hub that does not answer is said
    within seconds, not a minute (task FQAR)."""
    stale = fenv("FLEET_HUB_SESSIONS_STALE", 60)
    if (dash_global() / "hub_why").is_file():
        return min(stale, fenv("FLEET_HUB_SESSIONS_STALE_FAIL", 15))
    return stale


def hub_stale(now=None):
    """hub_ok older than hub_lost_after() — the bar's 入口连不上."""
    age = hub_age(now)
    return age is not None and age > hub_lost_after()


def hub_view_request(fleet):
    """Only a real list read renews the 30s viewing window (#4357).

    Opening a sleeping list broadcasts on the shared channel. Continuing reads
    renew its timestamp without waking every other renderer on every frame.
    """
    g = dash_global()
    if not fleet or not (g / ('remote_' + fleet)).is_file():
        return
    request = g / 'hubsess.view'
    try:
        age = time.time() - request.stat().st_mtime
    except OSError:
        age = 31
    try:
        request.touch()
    except OSError:
        return
    if age < 0 or age > 5:
        tm('wait-for', '-S', 'fleet-state-changed')


def hub_sessions_sh():
    return os.environ.get("FLEET_VIEW_HUBSESS") or str(Path(__file__).absolute().parent / "fleet-hub-sessions.sh")


def hub_spawn(mode, by="popup"):
    """`fleet-hub-sessions.sh <mode>` started DETACHED — a session of its own, no
    pipe, nothing it inherits from a curses screen — and never killed: the caller
    only decides how long it waits (hub_wait). It used to be killed (SIGKILL of
    its group) at its wait's end — --status 3 s, --refresh 5 s, --ensure 3 s: on a
    node at load 27-43 a killed refresh is a round's work thrown away and a killed
    --ensure may never start a loop, so ⌘P's other machines stood still for ~3
    minutes. The Popen, or None when it could not start; an unwaited child is
    reaped by subprocess's own bookkeeping (or the panel server's waitpid)."""
    try:
        env = dict(os.environ, FLEET_HUBSESS_BY=by)
        return subprocess.Popen(["bash", hub_sessions_sh(), mode], stdin=subprocess.DEVNULL,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env,
                                start_new_session=True, close_fds=True)
    except OSError:
        return None


def hub_wait(p, secs):
    """Wait at most <secs> for <p> (a Popen, or a pid another caller started) to
    end; True when it did. Never a signal: the process runs on either way."""
    if p is None:
        return True
    if not isinstance(p, int):
        try:
            p.wait(timeout=max(0.0, secs))
            return True
        except subprocess.TimeoutExpired:
            return False
    end = time.monotonic() + max(0.0, secs)
    while True:
        try:
            os.kill(p, 0)
        except OSError:
            return True
        if time.monotonic() >= end:
            return False
        time.sleep(0.05)


def hub_loop_alive():
    """Is fleet-hub-sessions.sh's loop running — does someone hold
    global/hubsess.lock (issue #2630)? The same probe as the script's lock_holder,
    in-process: no bash, no `--status` to wait on. A loop from before the lock
    (pid file only) reads as none: the --ensure that follows replaces it."""
    try:
        import fcntl
        fd = os.open(str(dash_global() / "hubsess.lock"), os.O_RDONLY)
    except (ImportError, OSError):
        return False
    try:
        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        return False
    except OSError:
        return True
    finally:
        os.close(fd)     # drops the probe's shared lock at once


def hub_ok_age():
    try:
        ok = int((dash_global() / "hub_ok").read_text().split()[0])
    except (OSError, ValueError, IndexError):
        ok = 0
    return time.time() - ok


def hub_ensure(fleet, by="panel"):
    """The resident panel's half of hub_fresh: a cache older than
    FLEET_VIEW_HUB_FRESH (10 s) with no loop alive ⇒ one --ensure, detached, not
    waited for. The Popen, or None when nothing was needed. Cheap enough for the
    panel server's main loop: two file reads and a lock probe."""
    if not fleet or not (dash_global() / ("remote_" + fleet)).is_file():
        return None
    if hub_ok_age() <= fenv("FLEET_VIEW_HUB_FRESH", 10) or hub_loop_alive():
        return None
    return hub_spawn("--ensure", by)


# hub_fresh's one --refresh at a time: the pid it started, in global/ beside the
# cache. A popup's Refresh thread asks every 2 s; with a refresh that is never
# killed any more, a slow hub would otherwise stack one per ask. A stamp older
# than a minute, or a pid that is gone, is no refresh.
def _refresh_running():
    f = dash_global() / "hubsess.refresh.pid"
    try:
        if time.time() - f.stat().st_mtime > 60:
            return 0
        pid = int(f.read_text().split()[0])
        os.kill(pid, 0)
        return pid
    except (OSError, ValueError, IndexError):
        return 0


def _refresh_stamp(pid):
    g = dash_global()
    tmp = g / ("hubsess.refresh.pid.%d" % os.getpid())
    try:
        tmp.write_text("%d\n" % pid)
        os.replace(str(tmp), str(g / "hubsess.refresh.pid"))
    except OSError:
        pass


def hub_fresh(fleet):
    """The other machines' rows are only as new as global/remote_<fleet>, which
    fleet-hub-sessions.sh's loop keeps — a loop the collector's tick (re)starts. A
    collector that stopped (mac-a's node supervisor wedged, 2026-10-10) froze that
    file, and ⌘P went on listing sessions reaped since (issue #3079). So the list
    checks it on every open: hub_ok within FLEET_VIEW_HUB_FRESH (10 s) → nothing;
    older with no loop alive → one --refresh (waited for at most
    FLEET_VIEW_HUB_REFRESH_SECS, 5 s) before the rows, then --ensure (at most
    FLEET_VIEW_HUB_ENSURE_SECS, 3 s); a loop alive
    but the hub silent → --ensure (it stamps the loop's life; the rows as they
    are, their 失联 says so). No cache file ⇒ no hub here ⇒ nothing.
    Both are started detached and run to their end whatever the wait (hub_spawn):
    the popup only stops waiting. A --refresh still running from an earlier ask is
    waited on, not doubled."""
    g = dash_global()
    if not fleet or not (g / ("remote_" + fleet)).is_file():
        return
    if hub_ok_age() <= fenv("FLEET_VIEW_HUB_FRESH", 10):
        return
    if not hub_loop_alive():
        secs = fenv("FLEET_VIEW_HUB_REFRESH_SECS", 5)
        pid = _refresh_running()
        if pid:
            hub_wait(pid, secs)
        else:
            p = hub_spawn("--refresh")
            if p is not None:
                _refresh_stamp(p.pid)
            hub_wait(p, secs)
    # waited for (≤ FLEET_VIEW_HUB_ENSURE_SECS, 3 s — what it was) so the loop it
    # starts is up when the caller looks, never killed at the wait's end
    hub_wait(hub_spawn("--ensure"), fenv("FLEET_VIEW_HUB_ENSURE_SECS", 3))


def hub_reread(fleet):
    """After a write to another machine's session: read the hub's rows once now
    (fleet-hub-sessions.sh --refresh, waited for ≤ FLEET_VIEW_HUB_REFRESH_SECS and
    left to finish past it — hub_spawn), so the next list read shows it — a reaped
    row gone, a new name. No cache ⇒ nothing."""
    if not fleet or not (dash_global() / ("remote_" + fleet)).is_file():
        return
    hub_wait(hub_spawn("--refresh"), fenv("FLEET_VIEW_HUB_REFRESH_SECS", 5))


def rows_cache(fleet):
    # a producer seam (FLEET_VIEW_ROWS_CMD, the selftests') keeps its own copy
    seam = os.environ.get("FLEET_VIEW_ROWS_CMD")
    tag = "-" + hashlib.sha1(seam.encode("utf-8", "replace")).hexdigest()[:10] if seam else ""
    return dash_global() / ("view-rows-" + re.sub(r"[^A-Za-z0-9_.@-]", "_", fleet) + tag)


def atomic_write(path, text):
    import tempfile
    tmp = None
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        # Rows may carry a private native proof (#4504). Keep every cached
        # copy private too, including replacements of an older 0644 cache.
        fd, tmp = tempfile.mkstemp(prefix=".%s." % path.name, dir=str(path.parent))
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            stream.write(text)
        os.replace(tmp, path)
    except OSError:
        pass
    finally:
        if tmp and os.path.exists(tmp):
            os.unlink(tmp)


# What the resident panel's worker tells the producer about the read it started
# (bin/fleet-panel-server.py read_list: FLEET_STATE_READ_AFTER / _NOW, docs/dev/STATE.md
# «The readers»). Handed to the producer's own process and to nothing else this
# process starts; empty everywhere else — every other caller's read is tmux's.
ROWS_HINTS = {}


def produce(fleet, kept=False):
    """tmux-dashboard-rows.sh --rows, every subtree open: the rows the old list
    drew, the same producer (it reads remote_<sess>, so other machines come too).
    entries() runs hub_fresh before it, unless told not to (#3311).
    Every read is kept (view-rows-<fleet>); kept=True — the popup's first frame —
    answers that copy when it is younger than FLEET_VIEW_ROWS_KEEP (600 s) instead
    of running the producer (issue #3514: 150-350 ms, seconds on a throttled box,
    before anything was drawn); the Refresh thread's first read, at once, replaces
    it. FLEET_VIEW_ROWS_KEEP=0 always runs it — the default under a producer seam
    (FLEET_VIEW_ROWS_CMD), whose rows a selftest changes between two popups."""
    path = rows_cache(fleet)
    if os.environ.get("FLEET_VIEW_ROWS_CMD") and "FLEET_VIEW_ROWS_KEEP" not in os.environ:
        kept = False
    if kept:
        try:
            if 0 <= time.time() - path.stat().st_mtime < fenv("FLEET_VIEW_ROWS_KEEP", 600):
                text = path.read_text(encoding="utf-8", errors="replace")
                if text:
                    return text
        except OSError:
            pass
    # FLEET_ROWS_COLS=1: the plan-B columns' fields 22-24 (ID · agent · repo, T493)
    env = dict(os.environ, FLEET_SESSION=fleet, FLEET_ROWS_UNFOLD="1", FLEET_ROWS_COLS="1")
    env.update(ROWS_HINTS)
    seam = os.environ.get("FLEET_VIEW_ROWS_CMD")
    argv = ["sh", "-c", seam] if seam else ["bash", str(Path(__file__).absolute().parent / "tmux-dashboard-rows.sh"), "--rows"]
    try:
        # a cell cut mid-character (bash slices bytes with no UTF-8 locale) is one
        # row's blemish, never the whole list's loss (issue #3444)
        out = subprocess.run(argv, env=env, capture_output=True, encoding="utf-8", errors="replace",
                             timeout=10).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ""
    if out:
        atomic_write(path, out)
    return out


def windows(fleet):
    """{window id: (fleet_id, role, activity, from_fid)} of the fleet session —
    from_fid the @fleet_id of the session that opened it (its spawn / task tool;
    the session tree's local half, no hub needed)."""
    rc, out = tm("list-windows", "-t", "=" + fleet, "-F",
                 "#{window_id}|#{@fleet_id}|#{@fleet_role}|#{@turn_activity_at}|#{@from_fid}")
    res = {}
    for line in out.splitlines() if rc == 0 else []:
        w, fid, role, act, frm = (line.split("|") + ["", "", "", ""])[:5]
        res[w] = (fid, role, int(act) if act.isdigit() else 0, frm)
    return res


# A rename of another machine's row (issue #3317) reaches this list only when that
# machine's next inventory has gone through the hub — up to a heartbeat. Until
# then the popup shows the name it just sent: `$G/view-names.<fleet>`, {target:
# [name, ts]}, written by the rename, read by entries(), each entry dropped once
# the hub's row says it or past FLEET_VIEW_NAME_HOLD_SECS (180 s).
def names_file(fleet):
    return dash_global() / ("view-names." + (fleet or "-"))


def names_raw(fleet):
    try:
        d = json.loads(names_file(fleet).read_text())
    except (OSError, ValueError):
        return {}
    return d if isinstance(d, dict) else {}


def names_live(d, now=None):
    now = time.time() if now is None else now
    hold = fenv("FLEET_VIEW_NAME_HOLD_SECS", 180)
    return {k: v for k, v in d.items() if isinstance(v, list) and len(v) == 2
            and isinstance(v[1], (int, float)) and now - v[1] < hold}


def names_save(fleet, d):
    p = names_file(fleet)
    try:
        p.parent.mkdir(parents=True, exist_ok=True)
        if not d:
            if p.exists():
                p.unlink()
            return
        tmp = p.with_name(p.name + ".%d" % os.getpid())
        tmp.write_text(json.dumps(d, ensure_ascii=False))
        os.replace(str(tmp), str(p))
    except OSError:
        pass


def name_hold(fleet, target, name):
    """A rename of a far row went out: show `name` on it until the hub agrees."""
    d = names_live(names_raw(fleet))
    d[target] = [name, time.time()]
    names_save(fleet, d)


# What a row is, in one cell (issue #3179, EPIC #3178 C1): a shape that reads
# without colour (16 colours, black and white, a reader who cannot tell red from
# green), every one an East-Asian-narrow character so it is one cell in a CJK
# terminal too, and in all seven of Termius iOS's fonts (✓ borrows a system font
# in UbuntuMono). FLEET_GLYPHS=ascii swaps in plain ASCII.
# Plan B (T486 v14, T493): seven states and lost, each a one-cell character with
# no emoji form — ↻ running · ! waiting on you · ✓ done · ✗ failed · ◌ exited (the
# agent gone, its window up: folded into 已收起, T688) · ∙ idle · ? lost (☾ asleep
# went with hibernation, T548).
GLYPHS = {"needs": "!", "fail": "✗", "work": "↻", "done": "✓", "exited": "◌", "idle": "∙", "lost": "?"}
GLYPHS_ASCII = {"needs": "!", "fail": "x", "work": ">", "done": "+", "exited": "o", "idle": ".", "lost": "?"}
# the 16-colour palette's numbers, present in every theme (the top line colours
# every glyph by them). The ⌘P rows colour only the two a person has to act on —
# ! and ✗, red and bold (ROW_RED); every other glyph keeps the row's colour.
GLYPH_COLORS = {"needs": 1, "fail": 1, "work": 2, "done": 4, "exited": 8, "idle": 8, "lost": 3}
ROW_RED = ("needs", "fail")
# A message's class (T701, bin/fleet_notice.py — the one book): the same single-
# cell shapes the rows and fleet-alerts.sh's ✖ ▲ use, one a class, its colour the
# class's: ✦ the count · ! asking you · ✖ error · ▲ warning · ✓ done (green) ·
# ✓ a result nobody took (yellow) · ∙ a note. FLEET_GLYPHS=ascii: letters.
MSG_GLYPHS = {"inbox": "✦", "ask": "!", "error": "✖", "warn": "▲", "done": "✓", "orphan": "✓", "info": "∙"}
MSG_GLYPHS_ASCII = {"inbox": "*", "ask": "!", "error": "x", "warn": "^", "done": "+", "orphan": "+", "info": "."}
MSG_COLORS = {"inbox": 3, "ask": 1, "error": 1, "warn": 3, "done": 2, "orphan": 3, "info": 8}
LEGEND = ("work", "needs", "done", "fail", "exited", "idle", "lost")
# The panel's groups (回收 D, T681): 置顶 · 等你 · 在干活 · 排队中, then 已收起 — the
# closed sessions, a folded section (sec "gone") under them; an exited agent whose
# window is still up sits there too (group_of's "shut", T688).
GROUPS = ("pin", "ask", "work", "queue")
MERGED_PR = ("merged", "live", "deploy…", "deploy✗")


def glyphs():
    return GLYPHS_ASCII if os.environ.get("FLEET_GLYPHS") == "ascii" else GLYPHS


def msg_glyphs():
    return MSG_GLYPHS_ASCII if os.environ.get("FLEET_GLYPHS") == "ascii" else MSG_GLYPHS


def color_on():
    """NO_COLOR (any value, no-color.org) or FLEET_COLOR=0 leaves the shapes alone."""
    return not os.environ.get("NO_COLOR") and os.environ.get("FLEET_COLOR", "1") != "0"


def sym_of(state, lost=False):
    """A row's glyph class: lost wins (whatever it last said is no longer known)."""
    if lost:
        return "lost"
    if state == "needs":
        return "needs"
    if state in ("failed", "error"):
        return "fail"
    if state == "exited":
        return "exited"
    if state in ("working", "looping"):
        return "work"
    if state in ("done", "landed"):
        return "done"
    return "idle"


def group_of(state, pinned, landed, ended, asked=False, stage=""):
    """Whether the row needs you (回收 D, T681; issues #3179, #4225; T688): 置顶 ·
    等你 — only what waits on YOUR hand: asking (needs, the `ask` tool's sticky
    blocked included — the window side of the record's 「问过你」, cleared by the
    answer; a plan page waiting on your nod asks the same way), failed, an
    unanswered ⛔ ask on its issue whatever the state — · 在干活 · 排队中 (waiting
    on something that is not you: an idle session with nothing asked — tagged
    空闲 —, done with its PR on its way to merge / ship, or done and about to be
    folded away — the producer's 已结束 mark included; unknown) · "shut": an exited
    agent whose window is still up, folded straight into 已收起 (↵ its recovery
    page: resume · new · close). `landed` / `stage` no longer split a group."""
    if pinned:
        return "pin"
    if state in ("needs", "failed", "error") or asked:
        return "ask"
    if state in ("working", "looping"):
        return "work"
    if state == "exited":
        return "shut"
    return "queue"


# A PR's step on its way out (issue #4225), off the producer's PR cell (field 11:
# `#75…` `#75✗` `#75✓↑` · `merged` · `live` · `deploy…` · `deploy✗` · `closed` · `—`)
# and its field 20 (`unknown`: merged, the deploy probe has not seen it live).
# "" = nothing to wait for: no PR, closed, live, or merged with no probe.
def stage_of(pr, dep=""):
    pr = (pr or "").strip()
    if pr == "deploy…":
        return "deploying"
    if pr == "deploy✗":
        return "deploy_red"
    if pr == "merged":
        return "train" if dep == "unknown" else ""
    if not pr or pr in ("—", "·", "-", "closed", "live"):
        return ""
    ci = re.sub(r"^#\d+", "", pr)
    if ci.startswith("✗") or ci == "✓!":
        return "red"
    if ci.startswith("✓"):
        return "green"
    return "checking"


def repo_slug(repo):
    """fleet_slug(fleet_norm_repo(repo)) — the cache dirs' and the ask book's key."""
    return re.sub(r"[^A-Za-z0-9._-]", "", (repo or "").strip().rstrip("/").replace("/", "-"))


def fleet_only_slug(fleet):
    """The slug of the fleet's one hosted repo (fleets/<fleet>/repos/<slug>.conf),
    "" unless it hosts exactly one — a one-repo list draws no repo heading."""
    try:
        confs = [p.stem for p in (conf_dir() / "fleets" / fleet / "repos").glob("*.conf")]
    except OSError:
        return ""
    return confs[0] if len(confs) == 1 else ""


ISSUES_LISTED = 300     # the collector's open-issue list holds this many (tmux-dash-collect.sh --limit)


def open_ask(slug, issue, lists=None):
    """The first line of the ⛔ ask still open on <slug>#<issue> (issue #4225), ""
    when none: the issue bridge's book ($G/asks/<slug>#<N>, written on the ⛔
    comment, removed by the answer — the bridge left with #4899, so no new one). An issue
    no longer on the collector's open-issue list (fleets/<slug>/issues, when it
    was read) is closed, so its ask is too. Local files only — the panel reads
    this on every pop and never asks GitHub. `lists`: a {slug: set} memo."""
    num = (issue or "").lstrip("#")
    if not slug or not num.isdigit():
        return ""
    try:
        line = (dash_global() / "asks" / ("%s#%s" % (slug, num))).read_text(
            encoding="utf-8", errors="replace").split("\n", 1)[0]
    except OSError:
        return ""
    lists = {} if lists is None else lists
    if slug not in lists:
        try:
            text = (dash_global().parent / "fleets" / slug / "issues").read_text(encoding="utf-8", errors="replace")
            lists[slug] = {ln.split("\t")[1] for ln in text.splitlines() if ln.count("\t") >= 1}
        except OSError:
            lists[slug] = None
    have = lists[slug]
    if have is not None and "#" + num not in have:
        # the list is the newest ISSUES_LISTED open ones: missing from a full one
        # says closed only for a number newer than its oldest
        nums = [int(n[1:]) for n in have if n[1:].isdigit()]
        if len(have) < ISSUES_LISTED or (nums and int(num) > min(nums)):
            return ""
    return one_line(line.split("\t", 2)[2] if line.count("\t") >= 2 else "") or say("view_ask_open")


def one_line(text, n=200):
    return re.sub(r"\s+", " ", text or "").strip()[:n]


# --- the 已回收 rows (issue #3286) --------------------------------------------------------

GONE_TX = re.compile(r"\x1b\[38;2;169;177;214m(.*?)\x1b\[0m")   # fleet-history.sh's TX: name, then title
ANSI = re.compile(r"\x1b\[[0-9;]*m")


def gone_file(fleet):
    return dash_global() / ("view-gone." + (fleet or "-"))


def gone_read(fleet, wait=True):
    """Write `fleet-history.sh rows` (FLEET_VIEW_LANDED_CMD — the selftest's seam)
    to gone_file, single-flight (a `.lock` dir; one older than 10 minutes is a dead
    reader's). A failed read keeps the last copy. wait=False: in the background, its
    own session. True when this call ran (or started) the read."""
    out = gone_file(fleet)
    lock = Path(str(out) + ".lock")
    try:
        out.parent.mkdir(parents=True, exist_ok=True)
        lock.mkdir()
    except FileExistsError:
        try:
            if time.time() - lock.stat().st_mtime < 600:
                return False
            os.utime(str(lock))
        except OSError:
            return False
    except OSError:
        return False
    # Under `nice` (a background list, never ahead of a session's work) and with a
    # wall-clock bound below the lock's 10 minutes, so one build never overlaps the
    # next: past it `rows` exits 4 and the `&& mv` keeps the last copy. Not
    # `taskpolicy -b`: Background QoS makes every fork dearer (the collector's
    # note in daemon-processtype-selftest.sh), and the bash fallback forks.
    prod = os.environ.get("FLEET_VIEW_LANDED_CMD") or 'nice -n 10 bash "$1" rows'
    script = '(%s) > "$2.$$" 2>/dev/null && mv -f "$2.$$" "$2"; rm -f "$2.$$"; rmdir "$3"' % prod
    argv = ["sh", "-c", script, "sh", str(Path(__file__).absolute().parent / "fleet-history.sh"), str(out), str(lock)]
    # FLEET_HISTORY_EPOCH: each row also carries its close time (issue #3731)
    env = dict(os.environ, FLEET_SESSION=fleet, FZF_COLUMNS="240", FLEET_HISTORY_EPOCH="1",
               FLEET_HISTORY_ROWS_SECS=os.environ.get("FLEET_HISTORY_ROWS_SECS") or "120")
    try:
        if wait:
            subprocess.run(argv, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=300)
        else:
            subprocess.Popen(argv, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL, start_new_session=True)
    except subprocess.TimeoutExpired:
        pass
    except OSError:
        try:
            lock.rmdir()
        except OSError:
            pass
        return False
    return True


def gone_text(fleet):
    """The last copy of the 已回收 list; one older than FLEET_VIEW_GONE_SECS (or
    none) starts a read in the background — never waited for here."""
    p = gone_file(fleet)
    try:
        age, text = time.time() - p.stat().st_mtime, p.read_text(errors="replace")
    except OSError:
        age, text = None, ""
    if age is None or age >= fenv("FLEET_VIEW_GONE_SECS", 60):
        gone_read(fleet, wait=False)
    return text


def gone_rows(text, now=None):
    """fleet-history.sh rows → (target, glyph, label, name, title, act, pr, when),
    one per `landed:…` target, the first (newest) of a key the ledger lists twice.
    Its fixed columns (cmd_rows): glyph · issue (5) · tree · window (26), then the
    title in its own colour, and the 21 right cells act (8) · PR (7) · dep (4);
    `when` is the close time a FLEET_HISTORY_EPOCH read appends (issue #3731), else
    None."""
    out, seen = [], set()
    for line in (text or "").split("\n"):
        parts = line.split(US, 2)
        if len(parts) < 3 or not parts[0].startswith("landed:") or parts[0] in seen:
            continue
        seen.add(parts[0])
        when = None
        if US in parts[2]:
            parts[2], _, ep = parts[2].rpartition(US)
            when = int(ep) if ep.strip().isdigit() else None
        plain = ANSI.sub("", parts[2]).rstrip("\n")
        tx = [t.strip() for t in GONE_TX.findall(parts[2])]
        name = tx[0] if tx else plain[11:37].strip()
        title = tx[1] if len(tx) > 1 else ""
        tail = plain[-21:] if len(plain) >= 59 else ""
        out.append((parts[0], plain[:1], plain[2:7].strip(), name, title, tail[:8].strip(), tail[9:16].strip(), when))
    return out


RELTIME = {"min": 60, "hour": 3600, "day": 86400, "wk": 604800, "mo": 2592000, "yr": 31536000}


def gone_age(when, act, now):
    """How long ago a closed session closed: its epoch, else the history row's own
    words (fleet_reltime: `now` · `3 mins` · `1 day` …), read as the least it can
    mean — a copy written before the epoch rode along still splits. None: unknown."""
    if when:
        return max(0, now - when)
    m = re.match(r"^(now|(\d+) (min|hour|day|wk|mo|yr)s?)$", (act or "").strip())
    if not m:
        return None
    return 0 if m.group(1) == "now" else int(m.group(2)) * RELTIME[m.group(3)]


def closed_secs():
    """FLEET_VIEW_CLOSED_HOURS (the environment, else fleet.conf's line; default 168,
    7 days — 回收 D): how far back the 已收起 group lists (issue #3731) — older ones
    only counted."""
    try:
        return max(0.0, float(conf_word("FLEET_VIEW_CLOSED_HOURS") or 168)) * 3600
    except ValueError:
        return 168 * 3600.0


# A session's short name (plan B, T486 v14 §1): what it is about, never its
# envelope, issue prefix, brackets or paths.
ENVELOPE_RE = re.compile(r'^\s*<cross-session-message\b([^>]*)(>|$)', re.S)
NAMED_RE = re.compile(r'^(T\d+)\s+(?:(?:Claude|Codex)\s*·\s*)?')
ISSUE_HEAD_RE = re.compile(r'^(?:[修查做改加]\s*)?#\d+\s*[：:]\s*')
BRACKET_RE = re.compile(r'\s*(?:（[^（）]*）|\([^()]*\)|【[^【】]*】|\[[^\[\]]*\])')
PATH_RE = re.compile(r'(?<!\S)(?:\S*:/|~/|\.{0,2}/)\S*|(?<!\S)[^\s/]+(?:/[^\s/]+){2,}/?|(?<!\S)[^\s/]+/[^\s/]*\.\w+(?!\S)')
EDGE = " \t·:：,，;；、-—…"


def short_name(text):
    """(the short name, the `T<n>` a `T<n> Claude · …` name carried): a
    cross-session message is 「来自 X：its words」 (its envelope is no name), the
    orchestrator's `T<n> <Agent> · ` / `T<n> ` prefix (the ID and Agent columns
    say it), a
    leading 「修/查/做 #N：」, brackets and paths go. '' when nothing is left."""
    text = " ".join((text or "").split())
    m = ENVELOPE_RE.match(text)
    if m:
        who = re.search(r'from-name="([^"]*)"?', m.group(1))
        body = text[m.end():] if m.group(2) == ">" else ""
        body = short_name(body.replace("</cross-session-message>", ""))[0]
        if not body:
            return "", ""
        return say("view_from_fmt", (who.group(1) if who else "").strip() or "?", body), ""
    tid = ""
    m = NAMED_RE.match(text)
    if m:
        tid, text = m.group(1), text[m.end():]
    text = ISSUE_HEAD_RE.sub("", text)
    bare = BRACKET_RE.sub("", text)
    text = bare if bare.strip(EDGE) else text
    bare = PATH_RE.sub("", text)
    text = bare if bare.strip(EDGE) else text
    return " ".join(text.split()).strip(EDGE), tid


def row_cols(e, tid, agent, title, name):
    """Fill a session line's plan-B columns: `id` (its hub task T<n> — id_apply
    turns it into an alias and puts the window's short code there), `agent` ('' ⇒ 未知) and its short
    `text` — the title cell (a name given, the issue's title, the first sentence)
    else the window name, the first that leaves a name."""
    tid = (tid or "").strip()
    found = ""
    for cand in (title, name):
        short, t = short_name(cand)
        found = found or t
        if short:
            e["text"] = short
            break
    e["id"] = tid if re.fullmatch(r"T\d+", tid) else found
    e["agent"] = agent.strip() if (agent or "").strip() in AGENTS else ""


# --- a window's ID (EPIC T497 C3, design page §8) --------------------------------
# The ID column is the window's own short code `K3F9` (bin/fleet_id.py: its
# @fleet_id, the ledger's `short`, else the shortest prefix this login knows no
# other ID to share) — never a hub task's T<n>, never a `T?`, never the issue or
# a predecessor. A row's ledger ($FLEET_CONF_DIR/ids/<ID>.ndjson) also gives its
# Agent (the newest native segment's, else the one it was opened with, else 未知),
# its latest result (S2: the newest one wins), its closing (no result ⇒ 已退出,
# S7), the issues it is linked to (searched, never drawn) and, on the actions
# page, its segments, aliases and whether the hub has it. Two live rows on the
# same native segment are a conflict (S9): both red 「等你」, the reason on the
# page. A ledger that cannot be read changes nothing: the row is drawn as before.
_ID_CACHE = {}
RESULT_STATE = {"failed": "failed", "error": "failed", "merged": "done", "succeeded": "done", "done": "done",
                "blocked": "needs"}
ISSUE_REF_RE = re.compile(r"(?:^|[^\w/#])(?:[\w.-]+/[\w.-]+)?#(\d+)\b")


def fleet_id_mod():
    """bin/fleet_id.py, loaded once (None when it cannot be)."""
    if "mod" not in _ID_CACHE:
        try:
            import fleet_id as mod   # noqa: E402 — the ledger's one reader (C1)
        except Exception:
            mod = None
        _ID_CACHE["mod"] = mod
    return _ID_CACHE["mod"]


def id_record(fid):
    """`fid`'s one record (fleet_id.record: this machine's ledger filled from the ID
    cache, else the cache's — another machine's ID, EPIC T644 C7), kept until either
    file changes; None when neither has it — then the ID is queued for id_cache_kick
    (a background pull) and the row shows its placeholder until the next frame."""
    fi = fleet_id_mod()
    if fi is None or not fi.is_fid(fid):
        return None
    stamp = []
    incache = fid in id_cache_set()
    for path in (fi.ledger_path(fid), fi.cache_path(fid) if incache else ""):
        try:
            st = os.stat(path)
            stamp.append((st.st_mtime_ns, st.st_size))
        except OSError:
            stamp.append(None)
    stamp = tuple(stamp)
    if stamp == (None, None):
        _ID_CACHE.setdefault("ids_want", set()).add(fid)
        return None
    key = "rec:" + fid
    hit = _ID_CACHE.get(key)
    if hit and hit[0] == stamp:
        return hit[1]
    try:
        rec = fi.record(fid, cached_here=stamp[1] is not None)
    except Exception:
        return None
    _ID_CACHE[key] = (stamp, rec)
    return rec


def id_cache_set():
    """The IDs the ID cache holds — its directory listed once per change (its
    mtime), so a row whose ID is not there costs no stat of a missing file."""
    fi = fleet_id_mod()
    d = fi.cache_dir()
    try:
        m = os.stat(d).st_mtime_ns
    except OSError:
        return frozenset()
    hit = _ID_CACHE.get("cache_set")
    if not hit or hit[0] != m:
        hit = _ID_CACHE["cache_set"] = (m, frozenset(fi.cache_ids()))
    return hit[1]


def far_fid(target):
    """Another machine's row → its ID: the hub's pair (wid_ids, written by
    fleet-hub-sessions.sh: a row is keyed `<fleet UUID>/<key>`, its ID is the
    worker's identity), else the worker_id's own tail when it is one (EPIC T644 C7)."""
    p = dash_global() / "wid_ids"
    try:
        st = p.stat()
        stamp = (st.st_mtime_ns, st.st_size)
    except OSError:
        stamp = None
    hit = _ID_CACHE.get("wid_ids")
    if not hit or hit[0] != stamp:
        pairs = {}
        if stamp is not None:
            try:
                for line in p.read_text(encoding="utf-8").splitlines():
                    w, _, fid = line.partition("\t")
                    if w and fid:
                        pairs[w] = fid.strip()
            except OSError:
                pass
        hit = _ID_CACHE["wid_ids"] = (stamp, pairs)
    return hit[1].get(target) or target.rpartition("/")[2]


def id_cache_kick():
    """After a frame: the IDs it showed and had no record of, pulled in the
    background (fleet_id.pull_later — single-flight); the next frame draws them."""
    want = _ID_CACHE.pop("ids_want", set())
    fi = fleet_id_mod()
    if want and fi is not None:
        try:
            fi.pull_later(sorted(want))
        except Exception:
            pass


def id_known(extra=()):
    fi = fleet_id_mod()
    try:
        return fi.known_ids(extra) if fi else set()
    except Exception:
        return set()


def id_short_fast(fid, known):
    """fleet_id.short_for over a frame's `known`, each ID encoded once per frame and
    its nearest neighbours found by bisection (T593: short_for re-encodes every
    known ID for every row — rows × IDs per frame)."""
    import bisect
    fi = fleet_id_mod()
    key = hash(frozenset(known))
    hit = _ID_CACHE.get("codes")
    if not hit or hit[0] != key:
        codes = sorted(fi.encode(k) for k in known if fi.is_fid(k))
        hit = _ID_CACHE["codes"] = (key, codes)
    codes, me = hit[1], fi.encode(fid)
    i = bisect.bisect_left(codes, me)
    lcp = 0
    for o in (codes[i - 1] if i > 0 else "", codes[i + 1] if i + 1 < len(codes) and codes[i] == me else
              (codes[i] if i < len(codes) and codes[i] != me else "")):
        n = 0
        while n < min(len(o), 26) and o[n] == me[n]:
            n += 1
        lcp = max(lcp, n)
    return me[:min(26, max(fi.SHORT_MIN, lcp + 1))]


def id_short(fid, rec, known):
    fi = fleet_id_mod()
    if fi is None or not fi.is_fid(fid):
        return ""
    have = ((rec or {}).get("opened") or {}).get("short") or ""
    try:
        mine = id_short_fast(fid, known)
    except Exception:
        mine = ""
    # the longer one: the hub may have lengthened it (S12), a newer ID may share it now
    return have if len(have) >= len(mine) else mine


def id_issues(rec):
    """The issue numbers a ledger links (§3.5): opened's issue / ticket_ref /
    `issue-<N>` key, results' issues, and every #N in the words it was opened with."""
    out = set()
    o = (rec or {}).get("opened") or {}
    for k in ("issue", "ticket_ref"):
        m = re.search(r"(\d+)$", str(o.get(k) or ""))
        if m:
            out.add(m.group(1))
    m = re.fullmatch(r"issue-(\d+)", str(o.get("key") or ""))
    if m:
        out.add(m.group(1))
    for r in (rec or {}).get("results") or ():
        for ref in r.get("issues") or ():
            m = re.search(r"#?(\d+)$", str(ref))
            if m:
                out.add(m.group(1))
    for k in ("title", "body", "words"):
        out.update(ISSUE_REF_RE.findall(str(o.get(k) or "")))
    return out


def id_hub(fid):
    """'' registered · 'unhubbed' never acknowledged · 'refused' (S13)."""
    fi = fleet_id_mod()
    if fi is None:
        return ""
    base = os.path.join(fi.hub_dir(), fid)
    if os.path.exists(base + ".refused"):
        return "refused"
    try:
        with open(base + ".seq", encoding="utf-8") as fh:
            seq = fh.read().split()
        return "" if seq and seq[0].isdigit() and int(seq[0]) > 0 else "unhubbed"
    except OSError:
        return "unhubbed"


EPIC_MARK_RE = re.compile(r"<!--\s*fleet:epic\b([^>]*)-->")   # fleet-epic-tick.py's MARK
SLUG_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")


def task_cache_file():
    return dash_global() / "view-tasks.json"


def task_cache():
    """The hub task records' panel words on disk, {T<n>: [read at, agent, repo,
    outcome]} (outcome since EPIC T644 C4; an older 3-long entry reads as open) —
    one file read per change (mtime), never a hub call (T593: a popup is a new
    process each time, so an in-process cache bought nothing and every ⌘P waited
    on the hub)."""
    p = task_cache_file()
    try:
        st = p.stat()
    except OSError:
        return {}
    hit = _ID_CACHE.get("tasks")
    if hit and hit[0] == (st.st_mtime_ns, st.st_size):
        return hit[1]
    try:
        got = json.loads(p.read_text())
        got = got if isinstance(got, dict) else {}
    except (OSError, ValueError):
        got = {}
    _ID_CACHE["tasks"] = ((st.st_mtime_ns, st.st_size), got)
    return got


def hub_task(task):
    """What the panel knows of a hub task record — {agent: actual_agent, repo: its
    repo, else the EPIC charter marker's `repo=` in its words (T593), outcome: its
    end (succeeded / failed / cancelled / refused, '' while open — C4)}, off
    task_cache only. A task it lacks, or read longer ago than
    FLEET_VIEW_TASK_AGENT_SECS (300 s), is queued for task_cache_kick: a detached
    read fills it for the next frame."""
    if not re.match(r"^T[1-9][0-9]*$", task or ""):
        return {}
    hit = task_cache().get(task)
    if not (isinstance(hit, list) and len(hit) >= 3 and time.time() - (hit[0] or 0) < fenv("FLEET_VIEW_TASK_AGENT_SECS", 300)):
        _ID_CACHE.setdefault("tasks_want", set()).add(task)
    if not isinstance(hit, list) or len(hit) < 3:
        return {}
    return {"agent": hit[1] if hit[1] in AGENTS else "", "repo": hit[2] if SLUG_RE.match(hit[2] or "") else "",
            "outcome": hit[3] if len(hit) > 3 and hit[3] in TASK_ENDS else ""}


# A task record's result (fleet_task_control.TERMINAL), separate from current
# work. PV4D: a completed task can receive more work in its retained session.
TASK_ENDS = ("succeeded", "failed", "cancelled", "refused")


def hub_task_agent(task):
    """The hub task record's actual_agent — the Agent column's last fallback (EPIC
    T497 C17)."""
    return hub_task(task).get("agent", "")


def task_read(task):
    """One record off the hub → [now, agent, repo, outcome] (None unread). `fleet-task-record.sh
    get`, bounded by FLEET_VIEW_PR_TIMEOUT; FLEET_VIEW_TASK_GET (a command, the T<n>
    appended) is the selftest's seam. Only task_cache_fill calls it — never a frame."""
    secs = fenv("FLEET_VIEW_PR_TIMEOUT", 3)
    try:
        seam = os.environ.get("FLEET_VIEW_TASK_GET", "")
        p = subprocess.run(seam.split() + [task] if seam else sh("fleet-task-record.sh", "get", task),
                           capture_output=True, text=True,
                           timeout=secs + 1, env=dict(os.environ, FLEET_HUB_TIMEOUT=str(secs)),
                           stdin=subprocess.DEVNULL)
        rec = json.loads(p.stdout) if p.returncode == 0 else None
        if not isinstance(rec, dict):
            return None
        t = rec.get("task") or rec
        # Requested/resolved/agent are plans, never actual evidence. The board
        # carries them separately as agent_basis=planned for unstarted records.
        agent = str(t.get("actual_agent") or "")
        repo = str(t.get("repo") or "")
        if not SLUG_RE.match(repo):
            words = str(t.get("body") or "")
            try:
                pl = t.get("request_payload") or ""
                words += "\n" + str((json.loads(pl) if isinstance(pl, str) and pl else pl or {}).get("body") or "")
            except (ValueError, AttributeError):
                pass
            m = EPIC_MARK_RE.search(words)
            repo = (re.search(r"\brepo=(\S+)", m.group(1)) or [None, ""])[1] if m else ""
        outcome = str(t.get("outcome") or "")
        return [time.time(), agent if agent in AGENTS else "", repo if SLUG_RE.match(repo) else "",
                outcome if outcome in TASK_ENDS else ""]
    except (OSError, subprocess.TimeoutExpired, ValueError, AttributeError, TypeError):
        return None


def task_cache_fill(tasks):
    """Read `tasks` side by side and merge them into task_cache's file (the detached
    filler; the selftest calls it directly). An unread one keeps its old words."""
    import threading
    tasks = sorted({t for t in tasks if re.match(r"^T[1-9][0-9]*$", t or "")})[:32]
    got = {}
    def one(t):
        got[t] = task_read(t)
    th = [threading.Thread(target=one, args=(t,), daemon=True) for t in tasks]
    for t in th:
        t.start()
    for t in th:
        t.join(fenv("FLEET_VIEW_PR_TIMEOUT", 3) + 2)
    p = task_cache_file()
    try:
        cur = json.loads(p.read_text())
        cur = cur if isinstance(cur, dict) else {}
    except (OSError, ValueError):
        cur = {}
    for t, v in got.items():
        if v:
            cur[t] = v
        elif t in cur and isinstance(cur[t], list) and len(cur[t]) >= 3:
            cur[t][0] = time.time()       # unread: tried again after the TTL, not every frame
        else:
            cur[t] = [time.time(), "", "", ""]
    try:
        p.parent.mkdir(parents=True, exist_ok=True)
        tmp = Path(str(p) + ".%d" % os.getpid())
        tmp.write_text(json.dumps(cur, ensure_ascii=False))
        os.replace(str(tmp), str(p))
    except OSError:
        pass


def task_cache_spawn(tasks):
    """Start task_cache_fill detached, single-flight (a `.lock` dir; one older than
    two minutes is a dead filler's) — the frame never waits for it."""
    lock = Path(str(task_cache_file()) + ".lock")
    try:
        lock.parent.mkdir(parents=True, exist_ok=True)
        lock.mkdir()
    except FileExistsError:
        try:
            if time.time() - lock.stat().st_mtime < 120:
                return
            os.utime(str(lock))
        except OSError:
            return
    except OSError:
        return
    code = ("import sys; sys.path.insert(0, sys.argv[1]); import fleet_view as fv, os\n"
            "try: fv.task_cache_fill(sys.argv[3:])\nfinally: os.rmdir(sys.argv[2])")
    try:
        subprocess.Popen([sys.executable, "-c", code, str(Path(__file__).absolute().parent), str(lock)] + sorted(tasks),
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                         start_new_session=True)
    except OSError:
        try:
            lock.rmdir()
        except OSError:
            pass


def task_cache_kick():
    """After a frame: the records it wanted and lacked, read in the background."""
    want = _ID_CACHE.pop("tasks_want", set())
    if want:
        task_cache_spawn(want)


def id_repo_ref(rec, task="", depth=0):
    """Where a row with no window @repo finds its repo (T593): (repo, '') when its
    ledger's opened names one, else ('', the hub task whose record does — an EPIC
    driver's carries it in the charter marker's `repo=`); a ledger with no task of
    its own asks the one it was continued from (opened.prev, a relay). ('', '') —
    truly none (an orchestrator, a no-repo task)."""
    o = (rec or {}).get("opened") or {}
    if SLUG_RE.match(o.get("repo") or ""):
        return o["repo"], ""
    task = task or o.get("task") or ""
    if task:
        return "", task
    prev = o.get("prev") or ""
    if depth < 4 and prev:
        return id_repo_ref(id_record(prev), "", depth + 1)
    return "", ""


def repo_fill(rows, repos):
    """Give each row of `rows` the repo id_repo_ref finds it (a hub record off
    task_cache — one it lacks fills for the next frame); a slug new to `repos`
    joins it."""
    refs = [(e, id_repo_ref(id_record(e.get("fid") or ""), e.get("task") or "")) for e in rows]
    for e, (full, task) in refs:
        full = full or (hub_task(task).get("repo", "") if task else "")
        if full:
            e["repo"] = full.rpartition("/")[2]
            if full not in repos:
                repos.append(full)


def id_apply(e, fid, known, live=True):
    """Lay one row's ID over it (see above). `fid` empty or unknown ⇒ the ID column
    is blank and the row is otherwise as T493 drew it."""
    alias = e.pop("id", "") or ""
    e["aliases"] = [alias] if alias else []
    e["id"] = ""
    fi = fleet_id_mod()
    if fi is None or not fi.is_fid(fid or ""):
        return
    rec = id_record(fid)
    e["fid"] = fid
    e["id"] = id_short(fid, rec, known)
    if rec is None:
        # not here and not cached yet: its code as this login knows it, the rest a
        # placeholder until the background pull lands (EPIC T644 C7)
        e["id_pending"] = True
        return
    o = rec.get("opened") or {}
    # a row whose window says no task (another machine's — the hub's rows carry
    # none) takes its record's: the EPIC tree hangs members by it
    if not e.get("task") and re.fullmatch(r"T\d+", str(o.get("task") or "")):
        e["task"] = o["task"]
    if o.get("task") and o["task"] not in e["aliases"]:
        e["aliases"].append(o["task"])
    # the old code (`T-` + 5 lowercase) still addresses it for one version (C11, compat-1v: 下一批删)
    e["aliases"].append("T-" + fi.legacy_encode(fid)[:5])
    segs = rec.get("segments") or []
    # C17: a ledger with no segment (a window opened before C1) falls back to the
    # window's @cc_agent (row_cols put it on the row), then the hub record's
    # actual_agent; only none of them is 未知
    agent = (segs[-1].get("agent") if segs else "") or o.get("agent") or ""
    if agent not in AGENTS:
        agent = e.get("agent") or ""
    if agent not in AGENTS:
        agent = hub_task_agent(e.get("task") or o.get("task") or "")
    e["agent"] = agent if agent in AGENTS else ""
    e["segs"] = segs
    # a task's redo is the same ID's next attempt (EPIC T644 C2): 「K5 · 第 2 次」
    e["attempt"] = rec.get("attempt", 1)
    if e["attempt"] > 1 and e.get("text"):
        e["text"] = say("view_id_attempt_fmt", e["text"], e["attempt"])
    e["issues"] = sorted(id_issues(rec))
    e["hub"] = id_hub(fid)
    e["native"] = segs[-1].get("native", "") if segs and live and not rec.get("closed") else ""
    cur = [r for r in rec.get("results") or () if r.get("attempt", 1) >= e["attempt"]]   # this attempt's (C2)
    res = cur[-1].get("state", "") if cur else ""
    st = RESULT_STATE.get(res, "")
    # Results describe earlier work. A live row retains its native observation,
    # including idle/unknown; a historical blocked result is not a new question.
    if not live and rec.get("closed"):
        # S7: a closed ID with no result exited; else its newest result
        e["sym"] = "exited" if not res else ("fail" if st == "failed" else "done")
        e["word"] = say("view_legend_exited") if not res else e.get("word", "")


def finished(e):
    """A row in 排队中 that has handed in its result (done, or the producer's 已结束
    mark): waiting to be folded away, no longer unfinished (EPIC T644 C4)."""
    return e.get("group") == "queue" and (bool(e.get("ended")) or e.get("state") in ("done", "landed"))


def id_display(groups):
    """Tasks keep their written code (or T alias when the code is unavailable).
    Legacy session-only rows retain their existing abbreviated display:
    the ID column tells the UNFINISHED sessions apart (EPIC T644 C4):
    every open row but a finished one in 排队中 (done, or the producer's 已结束 —
    回收 D) is unfinished; each of those rows shows
    fleet_id.display_short over them (2 places, one more while another unfinished one
    shares them) and keeps the written code (≥ 4) as `code` for its page. The set is
    saved (ids/.open) for the top bar and the notifications; finished and 已收起 rows keep
    the written code. Nothing to show ⇒ nothing changes."""
    fi = fleet_id_mod()
    if fi is None:
        return
    rows = [e for g in groups.values() for e in g if fi.is_fid(e.get("fid") or "")]
    live = {e["fid"] for e in rows if not finished(e)}
    for e in rows:
        if e.get("task"):
            code = e.get("task_code") or fi.task_code(e["task"]) or e["task"]
            if code:
                e["id"] = e["code"] = code
                e["open_id"] = False
                continue
        e["code"] = e.get("id") or ""
        e["open_id"] = e["fid"] in live
        try:
            e["id"] = fi.display_short(e["fid"], live)
        except Exception:
            pass
    try:
        fi.open_save(live)
    except Exception:
        pass


def id_conflicts(rows):
    """S9: live rows sharing one native segment — each marked with the others' codes;
    and (EPIC T644 C2) two live rows carrying one task's ID."""
    by = {}
    for e in rows:
        if e.get("native") and not e.get("far"):
            by.setdefault(e["native"], []).append(e)
    seen = {id(e) for es in by.values() if len(es) > 1 for e in es}
    for e in rows:
        if e.get("fid") and not e.get("far") and not e.get("gone") and id(e) not in seen:
            by.setdefault("fid:" + e["fid"], []).append(e)
    for native, es in by.items():
        if len(es) < 2:
            continue
        for e in es:
            e["conflict"] = ", ".join(x["id"] for x in es if x is not e)
            e["group"] = "ask"  # warning stays in details; do not invent a native question
            e["word"] = say("view_id_conflict")


def id_gone_index(live=()):
    """{opened key: fid} over the closed ledgers, newest opening first — a reaped
    row (fleet-history's `landed:issue:<N>` / `landed:scratch:<key>`) finds its ID —
    and {"native:<session id>": fid} over every segment: a scratch key is recycled
    (scratch-42 is many sessions), its conversation is not (T593), so that is asked
    first."""
    fi = fleet_id_mod()
    out = {}
    for fid in (fi.ledger_ids() if fi else []):
        rec = id_record(fid)
        if not rec or fid in live:
            continue
        o = rec.get("opened") or {}
        ts = o.get("ts") or 0
        # a ledger whose window went without its close (a reap that wrote only the
        # result) is still that conversation's: by native, closed or not
        for sg in rec.get("segments") or []:
            k = "native:" + (sg.get("native") or "")
            if sg.get("native") and (k not in out or ts > out[k][1]):
                out[k] = (fid, ts)
        if not rec.get("closed"):
            continue
        key = o.get("key") or ""
        if key and (key not in out or ts > out[key][1]):
            out[key] = (fid, ts)
    return {k: v[0] for k, v in out.items()}


def gone_sids(text):
    """{landed target: its session id} — fleet-history rows' second field."""
    out = {}
    for line in (text or "").split("\n"):
        parts = line.split(US, 2)
        if len(parts) == 3 and parts[0].startswith("landed:") and parts[0] not in out:
            out[parts[0]] = parts[1].strip()
    return out


def probe_title(title):
    """A probe's / placement demo's title (fleet_reap_policy.is_probe_title, BCYB):
    已收起 never lists one — it is closed, not work to resume."""
    try:
        import fleet_reap_policy
    except ImportError:
        return False
    return fleet_reap_policy.is_probe_title(title)


def id_gone_alone(have, now, keep):
    """The closed ledgers no history row and no window answers to (a no-repo task,
    a session /clear or a relay left — T593), closed within `keep`: [(fid, rec)],
    newest close first. fleet-history never lists them, so the ledger is their row."""
    fi = fleet_id_mod()
    out = []
    for fid in (fi.ledger_ids() if fi else []):
        if fid in have:
            continue
        rec = id_record(fid)
        ts = ((rec or {}).get("closed") or {}).get("ts") or 0
        if ts and probe_title((rec.get("opened") or {}).get("title") or ""):
            continue   # BCYB: 已收起 lists no probe
        # a dead record closed with nothing in it (C13's sweep) is no session
        if ts and now - ts < keep and (rec.get("segments") or (rec.get("opened") or {}).get("title")):
            out.append((ts, fid, rec))
    return [(fid, rec) for _, fid, rec in sorted(out, key=lambda x: x[0], reverse=True)]


def gone_key(target):
    m = re.match(r"landed:(issue|scratch):([^@]+)", target or "")
    if not m:
        return ""
    return ("issue-" + m.group(2)) if m.group(1) == "issue" else m.group(2)


def id_page(e, w):
    """The actions page's ID block (§8): the code and the full ID, its aliases, every
    native segment (agent · start–end · trigger · compactions), the hub's word and
    a conflict's reason. [(text, style)]."""
    if not e.get("fid"):
        return []
    out = [("", ())]
    # the WRITTEN code (≥ 4, EPIC T644 C4) — the one place a session's ID is shown (DDBQ)
    out.append(("  " + say("view_id_head_fmt", e.get("code") or e.get("id") or "", e["fid"]), ("dim",)))
    if e.get("aliases"):
        out.append(("  " + say("view_id_aliases_fmt", " ".join(e["aliases"])), ("dim",)))
    segs = e.get("segs") or []
    for s in segs:
        fi = fleet_id_mod()
        span = "%s–%s" % (fi.hhmm(s.get("start")), fi.hhmm(s["end"]) if s.get("end") else "")
        tail = s.get("trigger") or ""
        if s.get("compactions"):
            tail += "  " + say("view_id_compact_fmt", s["compactions"])
        out.append(("  " + say("view_id_seg_fmt", s.get("n", "?"), (s.get("agent") or "?").capitalize(), span, tail),
                    ("dim",)))
    if not segs and "segs" in e:
        out.append(("  " + say("view_id_no_segs"), ("dim",)))
    if e.get("hub") == "unhubbed":
        out.append(("  " + say("view_id_unhubbed"), ("dim",)))
    elif e.get("hub") == "refused":
        out.append(("  " + say("view_id_hub_refused"), ("red",)))
    if e.get("conflict"):
        out.append(("  " + say("view_id_conflict_fmt", e["conflict"], e.get("native") or ""), ("red",)))
    return out


def link_page(e, now=None):
    """The actions page's 「连接」 block (task FQAR): the row's machine and place,
    this machine's link to it (route · phase · rtt · up since · fails/strikes ·
    last error), the enter latency logged here (view-switch.ndjson p50/p95) and
    the hub's word on the machine — one fact a line, dim. [(text, style)]."""
    if e.get("kind") != "sess" or e.get("gone"):
        return []
    now = time.time() if now is None else now
    en = ui_lang() == "en"
    try:
        st = fleet_view_link.link_state(conf_dir(), now)
        link = fleet_view_link.link_of(st, e.get("machine") or "", e.get("login") or "") if e.get("far") else None
        node = fleet_view_link.node_of(dash_global() / "hub_nodes", e.get("machine") or "")
        stats = fleet_view_link.enter_stats(switch_log(), e.get("target") or "", e.get("machine") or "",
                                            e.get("login") or "")
        lines = fleet_view_link.detail_lines(e, link, node, stats, now, en, hub_age(now), hub_stale(now))
    except Exception:  # noqa: BLE001 — a detail block never costs the page
        return []
    out = [("", ())]
    for i, text in enumerate(lines):
        red = i and e.get("unreach") is not None and text.startswith(("状态", "state"))
        out.append(("  " + text, ("red",) if red else ("dim",)))
    return out


# --- an EPIC's members under its driver (T507, T486 v18 定稿 ⑪–⑭) -----------------
# Only an EPIC hangs: a driver is a window here wearing @epic (fleet-epic-heartbeat.sh)
# whose @task is the batch's parent task; its members are that task's children on
# the hub (`fleet-task-record.sh children T<n>` — parent_task, whatever their repo
# or state). A member's row follows its driver into the driver's group, its name the
# child's title (「C5 · EPIC 技能跟改」), the tree drawn in the name column only. The
# driver says 已完成/总数 (closed members counted) and is folded unless its window's
# @expand is `1` (⑭: kept until the window closes, a new member never opens it);
# folded, only a member that is ! or ✗ shows (⑬), counted red on the driver. A
# group heading counts every member hung in it, folded or not (T541): a member
# belongs to its driver's group — where it shows — whatever its own repo. A
# closed member stays in 已关闭 (⑫). An ordinary dispatch never hangs. The hub's
# answer is kept in remote-views/epic-<fleet>.json, read again every
# FLEET_VIEW_EPIC_SECS (30 s) by the refresh thread — never on the first frame.
EPIC_DONE = ("succeeded", "done", "merged")


def epic_windows(fleet):
    """{window id: (@epic, @expand)} of the fleet's windows that wear an @epic."""
    rc, out = tm("list-windows", "-t", "=" + fleet, "-F", "#{window_id}|#{@epic}|#{@expand}")
    res = {}
    for line in out.splitlines() if rc == 0 else []:
        w, epic, exp = (line.split("|") + ["", ""])[:3]
        if epic.strip():
            res[w] = (epic.strip(), exp.strip())
    return res


def epic_file(fleet):
    return views_dir() / ("epic-%s.json" % (fleet or "-"))


def epic_read_children(task):
    """The hub's children of `task`: [{id, title, state, outcome}], None when unread.
    FLEET_VIEW_EPIC_CMD (a seam, `sh -c` with the task as $1) answers instead."""
    seam = os.environ.get("FLEET_VIEW_EPIC_CMD")
    argv = ["sh", "-c", seam, "sh", task] if seam else \
        ["bash", str(Path(__file__).absolute().parent / "fleet-task-record.sh"), "children", task]
    try:
        p = subprocess.run(argv, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=8)
        got = json.loads(p.stdout) if p.returncode == 0 else None
    except (OSError, subprocess.TimeoutExpired, ValueError):
        return None
    if not isinstance(got, dict) or not isinstance(got.get("children"), list):
        return None
    return [{k: str(c.get(k) or "") for k in ("id", "title", "state", "outcome")}
            for c in got["children"] if isinstance(c, dict) and re.fullmatch(r"T\d+", str(c.get("id") or ""))]


def epic_members(fleet, tasks, refresh=True, now=None):
    """{driver task: its children} for `tasks`, off the kept copy; refresh=True reads
    the hub again for a task whose copy is older than FLEET_VIEW_EPIC_SECS."""
    now = time.time() if now is None else now
    p = epic_file(fleet)
    try:
        book = json.loads(p.read_text())
        book = book if isinstance(book, dict) else {}
    except (OSError, ValueError):
        book = {}
    changed = False
    for t in tasks:
        ent = book.get(t) if isinstance(book.get(t), dict) else None
        if refresh and (ent is None or now - (ent.get("ts") or 0) >= fenv("FLEET_VIEW_EPIC_SECS", 30)):
            kids = epic_read_children(t)
            if kids is not None:
                book[t] = ent = {"ts": now, "children": kids}
                changed = True
    if changed:
        keep = {t: v for t, v in book.items() if t in tasks}
        try:
            p.parent.mkdir(parents=True, exist_ok=True)
            atomic_write(p, json.dumps(keep, ensure_ascii=False))
        except OSError:
            pass
    return {t: (book.get(t) or {}).get("children") or [] for t in tasks if isinstance(book.get(t), dict)}


def epic_kept(e):
    """A folded driver still shows a member that waits on you (!) or failed (✗)."""
    return e.get("sym") in ROW_RED


def epic_tree(groups, ended, fleet, refresh=True, marks=None):
    """Hang every EPIC's open member rows under its driver (in place). `marks`:
    epic_windows' answer (read here when None)."""
    marks = epic_windows(fleet) if marks is None and fleet else (marks or {})
    far_open = epic_far_expanded(fleet)
    drivers = {}
    for g in GROUPS:
        for e in groups[g]:
            t = e.get("task") or ""
            # a driver here wears @epic; another machine's says so in the row's field
            # 25 (its node's epic=) — the same batch hangs whichever machine is home
            # (EPIC T644 C7)
            mark = e["target"] in marks if not e.get("far") else bool(e.get("epic_mark"))
            if mark and re.fullmatch(r"T\d+", t) and t not in drivers:
                drivers[t] = e
    if not drivers:
        return
    kids = epic_members(fleet, list(drivers), refresh)
    for t, d in drivers.items():
        if t not in kids:
            continue
        recs = {c["id"]: c for c in kids[t]}
        members = []
        for g in GROUPS:
            stay = []
            for e in groups[g]:
                (members if e is not d and e.get("task") in recs else stay).append(e)
            groups[g] = stay
        stay = []
        for e in ended:
            (members if e.get("task") in recs else stay).append(e)
        ended[:] = stay
        members.sort(key=lambda e: int(e["task"][1:]))
        for m in members:
            title = (recs[m["task"]].get("title") or "").strip()
            if title:
                m["text"] = title
            m.pop("sec", None)
            m["depth"], m["fold"], m["group"] = 0, d["target"], d["group"]
        done = sum(1 for c in recs.values() if (c.get("outcome") or c.get("state")) in EPIC_DONE)
        # rows: the member rows hung under it (an open window's; a folded-away one is
        # never here) — 0 ⇒ an ordinary row, no ▸ to open (T762)
        d["epic"] = {"done": done, "total": len(recs), "rows": len(members),
                     "needs": sum(1 for m in members if m.get("sym") == "needs"),
                     "fail": sum(1 for m in members if m.get("sym") == "fail")}
        d["expanded"] = (d["target"] in far_open) if d.get("far") else marks[d["target"]][1] == "1"
        lst = groups[d["group"]]
        i = next(n for n, e in enumerate(lst) if e is d)
        lst[i + 1:i + 1] = members


def epic_rehang(groups, gone):
    """After the board's re-lay (C25B): an EPIC's members in its own group sit
    right under it, in the board's order — the order drawn is the order ↑↓ walk —
    and only they are what its ▸ opens; a member the board put in another group
    or 已收起 is an ordinary row where it stands, never hidden by the fold. No
    member left under it ⇒ no ▸ (an ordinary row, T762)."""
    drivers = {e["target"]: e for g in GROUPS for e in groups[g] if e.get("epic")}
    if not drivers:
        return
    for g in GROUPS:
        hung = {}
        for e in groups[g]:
            f = e.get("fold")
            if f in drivers and drivers[f].get("group") == g and e is not drivers[f]:
                hung.setdefault(f, []).append(e)
        moved = {id(m) for ms in hung.values() for m in ms}
        lst = [e for e in groups[g] if id(e) not in moved]
        for t, ms in hung.items():
            i = next(n for n, e in enumerate(lst) if e is drivers[t])
            for m in ms:
                m["depth"] = 0
            lst[i + 1:i + 1] = ms
        for e in lst:
            if e.get("fold") in drivers and e.get("fold") not in hung:
                e.pop("fold", None)
                e["depth"] = 0
        groups[g] = lst
    for e in gone:
        if e.get("fold") in drivers:
            e.pop("fold", None)
    for t, d in drivers.items():
        ms = [e for e in groups[d["group"]] if e.get("fold") == t]
        d["epic"] = dict(d["epic"], rows=len(ms), needs=sum(1 for m in ms if m.get("sym") == "needs"),
                         fail=sum(1 for m in ms if m.get("sym") == "fail"))


def epic_folds(e):
    """A driver with member rows under it: its ▸ / ▾, → / ← and the click fold it
    (T762) — one with none is drawn and keyed as an ordinary row."""
    ep = e.get("epic")
    return bool(ep) and ep.get("rows", 1) > 0


def epic_hidden(e, drivers):
    """A member row a folded driver hides."""
    f = e.get("fold")
    return bool(f) and f in drivers and not drivers[f].get("expanded") and not epic_kept(e)


def epic_far_file(fleet):
    return views_dir() / ("epic-open-%s.json" % (fleet or "-"))


def epic_far_expanded(fleet):
    """The far drivers this view opened (→): their window is another machine's, so
    the bit is kept here (EPIC T644 C7) — a set of row targets."""
    try:
        got = json.loads(epic_far_file(fleet).read_text())
    except (OSError, ValueError):
        return set()
    return {x for x in got if isinstance(x, str)} if isinstance(got, list) else set()


def epic_toggle(items, fleet, target, on):
    """→ / ← on a driver: its window's @expand (⑭) — another machine's driver, this
    view's own book — and the list at once."""
    if target.startswith("@"):
        if on:
            tm("set-option", "-w", "-t", target, "@expand", "1")
        else:
            tm("set-option", "-wu", "-t", target, "@expand")
    else:
        book = epic_far_expanded(fleet)
        book = (book | {target}) if on else (book - {target})
        try:
            epic_far_file(fleet).parent.mkdir(parents=True, exist_ok=True)
            atomic_write(epic_far_file(fleet), json.dumps(sorted(book)))
        except OSError:
            pass
    for e in items:
        if e.get("epic") and e.get("target") == target:
            e["expanded"] = bool(on)


def entries(vid, now=None, hub=True, kept=None, view_request=True):
    """Every line the popup can show, in order (issue #3179): grouped by what you
    should do — 置顶 (@pin) · 等你 (needs / failed / blocked, or an unanswered ⛔
    ask on its issue — issue #4225) · 在干活 (working / looping) · 等合并/等发版
    (done, its PR open or merged-not-live; the step a tag at the row's end) ·
    刚落地 (done, its PR merged within FLEET_VIEW_LANDED_SECS, 24 h) · 其他 —
    then ▸ 已结束 (folds; the producer's mark — a bound session too once its
    issue closed and its PR merged past that window). Within a group the producer's order stands, and a
    row stays indented under its parent while the parent is in the same group.
    Machine, login and repo are tags, never groups. Each a dict:
    kind  hdr (a group heading, `group`) · sess · ask (the question a needs row
          asks, the line under it) · sec (已结束, folds) — `sec` names the
          section a line sits in
    text  the line's words · word (the state, available in actions) · sym
          (its glyph class) · group · ask · tags (lost / direct machine, ✗ broken
          configuration, ∅ no issue, k/N, repo when 2+) · right (the issue) · foot
          (the lit row's line; it says 「今天 N token」 when the hub recorded any —
          issue #3377) · today (that phrase alone) · target (what go() takes) · far (another
          machine/login)
    kept: the producer's kept copy answers (default: when hub=False — the
    popup's first paint); the resident panel's worker passes False with hub=False
    (fleet-panel-server.py: a fresh read, no hub wait) and view_request=False
    while its 看台 is idle (only a person looking renews the hub's window, #4357)."""
    now = time.time() if now is None else now
    row = view_row(vid)
    fleet = view_fleet(vid, row)
    if view_request:
        hub_view_request(fleet)
    here, me = here_label(row), getpass.getuser()
    pdoc = None     # the hub's account rows, read at the first far row
    wins = windows(fleet) if fleet else {}
    held0 = names_raw(fleet) if fleet else {}
    held = names_live(held0, now)
    # the environment, else fleet.conf's line — the producer reads the same one
    try:
        landed_secs = float(conf_word("FLEET_VIEW_LANDED_SECS") or 86400)
    except ValueError:
        landed_secs = 86400.0
    gl = glyphs()
    hage = hub_age(now)
    hstale = hage is not None and hage > hub_lost_after()
    groups = {g: [] for g in GROUPS}
    ended, repos, anc, norepo, shut = [], [], {}, [], []
    section, repo = "", ""
    seen = set()
    known = id_known(v[0] for v in wins.values())
    # the repo a row sits under, as the ask book's key (issue #4225): a heading's
    # owner/name; with no heading at all (a one-repo list) the fleet's one repo
    only = fleet_only_slug(fleet) if fleet else ""
    slug, lists = only, {}
    if hub:     # hub=False: the cache as it is — the popup's first paint (#3311)
        hub_fresh(fleet)
    for line in produce(fleet, kept=(not hub) if kept is None else kept).splitlines():
        f = line.split(US)
        if f[0] == "hdr":
            kind = f[1] if len(f) > 1 else ""
            text = f[3] if len(f) > 3 else ""
            if kind in ("pin", "ended"):
                section, slug = kind, only     # names no repo
            elif text.startswith("─") or not text.strip():
                section = ""          # the rule closing the pinned block
            else:
                section = ""
                repo = re.sub(r"\s*\(\d+\)$", "", re.sub(r"^▸\s*", "", text.strip()))
                slug = repo_slug(kind) if "/" in kind else ""
                if "/" in kind:       # a hosted repo's heading (`none` / '' are 无仓库 / ?)
                    repos.append(kind)
            continue
        if len(f) < 15 or not f[0]:
            continue
        f += [""] * (27 - len(f))
        key = f[0]
        local = not key.startswith("wid:")
        target = key if local else key[4:]
        # Reuse the producer's eligible rows and this read's canonical mapping.
        # Distinct @windows count separately even if a bad stamp shares a fid.
        if not local and row.get("fuid") and target.startswith(row["fuid"] + "/"):
            target, far = resolve(vid, target, row, fleet, wins)
            if not target or far:
                continue
            local = True
        if local and (not re.fullmatch(r"@[0-9]+", target) or
                      wins.get(target, ("", "", 0))[1] in ("home", "panel")):
            continue
        identity = (local, target)
        if identity in seen:
            continue
        seen.add(identity)
        mark = f[8]
        machine = mark.rstrip("!~") or here
        lost, direct = mark.endswith("!"), mark.endswith("~")
        if not local and pdoc is None:
            pdoc = person_doc()
        login = me if local else person_login(machine, here, pdoc)
        name = TAG_RE.sub("", f[3]).strip()
        title = (f[13] or "").strip()
        # a name the person gave it (issue #3317) is already the title cell — the
        # producer's for a window here, its node's title= for a far one; until a
        # far rename has gone round the hub, the name this client just sent
        if target in held:
            if held[target][0] in (title, name):
                held.pop(target)
            else:
                title = held[target][0]
        detail = (f[7] or "").strip()
        issue = f[9].strip() if f[9].strip() not in ("—", "·", "-") else ""
        depth = int(f[6]) if f[6].isdigit() else 0
        state = f[1]
        act = wins.get(target, ("", "", 0))[2] if local else 0
        if not act:
            # another machine's: the measurement bus's reading time is its last word
            ts = (f[18].split("|") + ["", "", ""])[2]
            act = int(ts) if ts.isdigit() else 0
        # the session's pool tokens today (issue #3377): the bus's sixth part, a
        # remote row's off the hub; none recorded ⇒ nothing said, never 0
        tok = (f[18].split("|") + [""] * 6)[5]
        today = say("view_today_fmt", tokens_short(tok)) if tok.isdigit() and int(tok) > 0 else ""
        # no activity known: 刚落地 — unless the producer already found it over
        # (issue #4225: its own clock, the last state, is past the window)
        landed = state in ("done", "landed") and f[10].strip() in MERGED_PR and \
            (now - act <= landed_secs if act else section != "ended")
        # issue #4225: an unanswered ⛔ ask on its issue is 等你 whatever the state;
        # a done row whose PR is still on its way is 等合并 / 等发版
        pend = open_ask(slug, issue, lists) if issue and section != "pin" else ""
        stage = stage_of(f[10], f[19].strip())
        grp = group_of(state, section == "pin", landed, section == "ended", bool(pend), stage)
        ask = one_line(f[17]) if state == "needs" else ""
        if not ask and pend and grp == "ask":
            ask = pend
        tags = []
        lost_secs = None
        if lost:
            # how long nothing new came: the hub's silence (hub_ok, the producer's
            # own source) while it is silent, else that machine's last reading
            lost_secs = hage if hstale else (now - act if act else hage)
        if lost and lost_secs is not None:
            # the glyph is the table's lost one (? — never a second symbol, #3194)
            tags.append(gl["lost"] + " " + say("view_tag_lost_min_fmt", max(1, int(lost_secs) // 60)))
        elif lost:
            tags.append(say("view_tag_lost_fmt", machine))
        elif direct:
            tags.append(say("view_tag_direct_fmt", machine))
        if f[12] == "broken":
            tags.append(("x " if gl is GLYPHS_ASCII else "✗ ") + say("view_tag_cfg_broken"))
        if f[15] == "failed":
            tags.append("-" if gl is GLYPHS_ASCII else "∅")
        if f[5].strip():
            tags.append(f[5].strip())
        if grp == "queue" and stage:
            tags.append(say("view_stage_" + stage))
        if grp == "queue" and state in ("idle", "sleeping") and section != "ended":
            tags.append(say("view_state_idle"))      # T688: idle waits in 排队中, said so
        e = {"kind": "sess", "target": target, "far": not local, "machine": machine, "login": login,
             "open": target in wins if local else True,
             "state": state, "text": title or name, "name": name, "reap": f[14].strip(), "issue": issue, "depth": depth,
             "detail": detail,
             "group": grp, "sym": sym_of(state, lost), "lost": lost, "lost_secs": lost_secs, "ask": ask, "tags": tags, "repo": repo,
             "word": state_words(state, detail if state == "needs" else ""),
             "today": today, "ctx": f[18], "act": act,
             "activity_at": int(f[27]) if len(f) > 27 and f[27].isdigit() else 0, "list_scope": fleet, "source_order": len(seen),
             "foot": " · ".join(x for x in (title or name, reap_words(f[14]),
                                            detail if detail and detail != state else "", today,
                                            " · ".join(x for x in (machine, login) if x)) if x)}
        if local:
            e["activity_at"] = max(e.get("activity_at", 0), wins.get(target, ("", "", 0))[2])
        # Column 21 carried a launch-proof session's status proof; nothing writes
        # it since EPIC T497 C8, an older producer's is ignored.
        e["deploy"] = f[19].strip()
        e["pr"] = f[10].strip()
        # plan B's columns (T493): ID · Agent · short name · the row's own repo
        own = f[23].strip()
        e["repo"] = own.rpartition("/")[2] if "/" in own else (repo if slug and not section else "")
        # a window here with no agent word (an older producer) is Claude — the
        # spawners' convention; another machine's says its own or 未知
        row_cols(e, f[21], f[22] or ("claude" if local else ""), title, name)
        e["task"] = f[21].strip() if re.fullmatch(r"T\d+", f[21].strip()) else ""
        # field 25 (EPIC T644 C7): the row drives an EPIC — here or on another machine
        e["epic_mark"] = f[24].strip() == "1"
        e["loop"] = recurring_plan(f[25], now)
        e["native_wait"] = f[26].strip()
        e["scheduled"] = bool(f[25].strip())
        # the window's own ID (EPIC T497 C3): its short code, ledger agent and result
        id_apply(e, wins.get(target, ("", "", 0))[0] if local else far_fid(target), known)
        # who opened it (the session tree): the opener's @fleet_id, matched in
        # compact_task_list when the hub has not said its parent
        frm = (tuple(wins.get(target) or ()) + ("", "", "", ""))[3] if local else ""
        if frm:
            e["from"] = frm
        if not e["repo"]:
            norepo.append(e)
        if e["state"] != state:
            grp = e["group"] = group_of(e["state"], section == "pin", landed, section == "ended", bool(pend), stage)
        if grp == "shut":
            # T688: the agent exited, its window still up — folded into 已收起 at
            # once, a live row there: ↵ goes to its window's recovery page
            e.update(group="folded", sec="gone", shut=True, depth=0)
            e["word"] = say("view_ended_exited")
            e["foot"] = " · ".join(x for x in (e["foot"], e["word"], say("view_gone_hint")) if x)
            shut.append(e)
            continue
        if section == "ended" and grp == "queue":
            # the producer's 已结束 (回收 D): no group of its own — 排队中, to be
            # folded away; its words say why, Tab reaps it now
            why = say("view_ended_merged") if f[10].strip() in MERGED_PR else say("view_ended_done")
            e["word"] = why
            e["ended"] = True
            e["right"] = say("view_ago_fmt", dur(now - act)) if act and local else ""
            e["depth"] = 0
            e["foot"] = " · ".join(x for x in (e["foot"], say("view_ended_reap_hint")) if x)
            groups["queue"].append(e)
            continue
        # indented under its parent only while the parent sits in the same group
        par = anc.get(depth - 1) if depth > 0 else None
        e["depth"] = par[1] + 1 if par and par[0] == grp else 0
        anc = {d: v for d, v in anc.items() if d < depth}
        anc[depth] = (grp, e["depth"])
        groups[grp].append(e)
    # T593: a row with no window @repo (an EPIC driver opens @norepo) takes the
    # ledger's / the task record's / the charter's repo; none ⇒ the column stays blank
    repo_fill(norepo, repos)
    # the sessions whose windows are gone (issue #3286): after the open ended rows,
    # one an open row already shows (its issue, restored since) left out
    open_issues = {e["issue"] for g in groups.values() for e in g if e.get("issue")} | \
        {e["issue"] for e in ended + shut if e.get("issue")}
    # issue #3731: they are their own group, 已关闭 — only the last
    # FLEET_VIEW_CLOSED_HOURS of them listed, the older ones a count that opens
    # /fleet-history; a row whose age cannot be read counts as older
    gone, older, keep, ages = [], 0, closed_secs(), {}
    gidx = None
    gtext = gone_text(fleet)
    sids = gone_sids(gtext)
    for target, glyph, label, name, title, act, pr, when in gone_rows(gtext):
        if label.startswith("#") and label in open_issues:
            continue
        if probe_title(title or name):
            continue   # a probe / placement demo is not work to come back to (BCYB)
        age = gone_age(when, act, now)
        if age is None or age >= keep:
            older += 1
            continue
        ages[target] = age
        grepo = target.rpartition("@")[2] if "@" in target else ""
        # Legacy history has no turn activity; leave it unknown until
        # board_apply supplies the persisted completed-turn timestamp.
        word = say("view_ended_gone_merged") if glyph == "✓" else say("view_ended_gone")
        gone.append({"kind": "sess", "target": target, "far": False, "gone": True, "machine": here, "login": me,
                     "state": "landed", "text": title or name, "name": name, "reap": "", "issue": label,
                     "depth": 0, "detail": "", "group": "folded", "sec": "gone", "activity_at": 0,
                     "sym": "done" if glyph == "✓" else "fail", "lost": False, "lost_secs": None, "ask": "",
                     "tags": [], "repo": grepo.rpartition("/")[2], "word": word, "right": act,
                     "foot": " · ".join(x for x in (title or name, label, say("view_pr_fmt", pr) if pr.startswith("#") else "",
                                                    word, say("view_gone_hint")) if x)})
        row_cols(gone[-1], label, "", title, name)
        if gidx is None:
            gidx = id_gone_index({v[0] for v in wins.values() if v[0]})
        id_apply(gone[-1], gidx.get("native:" + sids.get(target, ""), "") or gidx.get(gone_key(target), ""),
                 known, live=False)
    # T593: a closed ID no history row lists — its ledger is the row (no restore:
    # its Agent, title, result and ID page only)
    have = {e.get("fid") for e in gone if e.get("fid")} | {v[0] for v in wins.values() if v[0]}
    for fid, rec in id_gone_alone(have, now, keep):
        o = rec.get("opened") or {}
        title = o.get("title") or ""
        gone.append({"kind": "sess", "target": "id:" + fid, "far": False, "gone": True, "ledger": True,
                     "machine": here, "login": me, "state": "landed", "text": title, "name": title, "reap": "",
                     "issue": "", "depth": 0, "detail": "", "group": "folded", "sec": "gone", "sym": "done",
                     "lost": False, "lost_secs": None, "ask": "", "tags": [], "repo": "",
                     "word": say("view_ended_gone"), "right": say("view_ago_fmt", dur(now - rec["closed"]["ts"])),
                     "task": o.get("task") or "",
                     "foot": " · ".join(x for x in (title, o.get("task") or "", say("view_ended_gone")) if x)})
        row_cols(gone[-1], o.get("task") or "", "", title, title)
        id_apply(gone[-1], fid, known, live=False)
        gone[-1]["activity_at"] = 0
        ages["id:" + fid] = now - rec["closed"]["ts"]
    repo_fill([e for e in gone if e.get("ledger")], repos)
    gone.sort(key=lambda e: ages.get(e["target"], 0))
    if held != held0:
        names_save(fleet, held)
    # Native agents own internal orchestration; the list never reads children.
    ended = [e for e in groups["queue"] if e.get("ended")]
    # S9: two live windows on one conversation — both to 等你
    id_conflicts([e for g in GROUPS for e in groups[g]] + shut)
    for e in [e for e in shut if e.get("conflict")]:
        shut.remove(e)
        e.pop("sec", None)
        e.pop("shut", None)
        e["group"] = "ask"
        groups["ask"].append(e)
    for g in GROUPS:
        if g not in ("ask", "pin"):
            moved = [e for e in groups[g] if e.get("conflict")]
            groups[g] = [e for e in groups[g] if not e.get("conflict")]
            for e in moved:
                e["depth"] = 0
            for e in moved:
                e.pop("fold", None)
            groups["ask"] += moved
    # A4G2: the hub's one list, when fresh — the same entries, groups and order
    # the console draws
    board = board_read(now) if fleet else None
    if board:
        groups, gone = board_apply(board, groups, shut, gone, here, me)
        shut, older = [], int(board.get("gone_more") or 0)
        ended = [e for e in groups["queue"] if e.get("ended")]
    id_display(dict(groups, shut=shut))
    multi = len(set(repos)) >= 2
    out = []
    for g in GROUPS:
        if not groups[g]:
            continue
        out.append({"kind": "hdr", "group": g, "text": say("view_grp_" + g + "_fmt", len(groups[g]))})
        for e in groups[g]:
            if multi and e["repo"]:
                e["tags"].append(e["repo"])
            out.append(e)
            if e["ask"]:
                out.append({"kind": "ask", "of": e["target"], "text": e["ask"], "depth": e["depth"]})
        many = [e for e in ended if not e.get("lost")] if g == "queue" else []
        if many:
            # the producer's 已结束 rows still hold a window (each costs memory): ↵
            # folds them all now through dash-reap.sh --yes, its own gate each — a
            # dirty worktree is kept (only the window goes), a live one is skipped
            out.append({"kind": "cmd", "cmd": "reapall", "act": "reapall", "n": len(many),
                        "row": {"targets": [("wid:" if e["far"] else "") + e["target"] for e in many]},
                        "text": say("view_cmd_reapall_fmt", len(many))})
    # 已收起 (a record only; ↵ on a row resumes its conversation), folded until
    # opened (issue #3731)
    gone = shut + gone
    if gone or older:
        out.append({"kind": "sec", "sec": "gone", "text": say("view_sec_gone_fmt", len(gone)), "n": len(gone),
                    "older": older})
        for e in gone:
            if multi and e["repo"]:
                e["tags"].append(e["repo"])
            out.append(e)
        if older:
            out.append({"kind": "cmd", "cmd": "history", "act": "history", "sec": "gone", "n": older, "row": {},
                        "text": say("view_cmd_older_fmt", older)})
    task_cache_kick()
    id_cache_kick()
    for e in out:
        if e.get("kind") == "sess":
            e["list_scope"] = fleet
    link_overlay(out, here, me, now)
    return out


def link_overlay(out, here, me, now=None):
    """Task FQAR: a row the hub shows alive on another machine (or another login
    here) whose link from this machine is not up cannot be entered — its working
    state is not what ↵ gives. fleet_view_link.overlay marks it (`unreach`, the
    seconds the link has been down), off peerlink/state.json; a row of this
    machine and login is never touched. No keeper state ⇒ nothing changes."""
    try:
        fleet_view_link.overlay(out, fleet_view_link.link_state(conf_dir(), now), here, me, now)
    except Exception:  # noqa: BLE001 — a broken state file never costs the list
        pass
    return out


# The one session list (claude-fleet A4G2): the hub builds it once — rows,
# groups, order, count — inside every fleet_sessions answer (`board`), which
# fleet-hub-sessions.sh keeps as global/hubsess.body; the console's 会话 draws
# the same one. While it is fresh (hub_ok within FLEET_HUB_SESSIONS_STALE) the
# list takes its entries, groups, order and words from it: a window here only
# lends its row (state, actions), a row with no window is drawn from the board
# (a record not started yet: no actions). Stale or absent ⇒ the list as before.
_BOARD = {}


def board_read(now=None):
    """The hub's list off global/hubsess.body, or None (no hub, an older hub, stale)."""
    if os.environ.get("FLEET_VIEW_BOARD", "1") == "0" or hub_stale(now) or hub_age(now) is None:
        return None
    path = dash_global() / "hubsess.body"
    try:
        st = path.stat()
    except OSError:
        return None
    sig = (st.st_mtime_ns, st.st_size)
    if _BOARD.get("sig") != sig:
        try:
            b = json.loads(path.read_text(encoding="utf-8")).get("board")
        except (OSError, ValueError, AttributeError):
            b = None
        _BOARD.update(sig=sig, board=b if isinstance(b, dict) and isinstance(b.get("rows"), list) else None)
    return _BOARD.get("board")


def board_words(r):
    w = r.get("words") or ["", ""]
    if "lang" not in _BOARD:
        _BOARD["lang"] = ui_lang()
    return (w[1] if _BOARD["lang"] == "en" and len(w) > 1 else w[0]) or r.get("tag", "")


def board_why(r):
    """The hub's 「为什么还没收」 line for the row (E101, BoardRow.why), in the
    panel's language — the console's words, one source; "" when none."""
    w = r.get("why")
    if not isinstance(w, list) or len(w) != 2:
        return ""
    if "lang" not in _BOARD:
        _BOARD["lang"] = ui_lang()
    return str(w[1] if _BOARD["lang"] == "en" else w[0])


BOARD_SYM = {"asking": "needs", "waiting_you": "needs", "failed": "fail", "refused": "fail", "working": "work",
             "looping": "work", "retained_completed": "done", "completed": "done", "turn_done": "done", "ended": "done", "exited": "exited",
             "parked": "needs", "stopped": "fail"}


def cold_here(fid):
    """A cold park of this login (session-gate/<fid>/cold.json): no window, the
    session open — its row reopens it here, never a far switch."""
    if not re.fullmatch(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", fid or ""):
        return False
    conf = os.environ.get("FLEET_CONF_DIR") or os.path.join(
        os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config"), "claude-fleet")
    return os.path.isfile(os.path.join(os.environ.get("FLEET_GATE_DIR") or os.path.join(conf, "session-gate"),
                                       fid, "cold.json"))


def cold_row(e, fid):
    """A board row of a cold park: a parked session here, opened by its ID."""
    e.update(target="cold:" + fid, far=False, record_only=False, cold=True, open=True,
             state="parked", sym=BOARD_SYM["parked"])


def board_apply(board, groups, shut, gone, here, me):
    """Re-lay the list on the hub's one list: (groups, gone) in its order. A row
    is matched to an entry by its session's ID (fid), else its worker_id (another
    machine's target); a window here the hub has not heard of yet stays at the
    end of its group (the next round lists it); a closed row only this machine
    remembers is left out — the hub's 已收起 is the list's."""
    items = [e for g in GROUPS for e in groups[g]] + shut + gone
    by_fid, by_wid = {}, {}
    for e in items:
        if e.get("fid"):
            by_fid.setdefault(e["fid"], e)
        if e.get("far") and e.get("target"):
            by_wid.setdefault(e["target"], e)
    used = set()
    out = {g: [] for g in GROUPS}
    out_gone = []
    for source_order, r in enumerate(board.get("rows") or []):
        g = r.get("group") or "queue"
        if g == "gone" and probe_title(r.get("title") or ""):
            continue   # BCYB: 已收起 lists no probe — the hub's closed rows either
        e = by_fid.get(r.get("id") or "") or by_wid.get(r.get("worker_id") or "")
        if e is not None and e.get('fid') and e['fid'] != r.get('id'):
            e = None  # a recycled key belongs to a different conversation
        if e is not None and id(e) in used:
            e = None
        if e is None:
            title = r.get("title") or ""
            e = {"kind": "sess", "target": "id:" + r["id"], "far": True, "record_only": True, "ledger": True,
                 "machine": r.get("machine") or "", "login": r.get("login") or "", "open": True,
                 "state": r.get("state") or r.get("tag") or "", "text": title, "name": title, "reap": "",
                 "issue": "", "depth": 0, "detail": "", "sym": BOARD_SYM.get(r.get("tag"), "idle"),
                 "lost": bool(r.get("lost")), "lost_secs": None, "ask": "", "tags": [],
                 "repo": (r.get("repo") or "").rpartition("/")[2], "today": "", "task": r.get("task") or "",
                 "code": r.get("code") or "", "id": (r.get("code") or "")[:4], "fid": r.get("id")}
            if g == "gone":
                e["gone"] = True
                # this machine's and login's own closed ID: 恢复 reopens it here
                e["home"] = (r.get("machine") or here) == here and (r.get("login") or me) == me
            elif ((r.get("machine") or here) == here and (r.get("login") or me) == me
                    and cold_here(r.get("id") or "")):
                cold_row(e, r["id"])
        else:
            used.add(id(e))
            if r.get("title"):
                e["text"] = r["title"]
            if g != "gone" and e.get("gone"):
                # a closed session here, its record still open on the hub: the
                # record's row (counted, nothing to act on — it is not running)
                e.pop("gone", None)
                e.update(record_only=True, ledger=True, open=True, far=True, target="id:" + r["id"])
                if cold_here(r.get("id") or ""):
                    cold_row(e, r["id"])
        e["board"] = r.get("id")
        e["archived"] = bool(r.get("archived"))
        held = _ARCHIVE_HOLD.get(r["id"])
        if held and held[1] > time.monotonic() and held[0] != e["archived"]:
            e["archived"] = held[0]
        elif held:
            _ARCHIVE_HOLD.pop(r["id"], None)
        e["worker_id"] = r.get("worker_id") or ""
        e['home'] = (r.get('machine') or here) == here and (r.get('login') or me) == me
        # an ended session the hub lifted out of 已收起 into the group of the
        # sessions it opened that still work (task PV5W): listed there, closed all
        # the same — closed_row lets 恢复 reach it
        e["ended_opener"] = bool(r.get("ended_opener")) and g != "gone"
        e['recoverable'] = bool(g != 'gone' and (r.get('state') == 'parked'
                                               or (e.get('record_only') and r.get('worker_id')
                                                   and r.get('tag') not in ('queued', 'starting'))
                                               or r.get('tag') in ('not_seen', 'parked', 'session_parked')))
        if g != 'gone' and not (e.get('target') or '').startswith('@') and e['worker_id'] and '/' in e['worker_id'] and r.get('id'):
            # Inventory keys are readable aliases; every entry action pins the ID.
            e['target'] = e['worker_id'].split('/', 1)[0] + '/' + r['id']
            e['worker_id'] = e['target']
            e.update(record_only=False, ledger=False)
            if e.get('cold'):
                e['target'] = 'cold:' + r['id']
        # the identity worker_id a closed ID reopens under on its own machine (the
        # hub's history.resume_id: <its fleet UUID>/<fid>) — far 恢复's address
        h = r.get("history") if isinstance(r.get("history"), dict) else {}
        e["resume_id"] = h.get("resume_id") or ""
        e["task"] = r.get("task") or e.get("task") or ""
        e["cancel_request"] = r.get("cancel_request") or ""
        e["generation"] = r.get("generation")
        e["execution_endpoint"] = r.get("execution_endpoint") or e.get("execution_endpoint") or ""
        # Either source losing observation is enough to withhold a live glyph.
        e["lost"] = bool(e.get("lost") or r.get("lost"))
        e["source_order"] = source_order
        # The old board's queued tag also covers reserved, undispatched tasks.
        # Only starting proves an accepted start; never infer it from no session.
        e["pending_start"] = bool(r["pending_start"]) if "pending_start" in r else r.get("tag") == "starting"
        e["pending_start_explicit"] = r.get("pending_start") is True
        e["start_retry"] = r.get("start_retry") is True
        e["start_failure"] = r.get("start_failure") or ""
        if "running" in r:
            e["running"] = r["running"] is True
        if "active" in r:
            e["active"] = r["active"] is True
        if "loop" in r:
            e["loop"] = r["loop"] is True
        if "native_wait" in r:
            e["native_wait"] = r["native_wait"]
        e["needs_input"] = (r.get("state") or e.get("state")) in ("needs", "blocked")
        e["task"] = r.get("task") or e.get("task") or ""
        e["task_id"] = r.get("task_id") or ""
        e["task_code"] = (r.get("code") or "") if r.get("task") else ""
        if "agent_basis" in r or "agent_words" in r:
            e["agent"] = r.get("agent") or ""
            e["agent_basis"] = r.get("agent_basis") or ""
            e["agent_words"] = r.get("agent_words")
        e["activity_at"] = max(r.get("activity_at") or 0, e.get("activity_at") or 0)
        e["source"] = r.get("source") if r.get("source") in SOURCES else ""
        # the session tree (hub board rows; every field optional — an older hub
        # sends none and the list is flat): the row it nests under, who opened it
        e["tree_parent"] = r.get("parent") or ""
        for k in ("from", "from_title"):
            if r.get(k):
                e[k] = r[k]
        if "from_ended" in r:
            e["from_ended"] = r["from_ended"] is True
        if isinstance(r.get("tree_at"), (int, float)):
            e["tree_at"] = int(r["tree_at"])
        e["schedule_id"] = r.get("schedule_id") or ""
        e["list_preferences"] = board.get("session_list")
        e["attention_error"] = r.get("why_tone") == "red" or r.get("tag") in ("failed", "refused")
        e["board_context"] = board_words({"words": r.get("context") or ["", ""]})
        # 会话合一 (task PQ41): where the session was opened — web / terminal
        e["origin"] = r.get("origin") or ""
        at = r.get("at") or r.get("activity_at")   # no `at` (0 / missing): its activity
        if not e.get("act") and isinstance(at, (int, float)) and at:
            e["act"] = int(at)                  # the hub's last word for it (Q1A8: the landing's pick)
        e["word"] = board_words(r)
        if r.get("state"):
            e["state"] = r["state"]
        if r.get("tag"):
            e["sym"] = BOARD_SYM.get(r["tag"], "idle")
        e["tag"] = r.get("tag") or ""
        e["depth"] = int(r.get("depth") or 0)
        e["foot"] = " · ".join(x for x in (e.get("text") or "", e["word"], " · ".join(
            x for x in (e.get("machine") or here, e.get("login") or me) if x)) if x)
        why = board_why(r)
        if why:
            e["why"] = why
        else:
            e.pop("why", None)
        if g == "gone":
            e.update(group="folded", sec="gone")
            out_gone.append(e)
        else:
            e.pop("sec", None)
            e.pop("shut", None)
            e["group"] = g if g in out else "queue"
            out[e["group"]].append(e)
    for g in GROUPS:
        for e in groups[g]:
            if id(e) not in used and not e.get("far"):
                e["unboarded"] = True
                out[g].append(e)
    return out, out_gone


def counted_rows(items):
    """The rows the count counts, one per (far, target): a session up — never one
    put away, and never an exited agent's window folded into 已收起 (sec gone,
    A4G2: the hub's list counts the same)."""
    return {(bool(e.get("far")), e.get("target")): e for e in items
            if e.get("kind") == "sess" and e.get("target") and not e.get("gone") and e.get("open", True)
            and e.get("sec") != "gone"}


ACTIVE_STATES = ("working", "looping", "needs", "blocked", "idle", "done", "landed")


def active_row(e):
    """Its agent is running now (AWVX): the hub's BoardRow.active, else read off
    the row — a parked, exited or starting session, or a record with no session,
    is listed but not active."""
    if "active" in e:
        return bool(e["active"])
    return not e.get("record_only") and e.get("state") in ACTIVE_STATES


def session_count(items, query="", remote_unknown=False):
    """The number the list shows: its ACTIVE sessions (AWVX) — the rows it
    lists, less the parked and the session-less, which cost nothing. A lost row
    adds 「+?」 — unless it is archived: the person put it away, so its machine's
    silence is no news (a session archived on an offline machine never counted)."""
    rows = counted_rows(items)
    known = [e for e in rows.values() if not e.get("lost") and active_row(e)]
    unknown = remote_unknown or any(e.get("lost") and not (e.get("archived") or e.get("sec") == "archived")
                                    for e in rows.values())
    total = str(len(known)) + ("+?" if unknown else "")
    if query.strip():
        matched = str(sum(matches(e, query) for e in known))
        if unknown:
            matched += "+?"
        total = matched + "/" + total
    return say("view_count_fmt", total)


def banner(items, now=None):
    """The red line on top of the popup (issue #3184, EPIC #3178 C6): hub_ok older
    than FLEET_HUB_SESSIONS_STALE and another machine's rows on the list ⇒ 「<机器们>
    的会话 N 分钟没更新（连不上入口）· 正在重连」 — the list's own refresh calls
    hub_fresh's --ensure meanwhile; with no such row 「入口 N 分钟没响应」 alone (a
    row's PR is read off the hub, issue #4902). Nothing else is judged here: the
    hub fresh, or no hub_ok at all ⇒ no line."""
    age = hub_age(now)
    if age is None or age <= hub_lost_after():
        return ""
    names = []
    for e in items:
        if e["kind"] == "sess" and e.get("lost") and e.get("machine") and e["machine"] not in names:
            names.append(e["machine"])
    if not names:
        # no other machine's row to name (issue #4902): the hub is still what the
        # rows' PR is read off — say how long it has not answered, never a spinner
        return say("view_hub_down_banner_fmt", max(1, int(age) // 60))
    return say("view_stale_banner_fmt", "、".join(names), max(1, int(age) // 60))


def lost_msg(e):
    """↵ on a lost row: nothing to go to — say so instead of trying (None = go)."""
    if e.get("kind") == "sess" and e.get("lost"):
        return say("view_lost_go_fmt", e.get("machine") or "?")
    return None


class Refresh:
    """The open popup's list, read again every FLEET_VIEW_REFRESH (2 s) off the
    screen's thread (entries() runs the producer and hub_fresh, up to seconds when
    the hub is silent): `poll()` hands back a new list once one is read, else None.
    first: seconds to the first read (default `every`) — 0 when the popup drew its
    first frame from the cache and the hub check is still owed (issue #3311)."""

    def __init__(self, vid, every=None, first=None):
        self.vid, self.every = vid, fenv("FLEET_VIEW_REFRESH", 2) if every is None else every
        self.due = time.monotonic() + (self.every if first is None else first)
        self.res, self.busy = None, False
        # what age_mark reads (task EQBE): how long the last read took, whether it
        # failed, and since when the running one is busy — a read that is merely
        # on its way is not 「刷新中…」, only one that is late
        self.took, self.failed, self.since = 0.0, False, 0.0
        self.lock = threading.Lock()

    def _run(self):
        t0 = time.monotonic()
        try:
            res = entries(self.vid)
        except Exception:
            res = None
        with self.lock:
            self.res, self.busy = res, False
            self.took, self.failed = time.monotonic() - t0, res is None
            self.due = time.monotonic() + self.every

    def poll(self):
        with self.lock:
            res, self.res = self.res, None
            start = self.every > 0 and not self.busy and time.monotonic() >= self.due
            if start:
                self.busy, self.since = True, time.monotonic()
        if start:
            threading.Thread(target=self._run, daemon=True).start()
        return res

    def late(self, secs=None):
        """A read running longer than FLEET_VIEW_REFRESH_LATE_SECS (2 s)."""
        secs = fenv("FLEET_VIEW_REFRESH_LATE_SECS", 2) if secs is None else secs
        with self.lock:
            return self.busy and time.monotonic() - self.since > secs

    def wait_ms(self):
        return max(50, int((self.due - time.monotonic()) * 1000)) if self.every > 0 else 1000


# --- the filter: every word must hit, best first (the old ⌘P's scoring, #3179) ---------

def word_start(text, i):
    if i == 0:
        return True
    a, b = text[i - 1], text[i]
    return (not a.isalnum()) or (a.islower() and b.isupper())


def fuzzy(token, text):
    """(score, positions) of the letters of `token` in order in `text`, or None.
    Greedy, preferring a word start for each letter when one is ahead."""
    low, pos, at, score, last = text.lower(), [], 0, 0, -2
    for ch in token:
        i = low.find(ch, at)
        if i < 0:
            return None
        j = i
        while j >= 0 and not word_start(text, j) and j != last + 1:
            j = low.find(ch, j + 1)
        if j >= 0:
            i = j
        score += 10 if word_start(text, i) else 0
        score += 8 if i == last + 1 else -min(i - at, 10) * 0.2
        pos.append(i)
        last, at = i, i + 1
    return score, pos


def row_issues(e):
    """The row's linked issue numbers: its own, and its ID's (EPIC T497 C3 — the
    ledger's issues and every #N in the words it was dispatched with)."""
    issue = (e.get("issue") or "").lstrip("#")
    out = [issue] if issue.isdigit() else []
    return out + [n for n in e.get("issues") or () if n not in out]


def issue_hit(token, e):
    """The linked issue a word that is a number or `#number` names exactly (plan B,
    T493: an issue is never drawn on the row, but it is searched), or ''."""
    if re.fullmatch(r"#?\d+", token) is None:
        return ""
    n = token.lstrip("#")
    return n if n in row_issues(e) else ""


def id_code_hit(token, e):
    """A word written as the row's ID code (C11): `k3f9`, `#K3F9`, I/L/O read as 1/1/0,
    a prefix of the row's code; the old `t-hfkc7` for one version. A number never is.
    2 places are enough (EPIC T644 C4: the code a row shows); `visible` keeps a
    finished row's code hit only while no unfinished row has one (convention 4)."""
    fi = fleet_id_mod()
    fid = e.get("fid") or ""
    if fi is None or not fi.is_fid(fid):
        return False
    p = fi.parse_code(token, fi.DISPLAY_MIN)
    if p is None:
        return False
    return (fi.legacy_encode(fid) if p[1] else fi.encode(fid)).startswith(p[0])


CODE_HIT = 2100


def score_token(token, e):
    """The row's title (substring, a word start better) > its window name or ID >
    its linked issue (a whole number, exactly) > the title's letters in order. Only
    those (issue #3327): a machine's, a login's or a repo's name never hits —
    typing `mac-a` lights no row, the ⚡ row takes it."""
    name = e.get("text") or ""
    i = name.lower().find(token)
    if i >= 0:
        return 3000 - i + (200 if word_start(name, i) else 0)
    if id_code_hit(token, e):
        return CODE_HIT
    # a code is a PREFIX (id_code_hit above), never a substring, and the full ID
    # only for a word long enough to mean it: 2 typed places (C4) would light every
    # row whose code or hex happens to hold them
    fid = e.get("fid") or ""
    hay = " ".join(str(x) for x in [e.get("name"), "" if fid else e.get("id"), fid if len(token) >= 8 else ""]
                   + list(e.get("aliases") or ()) if x).lower()
    i = hay.find(token)
    if i >= 0:
        return 2000 - i
    if issue_hit(token, e):
        return 1500
    hit = fuzzy(token, name)
    return 1000 + hit[0] if hit else None


def match_why(e, query):
    """The bottom line under a search: why the lit row is listed — said only when
    its linked issue is what matched (a name hit explains itself)."""
    words = query.lower().split()
    name = (e.get("text") or "").lower()
    for w in words:
        n = issue_hit(w, e)
        if n and w not in name:
            return say("view_match_issue_fmt", "#" + n)
    return ""


def activity_time(e, derived=True):
    """Completed native turns only; terminal output and lifecycle dates never count."""
    keys = ("last_active_at", "tree_at", "activity_at") if derived else ("tree_at", "activity_at")
    return max(int(e.get(k) or 0) for k in keys)


def activity_label(at, now=None, detail=False):
    """Compact five-cell time, or an elapsed phrase for the selected-row detail."""
    if not at:
        return "—" if not detail else ""
    now = time.time() if now is None else now
    age = max(0, int(now - at))
    if age < 60:
        return say("view_activity_now")
    if detail:
        unit, n = ("minutes", age // 60) if age < 3600 else ("hours", age // 3600) if age < 86400 else ("days", age // 86400)
        return say("view_activity_ago_" + unit, n)
    if age < 3600:
        return say("view_activity_minutes", age // 60)
    if age < 86400:
        return say("view_activity_hours", age // 3600)
    days = (date.fromtimestamp(now) - date.fromtimestamp(at)).days
    if days == 1:
        return say("view_activity_yesterday")
    if days < 7:
        return say("view_activity_weekday_" + str(time.localtime(at).tm_wday))
    return time.strftime("%m-%d", time.localtime(at))


def note_of(e):
    """The lit session's bottom line (plan B): what its row no longer carries — lost,
    a broken configuration (red: a person has to act), k/N, the PR's step, the
    repo when 2+ — and, first, why the hub says it is still open (E101: the
    console card's 「为什么还没收」 line, one source). (text, red)."""
    tags = [t for t in (e.get("tags") or []) if t and t != e.get("repo")]
    red = any(say("view_tag_cfg_broken") in t for t in tags)
    unreach = e.get("unreach")
    if unreach is not None:
        # FQAR: the link is down — say that instead of the working state
        words = fleet_view_link.unreach_words(unreach, ui_lang() == "en")
        word = e.get("word") if task_status(e) == "needs" else ""
    else:
        words, word = "", e.get("word")
    activity = activity_label(activity_time(e), detail=True)
    facts = [say("view_last_activity_fmt", activity) if activity else "",
             ("Execution status unknown" if ui_lang() == "en" else "运行情况未知") if e.get("lost") else "",
             words, e.get("board_context"), word, e.get("ask"),
             task_status_word("loop") if e.get("loop") else "",
             agent_word(e) if e.get("agent_basis") == "planned" else "", e.get("why"),
             say("view_from_ended_fmt", e["from_title"]) if e.get("from_ended") and e.get("from_title")
             and not e.get("tree_opener") else ""]
    return " · ".join([x for x in facts if x] + tags), red


def score(query, e):
    """The row's score, or None when one word of `query` does not hit it."""
    total = 0
    for token in query.lower().split():
        s = score_token(token, e)
        if s is None:
            return None
        total += s
    return total


def matches(e, query):
    return not query.split() or score(query, e) is not None


def pickable(e):
    return e["kind"] in ("sess", "sec", "cmd")


# In-process ordering survives producer/board state-group changes while this
# panel is open. It is scoped by fleet and does not use heartbeat timestamps.
_TASK_ORDER = {}
TASK_GLYPHS = {"needs": "!", "pending": "◷", "work": "↻", "loop": "⟳", "quiet": " "}
TASK_GLYPHS_ASCII = {"needs": "!", "pending": ":", "work": ">", "loop": "~", "quiet": " "}


def recurring_plan(value, now=None):
    """Reuse the native mark reader; a one-shot wakeup is never a Loop."""
    from fleet_loop_mark import parse, prune
    plan = prune(parse(value), time.time() if now is None else now)
    return bool(plan.get("cron"))


def task_status(e):
    """One status slot, from observed facts; unknown/lost stays dim, not idle."""
    if e.get("lost"):
        return "quiet"
    state = e.get("state")
    if state in ("needs", "blocked"):
        return "needs"
    if e.get("unreach") is not None:
        return "quiet"     # FQAR: not enterable from here — no working glyph
    if e.get("pending_start"):
        return "pending"
    running = e.get("running") if "running" in e else (
        state == "working" or
        state == "looping" and bool(set((e.get("native_wait") or "").split(",")) & {"bg", "tool"}))
    if running:
        return "work"
    if e.get("loop"):
        return "loop"
    return "quiet"


def task_status_word(status):
    words = {"needs": ("需要我回答", "Needs your answer"), "pending": ("待启动", "Pending start"),
             "work": ("运行中", "Running"), "loop": ("Loop 已开启", "Loop enabled")}
    return words.get(status, ("", ""))[ui_lang() == "en"]


def task_list(items):
    """PIN / ordinary tasks / older conversations. Ignore legacy tree/group UI.

    Existing history membership is preserved except where an active observation
    requires visibility. An exited window alone is not evidence of old history.
    """
    rows = [dict(e, depth=0) for e in items if e.get("kind") == "sess"]
    scope = next((e.get("list_scope") for e in rows if e.get("list_scope")), None)
    if scope:
        prior = _TASK_ORDER.get(scope, [])
        identities = {e["target"] for e in rows}
        fresh = sorted((e for e in rows if e["target"] not in prior), key=lambda e: e.get("source_order", 10**9))
        order = [e["target"] for e in fresh] + [t for t in prior if t in identities]
        _TASK_ORDER[scope] = order
        ranks = {t: i for i, t in enumerate(order)}
        rows.sort(key=lambda e: ranks[e["target"]])
    pin, regular, history = [], [], []
    for e in rows:
        for k in ("epic", "epic_mark", "fold", "tree", "expanded"):
            e.pop(k, None)
        historical = e.get("sec") == "gone" and not e.get("shut")
        active = task_status(e) != "quiet" or e.get("lost") or e.get("scheduled")
        if e.get("group") == "pin":
            e.pop("sec", None)
            pin.append(e)
        elif historical and not active:
            history.append(e)
        else:
            e.pop("sec", None)
            regular.append(e)
    # Never use window output or inventory freshness as conversation recency.
    # Old nodes without activity keep their source order.
    recent = lambda e: (-int(e.get("activity_at") or 0), e.get("fid") or e["target"])
    if any(e.get("activity_at") for e in pin + regular + history):
        pin.sort(key=recent)
        regular.sort(key=recent)
        history.sort(key=recent)
    result = pin + regular     # no PIN heading: a pinned row says ⇡ itself (row_segs)
    older = [e for e in items if e.get("kind") == "cmd" and e.get("cmd") == "history"]
    if history or older:
        result.append({"kind": "sec", "sec": "gone", "text": "More sessions" if ui_lang() == "en" else "更多会话",
                       "n": len(history), "older": sum(e.get("n", 0) for e in older)})
        result += history + older
    return result


def list_preferences(value=None):
    value = value if isinstance(value, dict) else {}
    return {"max_visible": value.get("max_visible") if type(value.get("max_visible")) is int and value["max_visible"] in (5, 10, 15) else 10,
            "idle_hours": value.get("idle_hours") if type(value.get("idle_hours")) is int and value["idle_hours"] in (0, 12, 24, 72) else 24,
            # tree: a session's own children nest under it; flat: each its own row
            "layout": "flat" if value.get("layout") == "flat" else "tree"}


SOURCES = ("agent", "schedule", "api")
# the sources that are a folded section of their own: a session's spawn / task
# tool ("agent") is not one — its rows nest under the session that opened them
SECTION_SOURCES = ("schedule", "api")


def source_label(k):
    """A source group's heading (task DDBQ) — the web's words, session-list.ts sourceLabel."""
    en = ui_lang() == "en"
    return {"agent": "From sessions" if en else "会话派出的", "schedule": "Scheduled" if en else "定时任务",
            "api": "Via API" if en else "API 派发"}[k]


SCHEDULE_DAY_RE = re.compile(r"(?:[\s_-]+\d{4}-\d{2}-\d{2}|\s+\d{2}-\d{2})(?:(?:\s+#|-)\d+|\(-?\d+\))?$")


def schedule_label(title):
    """A schedule run's title without its day (X24T) — session-list.ts scheduleLabel."""
    return SCHEDULE_DAY_RE.sub("", title or "").strip() or (title or "")


def schedule_runs(group, keep=(), lift=None):
    """One schedule, one line (X24T) — session-list.ts scheduleRuns: the runs of
    a newest-first group under their schedule (the hub's schedule_id, else the
    title without its day), each [key, label, shown, older]; shown = the newest
    run, any run working or asking the person, and the rows in `keep`. `lift`
    (row ⇒ bool) widens «working or asking» to a row's whole session tree."""
    out = {}
    for e in group:
        label = schedule_label(e.get("text") or e.get("name") or "")
        key = e.get("schedule_id") or "title:" + label
        g = out.setdefault(key, [key, label, [], []])
        up = lift(e) if lift else (needs_attention(e) or task_status(e) in ("work", "pending") or e["target"] in keep)
        (g[2] if not g[2] or up else g[3]).append(e)
    return list(out.values())


# --- 定时任务: one row per schedule, its runs under it (the session tree's fold) ---------
# a run's board tag once it is over: its result (✓ / ✗) on its schedule's row
SCHED_DONE_TAGS = ("completed", "retained_completed", "ended")
SCHED_BAD_TAGS = ("failed", "cancelled", "ended_no_result", "refused", "stopped")


def sched_key(e):
    """A run's schedule: the hub's schedule_id, else its title without the day."""
    return e.get("schedule_id") or "title:" + schedule_label(e.get("text") or e.get("name") or "")


def sched_result(e):
    """An ended run's result — "ok" / "bad" — or "" while it is not over."""
    if task_status(e) != "quiet" and not e.get("lost"):
        return ""
    tag = e.get("tag") or ""
    if tag in SCHED_BAD_TAGS:
        return "bad"
    if tag in SCHED_DONE_TAGS:
        return "ok"
    if tag or not (e.get("gone") or e.get("ended")):
        return ""
    return "bad" if e.get("sym") in ("fail", "exited") or e.get("state") == "failed" else "ok"


def sched_when(ts, now=None):
    """HH:MM today, MM-DD before."""
    now = time.time() if now is None else now
    t = time.localtime(ts)
    return time.strftime("%H:%M" if t[:3] == time.localtime(now)[:3] else "%m-%d", t)


def sched_parent(key, name, runs, now=None):
    """The schedule's own row (synthetic): its name, its runs under it (newest
    first, shut by default — tree-open's `sched:<key>`), the most urgent run's
    status in its slot and the last ended run's ✓ / ✗ and time after its title."""
    st = {task_status(r) for r in runs}
    urgent = next((s for s in ("needs", "work", "loop", "pending") if s in st), "")
    last = next((r for r in runs if sched_result(r)), None)
    tail = ""
    if last is not None:
        at = last.get("act") or last.get("activity_at") or 0
        tail = ("✓" if sched_result(last) == "ok" else "✗") + (" " + sched_when(at, now) if at else "")
    return {"kind": "sess", "target": "sched:" + key, "board": "sched:" + key, "sched_parent": True,
            "sched_newest": runs[0]["target"], "text": name, "name": name, "group": "queue", "state": "",
            "source": "schedule", "agent": "", "repo": runs[0].get("repo") or "", "tags": [], "depth": 0,
            "activity_at": max(activity_time(r) for r in runs), "dup_status": urgent,
            "sched_tail": tail, "id": "", "foot": name}


def sched_run(items, e):
    """A schedule's own row stands for its newest run (↵, Tab); any other row is itself."""
    if not e.get("sched_parent"):
        return e
    return next((x for x in items if x.get("kind") == "sess" and x.get("target") == e.get("sched_newest")), e)


def needs_attention(e):
    return task_status(e) == "needs" or (not e.get("lost") and not e.get("gone") and
           (e.get("state") == "failed" or e.get("attention_error")))


# --- the session tree: a row opened by another session sits under it ------------------
# The hub's board row says `parent` (the row it nests under — never a live child
# under an ended parent), `from` / `from_title` / `from_ended` (who opened it) and
# `tree_at` (the newest activity in its subtree); without them, a window here says
# @from_fid and the same rule is applied to the rows of this list. Drawn inside
# the title column: a tree prefix (├ └ │), a two-cell twisty slot (▾ ▸ or blank),
# the title — at most two levels, a deeper one drawn at the second.
TREE_GLYPHS = {"open": "▾", "shut": "▸", "mid": "├ ", "end": "└ ", "bar": "│ "}
TREE_GLYPHS_ASCII = {"open": "v", "shut": ">", "mid": "|-", "end": "`-", "bar": "| "}


def tree_glyphs():
    return TREE_GLYPHS_ASCII if os.environ.get("FLEET_GLYPHS") == "ascii" else TREE_GLYPHS


def tree_key(e):
    """A row's node name in the tree: its board row ID (= its session's fid)."""
    return e.get("board") or e.get("fid") or e.get("target") or ""


def tree_over(e):
    """A row whose session is over: a live child is never nested under it."""
    return bool(e.get("gone") or e.get("ended") or e.get("archived"))


def tree_link(rows):
    """{id(row): [child rows]} and the roots, in `rows`' order. A pinned row
    under an unpinned parent stays a root (in PIN); a cycle is cut."""
    by, by_fid = {}, {}
    for e in rows:
        by.setdefault(tree_key(e), e)
        if e.get("fid"):
            by_fid.setdefault(e["fid"], e)
    up = {}
    for e in rows:
        p = by.get(e.get("tree_parent") or "") if e.get("tree_parent") else None
        if p is None and not e.get("tree_parent") and e.get("from"):
            # no hub word: the opener among this list's rows (@from_fid)
            o = by_fid.get(e["from"]) or by.get(e["from"])
            if o is not None and o is not e:
                if tree_over(o):
                    if not e.get("from_title"):
                        e["from_title"] = o.get("text") or o.get("name") or ""
                    e.setdefault("from_ended", True)
                else:
                    p = o
        if p is None or p is e or (e.get("group") == "pin" and p.get("group") != "pin"):
            continue
        up[id(e)] = p
    for e in rows:
        seen, x = {id(e)}, up.get(id(e))
        while x is not None:
            if id(x) in seen:
                up.pop(id(e), None)
                break
            seen.add(id(x))
            x = up.get(id(x))
    kids = {}
    for e in rows:
        if id(e) in up:
            kids.setdefault(id(up[id(e)]), []).append(e)
    return kids, [e for e in rows if id(e) not in up]


def tree_times(rows, kids):
    """{id(row): its subtree's newest activity} — the hub's tree_at, else the
    row's own and its descendants'; and each kid list sorted newest first (only
    when any activity is known — an older node keeps its source order)."""
    at = {}

    def walk(e):
        if id(e) not in at:
            at[id(e)] = max([activity_time(e, derived=False)] +
                            [walk(k) for k in kids.get(id(e), [])])
        return at[id(e)]
    for e in rows:
        e["last_active_at"] = walk(e)
    for lst in kids.values():
        if any(at[id(k)] for k in lst):
            lst.sort(key=lambda k: (-at[id(k)], k.get("fid") or k["target"]))
    return at


def tree_desc(e, kids):
    """Every row under `e`, preorder."""
    out, todo = [], list(reversed(kids.get(id(e), [])))
    while todo:
        x = todo.pop()
        out.append(x)
        todo.extend(reversed(kids.get(id(x), [])))
    return out


def row_status(e):
    """The status a row is drawn with: a merged row (duplicates folded into one,
    tree_dedupe) wears its group's most urgent, else its own task_status."""
    return e.get("dup_status") or task_status(e)


def row_tone(rows):
    """What a folded thing hides, as one colour: "ask" (a row asks the person) >
    "work" (a row runs or loops) > "" (dim) — a shut ▸, its (N), a heading's ▸."""
    st = {row_status(x) for x in rows}
    return "ask" if "needs" in st else "work" if st & {"work", "loop"} else ""


def tone_style(tone, col=True):
    return ("c1", "bold") if col and tone == "ask" else ("c2",) if col and tone == "work" else ("dim",)


def title_norm(e):
    return re.sub(r"\s+", " ", (e.get("text") or e.get("name") or "").strip().lower())


def tree_dedupe(lists, tat):
    """Duplicates fold into one row: in each sibling list, rows with the same
    `from` (never an empty one), title (normalised) and source keep only the
    newest, with dup_n (×N) and dup_status (the group's most urgent: asking >
    working > its own); the rest leave the list and are returned
    {id(kept): [the others]} — still searchable, never drawn."""
    dups = {}
    for lst in lists:
        groups = {}
        for e in lst:
            if e.get("from"):
                k = (e["from"], title_norm(e), e.get("source") or "", e.get("group") == "pin")
                groups.setdefault(k, []).append(e)
        drop = set()
        for g in groups.values():
            if len(g) < 2:
                continue
            g.sort(key=lambda e: -tat.get(id(e), 0))
            kept, rest = g[0], g[1:]
            dups[id(kept)] = rest
            kept["dup_n"] = len(g)
            st = {task_status(x) for x in g}
            urgent = "needs" if "needs" in st else "work" if "work" in st else ""
            if urgent:
                kept["dup_status"] = urgent
            drop |= {id(x) for x in rest}
        lst[:] = [e for e in lst if id(e) not in drop]
    return dups


def tree_family(e, kids, dups):
    """`e`, its folded duplicates and everything under any of them, preorder."""
    out = []
    todo = [e]
    while todo:
        x = todo.pop()
        out.append(x)
        todo.extend(reversed(dups.get(id(x), []) + kids.get(id(x), [])))
    return out


def tree_emit(root, kids, folds, dups=None):
    """`root` and its subtree as drawn: each row with tree_prefix / tree_twisty
    (open · shut · "") / tree_hidden_n / tree_tone (what a shut one hides: ask ·
    work · ""), tree_up (the row a ← folds), tree_opener (+ its title: the row g
    goes to). Shut is the default and hides everything under it, a question too;
    a hidden row (a shut ancestor's, or a duplicate folded into its newest) is
    kept with tree_hidden — search still finds it."""
    g = tree_glyphs()
    folds = folds or {}
    dups = dups or {}
    opened = lambda e: bool(folds.get(tree_key(e), False))
    lvl = [(k, tree_desc(k, kids)) for k in kids.get(id(root), [])]
    every = [d for k, ds in lvl for d in [k] + ds]
    root_open = opened(root)
    plan = [(k, ds, root_open and opened(k)) for k, ds in lvl]
    shown = {id(root)} | ({id(k) for k, _ in lvl} if root_open else set()) | \
        {id(d) for k, ds, o in plan if o for d in ds}
    opener = {}
    for x in [root] + every:
        for c in kids.get(id(x), []):
            opener[id(c)] = x
    out = []

    def mark(e, prefix, twisty, under, up, depth, hidden=None):
        hid = [d for x in under if id(x) not in shown for d in [x] + dups.get(id(x), [])]
        shut = bool(under) and twisty == "shut"
        e.update(tree_prefix=prefix, tree_twisty=twisty if under else "", tree_depth=depth,
                 tree_hidden_n=(len([d for d in (kids.get(id(e), []) if e.get("sched_parent") else under)
                                     if id(d) not in shown]) if shut else 0),
                 tree_tone=row_tone(hid) if shut else "",
                 tree_hidden=(id(e) not in shown) if hidden is None else hidden,
                 tree_key=tree_key(e), tree_up=tree_key(up) if up is not None else "")
        op = opener.get(id(e))
        e["tree_opener"] = tree_key(op) if op is not None else ""
        e["tree_opener_title"] = (op.get("text") or op.get("name") or "") if op is not None else ""
        out.append(e)
        for m in dups.get(id(e), []):
            # the duplicates folded into it: searchable, never drawn
            for x in tree_family(m, kids, dups):
                x.update(tree_prefix="", tree_twisty="", tree_depth=depth, tree_hidden_n=0, tree_tone="",
                         tree_hidden=True, dup_hidden=True, tree_key=tree_key(x), tree_up=e["tree_up"],
                         tree_opener=e["tree_opener"], tree_opener_title=e["tree_opener_title"])
                out.append(x)
    mark(root, "", "open" if root_open else "shut", every, None, 0)
    vis1 = [k for k, _ in lvl] if root_open else []
    for k, ds, k_open in plan:
        last1 = bool(vis1) and k is vis1[-1]
        mark(k, "  " + (g["end"] if last1 else g["mid"]), "open" if k_open else "shut", ds, root, 1)
        cont = "  " if last1 else g["bar"]
        vis2 = ds if k_open else []
        for d in ds:
            last2 = bool(vis2) and d is vis2[-1]
            mark(d, "  " + cont + "  " + (g["end"] if last2 else g["mid"]), "", [], k, 2)
    return out


def tree_reveal(folds, fleet, items, target, current="", selected=""):
    """The cursor landed on a row a shut ▸ hides (a search hit, a jump): its
    ancestors are opened — remembered as a → would be. Returns the choices."""
    rows = [e for e in compact_task_list(items, current, selected=selected, folds=folds) if e["kind"] == "sess"]
    by = {e.get("tree_key"): e for e in rows if not e.get("dup_hidden")}
    e = next((x for x in rows if x.get("target") == target), None)
    if e is None or not e.get("tree_hidden") or e.get("dup_hidden"):
        return folds
    up, seen = e.get("tree_up"), set()
    while up and up not in seen:
        seen.add(up)
        folds = tree_toggle(folds, fleet, up, True, items)
        up = (by.get(up) or {}).get("tree_up")
    return folds


def tree_arrow(e, right):
    """→ (`right`) / ← on row `e`: (the row key to fold, open?) or None. → opens
    a parent; ← shuts an open one, and on a child (or a parent already shut)
    goes up to the row it hangs under and shuts that."""
    if right:
        return (e["tree_key"], True) if e.get("tree_twisty") else None
    if e.get("tree_twisty") == "open" or (e.get("tree_twisty") and not e.get("tree_up")):
        return e["tree_key"], False
    return (e["tree_up"], False) if e.get("tree_up") else None


def tree_at_row(shown, key, at):
    """The index of the row named `key` (tree_key) in `shown`, else `at`."""
    return next((i for i, x in enumerate(shown) if x["kind"] == "sess" and x.get("tree_key") == key), at)


def tree_folds_file(fleet):
    return views_dir() / ("tree-open-%s.json" % (fleet or "-"))


def tree_folds_load(fleet):
    """This view's own ▸ / ▾ choices, {row key: open} — a row never toggled is
    shut."""
    try:
        got = json.loads(tree_folds_file(fleet).read_text())
    except (OSError, ValueError):
        return {}
    return {k: bool(v) for k, v in got.items() if isinstance(k, str)} if isinstance(got, dict) else {}


def tree_toggle(folds, fleet, key, on, items=()):
    """→ / ← on a parent: remembered per 看台 view; the choices for rows no longer
    in the list are dropped as it is written. Returns the new choices."""
    live = {tree_key(e) for e in items if e.get("kind") == "sess"} | \
        {"sched:" + sched_key(e) for e in items if e.get("kind") == "sess" and e.get("source") == "schedule"}
    folds = {k: v for k, v in (folds or {}).items() if not live or k in live}
    folds[key] = bool(on)
    try:
        tree_folds_file(fleet).parent.mkdir(parents=True, exist_ok=True)
        atomic_write(tree_folds_file(fleet), json.dumps(folds, sort_keys=True))
    except OSError:
        pass
    return folds


def compact_task_list(items, current="", preferences=None, now=None, selected="", folds=None):
    """Presentation only: no lifecycle flags change when a live row is folded."""
    ordered = task_list(items)
    archived = [dict(e, sec="archived") for e in ordered if e["kind"] == "sess" and e.get("archived")]
    archive_kids, _ = tree_link(archived)
    archive_times = tree_times(archived, archive_kids)
    archived.sort(key=lambda e: (-archive_times[id(e)], e.get("fid") or e["target"]))
    rows = [dict(e) for e in ordered if e["kind"] == "sess" and not e.get("archived")]
    prefs = list_preferences(preferences if preferences is not None else
                             next((e.get("list_preferences") for e in rows if e.get("list_preferences")), None))
    now = time.time() if now is None else now
    keep = (current, selected)
    # the session tree: a row opened by another session travels under it — the
    # folding, ordering and sections below are decided on the roots
    kids, roots = tree_link(rows)
    if prefs["layout"] == "flat":
        # flat (the person's session_list.layout): every row a root, ordered by
        # its own activity (never its subtree's tree_at), its opener named after
        # the title; a schedule's runs still fold under it (below)
        title = lambda x: x.get("text") or x.get("name") or ""
        opener = {id(c): p for p in rows for c in kids.get(id(p), [])}
        for e in rows:
            e.pop("tree_at", None)
            p = opener.get(id(e))
            e["flat_from"] = title(p) if p is not None else (e.get("from_title") or "") if e.get("from") else ""
        kids, roots = {}, list(rows)
    tat = tree_times(rows, kids)
    dups = tree_dedupe([roots] + list(kids.values()), tat)
    whole = lambda e: tree_family(e, kids, dups)
    pin = [e for e in roots if e.get("group") == "pin"]
    # who opened it (task DDBQ): a schedule or an API caller — each its own
    # folded group, newest first; a person's and a session's are the main list
    sourced = {k: [e for e in roots if e.get("group") != "pin" and e.get("source") == k] for k in SECTION_SOURCES}
    recent = [e for e in roots if e.get("group") != "pin" and e.get("source") not in SECTION_SOURCES]
    newest = lambda e: (-tat[id(e)], e.get("fid") or e["target"])
    if any(tat[id(e)] for e in recent):
        recent.sort(key=newest)
    # Completed turns decide order; a row asking for attention (or a tree
    # holding one) is never folded.
    protected = {id(e) for e in recent if any(x["target"] in keep or needs_attention(x) for x in whole(e))}
    room = max(0, prefs["max_visible"] - len(pin))  # protected trees are extra, never crowd out ordinary rows
    ordinary, history = [], []
    for e in recent:
        at = tat[id(e)]
        expired = prefs["idle_hours"] and at and now - at >= prefs["idle_hours"] * 3600 and \
            not any(task_status(x) in ("work", "pending") for x in whole(e))
        # Legacy closed rows have no turn clock. Keep their history membership
        # without using the close date as if it were a completed agent turn.
        expired = expired or (not at and e.get("sec") == "gone")
        if id(e) in protected or (not expired and room > 0):
            ordinary.append(e)
            if id(e) not in protected:
                room -= 1
        else:
            history.append(e)
    out = []

    def put(root, sec=None, folded=False, **extra):
        """The tree under `root` as drawn, every row of it in `sec` (None: shown;
        the one open now stays shown in a source group); `folded` = moved to 更多会话
        (list_folded: the list's choice, not the session's lifecycle)."""
        for x in tree_emit(root, kids, folds, dups):
            if x["kind"] == "sess":
                # Keep legacy history facts when its presentation section changes.
                if not x.get("gone") and ended(x):
                    x["ended"] = True
                if folded:
                    x["list_folded"] = x.get("sec") != "gone"
                x.pop("sec", None)
            if sec and (folded or x.get("target", x.get("of")) not in keep):
                x["sec"] = sec
                x.update(extra)
            out.append(x)
    # pinned first, newest turn first, with their trees — no heading: ⇡ after the title
    for e in sorted(pin, key=newest):
        put(e)
    for e in ordinary:
        put(e)
    # pinned · the list · 更多会话 · 定时任务 · API 派发 · 已归档
    older = [e for e in ordered if e.get("kind") == "cmd" and e.get("cmd") == "history"]
    if history or older:
        running = sum(task_status(x) == "work" for e in history for x in whole(e))
        label = ("More sessions" if ui_lang() == "en" else "更多会话") + " · %d" % len(history)
        if running:
            label += (" · %d running" if ui_lang() == "en" else " · %d 个运行中") % running
        out.append({"kind": "sec", "sec": "gone", "text": label, "n": len(history), "older": sum(e.get("n", 0) for e in older),
                    "tone": row_tone([x for e in history for x in whole(e)])})
        for e in history:
            put(e, "gone", folded=True)
        out += older
    for k in SECTION_SOURCES:
        group = sorted(sourced[k], key=newest)
        if not group:
            continue
        tone = row_tone([x for e in group for x in whole(e)])
        if k == "schedule":
            # one row per schedule (its runs under it, shut by default): the
            # heading counts schedules, not runs
            scheds = {}
            for e in group:
                scheds.setdefault(sched_key(e), []).append(e)
            out.append({"kind": "sec", "sec": "src-" + k, "text": source_label(k) + " · %d" % len(scheds),
                        "n": len(scheds), "tone": tone})
            for key, runs in scheds.items():
                sp = sched_parent(key, schedule_label(runs[0].get("text") or runs[0].get("name") or ""), runs, now)
                kids[id(sp)] = runs
                for x in tree_emit(sp, kids, folds, dups):
                    x.pop("sec", None)
                    x["sec"] = "src-" + k
                    out.append(x)
            continue
        # its ▸ says what it holds, as a shut parent's does (row_tone) — no words
        out.append({"kind": "sec", "sec": "src-" + k, "text": source_label(k) + " · %d" % len(group), "n": len(group),
                    "tone": tone})
        for e in group:
            put(e, "src-" + k)   # folded with its heading; the one open now stays shown
    if archived:
        out.append({"kind": "sec", "sec": "archived", "text": "Archived" if ui_lang() == "en" else "已归档", "n": len(archived)})
        out += archived
    return out


def visible(items, query, opened, current="", selected="", folds=None):
    """Single-line tasks, a session's own under it; search includes folded
    history and the rows a shut ▸ hides without opening either — drawn flat."""
    items = compact_task_list(items, current, selected=selected, folds=folds)
    if query.split():
        hits = [(score(query, e), i, e) for i, e in enumerate(items) if e["kind"] == "sess" and not e.get("sched_parent")]
        toks = query.split()
        if len(toks) == 1 and any(e.get("open_id") and id_code_hit(toks[0].lower(), e) for _, _, e in hits):
            hits = [h for h in hits if h[2].get("open_id") or h[0] != CODE_HIT]
        return [dict(e, tree_flat=True) for _, _, e in sorted((h for h in hits if h[0] is not None), key=lambda h: (-h[0], -activity_time(h[2]), h[1]))]
    return [dict(e, closed=e["sec"] not in opened) if e["kind"] == "sec" else e
            for e in items if not (e.get("sec") and e["kind"] != "sec" and e["sec"] not in opened)
            and not (e.get("sec_parent") and e["sec_parent"] not in opened) and not e.get("tree_hidden")]


def sec_fold(opened, sec, expand):
    """The open sections after → (`expand`) or ← on heading `sec`: → on an open
    one and ← on a shut one change nothing (issue #3666)."""
    return (opened | {sec}) if expand else (opened - {sec})


def legend():
    """The four facts sharing the row's single status slot."""
    gl = TASK_GLYPHS_ASCII if os.environ.get("FLEET_GLYPHS") == "ascii" else TASK_GLYPHS
    return "  ".join("%s %s" % (gl[k], task_status_word(k)) for k in ("needs", "pending", "work", "loop"))


PUNCT = "，。；：、！？,;:!?·—)）」』"
AGENT_W, ACTIVE_W, REPO_W = 7, 5, 13


def ellipsis(text, room, cells, clip):
    """`text` in `room` cells, `…` closing what was cut."""
    if cells(text) <= room:
        return text
    return clip(text, max(0, room - 1)) + "…" if room > 0 else ""


def clip_name(text, room, cells, clip):
    """`text` in `room` cells: whole when it fits, else cut at the last
    punctuation that leaves at least half the room (then `…`), else clipped."""
    if cells(text) <= room:
        return text
    body = clip(text, max(0, room - 1))
    cut = max((i for i, ch in enumerate(body) if ch in PUNCT), default=-1)
    if cut >= 0 and cells(body[:cut]) * 2 >= room:
        return body[:cut].rstrip(" ·") + "…"
    return body + "…"


def agent_word(e):
    if e.get("agent_words"):
        return board_words({"words": e["agent_words"]})
    a = e.get("agent") or ""
    return a.capitalize() if a else say("view_agent_unknown")


def name_col(width):
    """The cell the title column starts at, as row_segs lays a row out: right
    after the status slot (the title is the row's focus; Agent follows it)."""
    return TEXT_X


def context_word(cell):
    """Inventory's context cell; estimates stay explicit in the panel too."""
    left, band = ((cell or "").split("|") + ["", ""])[:2]
    if band == "reset":
        return say("view_ctx_reset")
    if left.isdigit() and 0 <= int(left) <= 100:
        return say("view_ctx_left_fmt", ("≈" if band == "est" else "") + left + "%")
    return ""


def row_segs(e, width, cells, clip, lit=False, glyph=True):
    """One status slot · the title column (tree prefix · twisty slot · title,
    the flexible one) · Agent(7) · last activity(5) · repo(13).
    The session ID is internal: the Tab detail shows it, the row does not (task DDBQ).
    Only a request for input is red/bold; lost observations dim the whole row.
    Legacy parent/member metadata never changes title geometry.
    """
    gl = TASK_GLYPHS_ASCII if os.environ.get("FLEET_GLYPHS") == "ascii" else TASK_GLYPHS
    col = color_on()
    base = (("dim",) if e.get("lost") or e.get("unreach") is not None else ()) + (("lit",) if lit else ())
    sym = row_status(e) if not e.get("tree_flat") else task_status(e)
    gstyle = base + (("c1", "bold") if col and sym == "needs" else ())
    show_activity = width >= 60
    show_repo = width >= 60
    show_agent = width >= 40
    agent = "" if e.get("sched_parent") else agent_word(e)
    segs = [(" " * ICON_X, base), (gl[sym], gstyle), (" ", base)]
    used = sum(cells(t) for t, _ in segs)
    tail = (AGENT_W + 1 if show_agent else 0) + (ACTIVE_W + 1 if show_activity else 0) + ((REPO_W + 2) if show_repo else 1)
    room = max(1, width - used - tail)
    # the title column (the session tree): its prefix, a two-cell twisty slot,
    # the title — red/bold while it asks the person — and a shut one's (N)
    tg = tree_glyphs()
    flat = e.get("tree_flat")
    twisty = "" if flat else (e.get("tree_twisty") or "")
    prefix = clip("" if flat else (e.get("tree_prefix") or ""), room - 1)
    slot = clip((tg[twisty] + " ") if twisty else "  ", max(0, room - 1 - cells(prefix)))
    avail = room - cells(prefix) - cells(slot)
    more = " (%d)" % e["tree_hidden_n"] if twisty == "shut" and e.get("tree_hidden_n") else ""
    times = " ×%d" % e["dup_n"] if not flat and (e.get("dup_n") or 0) > 1 else ""
    archived = " " + say("view_archived_label") if e.get("archived") else ""
    # a schedule's row: its last ended run, ✓ / ✗ and when (HH:MM today, MM-DD before)
    tail_word = e.get("sched_tail") or context_word(e.get("ctx"))
    tail = "  " + tail_word if tail_word else ""
    # a pinned row (never a child under it): ⇡ after its title, (N) and ×N
    pinned = " " + cmd_icons()["pin"] if e.get("group") == "pin" and not e.get("tree_up") else ""
    # the flat layout: who opened it, dim after everything else of the title —
    # what is left once the title keeps at least half the room (else nothing)
    origin = "  " + say("view_flat_from_fmt", e["flat_from"]) if e.get("flat_from") else ""
    if cells(more) > avail - 2:
        more = ""
    if cells(times) + cells(more) > avail - 2:
        times = ""
    if cells(times) + cells(more) + cells(tail) > avail - 2:
        tail = ""
    if cells(times) + cells(more) + cells(tail) + cells(pinned) > avail - 2:
        pinned = ""
    if archived:
        archived = ellipsis(archived, max(0, avail - 2), cells, clip)
    if origin:
        left = avail - 2 - cells(more) - cells(times) - cells(tail) - cells(pinned) - cells(archived) - \
            min(cells(e.get("text") or ""), max(8, avail // 2))
        # never a bare 「← 来自 …」: at least a few cells of the opener's title
        origin = ellipsis(origin, left, cells, clip) if left >= cells("  " + say("view_flat_from_fmt", "")) + 4 else ""
    name = clip_name(e.get("text") or "", avail - cells(more) - cells(times) - cells(tail) - cells(pinned) - cells(archived) - cells(origin), cells, clip)
    tone = e.get("tree_tone") if twisty == "shut" else ""
    if prefix:
        segs.append((prefix, base + ("dim",)))
    if slot:
        # a shut one's ▸: asking (red/bold) > running (green) > dim — and so its (N)
        segs.append((slot, base + tone_style(tone, col)))
    segs.append((name, base + (("c1", "bold") if col and sym == "needs" else ())))
    if archived:
        segs.append((archived, base + ("dim",)))
    if times:
        segs.append((times, base + ("dim",)))
    if more:
        segs.append((more, base + (tone_style("ask", col) if tone == "ask" else ("dim",))))
    if pinned:
        segs.append((pinned, base + tone_style("ask", col)))
    if tail:
        segs.append((tail, base + ("dim",)))
    if origin:
        segs.append((origin, base + ("dim",)))
    segs.append((" " * max(0, avail - cells(name) - cells(times) - cells(more) - cells(pinned) - cells(tail) - cells(archived) - cells(origin)), base))
    if show_agent:
        # Agent after the title, a fixed aligned column; the plan marker stays visible
        if e.get("agent_basis") == "planned":
            agent = (e.get("agent") or "?").capitalize()[:3] + ("·计" if _BOARD.get("lang") == "zh" else "(P)")
        aw = ellipsis(agent, AGENT_W, cells, clip)
        segs.append((" " + aw + " " * (AGENT_W - cells(aw)), base + (("dim",) if not e.get("agent") else ())))
    if show_activity:
        at = activity_time(e)
        label = activity_label(at)
        style = base if at and time.time() - at < 300 else base + ("dim",)
        segs.append((" " + " " * max(0, ACTIVE_W - cells(label)) + label, style))
    if show_repo:
        r = ellipsis(e.get("repo") or "", REPO_W, cells, clip)
        segs.append((" " + r + " " * (REPO_W - cells(r)) + " ", base))
    used = sum(cells(t) for t, _ in segs)
    if used < width:
        segs.append((" " * (width - used), base))
    return segs


# the left grid (T923): col 0-1 gutter, col 2 the ONE icon column (every icon
# exactly one cell — no wide, no ambiguous, no emoji presentation), col 3 a space,
# col 4 = TEXT_X, where every label, ID and input starts
ICON_X, TEXT_X = 2, 4
# a command row's icon by its `cmd` (T923): the ONE table — the strings carry words
# only; 消息's is MSG_GLYPHS' inbox (fleet_notice's book). An icon here is one cell
# wide, never East Asian W / F / A (fleet-panel-grid-selftest.py holds it)
CMD_ICONS = {"notices": "✦", "new": "+", "home": "$", "pin": "⇡", "unpin": "⇣", "lang": "⇄",
             "quit": "⏏", "reapall": "⌫", "history": "↺"}
CMD_ICONS_ASCII = {"notices": "*", "new": "+", "home": "$", "pin": "^", "unpin": "v", "lang": "~",
                   "quit": "<", "reapall": "-", "history": "<"}


def cmd_icons():
    t = CMD_ICONS_ASCII if os.environ.get("FLEET_GLYPHS") == "ascii" else CMD_ICONS
    return dict(t, notices=msg_glyphs()["inbox"])


def row_lead(icon=""):
    """The row start every kind shares: the gutter, the icon cell, a space."""
    return " " * ICON_X + (icon or " ") + " "


def cmd_line(text, cells, icon=None):
    """A command row: its icon (CMD_ICONS) in the one column, its words at TEXT_X.
    An old string still led by a lone symbol has that symbol taken off."""
    first, sep, rest = text.partition(" ")
    if sep and len(first) == 1 and not first.isalnum():
        if icon is None:
            icon = first
        text = rest
    return row_lead(icon or "") + text


def fill(text, width, cells, clip):
    """A row as wide as the list: cut with … when it does not fit, padded when it
    does — so a lit row's ground spans the row whatever its kind."""
    if cells(text) > width:
        text = clip(text, max(0, width - 1)) + "…"
    return text + " " * max(0, width - cells(text))


def paint(shown, at, width, cells, clip):
    """The list's lines as segments [(text, style)] — style a tuple of: bold ·
    lit · dim · c<N> (a 16-colour palette number). Kept off curses so the
    selftest reads exactly what is drawn. Selection changes style only; glyph/name columns are invariant."""
    lines = []
    for i, e in enumerate(shown):
        lit = i == at
        if e["kind"] == "hdr":
            lines.append([(clip("─ " + e["text"] + " ", width), ("bold",))])
            continue
        if e["kind"] == "sec":
            # a row the cursor stops on (T762): indented like one; only a ─ heading
            # starts at the left edge
            # its ▸ coloured by what it holds while shut (row_tone), as a parent's
            ls = ("lit",) if lit else ()
            shut = e.get("closed", True)
            tone = e.get("tone") if shut else ""
            lines.append([(" " * ICON_X, ls), ("▸" if shut else "▾", ls + tone_style(tone, color_on())),
                          (fill(" " + e["text"], width - ICON_X - 1, cells, clip), ls)])
            continue
        if e["kind"] == "cmd":
            icon = cmd_icons().get(e.get("icon") or e.get("cmd") or "")
            lines.append([(fill(cmd_line(e["text"], cells, icon), width, cells, clip), ("lit",) if lit else ())])
            continue
        if e["kind"] == "grid":
            # the ⚡ row's cells (issue #3327): the one Tab is on lit, the rest plain
            segs = [(" " * TEXT_X, ())]
            for n, (text, on) in enumerate(e.get("cells") or []):
                segs += ([("  ·  ", ("dim",))] if n else []) + [(text, ("lit", "bold") if on else ())]
            if not e.get("cells"):
                segs.append((e.get("text") or "", ("dim",)))
            if e.get("note"):
                segs.append(("  " + e["note"], ("dim",)))
            lines.append(segs)
            continue
        indent = "  " * (e.get("depth") or 0)
        if e["kind"] == "ask":
            # the question under its row, from the name column
            lines.append([(clip(" " * name_col(width) + (e.get("tree") or indent) + e["text"], width), ("dim",))])
            continue
        if e["kind"] == "note":
            lines.append([(clip(" " * TEXT_X + e["text"], width), ("dim",))])
            continue
        lines.append(row_segs(e, width, cells, clip, lit))
    return lines


def nav_step(shown, at, d):
    """↓ (d=1) / ↑ (d=-1) in the popup's list (T762): the next / previous row the
    cursor stops on, as drawn, round from the last to the first and back — the ONE
    rule, so ↑ walks exactly ↓'s way back. `at` itself when nothing stops."""
    sel = [i for i, e in enumerate(shown) if pickable(e)]
    if not sel:
        return at
    if d > 0:
        return next((i for i in sel if i > at), sel[0])
    return next((i for i in reversed(sel) if i < at), sel[-1])


def refreshed_selection(shown, selected, previous):
    """A refresh may reorder rows; the cursor follows the same session identity."""
    from fleet_panel import key_of
    return next((i for i, e in enumerate(shown) if pickable(e) and selected[1]
                 and key_of(e) == selected), row_gone_at(shown, previous))


def row_gone_at(shown, at):
    """Where the cursor goes when its row left the list: the nearest session, else
    ⚡ (T762: the commands sit above and below the sessions, so the old index
    would land on one of them), else the old index kept in range."""
    sess = [i for i, e in enumerate(shown) if e["kind"] == "sess"]
    if sess:
        return min(sess, key=lambda i: abs(i - at))
    return next((i for i, e in enumerate(shown) if e.get("cmd") == "new"), min(at, max(0, len(shown) - 1)))


def session_order(items):
    """The order ⌘↓ / ⌘↑ walk: every session line of the list, as it is drawn."""
    return [e["target"] for e in task_list(items) if e["kind"] == "sess" and e.get("target") and not e.get("gone")]


def order_file(vid):
    return views_dir() / (vid + ".d") / "order.json"


def order_save(vid, items):
    """Write the list's session order (+ each one's machine / login) — the popup on
    every open, view-order after a ⌘↓ — and return (seq, metas)."""
    seq = session_order(items)
    metas = {e["target"]: {"machine": e.get("machine", ""), "login": e.get("login", "")}
             for e in items if e["kind"] == "sess" and e.get("target") and not e.get("gone")}
    path = order_file(vid)
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_name("." + path.name + ".%d" % os.getpid())
        tmp.write_text(json.dumps({"ts": int(time.time()), "seq": seq, "meta": metas}, ensure_ascii=False))
        os.replace(str(tmp), str(path))
    except OSError:
        pass
    return seq, metas


def order_load(vid):
    try:
        d = json.loads(order_file(vid).read_text())
    except (OSError, ValueError):
        return None
    seq = [t for t in d.get("seq") or [] if isinstance(t, str)]
    metas = d.get("meta") if isinstance(d.get("meta"), dict) else {}
    return (seq, metas) if seq else None


# --- go: the one way a 看台 changes session (共同约定 8) ---------------------------------

def history_file(vid):
    return views_dir() / (vid + ".d") / "history.json"


def hist_load(qo, vid):
    try:
        h = json.loads(history_file(vid).read_text())
    except (OSError, ValueError):
        h = {}
    stack = [k for k in h.get("stack", []) if isinstance(k, str) and k]
    at = h.get("at", len(stack) - 1)
    at = at if isinstance(at, int) and 0 <= at < len(stack) else len(stack) - 1
    mru = [k for k in h.get("mru", []) if isinstance(k, str) and k]
    seen = h.get("seen") if isinstance(h.get("seen"), dict) else {}
    return {"stack": stack, "at": at, "mru": mru, "seen": seen}


def hist_save(qo, vid, h):
    return qo.write_atomic(history_file(vid), json.dumps(h, ensure_ascii=False) + "\n")


def current(vid, fleet=None):
    """The 看台's session in view, as go() targets it: `@<window>` here, or the far
    session a C4 window shows (its @peer_cur)."""
    rc, out = tm("display-message", "-p", "-t", "=%s@view-%s:" % (fleet or view_fleet(vid), vid),
                 "#{window_id}|#{@peer_cur}")
    if rc != 0 or not out:
        return ""
    w, _, pc = out.partition("|")
    return pc[4:] if pc.startswith("wid:") else (pc or w)


def resolve(vid, target, row, fleet, inventory=None):
    """(window id in the fleet, far) for a target: a window here; a worker id of
    this fleet (its UUID = the registry's fuid=) by @fleet_id; anything else far."""
    if target.startswith("@"):
        return target, False
    if target.startswith("cold:"):
        # a cold park here (fleet_park_cold.py): its window reopened into the
        # saved screen first, then found by its ID like any window of this fleet
        fid = target[len("cold:"):]
        try:
            sys.path.insert(0, str(Path(__file__).absolute().parent))
            import fleet_park_cold
            fleet_park_cold.warm(fid)
        except (ImportError, OSError, ValueError):
            pass
        matches = [w for w, v in (windows(fleet) if inventory is None else inventory).items() if v[0] == fid]
        return (matches[0] if len(matches) == 1 else ""), False
    uuid, _, fid = target.partition("/")
    if fid and uuid and uuid == row.get("fuid"):
        matches = [w for w, v in (windows(fleet) if inventory is None else inventory).items() if v[0] == fid]
        if not matches and inventory is None:
            import fleet_park_cold
            if fleet_park_cold.read(fid) and fleet_park_cold.warm(fid):
                matches = [w for w, v in windows(fleet).items() if v[0] == fid]
        return (matches[0] if len(matches) == 1 else ""), False
    return "", True


def log_switch(rec):
    try:
        path = switch_log()
        path.parent.mkdir(parents=True, exist_ok=True)
        with open(path, "a", encoding="utf-8") as out:
            out.write(json.dumps(rec, ensure_ascii=False, separators=(",", ":")) + "\n")
    except OSError:
        pass


def toast(client, text, level="warn", nxt="", secs=None, draw_it=True):
    """A 看台 message on this client only: a notice (T675, bin/fleet_notice.py —
    the message row: an error until seen, warn 6 s, info 3 s; recorded for ⌘P's ✦ 消息), never a
    0.75 s display-message."""
    try:
        sys.path.insert(0, str(Path(__file__).absolute().parent))
        import fleet_notice
        fleet_notice.notify(level, text, nxt, client=client, sock="" if os.environ.get("TMUX") else _SOCK[0],
                            source="看台", secs=secs, draw_it=draw_it)
    except Exception:
        if draw_it:
            tm("display-message", *(["-c", client] if client else []), "-d", "6000", text)


def notice_tag():
    """The tag a child's notices carry (FLEET_NOTICE_TAG): the one this run was
    handed, else a new one — so a caller can ask whether the child already said
    why (fleet_notice.seen) instead of saying it a second time."""
    return os.environ.get("FLEET_NOTICE_TAG") or "t%d-%d" % (os.getpid(), int(time.time() * 1000))


def notice_seen(tag):
    try:
        import fleet_notice
        return fleet_notice.seen(tag)
    except Exception:
        return False


# --- peer windows: the other machines, inside the 看台 (issue #2751, EPIC #2999 C4) -----

_PL = []


def peerlink():
    """bin/fleet-peerlink.py as a module (C5: the one owner of the links)."""
    if not _PL:
        path = Path(__file__).absolute().parent / "fleet-peerlink.py"
        spec = importlib.util.spec_from_file_location("fleet_peerlink", str(path))
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        _PL.append(mod)
    return _PL[0]


def peer_windows(fleet, vid):
    """{"<machine>@<login>": (window id, @peer_cur)} of the 看台's peer windows."""
    rc, out = tm("list-windows", "-t", "=" + fleet, "-F", "#{window_id}|#{@peer}|#{@peer_view}|#{@peer_cur}")
    res = {}
    for line in out.splitlines() if rc == 0 else []:
        w, peer, pv, pc = (line.split("|") + ["", "", ""])[:4]
        if peer and pv == vid:
            res.setdefault(peer, (w, pc))
    return res


def peer_make(fleet, vid, machine, login, want=""):
    """The 看台's window onto (machine, login): made hidden (-d), its pane the C5
    pane program (`want`: a worker id its first connect lands on). Its window id,
    "" when tmux said no."""
    me = getpass.getuser()
    pane = "exec python3 %s pane %s %s %s" % (
        shlex.quote(str(Path(__file__).absolute().parent / "fleet-peerlink.py")),
        shlex.quote(machine), shlex.quote(login), shlex.quote(vid))
    name = "@" + machine + ("" if login == me else "·" + login)
    rc, w = tm("new-window", "-d", "-P", "-F", "#{window_id}", "-t", "=%s@view-%s:" % (fleet, vid), "-n", name, pane)
    if rc != 0 or not w.startswith("@"):
        return ""
    tm("set-option", "-w", "-t", w, "@fleet_role", "panel", ";",
       "set-option", "-w", "-t", w, "@peer", "%s@%s" % (machine, login), ";",
       "set-option", "-w", "-t", w, "@peer_view", vid, ";",
       "set-option", "-w", "-t", w, "@peer_node", machine, ";",
       "set-option", "-w", "-t", w, "@peer_login", login, ";",
       "set-option", "-w", "-t", w, "automatic-rename", "off", ";",
       "set-option", "-w", "-t", w, "pane-border-status", "off",
       *([";", "set-option", "-w", "-t", w, "@peer_want", "wid:" + want] if want else []))
    return w


def peer_targets():
    """[(machine, login)] the 看台 should hold a window for: C5's own wanted set."""
    try:
        return sorted(peerlink().wanted_targets())
    except Exception:  # noqa: BLE001 — a broken peerlink makes no windows, never a crash
        return []


def view_peers(vid):
    """`view-peers`: a window for every (machine, login) your sessions are on."""
    row = view_row(vid)
    fleet = view_fleet(vid, row)
    if not fleet or "-via-" in vid:
        return 2
    have = peer_windows(fleet, vid)
    for m, l in peer_targets():
        if "%s@%s" % (m, l) not in have:
            peer_make(fleet, vid, m, l)
    return 0


def far_where(target, meta, fleet, here=None, wait=0):
    """(machine, login) of a far worker id: the go's meta (the list's), else the
    hub's row for it (global/remote_<fleet>). The login: yours ON THAT MACHINE as
    the hub's account table says (person_login) — "" when it names none or two,
    never this home's own login as a guess and never a session row's os_user, the
    meta's included (BREAK-IT peer-window-other-login, peer-login-not-from-accounts).
    `wait` (seconds; None = FLEET_VIEW_FAR_WAIT, 10): how long a worker id no row
    names yet is read for again — 0, the default, answers at once."""
    m, l = (meta or {}).get("machine") or "", ""
    if not m and fleet:
        m = far_row_machine(target, fleet)
        if not m and wait is None:
            wait = fenv("FLEET_VIEW_FAR_WAIT", 10)
        if not m and wait and wait > 0:
            # BREAK-IT view-far-new-unlisted: a session the hub JUST opened on
            # another machine (`fleet claude` placed there, a home that cannot run
            # the agent) is not in the hub's rows here yet — the list is asked to
            # look now and read again for a moment, never 「? 这台还没接上」 at once
            end = time.monotonic() + wait
            while not m and time.monotonic() < end:
                hub_view_request(fleet)
                time.sleep(0.4)
                m = far_row_machine(target, fleet)
    if m:
        l = person_login(m, here)
    return m, l


def far_row_machine(target, fleet):
    """The machine the hub's rows here (global/remote_<fleet>) put a worker id on:
    its own row, else another session of the SAME fleet (the id's UUID before its
    `/` is one fleet, which lives on one machine) — "" when no row says."""
    uuid = target.partition("/")[0] if "/" in target else ""
    by_fleet = ""
    try:
        for line in (dash_global() / ("remote_" + fleet)).read_text().splitlines():
            f = line.split(US)
            if len(f) < 2 or not f[0].startswith("wid:"):
                continue
            if f[0] == "wid:" + target:
                return f[1].rstrip("!~")
            if uuid and not by_fleet and f[0].startswith("wid:" + uuid + "/"):
                by_fleet = f[1].rstrip("!~")
    except OSError:
        pass
    return by_fleet


def peer_select(machine, login, sock, target, vid):
    """ONE channel on the link: the far 看台 shows `target`. The far end's rc (0 ·
    3 not live there · 5 no such 看台 there yet), 255 the channel failed."""
    pl = peerlink()
    cmd = "bash %s/fleet-remote-view.sh select %s %s" % (pl.remote_bin(), shlex.quote(target),
                                                         shlex.quote(pl.via_view(vid)))
    try:
        return subprocess.run(pl.ssh_cmd() + ["-S", sock, "-o", "ControlMaster=no", "-l", login,
                                              pl.link_host(machine, login), cmd],
                              stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                              timeout=max(fenv("FLEET_VIEW_PEER_SECS", 3), 65)).returncode
    except (OSError, subprocess.TimeoutExpired):
        return 255


def fenv(k, d):
    try:
        return float(os.environ.get(k) or d)
    except ValueError:
        return float(d)


def switch_args(client, g, w):
    """Show window w on 看台 g AS this client (task PMGT, the same rule as
    fleet-remote-view.sh rv_select, #1933): `switch-client -c` makes it the
    window's latest client, so under `window-size latest` the window takes THIS
    screen's size at once — a bare select-window leaves it at whichever device
    touched it last (blank rows under it, or cropped) until the next keypress."""
    if client:
        _, on = tm("display-message", "-p", "-c", client, "#{client_session}")
        if on == g:
            return ["switch-client", "-c", client, "-t", "=%s:%s" % (g, w)]
    return ["select-window", "-t", "=%s:%s" % (g, w)]


def go_far(vid, fleet, g, target, meta, client, panel_entry=False, wait=0):
    """go()'s other-machine half: (method, rc, machine, login, extra). `wait`:
    far_where's, for a session just opened elsewhere (go's `want` / `new`)."""
    m, l = far_where(target, meta, fleet, here_label(view_row(vid)), wait=wait)
    if not m:
        toast(client, say("view_far_fmt", "?"), draw_it=not panel_entry)
        return "far-none", 3, m, l, {}
    if not l:
        # whose login on m is not known: no window dialling a guessed one
        toast(client, say("view_far_login_fmt", m), draw_it=not panel_entry)
        return "far-none", 3, m, l, {}
    key = "%s@%s" % (m, l)
    w, _ = peer_windows(fleet, vid).get(key, ("", ""))
    made = not w
    if made:
        w = peer_make(fleet, vid, m, l, target)
        if not w:
            toast(client, say("view_far_fmt", m), draw_it=not panel_entry)
            return "far-none", 3, m, l, {}
    # @peer_cur is where a view last landed, not proof that its worker still
    # has a window. Always let the owner check it (it may have cooled meanwhile).
    sock = "" if made else peerlink().up_sock(m, l)
    extra = {}
    if sock:
        t1 = time.monotonic()
        prc = peer_select(m, l, sock, target, vid)
        # 5: the far 看台 is not there yet — the window's pane is attaching right
        # now (a fresh 看台, a line just back); it is, within moments. Asked again
        # FLEET_VIEW_PEER_RETRIES times and for at least FLEET_VIEW_PEER_READY_SECS
        # (15): the pane reads @peer_want only as it starts a connection, so a
        # want left for it while that attach is under way is never read — the far
        # 看台 came up on its last session instead (a home far from that machine:
        # each ask ~0.6 s, the attach ~5 s; BREAK-IT view-far-new-unlisted)
        n, ready_by = 0, t1 + fenv("FLEET_VIEW_PEER_READY_SECS", 15)
        retries = int(fenv("FLEET_VIEW_PEER_RETRIES", 8))
        while prc == 5 and (n < retries or time.monotonic() < ready_by):
            time.sleep(0.15 if n < retries else 0.4)
            prc = peer_select(m, l, sock, target, vid)
            n += 1
        extra["peer_ms"] = round((time.monotonic() - t1) * 1000, 1)
        if prc == 0:
            code, _ = tm(*switch_args(client, g, w) + [";",
                         "set-option", "-w", "-t", w, "@peer_cur", "wid:" + target, ";",
                         "set-option", "-w", "-u", "-t", w, "@peer_want"])
            return ("peer-select", 0, m, l, extra) if code == 0 else ("gone", 4, m, l, extra)
        if prc == 3:
            toast(client, entry_unavailable(), draw_it=not panel_entry)
            return "unavailable", 4, m, l, extra
    # the link not up (or the far 看台 not there yet): the window waits and lands there
    tm("set-option", "-w", "-t", w, "@peer_want", "wid:" + target)
    tm(*switch_args(client, g, w))
    toast(client, say("view_peer_wait_fmt", m), "info", draw_it=not panel_entry)
    return "peer-wait", 3, m, l, extra


def far_miss(vid, row, rc):
    """The line a go that did not land says: a browser 看台 cannot reach another
    machine's session at all (go's `unsupported`) — never 「<machine> 这台还没接上」,
    which sent the person looking for a broken link (C8X3)."""
    if rc == 3 and vid.startswith("wt-") and row.get("far"):
        return say("view_web_far")
    return say("view_far_fmt", row.get("machine") or "?") if rc == 3 else entry_unavailable()


def entry_unavailable():
    return ("Session window unavailable. Open its details → Restore; run fleet doctor --park for the reason."
            if ui_lang() == 'en' else '会话窗口暂不可用。打开会话详情 → 恢复；fleet doctor --park 可查看原因。')


WEB_GO_RE = re.compile(r"[A-Za-z0-9-]{1,64}/[A-Za-z0-9._:-]{1,128}")


def web_go(g, client, target):
    """A browser 看台's go to another machine's session (task C8X3): `ESC ] 7502 ;
    web-go ; w=<worker id> BEL` on its client's own tty — the page
    (extras/web-console terminal.tsx) opens /s/<id>?view=term, which the hub
    admits only on one of the person's own logins. True when it was written."""
    if not WEB_GO_RE.fullmatch(target or ""):
        return False
    if client:
        _, tty = tm("display-message", "-p", "-c", client, "#{client_tty}")
    else:
        _, out = tm("list-clients", "-t", "=" + g, "-F", "#{client_tty}")
        tty = (out.splitlines() or [""])[0]
    if not tty.startswith("/dev/"):
        return False
    try:
        fd = os.open(tty, os.O_WRONLY | os.O_NOCTTY)
        try:
            os.write(fd, ("\x1b]7502;web-go;w=%s\x07" % target).encode())
        finally:
            os.close(fd)
    except OSError:
        return False
    return True


def webterm_switch(vid, window):
    if not vid.startswith("wt-"):
        return None
    r = subprocess.run([sys.executable, os.path.join(os.path.dirname(__file__), "fleet-webterm.py"),
                        "switch", "--conn", vid[3:], "--window", window],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return r.returncode


# BREAK-IT park-page-copy-mode: a PARKED window whose pane sits in tmux copy-mode (the
# wheel scrolled it — copy-mode is the pane's, it outlives every 看台) would take every
# key the person types, ↵ included, and the park page would never see one. A go lets
# such a pane out first, in the same tmux call; a live window in copy-mode is someone
# reading and is never touched, nor is a parked one entered while being looked at
# (only this moment and the page's own start act).
PARK_UNMODE_IF = "#{?#{@parked},#{pane_in_mode},0}"


def park_unmode(w):
    """tmux words letting window `w`'s pane out of copy-mode iff it is parked."""
    return ["if-shell", "-F", "-t", w, PARK_UNMODE_IF, "send-keys -t %s -X cancel" % w]


def go(qo, vid, target, how="go", client="", meta=None, record=True):
    """Switch the 看台 to `target`. rc 0 switched · 3 another machine / login whose
    link is not up yet (C4: its window shown, waiting to land there) · 4 gone ·
    2 no such 看台."""
    t0 = time.monotonic()
    row = view_row(vid)
    fleet = view_fleet(vid, row)
    if not fleet:
        return 2
    g = "%s@view-%s" % (fleet, vid)
    before = current(vid, fleet)
    meta = meta or {}
    panel_entry = how in ('popup', 'menu')
    if meta.get('cold') or meta.get('state') == 'parked' or target.startswith('cold:'):
        toast(client, 'Waking session…' if ui_lang() == 'en' else '正在唤醒…', 'info', draw_it=not panel_entry)
    w, far = resolve(vid, target, row, fleet)
    stub = os.environ.pop("FLEET_STUB_DIR", "")
    far_words = None
    if stub:
        went, far_words = stub_handoff(stub, w, far)
        if not went:
            # the person closed the stub: the session opened (it is on the list),
            # the 看台 stays where they went instead
            return 0
    if far and not meta.get("machine"):
        cached = order_load(vid)
        meta = (cached[1].get(target) if cached else None) or meta
    extra = {}
    if far and vid.startswith("wt-"):
        # a browser 看台 has no peer window (no ssh of its own): its page opens
        # that session's own terminal through the hub instead (task C8X3)
        method, rc = ("web-go", 0) if web_go(g, client, target) else ("unsupported", 3)
        if rc:
            toast(client, say("view_web_far"))
    elif far:
        # a session just opened elsewhere (`--want` from `fleet claude`, ⌘N's
        # REMOTE) may not be in the hub's rows here yet: waited for, not refused
        method, rc, fm, fl, extra = go_far(vid, fleet, g, target, meta, client, panel_entry=panel_entry,
                                           wait=None if how in ("want", "new") else 0)
        meta = dict(meta, machine=fm or meta.get("machine") or "", login=fl or meta.get("login") or "")
    elif not w:
        method, rc = "unavailable", 4
        toast(client, entry_unavailable(), draw_it=not panel_entry)
    else:
        if vid.startswith("wt-"):
            tm(*park_unmode(w))
        code = webterm_switch(vid, w)
        if code is None:
            code, _ = tm(*park_unmode(w) + [";"] + switch_args(client, g, w))
        if code:
            toast(client, say("view_open_elsewhere"))
        method, rc = ("select-window", 0) if code == 0 else ("gone", 4)
    if stub:
        if far_words and not (far and rc == 0 and far_deliver(meta.get("machine"), meta.get("login"), target,
                                                             far_words, fleet_stub.read(Path(stub) / "lang"))):
            fleet_stub.keep(stub, far_words)
        fleet_stub.close(tm, stub)
    ms = round((time.monotonic() - t0) * 1000, 1)
    rec = {"ts": round(time.time(), 3), "view": vid, "from": before, "to": target,
           "machine": meta.get("machine") or ("" if far else row.get("node") or ""),
           "login": meta.get("login") or ("" if far else getpass.getuser()),
           "method": method, "ms": ms, "how": how}
    rec.update(extra)
    log_switch(rec)
    if rc == 0 and far:
        tell_cur(g)
    if rc == 0 and record:
        hist_save(qo, vid, qo.visit(hist_load(qo, vid), target if not target.startswith("@") else w))
    return rc


def stub_handoff(stub, w, far):
    """go()'s first word when a new session's stub is up (T992) → (go on, words
    for another machine). Here: wait for the agent in window `w` to keep a paste,
    then give it what the person typed in the stub. Another machine's session:
    the stub frozen, its words carried there (far_deliver) once the 看台 is on it.
    (False, None): the stub is gone — the person closed it."""
    if far or not w:
        got = fleet_stub.freeze(tm, stub)
        return (False, None) if got is None else (True, got if any(x.strip() for x in got[0] + [got[1]]) else None)
    _, pane = tm("display-message", "-p", "-t", w, "#{pane_id}")
    if not pane.startswith("%"):
        return fleet_stub.alive(tm, stub), None
    return fleet_stub.handoff(tm, stub, pane), None


def far_deliver(machine, login, target, got, lang=""):
    """The stub's words to the machine the session runs on (T992): its own
    `fleet-remote-view.sh deliver` waits for the agent there and pastes — on the
    standing link, in a child of its own (the agent may take a minute). True when
    it was handed on; the far end's failure keeps the words as a notice itself."""
    if not machine or not login:
        return False
    pl = peerlink()
    sock = pl.up_sock(machine, login)
    if not sock:
        return False
    if os.environ.get("FLEET_STUB_DELIVER_FG") != "1" and os.fork():
        return True
    try:
        cmd = "bash %s/fleet-remote-view.sh deliver %s" % (pl.remote_bin(), shlex.quote(target))
        try:
            rc = subprocess.run(pl.ssh_cmd() + ["-S", sock, "-o", "ControlMaster=no", "-l", login,
                                                pl.link_host(machine, login), cmd],
                                input=json.dumps({"queued": got[0], "unsent": got[1]}), text=True,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                timeout=fleet_stub.ready_secs() + 30).returncode
        except (OSError, subprocess.SubprocessError):
            rc = 255
        if rc != 0:
            fleet_stub.keep("", got, lang)
    finally:
        if os.environ.get("FLEET_STUB_DELIVER_FG") != "1":
            os._exit(0)
    return True


def tell_cur(g):
    """The 看台's session in view, to its thin loop (issue #3489): the `cur` hook's
    own mode (fleet-remote-view.sh cur — the one writer of `cur=` and its OSC 7502).
    A switch between two sessions of one other machine stays in ONE peer window, so
    no session-window-changed says it."""
    code, sp = tm("display-message", "-p", "-t", "=%s:" % g, "#{socket_path}")
    if code != 0 or not sp:
        return
    try:
        subprocess.run(["bash", str(Path(__file__).absolute().parent / "fleet-remote-view.sh"), "cur",
                        str(views_dir()), sp, g], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, timeout=5)
    except (OSError, subprocess.SubprocessError):
        pass


def do(qo, verb, vid, client="", target=None, new=None):
    """⌘↓ ⌘↑ ⌘[ ⌘] in a 看台 — and C7's ⌘N (new) · ⌘Q (quit) · ⌃\\ (home: this
    machine's command line, EPIC T651 C3; ⌘\\ too) · shell (`--target <row>`: that
    session's, issue #3183). `new`: go_new's repo / agent / prompt (⌘P's ⚡ row,
    issue #3327)."""
    if verb == "home":
        return open_home_shell(qo, vid, client)
    if verb == "new":
        return go_new(qo, vid, client, **(new or {}))
    if verb == "land":
        return land(qo, vid, client)
    if verb == "quit":
        return quit_view(vid, client)
    if verb == "shell":
        return open_shell(qo, vid, client, target or None)
    row = view_row(vid)
    fleet = view_fleet(vid, row)
    if not fleet:
        return 2
    cur = current(vid, fleet)
    if verb in ("next", "prev"):
        # The list's order as last drawn (order.json, beside the history): a press
        # never waits for the row producer (~0.2 s); it refreshes after the switch.
        cached = order_load(vid)
        if cached:
            seq, metas = cached
            refresh = True
        else:
            items = entries(vid)
            seq, metas = order_save(vid, items)
            refresh = False
        if not seq:
            return 1
        # the current window may be listed by its window id or its worker id
        wins = windows(fleet)
        fid = wins.get(cur, ("",))[0]
        alias = "%s/%s" % (row.get("fuid", ""), fid) if fid else ""
        i = next((n for n, t in enumerate(seq) if t in (cur, alias)), -1)
        i = (i + (1 if verb == "next" else -1)) % len(seq) if i >= 0 else 0
        rc = go(qo, vid, seq[i], verb, client, metas.get(seq[i]) or {})
        if refresh:
            subprocess.Popen([sys.executable, qo.__file__, "view-order", "--view", vid], stdin=subprocess.DEVNULL,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        return rc
    if verb in ("back", "fwd"):
        h = hist_load(qo, vid)
        if not h["stack"]:
            return 1
        wins = windows(fleet)
        live = lambda k: k in wins or (not k.startswith("@") and "/" in k)
        key = qo.step(h, live, -1 if verb == "back" else 1)
        if not key:
            return 1
        rc = go(qo, vid, key, verb, client, record=False)
        if rc == 0:
            hist_save(qo, vid, qo.visit(h, key))
        return rc
    return 2


# --- ⌘N ⌘Q ⌃\ (issue #3004, EPIC #2999 C7) ----------------------------------------------

def land_pick(items):
    """(any, pick) for a first screen with nowhere named (task Q1A8): any — the
    person has a session up anywhere (the list's own count, counted_rows: the hub's
    board when fresh, so every machine's; a task record with no session yet is not
    one); pick — the most recently active of them (its `act`, ties in the list's
    order), one whose machine is not lost first. (False, None) ⇒ none at all."""
    rows = [e for e in counted_rows(items).values() if not e.get("record_only")]
    if not rows:
        return False, None
    order = {id(e): n for n, e in enumerate(items)}
    pool = [e for e in rows if not e.get("lost")] or rows
    return True, max(pool, key=lambda e: (int(e.get("act") or 0), -order.get(id(e), 0)))


def land_how():
    """FLEET_VIEW_LAND (the environment, else fleet.conf): `panel` (default) — ⌘P's
    list, its cursor on the pick · `last` — straight onto the pick · `new` — the
    old first screen, a new session every time."""
    how = (conf_word("FLEET_VIEW_LAND") or "panel").strip()
    return how if how in ("panel", "last", "new") else "panel"


def land(qo, vid, client=""):
    """The first screen of an attach with nowhere named to go back to (task Q1A8:
    a phone in Termius, `ssh` to the entry, `fleet connect`, a plain `fleet` whose
    last session is gone): a new session ONLY when the person has none anywhere;
    with one, ⌘P's panel opens on its client, the cursor on the most recently
    active (↵ goes back to it) — or, FLEET_VIEW_LAND=last, the 看台 goes there.
    An explicit new session (the panel's 「新会话」, ⌘N) is go_new as always."""
    how = land_how()
    if how == "new":
        return go_new(qo, vid, client)
    has, pick = land_pick(entries(vid))
    if not has:
        return go_new(qo, vid, client)
    fleet = view_fleet(vid)
    if not fleet:
        return 2
    g = "%s@view-%s" % (fleet, vid)
    if how == "last" and pick is not None and not pick.get("lost"):
        rc = go(qo, vid, pick["target"], "land", client,
                {k: pick.get(k) for k in ("machine", "login") if pick.get(k)})
        if rc in (0, 3):
            return rc
    # the panel needs the client on: an attach's first word comes before it is up
    clients = [client] if client else []
    for _ in range(20):
        if clients:
            break
        _, out = tm("list-clients", "-t", "=" + g, "-F", "#{client_name}")
        clients = [c for c in out.splitlines() if c]
        if not clients:
            time.sleep(0.25)
    if not clients:
        return 1
    c = clients[0]
    _, width = tm("display-message", "-p", "-c", c, "#{client_width}")
    narrow = not width.isdigit() or int(width) < NARROW
    me = os.path.normpath(os.path.abspath(qo.__file__))
    popup_sh = str(Path(me).parent / "dash-popup.sh")
    cmd = ("bash %s --client %s --no-inline --freeze -w %s -h %s --title view_title -- python3 %s --view %s "
           "--client %s --at %s >/dev/null 2>&1 || :") % (
        shlex.quote(popup_sh), shlex.quote(c), "100%" if narrow else "90%", "100%" if narrow else "80%",
        shlex.quote(me), shlex.quote(g), shlex.quote(c), shlex.quote(pick["target"]))
    rc, _ = tm("run-shell", "-b", "-t", g + ":", cmd.replace("#", "##"))
    return 0 if rc == 0 else 1


def go_new(qo, vid, client="", repo="", agent="", prompt="", draft="", t0="", stub=""):
    """go_new's road with a stub (T992): the stub's window is already on the
    screen (the panel opened it at the ↵); the road says how it goes on it, and
    go() hands the session the stub's words. A failure stays on the stub."""
    if not stub:
        return go_new_road(qo, vid, client, repo, agent, prompt, draft, t0)
    os.environ["FLEET_STUB_DIR"] = stub
    # where the box's starts go (T992): this machine when it has room, the hub's
    # placement only when it does not — FLEET_NEW_NODE (here-first · auto · local)
    node = (conf_word("FLEET_NEW_NODE") or "here-first").strip()
    if node in ("here-first", "auto", "local"):
        os.environ["FLEET_START_NODE"] = node
    fleet_stub.note_road(stub, os.getpid())
    fleet_stub.expect(stub)   # the plan and its usual times, on the stub at its next tick
    _NEW_SAID[:] = []
    rc = go_new_road(qo, vid, client, repo, agent, prompt, draft, t0)
    if rc != 0 and os.environ.get("FLEET_STUB_DIR"):
        # not handed off: the reason on the stub, which stays (esc ×2 closes it)
        said = (_NEW_SAID or [say("view_new_failed_fmt", say("view_new_exit_fmt", rc))])[-1]
        fleet_stub.status(tm, stub, "✗ " + said.lstrip("✗ "))
    return rc


# the last refusal go_new_road said (its stub shows it, T992)
_NEW_SAID = []


def go_new_road(qo, vid, client="", repo="", agent="", prompt="", draft="", t0=""):
    """⌘N (issue #3119): a NEW session — a no-repo one on this machine, in $HOME
    (dash-raw-session.sh --no-repo, the hub's own origin), then go() onto it: the
    pane is the agent's input. No session is special, so nothing here names a
    template. rc as go(); 3 when none opened (one line on the client).
    ⌘P's ⚡ row — the 「新会话」 box (issue #3327, T652) — names its two values:
    `repo` (--repo, else --no-repo) and `agent` (--agent, the box's selection);
    nothing is typed. `draft` (an older panel's words, left unsubmitted) is read
    one more version (compat-1v: 下一批删). Explicit `prompt` callers retain
    seeded starts.
    Every start is clocked (T684, fleet_timing.py's `session`): `t0` is the box's
    ↵ (`--t0`; none ⇒ now), carried down the road as FLEET_TIMING_T0 so each
    stage — record · placed · window · switched · ready · input — is its time
    since that ↵ (T716: `input`, the agent's input box, is the one judged)."""
    fleet = view_fleet(vid)
    if not fleet:
        return 2
    run = fleet_timing.Run("session", fleet_timing_t0(t0))
    os.environ["FLEET_TIMING_T0"] = "%.3f" % run.t0
    mode = new_authority(fleet, vid, repo) if repo and not prompt else ""
    if mode in ("hub", "legacy") and not os.environ.get("FLEET_AUTHORITY_SEEN"):
        # asked once a start (T716): the spawner takes this answer while it is fresh
        os.environ["FLEET_AUTHORITY_SEEN"] = "%s %d" % (mode, int(time.time()))
    if mode == "hub":
        # under hub authority a repo's start is a task record first (issue #4965):
        # a blank one (T652, EPIC T651 C1) is a record titled 「新会话」 with no first
        # turn, renamed by its first prompt. `draft` words: an older panel's send
        # (compat-1v: 下一批删)
        rc = bolt_task(vid, client, repo, agent, draft) if draft else bolt_blank(vid, client, repo, agent)
        if rc == 0:
            new_typeable(run, client)
        return rc
    seam = os.environ.get("FLEET_VIEW_NEW_CMD")
    argv = shlex.split(seam) if seam else ["bash", str(Path(__file__).absolute().parent / "dash-raw-session.sh")]
    chosen = bool(agent)    # the box names both (T670): its choice is the next box's default
    if not agent:
        agent, why = new_agent(fleet, vid)
        if why:
            toast(client, say("view_new_agent_fmt", why, agent.capitalize()), "info")
    named = ["--repo", repo] if repo else ["--no-repo"]
    named += (["--agent", agent] if agent else []) + (["--prompt", prompt] if prompt else [])
    named += ["--draft", draft] if draft else []
    secs = fenv("FLEET_VIEW_NEW_SECS", 60)
    # its refusal is drawn by dash-raw-session.sh itself (fleet_ui_fail) on THIS
    # client, tagged — said once, never re-said here over it (T675)
    tag = notice_tag()
    env = dict(os.environ, FLEET_NOTICE_TAG=tag, **({"FLEET_UI_CLIENT": client} if client else {}))
    try:
        p = subprocess.run(argv + ["--origin", "hub"] + named + ["--print", fleet],
                           stdin=subprocess.DEVNULL, capture_output=True, encoding="utf-8",
                           errors="replace", timeout=secs, env=env)
        rc, w = p.returncode, ((p.stdout.strip().splitlines() or [""])[-1].split("\t") + [""])[0].strip()
        why = new_why(p.stderr, rc)
    except subprocess.TimeoutExpired:
        rc, w, why = 1, "", say("view_new_timeout_fmt", "%g" % secs)
    except OSError as error:
        rc, w, why = 1, "", str(error)
    far = next((l.split("\t") for l in (p.stdout or "").splitlines() if l.startswith("REMOTE\t")), None) \
        if rc == 0 and not re.fullmatch(r"@[0-9]+", w) else None
    if far and len(far) >= 3 and far[2].strip():
        # the hub opened it on another machine (T716): the 看台 goes to it there
        if chosen and not prompt:
            new_remember(repo, agent)
        # its machine as the hub said it: the 看台 dials it at once, never waiting
        # for the hub's rows here to list the new session (BREAK-IT view-far-new-unlisted)
        went = go(qo, vid, far[2].strip(), "new", client, {"machine": far[1].strip()} if far[1].strip() else None)
        toast(client, say("view_new_remote_fmt", far[1].strip()), "info")
        return 0 if went in (0, 3) else went
    if rc == 0 and re.fullmatch(r"@[0-9]+", w):
        if chosen and not prompt:
            new_remember(repo, agent)
        went = go(qo, vid, w, "new", client)
        if went == 0:
            new_typeable(run, client)
        return went
    # the reason travels (issue #3458): the notice, and stderr — the ⚡ row's popup
    # shows `do new`'s last line, which was nothing, so the panel said no why. A
    # refusal dash-raw-session.sh already drew (its tag recorded) is not drawn again
    said = say("view_new_failed_fmt", why or say("view_new_exit_fmt", rc))
    _NEW_SAID.append(said)
    if not notice_seen(tag):
        toast(client, said, "error")
    print(said, file=sys.stderr, flush=True)
    return 3


def fleet_timing_t0(t0):
    """`do new --t0`'s ↵ (epoch seconds) when it is a recent number, else None (now)."""
    try:
        t = float(t0)
    except (TypeError, ValueError):
        return None
    return t if 0 <= time.time() - t < 600 else None


def new_typeable(run, client):
    """The 看台 is on the new session: `switched` under the run (T716 — `typeable`
    before); then the person's real wait, the agent's input box (`input`, which
    its relay writes), on the client: 「新会话 N 秒就能打字」. An agent whose
    input box the clock never sees within FLEET_VIEW_INPUT_WAIT (20 s) says
    nothing more — the switch's own time is not that number."""
    run.at("switched")
    secs = fenv("FLEET_VIEW_INPUT_WAIT", 20)
    # the wait is a child of its own: `do new` (its popup waits on it) ends now
    if secs <= 0 or os.environ.get("FLEET_VIEW_INPUT_WAIT_FG") != "1" and os.fork():
        return
    try:
        ms = fleet_timing.wait_seg("session", run.t0, "input", secs)
        if ms is not None:
            toast(client, say("view_new_timing_fmt", "%.1f" % (ms / 1000.0)), "info")
    finally:
        if os.environ.get("FLEET_VIEW_INPUT_WAIT_FG") != "1":
            os._exit(0)


def new_remember(repo, agent):
    """The box's session opened: its repo ("" = 不绑仓库) and agent are the next
    box's defaults — written by fleet-quick-dispatch.py, their one reader (T670).
    Under hub authority its own send remembers them."""
    try:
        subprocess.run([sys.executable, str(Path(__file__).absolute().parent / "fleet-quick-dispatch.py"),
                        "remember", "--repo", repo or "", "--agent", agent], stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
    except (OSError, subprocess.SubprocessError):
        pass


def authority_cache():
    return conf_dir() / "state" / "authority-seen.json"


def authority_seen(fleet, repo, secs):
    """A recent answer (T992): (mode, its epoch s) when it is younger than `secs`,
    else None. The panel asks as it opens (authority_prefetch) so the ↵ does not."""
    try:
        mode, at = json.loads(authority_cache().read_text(encoding="utf-8"))["%s\t%s" % (fleet, repo)]
        return (mode, float(at)) if mode in ("hub", "legacy", "frozen") and 0 <= time.time() - float(at) < secs \
            else None
    except (OSError, ValueError, KeyError, TypeError):
        return None


def authority_keep(fleet, repo, mode):
    if mode not in ("hub", "legacy", "frozen"):
        return
    path = authority_cache()
    try:
        seen = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        seen = {}
    seen["%s\t%s" % (fleet, repo)] = [mode, round(time.time(), 3)]
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_suffix(".%d" % os.getpid())
        tmp.write_text(json.dumps(seen), encoding="utf-8")
        os.replace(tmp, path)
    except OSError:
        pass


def authority_prefetch(fleet, vid, repo):
    """⌘P's panel, as it opens (off its first frame): the box's repo's authority,
    asked now unless asked in the last 20 s — so the 「新会话」 ↵ finds it fresh
    (go_new: the start's own ask was 1.4 s of its road, T992)."""
    if repo and authority_seen(fleet, repo, 20) is None:
        new_authority(fleet, vid, repo, cached=False)


def new_authority(fleet, vid, repo, cached=True):
    """The task authority a start of `repo` meets (fleet-quick-dispatch.py
    authority): hub · legacy · frozen, "" when it cannot tell — the old road.
    `cached`: an answer the panel got within FLEET_AUTHORITY_FRESH_SECS (30 —
    what the spawner's own gate trusts as fresh, T716) stands (T992)."""
    if cached:
        try:
            fresh = float(os.environ.get("FLEET_AUTHORITY_FRESH_SECS") or 30)
        except ValueError:
            fresh = 30.0
        got = authority_seen(fleet, repo, fresh) if fresh > 0 else None
        if got:
            # the spawner's gate reads its age, not this process's ↵
            os.environ["FLEET_AUTHORITY_SEEN"] = "%s %d" % (got[0], int(got[1]))
            return got[0]
    try:
        out = subprocess.run([sys.executable, str(Path(__file__).absolute().parent / "fleet-quick-dispatch.py"),
                              "authority", "--repo", repo, "--view", "%s@view-%s" % (fleet, vid)],
                             stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=30).stdout
    except (OSError, subprocess.SubprocessError):
        return ""
    mode = (out.strip().splitlines() or [""])[-1].strip()
    authority_keep(fleet, repo, mode)
    return mode


def bolt_task(vid, client, repo, agent, words):
    """go_new's repo + words under hub authority: the ⚡ row's own send (issue #4965)."""
    argv = [sys.executable, str(Path(__file__).absolute().parent / "fleet-quick-dispatch.py"), "send",
            "--title", words, "--repo", repo, "--view", "%s@view-%s" % (view_fleet(vid), vid), "--toast",
            "--draft"] + (["--agent", agent] if agent else []) + (["--client", client] if client else [])
    try:
        return 0 if subprocess.run(argv, stdin=subprocess.DEVNULL).returncode == 0 else 3
    except OSError:
        return 3


_QD = []


def quick_dispatch():
    """fleet-quick-dispatch.py as a module, loaded once (T992: in-process, not an
    interpreter of its own on every ⌘P start)."""
    if not _QD:
        spec = importlib.util.spec_from_file_location("fleet_quick_dispatch",
                                                      str(Path(__file__).absolute().parent / "fleet-quick-dispatch.py"))
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        mod.TEXT = mod.load_text()
        _QD.append(mod)
    return _QD[0]


def bolt_blank(vid, client, repo, agent):
    """go_new's blank repo session under hub authority (T652): `send --blank` —
    the record, then its session here, the 看台 onto it. rc as go_new.
    In-process (T992): its task_send here, not an interpreter of its own;
    FLEET_VIEW_BLANK_PROC=1 (a selftest's) runs it as `send --blank`."""
    if os.environ.get("FLEET_VIEW_BLANK_PROC") != "1":
        try:
            qd = quick_dispatch()
            ok, said = qd.task_send({"repo": repo, "agent": agent if agent in AGENTS else None, "blank": True,
                                     "via": "dispatch"}, "%s@view-%s" % (view_fleet(vid), vid), client)
        except Exception as error:  # noqa: BLE001 — never a start lost to the in-process road
            ok, said = None, str(error)
        if ok:
            return 0
        if ok is False:
            said = said or say("view_new_failed_fmt", say("view_new_exit_fmt", 1))
            _NEW_SAID.append(said)
            toast(client, said, "error")
            print(said, file=sys.stderr, flush=True)
            return 3
    argv = [sys.executable, str(Path(__file__).absolute().parent / "fleet-quick-dispatch.py"), "send", "--blank",
            "--repo", repo, "--view", "%s@view-%s" % (view_fleet(vid), vid)] + \
        (["--agent", agent] if agent else []) + (["--client", client] if client else [])
    try:
        p = subprocess.run(argv, stdin=subprocess.DEVNULL, capture_output=True, encoding="utf-8", errors="replace",
                           timeout=fenv("FLEET_VIEW_NEW_SECS", 60) + 120)
    except (OSError, subprocess.SubprocessError) as error:
        p = subprocess.CompletedProcess(argv, 1, "", str(error))
    if p.returncode == 0:
        return 0
    last = ((p.stdout or "").strip().splitlines() or (p.stderr or "").strip().splitlines() or [""])[-1]
    said = last or say("view_new_failed_fmt", say("view_new_exit_fmt", p.returncode))
    _NEW_SAID.append(said)
    toast(client, said, "error")
    print(said, file=sys.stderr, flush=True)
    return 3


def new_agent(fleet, vid):
    """⌘N names no agent: ("", "") = the fleet's default, as always. Only when the
    admin's allowlists block one (issue #3826 — fleet_agent_allow.py's cached
    verdict, no hub on the fast path) is ⌘T's rule asked (fleet-quick-dispatch.py
    agent): the default if usable, else the usable one + why, which ⌘N says."""
    try:
        sys.path.insert(0, str(Path(__file__).absolute().parent))
        import fleet_agent_allow
        if not fleet_agent_allow.blocked():
            return "", ""
        out = subprocess.run([sys.executable, str(Path(__file__).absolute().parent / "fleet-quick-dispatch.py"),
                              "agent", "--view", "%s@view-%s" % (fleet, vid)], stdin=subprocess.DEVNULL,
                             capture_output=True, text=True, timeout=15).stdout
        got = json.loads((out.strip().splitlines() or ["{}"])[-1])
    except Exception:       # never let the check stop a new session
        return "", ""
    a, why = got.get("agent") or "", got.get("why") or ""
    return (a, why) if why and a in AGENTS else ("", "")


def new_why(err, rc):
    """dash-raw-session.sh's reason for not opening: its last stderr line (a refusal
    is `dash-raw-session: <why>`), the prefix off; "" when it said nothing."""
    lines = [ln.strip() for ln in (err or "").splitlines() if ln.strip()]
    if rc == 0 or not lines:
        return ""
    return re.sub(r"^dash-raw-session:\s*", "", lines[-1])


def quit_view(vid, client=""):
    """⌘Q: tell the thin loop on the person's computer this connection is over
    (`ESC ] 7502 ; quit ; token=… BEL` on the client's own tty, the token its
    attach registered — 约定 10), then detach: ssh ends 0 and the loop exits."""
    row = view_row(vid)
    fleet = view_fleet(vid, row)
    if not fleet:
        return 2
    g = "%s@view-%s" % (fleet, vid)
    if client:
        _, tty = tm("display-message", "-p", "-c", client, "#{client_tty}")
    else:
        _, out = tm("list-clients", "-t", "=" + g, "-F", "#{client_tty}")
        tty = (out.splitlines() or [""])[0]
    token = row.get("token") or ""
    if token and re.fullmatch(r"[A-Za-z0-9._:-]{1,128}", token) and tty.startswith("/dev/"):
        try:
            fd = os.open(tty, os.O_WRONLY | os.O_NOCTTY)
            try:
                os.write(fd, ("\x1b]7502;quit;token=%s\x07" % token).encode())
            finally:
                os.close(fd)
        except OSError:
            pass
    rc, _ = tm("detach-client", *(["-t", client] if client else ["-s", "=" + g]))
    return 0 if rc == 0 else 1


def far_name(fleet, wid):
    """A far session's name as the hub's rows say it (global/remote_<fleet>, field 8)."""
    try:
        for line in (dash_global() / ("remote_" + fleet)).read_text().splitlines():
            f = line.split(US)
            if f[0] == "wid:" + wid and len(f) > 7 and f[7].strip():
                return f[7].strip()
    except OSError:
        pass
    return wid.rsplit("/", 1)[-1]


def far_agent(fleet, wid):
    """A far session's agent as the hub's rows say it (global/remote_<fleet>,
    field 7): claude · codex, '' when the row is not there (issue #4184)."""
    try:
        for line in (dash_global() / ("remote_" + fleet)).read_text().splitlines():
            f = line.split(US)
            if f[0] == "wid:" + wid and len(f) > 6:
                return f[6].strip()
    except OSError:
        pass
    return ""


def open_shell(qo, vid, client="", target=None, meta=None):
    r"""⌃\ (#2744's meaning, in a 看台): a SESSION's shell — a login shell on
    the machine it runs on, as its login, in the directory its agent is in right
    now (the agent pane's, else `@worktree`, else $HOME — issue #3183) — a window
    of the 看台's group marked `@view_shell <machine>@<login>:<worker id>` +
    `@peer_view <view>` (rv_peer_sweep takes it with the 看台), one a session.
    `target` (the panel's lit row, issue #3183): that session, on screen or not —
    `@<window>`, a worker id (`wid:` optional) or a bare `@fleet_id`; `meta` its
    machine / login when the row knows them. None: the session in view, and in
    its shell the next ⌃\ is back on the session. Another machine's rides C5's
    standing link (`ssh -S <link> -tt … fleet-remote-view.sh shell-here <wid>`);
    a session reaped takes its shell along, never the other way. No session in
    view: the home shell (open_home_shell). rc 0 · 3 that session is gone (a line
    on the client)."""
    row = view_row(vid)
    fleet = view_fleet(vid, row)
    if not fleet:
        return 2
    g = "%s@view-%s" % (fleet, vid)
    # Web PTYs share the persistent personal home shell (C4), not a shell
    # whose lifetime is a disposable view. The second press returns to the
    # selected worker; direct native clients keep their existing shell road.
    _, home = tm("display-message", "-p", "-t", "=" + g + ":", "#{@view_web_home}")
    if home:
        _, current = tm("display-message", "-p", "-t", "=" + g + ":", "#{window_id}")
        if current == home:
            _, dest = tm("display-message", "-p", "-t", "=" + g + ":{last}", "#{window_id}")
        else:
            dest = home
        code = webterm_switch(vid, dest)
        if code is None:
            code, _ = tm("select-window", "-t", "=%s:%s" % (g, dest))
        return 0 if code == 0 else 3
    here, me = here_label(row), getpass.getuser()
    if target:
        t = target[4:] if target.startswith("wid:") else target
        if not t.startswith("@") and "/" not in t:
            # a bare @fleet_id: this fleet's window carrying it
            t = next((w for w, v in windows(fleet).items() if v[0] == t), "")
        w, far = resolve(vid, t, row, fleet) if t else ("", False)
        if far:
            m, l = far_where(t, meta, fleet, here)
            if not m:
                toast(client, say("view_gone"))
                return 3
            if not l:
                toast(client, say("view_far_login_fmt", m))
                return 3
            m, l, wid, name, prog = m, l, t, far_name(fleet, t), "far"
        else:
            rc, wname = tm("display-message", "-p", "-t", w, "#{window_name}") if w else (1, "")
            if rc != 0 or w not in windows(fleet):
                toast(client, say("view_gone"))
                return 3
            m, l, wid, name, prog = here, me, w, TAG_RE.sub("", wname).strip() or w, "here"
    else:
        rc, out = tm("display-message", "-p", "-t", "=%s:" % g,
                     "#{window_id}|#{@fleet_id}|#{@peer_node}|#{@peer_login}|#{@peer_cur}|#{@view_shell}|#{window_name}")
        if rc != 0 or not out:
            return 2
        w, fid, pnode, plogin, pcur, vsh, wname = (out.split("|") + [""] * 7)[:7]
        if vsh:
            code, _ = tm("last-window", "-t", "=" + g)
            return 0 if code == 0 else 1
        if pcur.startswith("wid:") and pnode:
            if not plogin:
                # a peer window that names no login: never this home's as a guess
                toast(client, say("view_far_login_fmt", pnode))
                return 3
            m, l, wid, name, prog = pnode, plogin, pcur[4:], far_name(fleet, pcur[4:]), "far"
        elif fid:
            m, l, wid, name, prog = here, me, w, TAG_RE.sub("", wname).strip() or w, "here"
        else:
            return open_home_shell(qo, vid, client)
    return shell_window(qo, vid, client, fleet, g, prog, m, l, wid, name)


def open_home_shell(qo, vid, client=""):
    r"""⌘\ · ⌃\ (EPIC T651 C3): the command line of the machine this 看台 lives on —
    this login's login shell in $HOME, from any screen, with no session and no
    hub. ONE window of the 看台's group, marked `@view_shell home`: open ⇒ go to
    it; on it ⇒ back to where you were. A web PTY's persistent home shell (C4)
    keeps its own road (open_shell). rc 0 · 1 the window would not open · 2 no 看台."""
    row = view_row(vid)
    fleet = view_fleet(vid, row)
    if not fleet:
        return 2
    g = "%s@view-%s" % (fleet, vid)
    _, out = tm("display-message", "-p", "-t", "=" + g + ":", "#{@view_web_home}|#{@view_shell}")
    web, vsh = (out.split("|") + [""])[:2]
    if web:
        return open_shell(qo, vid, client)
    if vsh == "home":
        code, _ = tm("last-window", "-t", "=" + g)
        return 0 if code == 0 else 1
    return shell_window(qo, vid, client, fleet, g, "home", here_label(row), getpass.getuser(), "", "")


def shell_window(qo, vid, client, fleet, g, prog, m, l, wid, name):
    r"""The ⌃\ window itself: the one already open for this key in this 看台, else a
    new window running `view-shell <prog>` — a session's (`<machine>@<login>:<wid>`)
    or the home shell (`home`)."""
    key = "%s@%s:%s" % (m, l, wid) if wid else "home"
    _, lst = tm("list-windows", "-t", "=" + fleet, "-F", "#{window_id}|#{@view_shell}|#{@peer_view}")
    for line in lst.splitlines():
        sw, sk, sv = (line.split("|") + ["", ""])[:3]
        if sk == key and sv == vid:
            tm(*switch_args(client, g, sw))
            return 0
    pane = "exec python3 %s view-shell %s %s %s %s --view %s" % (
        shlex.quote(os.path.abspath(qo.__file__)), prog, shlex.quote(m), shlex.quote(l), shlex.quote(wid or "-"), shlex.quote(vid))
    title = say("view_shell_title_fmt", name, m) if wid else say("view_shell_home_fmt", m)
    rc, sw = tm("new-window", "-P", "-F", "#{window_id}", "-t", "=%s:" % g, "-c", os.path.expanduser("~"),
                "-n", title[:60], pane)
    if rc != 0 or not sw.startswith("@"):
        toast(client, say("view_shell_failed_fmt", m), "error")
        return 1
    tm("set-option", "-w", "-t", sw, "@fleet_role", "panel", ";",
       "set-option", "-w", "-t", sw, "@view_shell", key, ";",
       "set-option", "-w", "-t", sw, "@peer_view", vid, ";",
       "set-option", "-w", "-t", sw, "automatic-rename", "off", ";",
       "set-option", "-w", "-t", sw, "allow-rename", "off", ";",
       "set-option", "-w", "-t", sw, "pane-border-status", "off")
    return 0


def wait_key(text):
    sys.stdout.write("\r\n" + text + "\r\n")
    sys.stdout.flush()
    try:
        import termios
        import tty
        old = termios.tcgetattr(0)
        tty.setraw(0)
        try:
            os.read(0, 1)
        finally:
            termios.tcsetattr(0, termios.TCSADRAIN, old)
    except Exception:  # noqa: BLE001 — no terminal: just end
        pass


def login_shell():
    import pwd
    sh = os.environ.get("SHELL") or ""
    if not os.access(sh, os.X_OK):
        try:
            sh = pwd.getpwuid(os.getuid()).pw_shell
        except KeyError:
            sh = "/bin/sh"
    return sh or "/bin/sh"


def agent_dir(w):
    """Where a session's agent is right now (issue #3183): the cwd its last Bash
    call left (`@agent_cwd`, stamped by set-claude-state.sh — Claude Code never
    chdirs its process), else its pane's `pane_current_path` — the pane the
    wrapper started, else the window's first, never a shell beside it — else the
    window's `@worktree`; "" when none is a directory. fleet-remote-view.sh
    shell-here keeps the same order."""
    _, out = tm("list-panes", "-t", w, "-F", "#{@agent_cwd}\t#{pane_current_path}\t#{pane_start_command}")
    panes = [(ln.split("\t") + ["", ""])[:3] for ln in out.splitlines() if ln]
    pick = next((p for p in panes if "fleet-session-wrap" in p[2]), panes[0] if panes else ["", "", ""])
    for d in pick[:2]:
        if d and os.path.isdir(d):
            return d
    _, wt = tm("display-message", "-p", "-t", w, "#{@worktree}")
    return wt if wt and os.path.isdir(wt) else ""


def shell_pane(vid, prog, m, l, wid):
    r"""`view-shell` — the ⌃\ window's program. here: the session's window (wid)
    in this fleet; its directory, a login shell there, HUP'd when that window goes.
    far: a channel on C5's link into the far machine's `shell-here`. home: $HOME."""
    bin_dir = str(Path(__file__).absolute().parent)
    path = os.path.expanduser("~/.local/bin") + ":" + bin_dir + ":" + os.environ.get("PATH", "")
    env = {k: v for k, v in os.environ.items() if k != "FLEET_WORKER_CRED"}
    env["PATH"] = path
    if prog == "far":
        pl = peerlink()
        sock, waited = "", 0.0
        while not sock and waited <= fenv("FLEET_VIEW_SHELL_WAIT", 10):
            sock = pl.up_sock(m, l)
            if not sock:
                if waited == 0:
                    sys.stdout.write(say("view_peer_wait_fmt", m) + "\r\n")
                    sys.stdout.flush()
                time.sleep(0.5)
                waited += 0.5
        if not sock:
            wait_key(say("view_shell_nolink_fmt", m))
            return 1
        cmd = "bash %s/fleet-remote-view.sh shell-here %s" % (pl.remote_bin(), shlex.quote(wid))
        rc = subprocess.call(pl.ssh_cmd() + ["-S", sock, "-o", "ControlMaster=no", "-tt", "-l", l,
                                             pl.link_host(m, l), cmd], env=env)
        if rc == 3:
            wait_key(say("view_shell_gone_fmt", m))
        elif rc == 255:
            wait_key(say("view_shell_nolink_fmt", m))
        return 0
    d = os.path.expanduser("~")
    if prog == "here":
        d = agent_dir(wid) or d
        # `codex` / `claude` here (issue #3463): the session's own agent is said
        # back to it (fleet-session-shell-agent.sh) — a bare one has no fleet login
        env["FLEET_SESSION_SHELL_WIN"] = wid
        env["PATH"] = bin_dir + "/session-shell:" + path
    sh = login_shell()
    pid = os.fork()
    if pid == 0:
        try:
            os.chdir(d)
        except OSError:
            pass
        env["PWD"] = d
        os.execve(sh, [sh, "-l"], env)
    if prog != "here":
        return rc_wait(pid)
    # the session's window gone (reaped, moved): its shell goes with it
    every = fenv("FLEET_SESSION_SHELL_WATCH", 5)
    while True:
        done, st = os.waitpid(pid, os.WNOHANG)
        if done:
            return 0
        time.sleep(every)
        rc, out = tm("list-windows", "-a", "-F", "#{window_id}")
        if rc == 0 and wid not in out.split():
            try:
                os.kill(pid, signal.SIGHUP)
            except OSError:
                pass
            return rc_wait(pid)


def rc_wait(pid):
    try:
        os.waitpid(pid, 0)
    except OSError:
        pass
    return 0


# --- the key tables (conf/tmux-view.conf) ------------------------------------------------

ROOT_RE = re.compile(r"^(bind-key(?:\s+-r)?)\s+-T\s+root\s")


def key_extra(store=True):
    """The client keys this server binds (issue #3185): the union of every attach's
    FLEET_KEYS_EXTRA (fleet_keys.carried, in the attach's environment) — kept as the
    server option `@fleet_view_keys_extra`, so a conf re-source (no attach, no env)
    binds them again, and a phone attaching with none leaves the Mac's in place. A
    code no client's profile sends is bound to nothing that arrives."""
    _, have = tm("show-options", "-gqv", "@fleet_view_keys_extra")
    words = have.split()
    for w in (os.environ.get("FLEET_KEYS_EXTRA") or "").split():
        if w not in words:
            words.append(w)
    if store and " ".join(words) != have.strip():
        tm("set-option", "-g", "@fleet_view_keys_extra", " ".join(words))
    return " ".join(words)


def tkey(key):
    """A tmux key name as a bind-key argument."""
    return "'%s'" % key if not re.match(r"^[A-Za-z0-9-]+$", key) else key


def key_lines(me, extra=None, browser=False):
    """The commands that rebuild both tables: root copied into fleet-view, then the
    看台's keys (issue #3185, EPIC #3178 C7; T685) — by default ONE action, the
    panel: its ⌘ code (User927, ⌘P on the client) and the phone keys FLEET_KEY_PHONE
    (F12 · ⌃] p, T705 — iTerm2's F12 arrives as User933 and goes on to the pane); then what the person added — the clients' FLEET_KEYS_EXTRA (key_extra:
    a ⌘ chord → its action's code, any other chord → that tmux key) and this
    machine's FLEET_KEYS_PHONE_EXTRA (`ctrl+]n=next` → ⌃] n); ⌃] ⌃] always sends
    one ⌃] on. Every other code (the retired ⌘ keys an older profile still sends)
    is caught as a user key and bound to nothing: swallowed."""
    import fleet_keys
    rc, root = tm("list-keys", "-T", "root")
    lines = ["unbind-key -q -a -T fleet-view", "unbind-key -q -a -T fleet-view-pfx"]
    for line in root.splitlines() if rc == 0 else []:
        if ROOT_RE.match(line):
            lines.append(ROOT_RE.sub(r"\1 -T fleet-view ", line, count=1))
    keymap = lambda what: subprocess.run(["bash", str(Path(me).parent / "dash-keymap.sh"), "--panel", "switch", what],
                                         capture_output=True, text=True, timeout=5).stdout
    try:
        table = keymap("list")
        defaults = keymap("default").split()
    except (OSError, subprocess.TimeoutExpired):
        table, defaults = "", ["quickopen"]
    codes = {t.split()[0]: t.split()[3] for t in table.splitlines() if len(t.split()) >= 5}
    # the codes too (conf/tmux-view.conf sets the same, idempotent); 924 926 930 retired
    lines += ['set-option -s user-keys[%s] "\\e[%s~"' % (c, c)
              for c in sorted(set(codes.values()) | {"924", "926", "930"} | {p[2] for p in fleet_keys.ITERM_PASS})
              if c.isdigit()]
    size = lambda pc: "#{?#{e|<:#{client_width},%d},100%%,%d%%}" % (NARROW, pc)
    popup = str(Path(me).parent / "dash-popup.sh")
    direct = direct_popup(me)

    def cmd_of(action, forward="", door=False):
        verb = "do " + action if action in fleet_keys.CODELESS else VIEW_ACTIONS.get(action)
        if verb == "forward":
            forward = forward or action
        if forward:
            verb = "popup"
        if verb == "popup" and direct and not forward and not door:
            # ⌘P straight into its popup (T890): the connector hands the terminal to
            # the resident panel, else runs this same panel itself
            return direct
        if verb == "popup":
            # through the one popup door (dash-popup.sh, issue #3044), from a
            # run-shell, which expands the formats — the old client's road too.
            # Narrower than NARROW columns (a phone, C9): the whole screen.
            # --freeze: the session behind holds still while the list is up — tmux
            # 3.7c bleeds a pane's wrapped CJK through any popup (issue #3058)
            return ("run-shell -b \"bash '%s' --client '#{client_name}' --no-inline --freeze -w %s -h %s --title view_title "
                    "-- python3 '%s' --view '#{session_name}' --client '#{client_name}'%s "  # view-ok: the key's own session IS the 看台
                    ">/dev/null 2>&1 || :\"") % (popup, size(90), size(80), me,
                                                  " --forward %s" % forward if forward else "")
        if verb:
            return ("run-shell -b \"python3 '%s' %s --view '#{session_name}' --client '#{client_name}' "  # view-ok: the 看台
                    ">/dev/null 2>&1 || :\"") % (me, verb)
        return ""

    binds = {}      # (table, key) → command; a later layer wins a key it names again

    def bind(table, key, action, forward=""):
        c = cmd_of(action, forward)
        if c and key:
            binds[(table, key)] = c

    def bind_chord(chord, action):
        if fleet_keys.is_cmd(chord):
            code = codes.get(action, "")
            if code.isdigit():
                bind("fleet-view", "User%s" % code, action)
            elif code == "x1c":
                # ⌘\ sends ⌃\'s byte (dash-keymap.sh): it arrives as ⌃\
                tk = fleet_keys.tmux_key(fleet_keys.HOME_CHORD)
                bind(tk[0], tk[1], action)
        else:
            tk = fleet_keys.tmux_key(chord)
            if tk and tk != ("fleet-view", PFX_KEY) and tk != ("fleet-view-pfx", PFX_KEY):
                bind(tk[0], tk[1], action)

    known = set(VIEW_ACTIONS) | set(fleet_keys.CODELESS)
    for action in defaults:                                   # ⌘P: User927, whatever chord the client picked
        if action in VIEW_ACTIONS and codes.get(action, "").isdigit():
            bind("fleet-view", "User%s" % codes[action], action)
    for chord in fleet_keys.phone():                          # ⌃] p
        bind_chord(chord, "quickopen")
    carried = key_extra() if extra is None else extra
    for action, chord in fleet_keys.pairs(carried, known):
        bind_chord(chord, action)
    for action, chord in fleet_keys.pairs(fleet_keys.phone_extra(), known):
        bind_chord(chord, action)
    # ⌃\ is the terminal's again (T685) — sent on to the pane — unless the person
    # bound it (home=ctrl+\\ or ⌘\); a web PTY's persistent home shell (EPIC T651
    # C4) keeps its own road
    shell_key = fleet_keys.tmux_key(fleet_keys.HOME_CHORD)
    fallback = binds.get(shell_key, "send-keys 'C-\\'")
    binds[shell_key] = "if-shell -F '#{@view_web_home}' { %s } { %s }" % (cmd_of("shell"), fallback)
    # a click on the message row (T701, #[range=user|inbox]) opens ⌘P's 消息 — every
    # other status click stays root's own
    stock = next((l.split("MouseDown1Status", 1)[1].strip() for l in lines
                  if l.startswith("bind-key") and " -T fleet-view " in l and re.search(r"\sMouseDown1Status\s", l)), "")
    page = ("run-shell -b \"bash '%s' --client '#{client_name}' --no-inline --freeze -w %s -h %s --title notice_page_title "
            "-- python3 '%s' page --view '#{session_name}' --client '#{client_name}' >/dev/null 2>&1 || :\"") % (  # view-ok: the 看台
        popup, size(90), size(80), str(Path(me).parent / "fleet_notice.py"))
    binds[("fleet-view", "MouseDown1Status")] = "if-shell -F '#{==:#{mouse_status_range},inbox}' { %s }%s" % (
        page, " { %s }" % stock if stock else "")
    # ⌃] x (task EQBE): the message on the 看台's line marked read, the line
    # redrawn at once — a terminal with ⌘ and a phone alike
    binds[("fleet-view-pfx", "x")] = (
        "run-shell -b \"python3 '%s' dismiss >/dev/null 2>&1; tmux refresh-client -S -t '#{client_name}' "
        ">/dev/null 2>&1 || :\"") % str(Path(me).parent / "fleet_notice.py")
    # F12 from iTerm2 (T705): its `fleet` profile sends the code, not F12 — the
    # session's key, handed on; the phone's F12 is FLEET_KEY_PHONE's, above
    for chord, _k, code in fleet_keys.ITERM_PASS:
        binds[("fleet-view", "User%s" % code)] = "send-keys %s" % fleet_keys.tmux_key(chord)[1]
    _OURS[0] = {tk for tk in binds if tk[0] == "fleet-view"}
    for (table, key), c in binds.items():
        lines.append("bind-key -T %s %s %s" % (table, tkey(key), c))
    lines.append("bind-key -T fleet-view %s switch-client -T fleet-view-pfx" % PFX_KEY)
    lines.append("bind-key -T fleet-view-pfx %s send-keys %s" % (PFX_KEY, PFX_KEY))
    # A browser may switch only through the controller's transaction. Root
    # and prefix include unfenced next-window, select-pane and command-prompt.
    if browser:
        lines += ["unbind-key -q -a -T fleet-webterm", "unbind-key -q -a -T fleet-webterm-pfx",
                  "bind-key -T fleet-webterm Any send-keys",
                  "bind-key -T fleet-webterm User927 " + cmd_of("quickopen", door=True),
                  "bind-key -T fleet-webterm 'C-\\' " + cmd_of("shell"),
                  "bind-key -T fleet-webterm C-] switch-client -T fleet-webterm-pfx",
                  "bind-key -T fleet-webterm-pfx p " + cmd_of("quickopen", door=True),
                  "bind-key -T fleet-webterm-pfx C-] send-keys C-]",
                  # root's own wheel (iTerm2's 看台 has it): an app that asked for the
                  # mouse — Claude Code's fullscreen transcript, no tmux history —
                  # scrolls itself; only a plain pane goes into copy-mode (C8X3)
                  "bind-key -T fleet-webterm WheelUpPane if-shell -F '#{||:#{pane_in_mode},#{mouse_any_flag}}'"
                  " { send-keys -M } { copy-mode -e }",
                  "bind-key -T fleet-webterm WheelDownPane send-keys -M"]
    return lines


def direct_popup(me):
    """The bind that opens ⌘P's panel with no shell before it (T890) — `ccquota
    panel attach` in fleet-popup-lib.sh's fleet_popup_bind frame — or "" when this
    install has no connector (no bin/ccquota beside us, or one without `panel`) or
    FLEET_PANEL_SERVER=0: the key keeps the popup door (dash-popup)."""
    if os.environ.get("FLEET_PANEL_SERVER", "1") == "0" or not me:
        return ""
    here = Path(me).parent
    cq = os.environ.get("FLEET_PANEL_CONNECTOR") or str(here / "ccquota")
    try:
        ok = subprocess.run([cq, "panel", "probe"], capture_output=True, text=True, timeout=5).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return ""
    if ok != "panel 1":
        return ""
    try:
        out = subprocess.run(["bash", "-c", '. "$1"; shift; fleet_popup_bind "$@"', "-",
                              str(here / "fleet-popup-lib.sh"), str(NARROW), "90%", "80%",
                              cq, "panel", "attach", "--", "python3", me],
                             capture_output=True, text=True, timeout=5).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ""
    return out.strip()


def our_keys(lines):
    """The fleet-view keys a build binds beyond its root copy (the copy check skips them)."""
    return {k for t, k in _OURS[0]} if _OURS[0] is not None else set()


_OURS = [None]


def keys_sig(lines):
    """What a build of the tables says it is: a hash of its commands, stamped as
    the server's `@fleet_view_keys_sig` (issue #3085)."""
    import hashlib
    return hashlib.sha1("\n".join(lines).encode("utf-8")).hexdigest()[:16]


def view_keys(me, if_stale=False, browser=False):
    """Rebuild both tables. --if-stale (attach --thin, every attach): only when
    fleet-view exists and either its copy of root no longer IS root — a personal
    conf re-sourced after the fleet's moved root, and the 看台's mouse with it — or
    it was built by another version's key_lines (its `@fleet_view_keys_sig` is not
    this build's): a release that changed a bind (#3058's --freeze) reached a
    server whose conf it never re-sourced, and ⌘P kept the old popup (issue #3085)."""
    if if_stale:
        rc, fv = tm("list-keys", "-T", "fleet-view")
        _, root = tm("list-keys", "-T", "root")
        if rc != 0 or not fv:
            return 0          # never loaded here: attach --thin adds no table (C1's rule)
        lines = key_lines(me, browser=browser)
        sig = keys_sig(lines)
        ours = our_keys(lines) | {"C-]"}
        norm = lambda line: " ".join(line.split())
        def key_of(line):
            f = line.split()
            i = f.index("-T") + 2 if "-T" in f else len(f)
            return f[i].replace("\\\\", "\\") if i < len(f) else ""
        copy = sorted(norm(ROOT_RE.sub(r"\1 -T root ", l.replace(" -T fleet-view ", " -T root ", 1)))
                      for l in fv.splitlines() if key_of(l) not in ours)
        want = sorted(norm(l) for l in root.splitlines() if key_of(l) not in ours)
        _, have = tm("show-options", "-gqv", "@fleet_view_keys_sig")
        if have.strip() == sig and copy == want:
            return 0
    else:
        lines = key_lines(me, browser=browser)
        sig = keys_sig(lines)
    import tempfile
    fd, tmp = tempfile.mkstemp(prefix="fleet-view-keys.", suffix=".conf")
    try:
        with os.fdopen(fd, "w") as out:
            out.write("\n".join(lines + ["set-option -g @fleet_view_keys_sig %s" % sig]) + "\n")
        rc, _ = tm("source-file", tmp)
        return rc
    finally:
        try:
            os.unlink(tmp)
        except OSError:
            pass


# --- a row's actions: Tab (issue #3181, EPIC #3178 C3) ----------------------------------
#
# THE table (共同约定 2): every thing the old sidebar's row menu did to a session
# (fleet_view.py ACTIONS) is one ACTIONS entry — `id` · `label(row)` · `when(row)`
# · `local(row, answer)` · `far(row, answer)` (C4 fills it; None = not on another
# machine's row yet) · `ask` (None | "text" | "key" | "choice": the question the
# panel's bottom line asks first). `local` / `far` return the argv of the SAME
# script the sidebar ran (nothing re-implemented), or a verb this module does
# itself (go · shell · resume). The popup's Tab menu, `view-menu` and `view-act`
# (C2's command line) all read this one table. A row is the list's entry (entries())
# plus what its window says now (facts()).

def act_bin():
    """Where the actions' scripts are: beside this file (FLEET_VIEW_ACT_BIN — the
    selftest's stubs)."""
    return Path(os.environ.get("FLEET_VIEW_ACT_BIN") or Path(__file__).absolute().parent)


def sh(name, *args):
    return ["bash", str(act_bin() / name)] + [str(a) for a in args]


def facts(fleet, e):
    """What a local row's window says now: pin · agent · the
    needs kind · @fleet_id · its name · the wrapper's page up · its PR."""
    t = e.get("target") or ""
    if e.get("far"):
        # another machine's: what it asks is all the panel needs to know (a
        # permission prompt is y / n; fleet-row-remote.sh reads the rest), and
        # which agent it runs — 换 Codex / 换 Claude names the other (issue #4184)
        return {"needs": ("perm" if e.get("detail") == "perm" else "ask") if e.get("state") == "needs" else "",
                "pin": e.get("group") == "pin", "agent": far_agent(fleet, t) or "claude",
                "resume_wid": far_reopen_wid(fleet, e) if far_reopen_row(e) else ""}
    if not t.startswith("@"):
        return {}
    rc, out = tm("display-message", "-p", "-t", t, "#{window_id}|#{@pin}|"
                 "#{@cc_agent}|#{@claude_needs}|#{@fleet_id}|#{window_name}|#{@wrap_exit_rc}|#{pane_id}|#{@task}|#{@task_execution}")
    f = (out.split("|") + [""] * 10)[:10] if rc == 0 else [""] * 10
    if f[0] != t:     # tmux answers a gone id with another window's format
        return {"gone": True}
    pr, pr_url = task_pr(fleet, f[8])
    return {"pin": f[1] == "1", "agent": f[2] or "claude", "needs": f[3],
            "fid": f[4], "wname": f[5], "page": f[6] != "", "pane": f[7], "pr": pr, "pr_url": pr_url,
            "task": f[8] or e.get('task') or '', "task_execution": f[9]}


PR_REF = re.compile(r"^([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#([1-9][0-9]*)$")


def task_pr(fleet, task):
    """A session's PR, off its hub task record (issue #4902): (`#N`, its URL), or
    ("?", "") when the hub did not answer — the row says it does not know, it
    never asks GitHub — or ("", "") for no record, no PR on it, or no hub here
    (fleet-task-record.sh exit 3). FLEET_VIEW_PR_TIMEOUT (3 s) bounds the read."""
    if not re.match(r"^T[1-9][0-9]*$", task or ""):
        return "", ""
    secs = fenv("FLEET_VIEW_PR_TIMEOUT", 3)
    env = dict(act_env(fleet), FLEET_HUB_TIMEOUT=str(secs))
    try:
        seam = os.environ.get("FLEET_VIEW_TASK_GET", "")
        p = subprocess.run(seam.split() + [task] if seam else sh("fleet-task-record.sh", "get", task),
                           capture_output=True, text=True,
                           timeout=secs + 1, env=env, stdin=subprocess.DEVNULL)
    except (OSError, subprocess.TimeoutExpired):
        return "?", ""
    if p.returncode == 3:
        return "", ""
    try:
        rec = json.loads(p.stdout) if p.returncode == 0 else None
    except ValueError:
        rec = None
    if not isinstance(rec, dict):
        return "?", ""
    m = PR_REF.match(str((rec.get("task") or {}).get("pr") or ""))
    if not m:
        return "", ""
    return "#" + m.group(2), "https://github.com/%s/pull/%s" % (m.group(1), m.group(2))


def pr_label(r):
    if r.get("pr") == "?":
        age = hub_age()
        return say("view_act_pr_unknown_fmt", max(1, int(age) // 60)) if age is not None and age > 60 \
            else say("view_act_pr_unknown")
    return say("view_act_pr_fmt", r.get("pr"))


def live(r):
    return not r.get("far") and not r.get("gone") and r.get("state") not in ("exited",)


def ended(r):
    return bool(r.get("ended") or r.get("gone")) or (r.get("sec") == "gone" and not r.get("list_folded"))


def other_agent(r):
    return "Claude" if r.get("agent") == "codex" else "Codex"


REAP_CHOICES = (("merged", "reap_menu_merged"), ("done:15m", "reap_menu_done_15m"), ("loop-end", "reap_menu_loop_end"),
                ("at", "reap_menu_at"), ("keep", "reap_menu_keep"))


def reap_choices(r, fleet):
    cur = (r.get("reap") or "").partition(":")[0]
    return [(v, ("● " if cur and cur == v.partition(":")[0] else "") + say(k)) for v, k in REAP_CHOICES]


def answer_ask(r):
    """A permission prompt is y / n, a question its option number(s); anything
    else (a login, a blocked worker) is answered in its own pane: go there."""
    return {"perm": "key", "ask": "text"}.get(r.get("needs"), None)


def answer_local(r, ans, fleet):
    w = r["target"]
    if r.get("needs") == "perm":
        return sh("fleet-permission.sh", "--allow" if ans in ("y", "Y") else "--deny", w,
                  "--session", fleet, "--by", getpass.getuser())
    if r.get("needs") == "ask":
        return sh("fleet-answer.sh", "--answer", w, "--session", fleet, *ans.split())
    return "go"


def reappol_local(r, ans, fleet):
    return sh("fleet-reap-policy.sh", "set", ans, "--win", r["target"], "--session", fleet)


def far(action):
    """Another machine's row: the hub write the old sidebar made for it
    (fleet-row-remote.sh <action> <fleet> wid:<worker_id>); the answer rides
    FLEET_SIDEBAR_TEXT (act_run)."""
    return lambda r, a, f: sh("fleet-row-remote.sh", action, f, "wid:" + r["target"])


def far_live(r):
    return bool(r.get("far")) and r.get("state") != "exited" and not ended(r)


def reopen_fid(r):
    """The closed session's ID a 已收起 row reopens: the row's own, else its `id:` target."""
    t = r.get("target") or ""
    return r.get("fid") or (t[3:] if t.startswith("id:") else "")


def closed_row(r):
    """A session that is over and has no window: 已收起's row, or an ended opener
    the hub lifts out of 已收起 into the group of the sessions it opened that
    still work (board `ended_opener`, task PV5W) — listed there, its record row
    (`id:`), closed the same. 恢复 is its one action, as it is 已收起's."""
    return bool(r.get("gone") or (r.get("ended_opener") and (r.get("target") or "").startswith("id:")))


def reopen_row(r):
    """A closed session of 已收起 (closed_row) that 恢复 reopens as the SAME ID through
    fleet-id.sh reopen: one only its ledger remembers (`id:`), or a task's history
    row (`landed:` + its task — the others keep fleet-restore-pick's road). Only
    this machine's and login's own (a row made here, or the hub's whose machine and
    login are these); another machine's is far_reopen_row's. A task's row reopens
    its CONVERSATION only — the record is not touched, nothing is dispatched; going
    on with the task itself is still 继续任务 (#5396)."""
    t = r.get("target") or ""
    return bool((closed_row(r) or r.get('recoverable')) and reopen_fid(r) and r.get("home", not r.get("far"))
                and (r.get('recoverable') or t.startswith("id:") and r.get("ledger") or t.startswith("landed:") and r.get("task")))


def far_reopen_row(r):
    """Another machine's (or login's) closed session (closed_row) — the hub's row,
    `id:<fid>`: 恢复 reopens it THERE, from this panel, as the hub's worker_resume
    on its identity worker_id (far_reopen_wid); that machine runs the road local
    恢复 runs, fleet-id.sh reopen --exec --rebuild behind its gates
    (fleet-control-read.sh `resume fid:`). Conversation only, as reopen_row."""
    t = r.get("target") or ""
    return bool((closed_row(r) or r.get('recoverable')) and r.get("far") and not r.get("home", False) and reopen_fid(r)
                and (r.get('recoverable') or t.startswith("id:") and r.get("ledger")))


def far_reopen_wid(fleet, r):
    """The worker_id far 恢复 sends: `<fleet UUID>/<fid>` — the hub row's own
    worker_id or its history.resume_id when either is that ID's, else the fleet
    UUID of the row's machine and login off what the hub's rows already say
    (global/remote_<fleet>: a row of that machine, fleet_logins: its login) — one,
    or "" (none, or two answer: never a guess)."""
    fid = reopen_fid(r)
    for wid in (r.get("worker_id"), r.get("resume_id")):
        u, _, k = (wid or "").partition("/")
        if u and k == fid:
            return wid
    m, l = r.get("machine") or "", r.get("login") or ""
    if not m or not fleet:
        return ""
    logins, found = fleet_logins(), set()
    try:
        lines = (dash_global() / ("remote_" + fleet)).read_text().splitlines()
    except OSError:
        lines = []
    for line in lines:
        f = line.split(US)
        if not f[0].startswith("wid:") or len(f) < 2 or f[1].rstrip("!~") != m:
            continue
        u = f[0][4:].partition("/")[0]
        if u and (not l or logins.get(u, l) == l):
            found.add(u)
    return "%s/%s" % (found.pop(), fid) if len(found) == 1 else ""


def far_reopen_why(r):
    """"" = far 恢复 can be sent; else why not: the machine lost, the hub silent
    (fleet-row-remote.sh's own rule — it would send nothing), no worker_id to name."""
    m = r.get("machine") or "?"
    en = ui_lang() == "en"
    if r.get("lost"):
        return say("view_lost_act_fmt", m)
    if hub_stale():
        return "The hub is not answering — try again shortly" if en else "入口连不上，稍后再试"
    if not r.get("resume_wid"):
        return (("On %s — its fleet is not known here; restore it from that machine" % m) if en
                else "在 %s 上：这里认不出它的 fleet，到那台机器恢复" % m)
    return ""


def far_reopen_label(r):
    a = ACTION["resume"]
    m = r.get("machine") or "?"
    return a["label"](r) + (" (on %s)" % m if ui_lang() == "en" else "（在 %s 上）" % m)


def far_reopen_wait(fleet, fid):
    """After far 恢复 went out: the worker_id of the live window the hub lists for
    `fid` (its board, re-read each round), or "" once FLEET_VIEW_FAR_REOPEN_SECS
    (8 s) pass — never longer."""
    deadline = time.monotonic() + fenv("FLEET_VIEW_FAR_REOPEN_SECS", 8)
    while True:
        hub_reread(fleet)
        for row in (board_read() or {}).get("rows") or []:
            if row.get("id") == fid and row.get("group") != "gone" and row.get("worker_id") and not row.get("lost"):
                return row["worker_id"]
        if time.monotonic() >= deadline:
            return ""
        time.sleep(0.5)


_REOPEN = {}


def reopen_check(r):
    """(why, from): fleet-id.sh reopen --check --rebuild, asked once per ID while the
    popup runs — why "" = 恢复 can run, else the road's own refusal (the
    conversation not found, a worktree that cannot be made again); from = the
    branch a reaped worktree is made again off ("" = it is still there)."""
    fid = reopen_fid(r)
    if fid not in _REOPEN:
        env = dict(os.environ)
        env.pop("TMUX_PANE", None)
        frm = ""
        try:
            p = subprocess.run(sh("fleet-id.sh", "reopen", fid, "--check", "--rebuild"), env=env,
                               capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=60)
            why = "" if p.returncode == 0 else one_line(((p.stderr.strip() or p.stdout.strip()).splitlines()
                                                         or ["?"])[-1], 120)
            if not why and p.stdout.startswith("ok rebuild "):
                frm = p.stdout.split()[2] if len(p.stdout.split()) > 2 else "?"
        except (OSError, subprocess.TimeoutExpired):
            why = "?"
        _REOPEN[fid] = (("Can't restore: " if ui_lang() == "en" else "无法恢复：") + why if why else "", frm)
    return _REOPEN[fid]


def reopen_why(r):
    return reopen_check(r)[0]


def reopen_label(r):
    """恢复, and what it will do beyond reopening: a reaped worktree made again off
    <branch>, a task's record left as it is."""
    a = ACTION["resume"]
    frm = reopen_check(r)[1]
    en = ui_lang() == "en"
    notes = []
    if frm:
        notes.append(("worktree rebuilt from %s" % frm) if en else "工作目录按 %s 重建" % frm)
    if r.get("task"):
        notes.append("conversation only, task unchanged" if en else "只恢复对话，任务不变")
    return a["label"](r) + ("（%s）" % "；".join(notes) if notes and not en else " (%s)" % "; ".join(notes) if notes else "")


# Each entry: id · label · when · local · far · ask (+ prompt / choices / slow: run
# in the background from the popup — a stop, a reap, a move take seconds).
_ARCHIVE_HOLD = {}  # short bridge until the saved Hub preference reaches the cached board


def archive_action(r, answer, fleet):
    return sh("fleet-hub-write.sh", "session_archive", json.dumps({"id": r["board"], "archived": not r.get("archived", False)}))


def archive_stops(r):
    """Archive = stop + hide (task DDBQ): archiving a session that can be stopped
    stops it first; unarchiving only shows it again. A row whose machine is out of
    reach cannot be stopped from here: it is archived as it is."""
    return not r.get("archived") and not r.get("lost") and ACTION["stop"]["when"](r)


def archive_ask(r):
    """Ask first only while it is still doing something; an idle one just goes."""
    return "key" if archive_stops(r) and task_status(r) != "quiet" else None


ACTIONS = [
    {"id": "retrystart", "label": lambda r: "Retry start" if ui_lang() == "en" else "重试启动",
     "when": lambda r: bool(retry_start_task(r)), "local": lambda r, a, f: "retrystart",
     "far": lambda r, a, f: "retrystart", "ask": None, "slow": True, "thread": True},
    {"id": "deletestart", "label": lambda r: "Delete request" if ui_lang() == "en" else "删除请求",
     "when": lambda r: bool(retry_start_task(r)), "local": lambda r, a, f: "deletestart",
     "far": lambda r, a, f: "deletestart", "ask": None, "slow": True, "thread": True},
    {"id": "archive", "label": lambda r: (("Unarchive" if r.get("archived") else "Archive") if ui_lang() == "en" else ("取消归档" if r.get("archived") else "归档")),
     "when": lambda r: bool(r.get("board")), "local": archive_action, "far": archive_action, "ask": archive_ask,
     "prompt": lambda r: ("Still running — stop and archive? y / n" if ui_lang() == "en" else "会话还在运行，归档会停止它。确定？ y / n"),
     "keys": "yYnN", "yes": True, "slow": True, "thread": True},
    {"id": "continue", "label": lambda r: "Continue task" if ui_lang() == "en" else "继续任务",
     "when": lambda r: bool(controlled_stop_task(r)) and bool(r.get("cancel_request")) and not r.get("running") and not pending_start_task(r),
     "local": lambda r, a, f: "taskcontinue", "far": lambda r, a, f: "taskcontinue", "ask": "choice",
     "choices": lambda r, f: [("same", "Continue with original agent" if ui_lang() == "en" else "沿用原 Agent 继续"),
                                ("claude", "Continue with Claude" if ui_lang() == "en" else "用 Claude 继续"),
                                ("codex", "Continue with Codex" if ui_lang() == "en" else "用 Codex 继续")],
     "slow": True, "thread": True},
    {"id": "cancelstart", "label": lambda r: "Cancel start" if ui_lang() == "en" else "取消启动",
     "when": lambda r: bool(pending_start_task(r)), "local": lambda r, a, f: "cancelstart",
     "far": lambda r, a, f: "cancelstart", "ask": None, "slow": True, "thread": True},
    # 进入
    {"id": "enter", "label": lambda r: say("view_act_enter"), "when": lambda r: not r.get("gone"),
     "local": lambda r, a, f: "go", "far": lambda r, a, f: "go", "ask": None},
    {"id": "shell", "label": lambda r: say("view_act_shell"),
     "when": lambda r: not r.get("gone") and not r.get("lost") and r.get("state") != "exited",
     "local": lambda r, a, f: "shell", "far": lambda r, a, f: "shell", "ask": None},
    # the ONE place a row's PR shows (issue #4902): its hub task record's, read
    # when the menu opens (facts); `?` when the hub did not answer. far None
    # (issue #4184): another machine's row carries no task record here
    {"id": "pr", "label": pr_label, "when": lambda r: bool(r.get("pr")),
     "local": lambda r, a, f: "pr-unknown" if r.get("pr") == "?" else sh("open-url.sh", r.get("pr_url") or ""),
     "far": None, "ask": None},
    # 消息
    {"id": "answer", "label": lambda r: say("view_act_answer"),
     "when": lambda r: (live(r) or far_live(r)) and r.get("state") == "needs",
     "local": answer_local, "far": far("answer"), "ask": answer_ask,
     "prompt": lambda r: say("view_ask_perm") if r.get("needs") == "perm" else say("view_ask_pick"), "keys": "yYnN"},
    {"id": "message", "label": lambda r: say("view_act_message"), "when": lambda r: live(r) or far_live(r),
     "local": lambda r, a, f: sh("fleet-peer-send.sh", r["target"], a), "far": far("message"), "ask": "text",
     "prompt": lambda r: say("view_ask_message")},
    # 控制
    {"id": "rename", "label": lambda r: say("view_act_rename"), "when": lambda r: not r.get("gone"),
     "local": lambda r, a, f: sh("dash-rename.sh", "--wid", r["target"], a), "far": far("rename"), "ask": "text",
     "prompt": lambda r: say("view_ask_rename"), "default": lambda r: r.get("wname") or r.get("name") or ""},
    # another machine's row (issue #3517): a hub write — @pin on its own machine
    {"id": "pin", "label": lambda r: say("view_act_unpin" if r.get("pin") else "view_act_pin"),
     "when": lambda r: not r.get("gone"),
     "local": lambda r, a, f: sh("dash-pin-toggle.sh", r["target"]),
     "far": lambda r, a, f: sh("fleet-row-remote.sh", "pin", f, "wid:" + r["target"]), "ask": None},
    {"id": "reappol", "label": lambda r: say("view_act_reappol"), "when": lambda r: not r.get("gone"),
     "local": reappol_local, "far": far("reappol"), "ask": "choice", "choices": reap_choices,
     "then": {"at": ("text", lambda r: say("view_ask_at"))}},
    {"id": "stop", "label": lambda r: say("view_act_stop"),
     "when": lambda r: not pending_start_task(r) and (bool(controlled_stop_task(r)) or (live(r) and bool(r.get("fid"))) or far_live(r)),
     "local": lambda r, a, f: "taskstop", "far": lambda r, a, f: "taskstop", "ask": None,
     "slow": True, "thread": True},
    {"id": "resume", "label": lambda r: say("view_act_restore" if ended(r) or closed_row(r) else "view_act_resume"),
     "when": lambda r: reopen_row(r) or far_reopen_row(r) or (not r.get("task") and ((r.get("gone") and not r.get("ledger")) or (r.get("state") == "exited" and (r.get("far") or r.get("page"))))),
     "local": lambda r, a, f: "reopen" if reopen_row(r) else "restore" if r.get("gone") else "resume",
     # another machine's closed ID (far_reopen_row): reopened there by its ID
     "far": lambda r, a, f: "reopen" if reopen_row(r) else "farreopen" if far_reopen_row(r) else far("resume")(r, a, f),
     "ask": None,
     "slow": True, "keys": "yYrR"},
    # another machine's row (issue #4184): the hub's worker_transfer — the same
    # fleet-transfer.sh, run on that machine, its --dry-run's refusal said here
    {"id": "agent", "label": lambda r: say("view_act_agent_fmt", other_agent(r)),
     "when": lambda r: live(r) or far_live(r),
     "local": lambda r, a, f: sh("fleet-transfer.sh", "--from-panel", "--session", f, "--window", r["target"], "--to",
                                 other_agent(r).lower()),
     "far": far("agent"), "ask": None, "slow": True},
    # 在网页里打开 (task PQ41, 会话合一; T810's 在 WebChat 里继续 before it): the
    # session's page in the console, on the person's own screen — nothing moves,
    # no lock; any machine's session (the page talks to it where it runs)
    {"id": "webopen", "label": lambda r: say("view_act_webopen"),
     "when": lambda r: (live(r) and bool(r.get("fid"))) or far_live(r),
     "local": lambda r, a, f: sh("fleet-web-open.sh", "fid:" + r["fid"]),
     "far": lambda r, a, f: sh("fleet-web-open.sh", "wid:" + r["target"]), "ask": None},
    {"id": "reap", "label": lambda r: say("view_act_reap"), "when": lambda r: not r.get("gone"),
     "local": lambda r, a, f: sh("dash-reap.sh", r["target"], "--yes"), "far": far("reap"), "ask": "key",
     "prompt": lambda r: say("view_ask_reap_fmt", r.get("text") or r.get("name") or r["target"]), "keys": "yYnN",
     "yes": True, "slow": True},
    # row-less (issue #3180, C2; #3327): the panel's ⚡ and ⏻ rows, never a Tab menu's
    # — the ⚡ row's ↵ is the popup's own (its cells, its progress: bolt_job)
    {"id": "new", "label": lambda r: say("view_cmd_blank"), "when": lambda r: True, "rowless": True,
     "local": lambda r, a, f: "new", "far": None, "ask": None},
    # 退出 asks first (T685: it is a row now, not ⌘Q — one ↵ too many must not end it)
    {"id": "quit", "label": lambda r: say("view_cmd_quit"), "when": lambda r: True, "rowless": True,
     "local": lambda r, a, f: "quit", "far": None, "ask": "key", "prompt": lambda r: say("view_ask_quit"),
     "keys": "yYnN", "yes": True},
    # $ 命令行 (T685, T774; EPIC T651 C3's ⌘\ before): this machine's shell in $HOME
    {"id": "home", "label": lambda r: say("view_cmd_home"), "when": lambda r: True, "rowless": True,
     "local": lambda r, a, f: "home", "far": None, "ask": None},
    # ✦ 消息 (T675, T701): every message in the one book — the popup's Enter opens the page
    {"id": "notices", "label": lambda r: say("view_notices_row"), "when": lambda r: True, "rowless": True,
     "local": lambda r, a, f: "notices", "far": None, "ask": None},
    # the interface language (issue #3329): ↵ flips it, Tab offers 跟系统走 too
    {"id": "lang", "label": lambda r: say("view_lang_row"), "when": lambda r: True, "rowless": True,
     "local": lambda r, a, f: "lang", "far": None, "ask": None,
     "choices": lambda r, f: [("zh", "中文"), ("en", "English"), ("auto", say("view_lang_auto"))]},
    # the 排队中 group's last row (issue #3731, 回收 D): every session in it, each
    # through its own row's reap (dash-reap.sh --yes: a dirty worktree kept, a live
    # one skipped) — off the screen's thread, the line it prints said after
    {"id": "reapall", "label": lambda r: say("view_act_reapall"), "when": lambda r: True, "rowless": True,
     "local": lambda r, a, f: sh("fleet-view-reap-all.sh", f, *r["targets"]), "far": None, "ask": "key",
     "prompt": lambda r: say("view_ask_reapall_fmt", len(r["targets"])), "keys": "yYnN", "yes": True,
     "slow": True, "thread": True},
    # the 已关闭 group's last row: the older ones are /fleet-history's — its list,
    # in this terminal (fleet-restore-pick.sh --pick: ↵ there restores one)
    {"id": "history", "label": lambda r: say("view_act_history"), "when": lambda r: True, "rowless": True,
     "local": lambda r, a, f: "history", "far": None, "ask": None},
]
ACTION = {a["id"]: a for a in ACTIONS}
# The sidebar menu's letters (fleet-ui-lang.sh menu_keys) → the action here; the
# row-less ones (no row to act on) live elsewhere — the list's top lines (C2), the
# client's own keys (C7). fleet-view-actions-selftest.sh holds the two lists in step.
SIDEBAR_ACTIONS = {"rename": "rename", "pin": "pin", "pr": "pr", "answer": "answer",
                   "reappol": "reappol", "agent": "agent", "reap": "reap", "open": "enter",
                   "message": "message", "stop": "stop", "resume": "resume", "restore": "resume"}
ROWLESS = {"new": "C2", "newto": "C2", "repo": "C2", "clients": "C7", "quit": "C7", "home": "T685", "notices": "T675", "lang": "#3329",
           "reapall": "#3731", "history": "#3731"}


def act_env(fleet):
    """The scripts' context: bare tmux on THIS fleet's server (TMUX inherited in a
    pane, else pointed at the socket — as fleet-control-read.sh does), never a
    TMUX_PANE (an empty one is the pane the person looks at)."""
    env = dict(os.environ, FLEET_SESSION=fleet)
    env.pop("TMUX_PANE", None)
    if not env.get("TMUX") and _SOCK[0]:
        rc, sp = tm("display-message", "-p", "#{socket_path}")
        if rc == 0 and sp:
            env["TMUX"] = sp + ",0,0"
    return env


def act_row(fleet, e):
    r = dict(e)
    r.update(facts(fleet, e))
    return r


def menu_of(r):
    """The actions a row gets, in the table's order: (action, label)."""
    if (closed_row(r) or r.get('record_only')) and (reopen_row(r) or far_reopen_row(r)):
        a = ACTION["resume"]
        return [(a, a["label"](r))] + ([(ACTION["archive"], ACTION["archive"]["label"](r))] if r.get("board") else [])
    if retry_start_task(r):
        return [(ACTION[k], ACTION[k]["label"](r)) for k in ("retrystart", "deletestart")]
    if r.get("record_only"):
        a = ACTION["cancelstart"] if pending_start_task(r) else ACTION["stop"]
        items = [(a, a["label"](r))] if pending_start_task(r) or controlled_stop_task(r) else []
        if r.get("board"):
            items.append((ACTION["archive"], ACTION["archive"]["label"](r)))
        c = ACTION['continue']
        return [(c, c['label'](r))] + items if c['when'](r) else items
    out = []
    for a in ACTIONS:
        if a.get("rowless") or (a["far"] if r.get("far") else a["local"]) is None:
            continue
        try:
            if a["when"](r):
                out.append((a, a["label"](r)))
        except (KeyError, TypeError):
            continue
    return out


# The actions page (plan B, T486 v14 §2): five, in this order — the rest stay
# in ACTIONS for `fleet view-act` and the command line, and are done from
# elsewhere (进入 answers and resumes; ⌃\ the shell; ⌃T the pin). A
# reaped session's one item is 恢复.
PAGE_ACTIONS = ("retrystart", "deletestart", "continue", "resume", "enter", "pr", "rename", "agent", "webopen", "stop", "cancelstart")


def _page_of(r, missing=None):
    """The actions page of row `r`: [(action, label, why)] in PAGE_ACTIONS order;
    `why` non-empty = shown grey, unnumbered, skipped — the switch to an agent
    this machine lacks (`missing`: grid_read's {agent: why})."""
    if closed_row(r) and (r.get("ledger") or r.get("task")) and not ACTION["continue"]["when"](r):
        # 已收起's closed row (or an ended opener listed with its children): its one item is 恢复 — grey with the reason when the
        # reopen would refuse, when another machine's cannot be reached (lost, the
        # hub silent, no worker_id to name) or when the row names no session;
        # never a page with nothing on it. Another machine's is reopened there
        # (far_reopen_row; no --check preview from here)
        a = ACTION["resume"]
        en = ui_lang() == "en"
        if reopen_row(r):
            why = reopen_why(r)
            return [(a, a["label"](r) if why else reopen_label(r), why)]
        if far_reopen_row(r):
            return [(a, far_reopen_label(r), far_reopen_why(r))]
        if reopen_fid(r) and not r.get("home", not r.get("far")):
            m = r.get("machine") or "?"
            return [(a, a["label"](r), ("On %s — restore it from that machine" % m) if en
                     else "在 %s 上：到那台机器恢复" % m)]
        return [(a, a["label"](r), "No session is recorded for this row — nothing to reopen" if en
                 else "这一行没有记下会话：没有可恢复的")]
    if retry_start_task(r):
        return [(a, label, "") for a, label in menu_of(r)]
    if r.get("record_only"):
        if pending_start_task(r):
            a = ACTION["cancelstart"]
            return [(a, a["label"](r), "")]
        if controlled_stop_task(r):
            return [(a, label, '') for a, label in menu_of(r)]
        why = "No live session or confirmed pending start; refresh to check" if ui_lang() == "en" else "暂无运行会话或已确认的待启动请求；请刷新核对"
        a = ACTION["stop"]
        return [(a, a["label"](r), why)]
    have = {a["id"]: (a, label) for a, label in menu_of(r)}
    out = []
    for aid in PAGE_ACTIONS:
        if aid not in have or (aid == "resume" and not r.get("gone")):
            continue
        a, label = have[aid]
        why = ""
        if aid == "agent":
            why = str((missing or {}).get(other_agent(r).lower(), "") or "")
        out.append((a, label, why))
    return out


def page_of(r, missing=None):
    out = _page_of(r, missing)
    # Visibility is editable for a live, closed, pending or offline session.
    a = ACTION["archive"]
    if a["when"](r) and not any(item[0]["id"] == "archive" for item in out):
        out.append((a, a["label"](r), ""))
    return out


def act_ask(a, r):
    ask = a["ask"]
    return ask(r) if callable(ask) else ask


def history_pick(screen, fleet):
    """Read older history; selecting history itself never restores a session."""
    curses.def_prog_mode()
    curses.endwin()
    try:
        subprocess.run(sh("fleet-history.sh", "list"), env=act_env(fleet))
        wait_key("Press any key to return" if ui_lang() == "en" else "按任意键返回")
    except OSError:
        pass
    finally:
        curses.reset_prog_mode()
        screen.clear()
    return 1  # remain in the list; no session was launched


def restore_archived(r, fleet):
    """An explicit resume/message restores visibility after it succeeds."""
    if not r.get("archived") or not r.get("board"):
        return 0
    try:
        p = subprocess.run(sh("fleet-hub-write.sh", "session_archive",
                             json.dumps({"id": r["board"], "archived": False})),
                           env=act_env(fleet), capture_output=True, text=True,
                           stdin=subprocess.DEVNULL, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return 1
    if p.returncode == 0:
        r["archived"] = False
        _ARCHIVE_HOLD[r["board"]] = (False, time.monotonic() + 30, r.get("activity_at") or 0)
        hub_reread(fleet)
    return p.returncode


def act_run(qo, vid, fleet, a, r, ans, client="", wait=True):
    reactivates = a.get("id") in ("resume", "continue", "message", "answer")
    result = _act_run(qo, vid, fleet, a, r, ans, client, wait=True if r.get("archived") and reactivates else wait)
    if result[0] == 0 and reactivates and restore_archived(r, fleet):
        return 1, say("view_act_failed_fmt", ACTION["archive"]["label"](r), ""), result[2]
    return result


def _act_run(qo, vid, fleet, a, r, ans, client="", wait=True):
    """Do one action: (rc, the line to say, went — the 看台 is on the row now).
    `wait` False runs a slow one in the background (the popup does not freeze on
    a reap)."""
    if a.get('id') == 'resume' and r.get('task') and not reopen_row(r) and not far_reopen_row(r):
        return 1, ('Use Continue task explicitly' if ui_lang() == 'en' else '请显式选择“继续任务”'), False
    fn = a["far"] if r.get("far") else a["local"]
    argv = fn(r, ans, fleet)
    label = a["label"](r).rstrip("…")
    if a["id"] == "archive":
        # Archive = stop + hide (task DDBQ): stop first; a stop that fails archives nothing.
        if archive_stops(r):
            result = stop_task(r, ui_lang(), bin_dir=act_bin())
            if result is None:
                cmd = far('stop')(r, ans, fleet) if r.get('far') else sh('fleet-worker-stop.sh', fleet, 'fid:' + r['fid'])
                try:
                    q = subprocess.run(cmd, env=act_env(fleet), capture_output=True, text=True,
                                       stdin=subprocess.DEVNULL, timeout=60)
                    result = (q.returncode, one_line(((q.stderr.strip() or q.stdout.strip()).splitlines() or [""])[-1], 120))
                except (OSError, subprocess.TimeoutExpired):
                    result = (1, "")
            if result[0] != 0:
                return result[0], say("view_act_failed_fmt", label, result[1]), False
        # A Hub preference works even when the session's node is offline.
        # Wait off the UI thread: success means saved, not merely spawned.
        try:
            p = subprocess.run(argv, env=act_env(fleet), capture_output=True, text=True,
                               stdin=subprocess.DEVNULL, timeout=30)
        except (OSError, subprocess.TimeoutExpired):
            return 1, say("view_act_failed_fmt", label, ""), False
        if p.returncode != 0:
            said = (p.stderr.strip() or p.stdout.strip()).splitlines()
            return p.returncode, say("view_act_failed_fmt", label, one_line(said[-1] if said else "", 120)), False
        r["archived"] = not r.get("archived", False)
        _ARCHIVE_HOLD[r["board"]] = (r["archived"], time.monotonic() + 30, 0)
        hub_reread(fleet)
        return 0, say("view_act_done_fmt", label), False
    if argv == 'taskcontinue':
        if ans not in ('', 'same', 'claude', 'codex'):
            return 1, 'Choose the continuation agent explicitly', False
        options = {'agent': ans} if ans in ('claude', 'codex') else {}
        rc, said = continue_task(r, ui_lang(), bin_dir=act_bin(), **options)
        hub_reread(fleet)
        return rc, said, False
    if argv == "retrystart":
        rc, said = retry_task_start(r, ui_lang(), bin_dir=act_bin())
        hub_reread(fleet)
        return rc, said, False
    if argv == "deletestart":
        rc, said = cancel_pending_start(retry_start_task(r), ui_lang())
        hub_reread(fleet)
        return rc, said, False
    if argv == "cancelstart":
        task = pending_start_task(r)
        rc, said = cancel_pending_start(task, ui_lang())
        hub_reread(fleet)
        return rc, said, False
    if argv == 'taskstop':
        result = stop_task(r,ui_lang(),bin_dir=act_bin())
        if result is not None:
            hub_reread(fleet)
            return result[0],result[1],False
        argv = far('stop')(r,ans,fleet) if r.get('far') else sh('fleet-worker-stop.sh',fleet,'fid:'+r['fid'])
    if argv == "pr-unknown":
        return 1, pr_label(r), False
    if argv in ("go", "shell") and lost_msg(r):
        return 1, lost_msg(r), False
    if argv == "go":
        rc = go(qo, vid, r["target"], "menu", client, r)
        return rc, "" if rc == 0 else far_miss(vid, r, rc), rc == 0
    if argv == "shell":
        # C5's road (issue #3183): a shell beside that session, where its agent is
        rc = open_shell(qo, vid, client, r["target"], r)
        return rc, "" if rc == 0 else (say("view_gone") if rc == 3 else
                                       say("view_shell_failed_fmt", r.get("machine") or "?")), rc == 0
    if argv == "quit":
        rc = quit_view(vid, client)
        return rc, "", rc == 0
    if argv == "home":
        rc = open_home_shell(qo, vid, client)
        return rc, "" if rc == 0 else say("view_shell_failed_fmt", here_label(view_row(vid))), rc == 0
    if argv == "notices":
        return 0, "", False     # the popup opens the page itself (notices_pick)
    if argv == "lang":
        rc, said = lang_set(fleet, ans)
        return rc, said, False
    if argv == "restore":
        # a gone row (issue #3286): the sidebar's ⌃t restore, the same script. A
        # `landed:issue:` row may have to ask first (a CLOSED-unmerged PR, #543):
        # --ask exits 4 with the question, the answer comes back as --answer y|r
        cmd = sh("fleet-restore-pick.sh", "--select", r["target"], "--session", fleet)
        env = act_env(fleet)
        if not wait and not ans and not r["target"].startswith("landed:issue:"):
            try:
                subprocess.Popen(cmd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                 stderr=subprocess.DEVNULL, start_new_session=True)
            except OSError:
                return 1, say("view_act_failed_fmt", label, ""), False
            return 0, say("view_act_sent_fmt", label), False
        try:
            p = subprocess.run(cmd + (["--answer", ans.lower()] if ans else ["--ask"]), env=env, capture_output=True,
                               text=True, stdin=subprocess.DEVNULL, timeout=300)
        except (OSError, subprocess.TimeoutExpired):
            return 1, say("view_act_failed_fmt", label, ""), False
        said = ((p.stdout.strip() or p.stderr.strip()).splitlines() or [""])[-1]
        if p.returncode == 4:
            return 4, one_line(said, 160), False
        if p.returncode != 0:
            return p.returncode, say("view_act_failed_fmt", label, one_line(said, 120)), False
        return 0, say("view_act_done_fmt", label), False
    if argv == "reopen":
        # 已收起's closed session (reopen_row): the SAME ID reopened by the one road,
        # fleet-id.sh reopen --exec --rebuild — its own check first (the conversation
        # found; a reaped scratch worktree made again where it was), then
        # dash-raw-session.sh --fid; the 看台 goes to it
        fid = reopen_fid(r)
        try:
            p = subprocess.run(sh("fleet-id.sh", "reopen", fid, "--exec", "--rebuild"), env=act_env(fleet),
                               capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=300)
        except (OSError, subprocess.TimeoutExpired):
            return 1, say("view_act_failed_fmt", label, ""), False
        _REOPEN.pop(fid, None)
        if p.returncode != 0:
            said = ((p.stderr.strip() or p.stdout.strip()).splitlines() or [""])[-1]
            return p.returncode, say("view_act_failed_fmt", label, one_line(said, 120)), False
        _, wins = tm("list-windows", "-a", "-F", "#{window_id}\t#{@fleet_id}")
        wid = next((w for w, f in (x.split("\t", 1) for x in wins.splitlines() if "\t" in x) if f == fid), "")
        went = bool(wid) and go(qo, vid, wid, "menu", client, r) == 0
        return 0, say("view_act_done_fmt", label), went
    if argv == "farreopen":
        # another machine's closed ID (far_reopen_row): ONE hub write, worker_resume
        # on <its fleet UUID>/<fid> (fleet-row-remote.sh) — that machine reopens it
        # by the road above, behind its gates; a refusal (NOT_RESUMABLE ·
        # ALREADY_RUNNING · RESOURCE_GATE · AT_CAPACITY · its reason) said as one
        # line. Then the 看台 goes to the window the hub lists for that ID, as a
        # local 恢复 does — waited for a few seconds at most (far_reopen_wait)
        why = far_reopen_why(r)
        if why:
            return 1, why, False
        m = r.get("machine") or "?"
        env = act_env(fleet)
        env.update(FLEET_SIDEBAR_TEXT="", FLEET_REMOTE_SAY="print", FLEET_REMOTE_ROW_NODE=m,
                   FLEET_REMOTE_ROW_NAME=r.get("text") or r.get("name") or reopen_fid(r)[:8])
        try:
            p = subprocess.run(sh("fleet-row-remote.sh", "resume", fleet, "wid:" + r["resume_wid"]), env=env,
                               capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=150,
                               start_new_session=True)
        except (OSError, subprocess.TimeoutExpired):
            return 1, say("view_act_failed_fmt", label, ""), False
        said = one_line(p.stdout.strip() or p.stderr.strip() or label, 200)
        if p.returncode != 0:
            hub_reread(fleet)
            return p.returncode, "✗ " + said, False
        wid = far_reopen_wait(fleet, reopen_fid(r))
        if not wid:
            return 0, "✓ " + said + (" · restoring on %s" % m if ui_lang() == "en" else " · 正在 %s 上恢复" % m), False
        went = go(qo, vid, wid, "menu", client, {"machine": r.get("machine") or "", "login": r.get("login") or ""}) == 0
        return 0, "✓ " + said, went
    if argv == "resume":
        # the wrapper's page (fleet-session-wrap.sh): ↵ resumes the same conversation
        rc, _ = tm("send-keys", "-t", r.get("pane") or r["target"], "Enter")
        went = rc == 0 and go(qo, vid, r["target"], "menu", client, r) == 0
        return rc, say("view_act_done_fmt", label) if rc == 0 else say("view_act_failed_fmt", label, ""), went
    env = act_env(fleet)
    if r.get("far"):
        # a hub write (fleet-row-remote.sh): nothing goes out for a lost row
        if r.get("lost"):
            return 1, say("view_lost_act_fmt", r.get("machine") or "?"), False
        env.update(FLEET_SIDEBAR_TEXT=ans, FLEET_REMOTE_SAY="print")
        try:
            p = subprocess.run(argv, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=150,
                               start_new_session=True)
        except (OSError, subprocess.TimeoutExpired):
            return 1, say("view_act_failed_fmt", label, ""), False
        said = ((p.stdout.strip() or p.stderr.strip()).splitlines() or [""])[-1]
        if p.returncode == 0 and a["id"] == "rename" and ans.strip():
            name_hold(fleet, r["target"], ans.strip())
        hub_reread(fleet)
        if p.returncode != 0:
            return p.returncode, "✗ " + one_line(said or label, 160), False
        return 0, "✓ " + one_line(said or label, 160), False
    if not wait and a.get("slow"):
        try:
            subprocess.Popen(argv, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL, start_new_session=True)
        except OSError:
            return 1, say("view_act_failed_fmt", label, ""), False
        return 0, say("view_act_sent_fmt", label), False
    try:
        p = subprocess.run(argv, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL,
                           timeout=300 if a.get("slow") else 30)
    except (OSError, subprocess.TimeoutExpired):
        return 1, say("view_act_failed_fmt", label, ""), False
    said = ((p.stdout.strip() or p.stderr.strip()).splitlines() or [""])[-1]
    if p.returncode != 0:
        return p.returncode, say("view_act_failed_fmt", label, one_line(said, 120)), False
    return 0, say("view_act_done_fmt", label) + ((" · " + one_line(said, 80)) if said else ""), False


def find_row(vid, target):
    for e in entries(vid):
        if e["kind"] == "sess" and e.get("target") == target:
            return e
    return None


def cli_menu(vid, target):
    """view-menu: the row's actions, `id<TAB>label<TAB>ask` a line."""
    e = find_row(vid, target)
    if e is None:
        print(say("view_gone"), file=sys.stderr)
        return 1
    r = act_row(view_fleet(vid), e)
    for a, label in menu_of(r):
        print("\t".join((a["id"], label, act_ask(a, r) or "")))
    return 0


def cli_act(qo, vid, target, aid, text=None, yes=False, client=""):
    """view-act: one action on one row, as the Tab menu does it (C2's command line).
    A question the action asks is --text (a line, a choice's value, a key); a
    confirming one needs --yes. Exit: the script's, 2 not applicable / no answer,
    3 not confirmed."""
    fleet = view_fleet(vid)
    e = find_row(vid, target)
    if e is None or aid not in ACTION:
        print(say("view_gone") if e is None else "no action " + aid, file=sys.stderr)
        return 2
    r = act_row(fleet, e)
    a = ACTION[aid]
    if all(x is not a for x, _ in menu_of(r)):
        print("%s: not for this row" % aid, file=sys.stderr)
        return 2
    if a.get("yes") and act_ask(a, r):
        # a y / n confirm (回收; 归档 of a running session): --yes is the y
        if not yes and (text or "").lower() != "y":
            print("%s: not confirmed (--yes)" % aid, file=sys.stderr)
            return 3
        text = "y"
    if act_ask(a, r) and text is None:
        print("%s: needs --text" % aid, file=sys.stderr)
        return 2
    rc, said, _ = act_run(qo, vid, fleet, a, r, text or "", client, wait=True)
    if said:
        print(said)
    return rc


# --- the interface language (issue #3329, EPIC #3178 D7) ------------------------------

def ui_lang():
    """zh | en — the language fleet-ui-lang.sh draws in right now: asked once per
    words_key() (a shell run, 25-30 ms on a busy machine, each ⌘P — T890), kept
    beside the words."""
    kept = dash_global() / ("view-lang-" + words_key())
    try:
        out = kept.read_text(encoding="utf-8").strip()
    except OSError:
        out = ""
    if out in ("zh", "en"):
        return out
    try:
        out = subprocess.run(["sh", str(Path(__file__).absolute().parent / "fleet-ui-lang.sh"), "lang"],
                             capture_output=True, text=True, timeout=5).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        out = ""
    if out in ("zh", "en"):
        atomic_write(kept, out)
    return out if out in ("zh", "en") else "zh"


_LANG_NONE = []


def lang_said_none():
    """The 看台's client brought no language (D6/D9: the door kept none) and the
    person never chose one — what the row's footer explains how to fix. Asked
    once per popup (lang_set asks again)."""
    if _LANG_NONE:
        return _LANG_NONE[0]
    none = False
    if os.environ.get("FLEET_VIEW_LANG", "-") in ("", "C", "POSIX"):
        try:
            none = subprocess.run(["sh", "-c", '. "$1"; fleet_ui_person_lang >/dev/null', "-",
                                   str(Path(__file__).absolute().parent / "fleet-ui-lang.sh")],
                                  capture_output=True, timeout=5).returncode != 0
        except (OSError, subprocess.TimeoutExpired):
            none = False
    _LANG_NONE.append(none)
    return none


def lang_set(fleet, want=""):
    """(rc, line): `want` zh · en · auto (跟系统走), "" flips the one in use. Kept
    on the hub under the person — fleet-config.py lang, which re-reads this
    computer's copy at once — and every word after it is drawn in the new one."""
    want = want or ("en" if ui_lang() == "zh" else "zh")
    try:
        p = subprocess.run([sys.executable, str(Path(__file__).absolute().parent / "fleet-config.py"), "lang", want],
                           capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=60)
        rc, why = p.returncode, ((p.stderr.strip() or p.stdout.strip()).splitlines() or [""])[-1]
    except (OSError, subprocess.TimeoutExpired) as error:
        rc, why = 1, str(error)
    if rc != 0:
        return 1, say("view_lang_failed_fmt", one_line(why.replace("fleet config · ", ""), 120))
    _WORDS.clear()
    del _LANG_NONE[:]
    return 0, say("view_lang_auto_saved" if want == "auto" else "view_lang_saved")


def view_lang_env(vid):
    """The 看台's client language into this process's environment when the popup
    was not handed it (fleet-remote-view.sh puts FLEET_VIEW_LANG in the 看台
    session's environment; `@view_lang_set` says the door recorded one)."""
    if "FLEET_VIEW_LANG" in os.environ:
        return
    rc, out = tm("display-message", "-p", "-t", "=%s@view-%s:" % (view_fleet(vid), vid),
                 "#{@view_lang_set}|#{@view_lang}")
    said, _, lang = (out or "").partition("|")
    if rc == 0 and said == "1":
        os.environ["FLEET_VIEW_LANG"] = lang


def panel_t0(pre, qo=None):
    """When this ⌘P began (epoch seconds): the connector's start — handed in
    (`pre["t0"]`) or, when it fell back to this process, FLEET_PANEL_T0 — else the
    process start (Linux) or the module's import (T890: a Mac's clock started after
    the interpreter and the imports, ~0.2 s late)."""
    now = time.time()
    for v in ((pre or {}).get("t0"), os.environ.pop("FLEET_PANEL_T0", None)):
        try:
            t = float(v)
        except (TypeError, ValueError):
            continue
        if 0 <= now - t < 60:
            return t
    return fleet_timing.proc_start() or getattr(qo, "T_START", None)


def rows_age_at(vid):
    """When the rows the popup's first paint reads were read: the producer's kept
    copy's time while produce() would answer it, else now (it runs the producer)."""
    try:
        m = rows_cache(view_fleet(vid)).stat().st_mtime
    except OSError:
        return time.time()
    return m if 0 <= time.time() - m < fenv("FLEET_VIEW_ROWS_KEEP", 600) else time.time()


def ago(secs):
    secs = max(0, int(secs))
    if secs < 60:
        return say("view_ago_s_fmt", secs)
    if secs < 3600:
        return say("view_ago_m_fmt", secs // 60)
    return say("view_ago_h_fmt", secs // 3600)


def age_mark(at, fresh=None, down=False, now=None):
    """The words after 「会话 N」 when the list in hand is older than one refresh
    should ever leave it (task EQBE; T890 marked anything past 3 s, and a 2 s
    refresh whose read takes ~1 s crossed that on every cycle — the mark blinked
    for good): FLEET_VIEW_STALE_MARK_SECS (10), at least two refreshes plus the
    last read's own time. Then 「 · 2 分钟前」, 「 · 刷新中…」 only while a read is
    late (Refresh.late), 「 · 刷新失败」 when the last one failed; the age alone
    under the 失联 banner; "" fresh."""
    if not at:
        return ""
    age = (time.time() if now is None else now) - at
    every = getattr(fresh, "every", 1) if fresh is not None else 0
    limit = max(fenv("FLEET_VIEW_STALE_MARK_SECS", 10), 2 * max(every, 0) + getattr(fresh, "took", 0.0))
    if age <= limit:
        return ""
    if down or fresh is None or every <= 0:
        return say("view_age_fmt", ago(age))
    if getattr(fresh, "failed", False):
        return say("view_age_failed_fmt", ago(age))
    late = getattr(fresh, "late", None)
    if late is not None and not late():
        return say("view_age_fmt", ago(age))
    return say("view_age_refreshing_fmt", ago(age))


def popup_title_set(vid):
    """The popup frame's title (「会话 · <机器>」, the popup door's) on the 看台
    session, where the key's own popup (`-T '#{@view_popup_title}'`) reads
    it (T890); set only when it changed."""
    fleet = view_fleet(vid)
    if not fleet:
        return
    text = say("view_title")
    me = here_label(view_row(vid))
    if me:
        text += " · " + me
    want = "#[align=centre] %s " % text.replace("#", "##")
    target = "=%s@view-%s" % (fleet, vid)
    rc, have = tm("show-option", "-qv", "-t", target, "@view_popup_title")
    if rc == 0 and have == want:
        return
    tm("set-option", "-t", target, "@view_popup_title", want)


def after_frame(vid, client, items, pre):
    """What a ⌘P does once its first frame is up, off the screen's thread (T890):
    the order file; the frame's title; on the direct road (the key's own popup,
    FLEET_PANEL_DIRECT) the popup's book — @popup_open, the freeze of the panes
    under it (#3058) and the keypress context's cleanup (the popup door's
    `--hold`) —
    and, when this IS the fallback, the resident panel for the next ⌘P."""
    direct = os.environ.get("FLEET_PANEL_DIRECT") == "1"
    ctx_session = ((pre or {}).get("ctx") or {}).get("session") or "%s@view-%s" % (view_fleet(vid), vid)

    def run():
        try:
            order_save(vid, items)
        except Exception:   # noqa: BLE001 — never the panel's death
            pass
        if direct:
            try:
                subprocess.Popen(["bash", str(Path(__file__).absolute().parent / "dash-popup.sh"), "--hold", str(os.getpid()),
                                  "--client", client or "", "--session", ctx_session, "--freeze", "--title", "view_title"],
                                 stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                 start_new_session=True)
            except OSError:
                pass
            if not pre:
                try:
                    subprocess.Popen([sys.executable, str(Path(__file__).absolute().parent / "fleet-panel-server.py"),
                                      "ensure", "--view", vid], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                     stderr=subprocess.DEVNULL, start_new_session=True)
                except OSError:
                    pass
        try:
            popup_title_set(vid)
        except Exception:   # noqa: BLE001
            pass
    threading.Thread(target=run, daemon=True).start()


def caches_export():
    """What a resident panel's worker read, for the server to keep (T890): the ID
    records, the hub board, the words — so the next read starts warm."""
    return {"id": {k: v for k, v in _ID_CACHE.items() if k != "mod"},
            "board": {k: v for k, v in _BOARD.items() if k != "lang"}, "words": dict(_WORDS)}


def caches_import(c):
    _ID_CACHE.update(c.get("id") or {})
    _BOARD.update(c.get("board") or {})
    if c.get("words"):
        _WORDS.clear()
        _WORDS.update(c["words"])


def caches_words_reset():
    """Another language than the server read in: every word read again."""
    _WORDS.clear()
    _BOARD.pop("lang", None)
    del _LANG_NONE[:]
    try:
        import fleet_notice
        fleet_notice._WORDS.clear()
    except Exception:   # noqa: BLE001
        pass


def lang_row(query):
    """「⇄ 语言 / Language」 (issue #3329) — when there are no words, or they name it."""
    text = say("view_lang_row")
    q = query.strip().lower()
    if q and not all(w in text.lower() for w in q.split()):
        return None
    return {"kind": "cmd", "cmd": "lang", "act": "lang", "row": {}, "text": text,
            "foot": say("view_lang_nolang_fmt", here_label({})) if lang_said_none() else say("view_lang_foot")}


def compose_title(cells):
    """The 「新会话」 box's first line (T774): + 新会话, its icon in the one column."""
    return cmd_line(say("view_composer"), cells, cmd_icons()["new"])


def notices_row(query):
    """「✦ 消息 N」 (T675, T701): every reminder in the one book — asking you, stuck,
    done, an alert, a result nobody took, a notice — N the ones not seen yet, on any
    machine; the panel's FIRST row, and what the words 消息 / message find."""
    try:
        sys.path.insert(0, str(Path(__file__).absolute().parent))
        import fleet_notice
        n = fleet_notice.unread()
    except Exception:
        n = 0
    text = say("view_notices_row_fmt", n) if n else say("view_notices_row")
    q = query.strip()
    if q and not panel_hit(q, text, say("view_notices_words")):
        return None
    return {"kind": "cmd", "cmd": "notices", "act": "notices", "row": {}, "text": text,
            "foot": say("view_notices_foot"), "hit": bool(q)}


def notices_pick(screen, vid="", client=""):
    """「✦ 消息」 in the popup's own terminal (T675, T701): curses steps aside,
    bin/fleet_notice.py's page runs, curses resumes. True when the page took the
    看台 to a message's session (its exit 3): the popup closes."""
    curses.def_prog_mode()
    curses.endwin()
    rc = 0
    try:
        rc = subprocess.run([sys.executable, str(Path(__file__).absolute().parent / "fleet_notice.py"), "page"]
                            + (["--view", vid] if vid else []) + (["--client", client] if client else [])).returncode
    except OSError:
        pass
    curses.reset_prog_mode()
    screen.clear()
    return rc == 3


def pin_row(items, query, cur):
    """「置顶当前会话」 / 「取消置顶当前会话」 (issue #3517) — the session in view, as
    the list's 置顶 group has it; when there are no words, or they name it. None
    with no session in view (or one already over)."""
    e = next((x for x in items if x["kind"] == "sess" and cur and x.get("target") == cur), None)
    if e is None or e.get("gone") or e.get("ended"):
        return None
    text = say("view_unpin_current" if e.get("group") == "pin" else "view_pin_current")
    q = query.strip().lower()
    if q and not all(w in (text + " pin top 置顶").lower() for w in q.split()):
        return None
    return {"kind": "cmd", "cmd": "pin", "act": "pin", "row": e, "text": text,
            "icon": "unpin" if e.get("group") == "pin" else "pin",
            "foot": say("view_pin_foot_fmt", label_of(e))}


# --- the panel's ⚡ and ⏻ rows (issue #3180, EPIC #3178 C2; issue #3327 ④) ---------------

PANEL_WORDS = ("new", "quit", "landed")


def conf_word(key):
    """A setting the panel reads: the environment, else fleet.conf's line —
    fleet-conf.sh line's own grep, without its bash and shell library (issue #3514:
    ~50 ms before every ⌘P's first frame): the lines of fleet.conf that set it,
    the last one wins. '' when neither has it."""
    raw = os.environ.get(key)
    if raw is not None:
        return raw
    conf = os.path.join(os.environ.get("FLEET_CONF_DIR") or os.path.expanduser("~/.config/claude-fleet"), "fleet.conf")
    try:
        with open(conf, encoding="utf-8", errors="replace") as fh:
            line = "".join(l for l in fh if re.match(r"[ \t]*(export[ \t]+)?%s=" % key, l))
    except OSError:
        line = ""
    m = re.search(r"%s=(['\"]?)([^'\"\n]*)\1" % key, line.strip().splitlines()[-1] if line.strip() else "")
    return m.group(2) if m else ""


def panel_commands():
    """FLEET_PANEL_COMMANDS (the environment, else fleet.conf's line; default
    `new quit`): new (the ⚡ row and its cells) and quit (⏻) are always there —
    the words are accepted, in any order —, landed moves the 刚落地 group first,
    `none` takes ⚡ and ⏻ away. The old `shell` / `newsess` are read and dropped
    (issue #3327: the shell is the row's Tab, a blank session is ⚡ on no words)."""
    words = conf_word("FLEET_PANEL_COMMANDS").replace(",", " ").split()
    if "none" in words:
        return []
    return ["new", "quit"] + (["landed"] if "landed" in words else [])


def label_of(e):
    """A session as the keys line names it: #N, else its title's first 12 cells."""
    issue = ((e or {}).get("issue") or "").lstrip("#")
    if issue:
        return "#" + issue
    title = (e or {}).get("text") or (e or {}).get("name") or ""
    return title[:12] + "…" if len(title) > 12 else title


def landed_first(items):
    """The 排队中 group (刚落地's heir: plan B's 做完待收, 回收 D) moved above the
    others (`landed` in FLEET_PANEL_COMMANDS)."""
    i = next((n for n, e in enumerate(items) if e["kind"] == "hdr" and e.get("group") == "queue"), -1)
    if i < 0:
        return items
    j = next((n for n in range(i + 1, len(items)) if items[n]["kind"] in ("hdr", "sec")), len(items))
    return items[i:j] + items[:i] + items[j:]


AGENTS = ("claude", "codex")


def grid_read(vid, repo=""):
    """The 「新会话」 box's values as fleet-quick-dispatch.py grid reads them — its
    defaults() is the one reader (T670, EPIC T651 C2; the panel only shows):
    {repos (every repo the hub names), last (the box's repo: `repo` — the session
    in view's — else the last new session's), agent (the fleet's default), agents
    ({repo: the agent it last opened with, else the default}), missing ({agent:
    why} this machine lacks, or the admin has not opened — issue #3826), blocked
    (those last ones)}."""
    g = {"repos": [], "last": "", "agent": "claude", "agents": {}, "missing": {}, "blocked": [], "models": []}
    argv = [sys.executable, str(Path(__file__).absolute().parent / "fleet-quick-dispatch.py"), "grid",
            "--view", "%s@view-%s" % (view_fleet(vid), vid)] + (["--repo", repo] if repo else [])
    try:
        out = subprocess.run(argv, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=10).stdout
        got = json.loads((out.strip().splitlines() or ["{}"])[-1])
        if isinstance(got, dict):
            g.update({k: v for k, v in got.items() if k in g and v is not None})
    except (OSError, subprocess.TimeoutExpired, ValueError):
        pass
    return g


def view_repo(vid, cur="", items=()):
    """The repo of the session in view (`cur`, current()'s): a window here says
    its @repo (owner/name); another machine's row its short name, which grid
    resolves against the hub's list. "" when it has none."""
    if not cur:
        return ""
    if cur.startswith("@"):
        rc, out = tm("display-message", "-p", "-t", cur, "#{@repo}")
        if rc == 0 and SLUG_RE.match(out.strip()):
            return out.strip()
    e = next((e for e in items if e.get("kind") == "sess" and e.get("target") == cur), None)
    return (e or {}).get("repo") or ""


def bolt_new(g=None):
    """The ⚡ row's state: the cells read (`g`), what the person changed — `repo`
    None is the pick (the last send's repo, else the only one), `agent` None is the
    fleet's default — and the cell Tab is on ('' · repo · agent).
    No `g` yet (the popup reads it off its thread): not `ready` — the repo cell
    says …, and a ↵ waits for the read rather than guess 不绑仓库."""
    return {"g": g or {"repos": [], "last": "", "agent": "claude", "agents": {}, "missing": {}, "blocked": [],
                       "models": []},
            "repo": None, "agent": None, "model": None, "focus": "", "ready": g is not None}


# the start models the box may offer (task J7BN), as a person reads them
MODEL_NAMES = {"deepseek": "DeepSeek", "deepseek-pro": "DeepSeek Pro"}


def bolt_models(st):
    """The models the hub lets this person choose (grid's `models`, task J7BN):
    [] = none, and the box has no 模型 cell — a start exactly as before."""
    return [m for m in (st.get("g") or {}).get("models") or [] if m in MODEL_NAMES]


def bolt_model(st):
    """The box's model: the person's pick while the hub still offers it, else ""
    (the agent's own — go_new's road, untouched)."""
    m = st.get("model") or ""
    return m if m and m in bolt_models(st) else ""


def bolt_order(st):
    """The box's items in drawn order (its `box` ids): 0 仓库 · 1 Agent · [3 模型,
    only when the hub offers models] · 2 开."""
    return [0, 1] + ([3] if bolt_models(st) else []) + [2]


BOLT_FOCUS = {0: "repo", 1: "agent", 3: "model"}


def bolt_repo(st, query=""):
    """The box's repo: the person's choice, else the pick (the last send's repo,
    else the only one) — the 「新会话」 box opens chosen (T652)."""
    if st["repo"] is not None:
        return st["repo"]
    return st["g"].get("last") or ""


def bolt_dflt(st):
    a = st["g"].get("agent") or "claude"
    return a if a in AGENTS else "claude"


def bolt_usable(st):
    miss = st["g"].get("missing") or {}
    return [a for a in AGENTS if a not in miss] or [bolt_dflt(st)]


def bolt_agent(st):
    if st["agent"] is not None:
        return st["agent"]    # an explicit selection is never silently reassigned
    # the repo's own (the agent it last opened with — T670), else the fleet's
    a = (st["g"].get("agents") or {}).get(bolt_repo(st)) or bolt_dflt(st)
    use = bolt_usable(st)
    return a if a in use else use[0]


def bolt_step(st, query, d):
    """←→ on the cell Tab is on: the next repo (不绑仓库 is one) / usable agent."""
    if not st.get("ready", True):
        return      # the cells are not read yet: nothing to step through
    if st["focus"] == "repo":
        opts = [""] + [r for r in st["g"].get("repos") or [] if r]
        cur = bolt_repo(st, query)
        i = opts.index(cur) if cur in opts else 0
        st["repo"] = opts[(i + d) % len(opts)]
    elif st["focus"] == "agent":
        if bolt_model(st):
            return      # a DeepSeek model is a Claude Code session (task J7BN)
        use = bolt_usable(st)
        cur = bolt_agent(st)
        i = use.index(cur) if cur in use else 0
        st["agent"] = use[(i + d) % len(use)]
    elif st["focus"] == "model":
        opts = [""] + bolt_models(st)
        cur = bolt_model(st)
        i = opts.index(cur) if cur in opts else 0
        st["model"] = opts[(i + d) % len(opts)]


def bolt_cells(st, query):
    """([(text, focused)], note): 仓库 ‹…› · Agent ‹…›, and why an agent is grey."""
    repo = bolt_repo(st, query) if st.get("ready", True) or st["repo"] is not None else "…"
    cells = [("%s ‹%s›" % (say("view_grid_repo"), repo or say("view_grid_norepo")), st["focus"] == "repo"),
             ("%s ‹%s›" % (say("view_grid_agent"), ("claude" if bolt_model(st) else bolt_agent(st)).capitalize()),
              st["focus"] == "agent")]
    if bolt_models(st):
        # 模型 (task J7BN): only when the hub offers this person a model
        m = bolt_model(st)
        cells.append(("%s ‹%s›" % (say("view_grid_model"), MODEL_NAMES.get(m) or say("view_grid_model_default")),
                      st["focus"] == "model"))
    miss = st["g"].get("missing") or {}
    note = " · ".join(str(why) for why in miss.values())
    use = [a for a in AGENTS if a not in miss]
    if st["g"].get("blocked") and len(use) == 1:
        # one agent left (issue #3826): it is the one, and the row says so
        note += " · " + say("view_grid_only_fmt", use[0].capitalize())
    return cells, note


def panel_rows(items, query, opened, cmds=None, bolt=None, busy=None, cur="", selected="", folds=None):
    """The full-width list projection. Composer controls belong to the overlay,
    never inserted rows; search words may seed an empty draft on explicit open.
    `busy` is retained for the command-line projection; the popup keeps its list
    geometry and shows progress in the feedback line (#4416)."""
    words = panel_commands() if cmds is None else cmds
    if "landed" in words:
        items = landed_first(items)
    q = query.strip()
    rows = visible(items, query, opened, cur, selected, folds)
    # ONE order (T762): what is drawn top to bottom is what ↓ walks and ↑ walks
    # back — ✦ 消息 · ⚡ 新会话 · $ 命令行 on top, the sessions, then 置顶 · ◐ · ⏻
    top, bottom = [], []
    nr = notices_row(query) if words else None
    if nr:
        top.append(nr)      # the FIRST row (T701): every message is two steps away
    if "new" in words:
        st = bolt or bolt_new()
        if busy:
            top.append({"kind": "cmd", "cmd": "new", "act": "new", "row": {}, "busy": True,
                        "text": say("view_task_starting_fmt", busy["title"]) if busy["title"] else say("view_task_opening")})
        else:
            hit = any(e["kind"] == "sess" for e in rows)
            top.append({"kind": "cmd", "cmd": "new", "act": "new", "row": {},
                        "text": say("view_cmd_blank"),
                        "foot": say("view_nomatch") if q and not hit else ""})
    if "quit" in words and (not q or panel_hit(q, say("view_cmd_home"), HOME_WORDS)):
        # $ 命令行 (T685, T774): typed words that name it keep it in view, lit
        top.append({"kind": "cmd", "cmd": "home", "act": "home", "row": {}, "text": say("view_cmd_home"),
                    "foot": say("view_cmd_home_foot"), "hit": bool(q)})
    pr = pin_row(items, query, cur) if words else None
    if pr:
        bottom.append(pr)   # under the sessions (issue #3517)
    lr = lang_row(query) if words else None
    if lr:
        bottom.append(lr)   # above ⏻ (issue #3329)
    if "quit" in words:
        bottom.append({"kind": "cmd", "cmd": "quit", "act": "quit", "row": {}, "text": say("view_cmd_quit"),
                       "hit": bool(q) and panel_hit(q, say("view_cmd_quit"), QUIT_WORDS)})
    if not q and not any(e["kind"] == "sess" for e in rows):
        rows = [{"kind": "note", "text": say("view_empty")}] + rows
    out = top + rows + bottom
    return out


# the words that name the panel's own rows besides their label (T685: the keys
# they replaced are gone, so typing is the other road straight to them)
HOME_WORDS = "home shell terminal 回家 命令行 终端 本机 ⌘\\"
QUIT_WORDS = "quit exit 退出 ⌘q"


def panel_hit(q, text, extra=""):
    """Every typed word is in the row's label or its extra words."""
    hay = (text + " " + extra).lower()
    return all(w in hay for w in q.lower().split())


def bolt_argv(qo, vid, client, st, query=""):
    """The 「新会话」 box's 开 (T652, EPIC T651 C1): ONE road, `do new` (go_new) with
    the repo and agent — nothing typed, no draft, no first turn. Under hub
    authority go_new makes a repo's start a record titled 「新会话」 first.
    A model picked in the box (task J7BN) is not go_new's: `fleet-quick-dispatch.py
    send --blank --model` — the record first, placed by the hub in its region, the
    看台 onto the worker it names; no model = go_new, byte for byte."""
    repo, agent = bolt_repo(st), bolt_agent(st)
    cl = ["--client", client] if client else []
    model = bolt_model(st)
    if model:
        argv = [sys.executable, str(Path(__file__).absolute().parent / "fleet-quick-dispatch.py"), "send", "--blank",
                "--model", model, "--view", "%s@view-%s" % (view_fleet(vid), vid), "--toast"] + \
            (["--repo", repo] if repo else []) + cl
        return argv, "", " · ".join((repo or say("view_grid_norepo"), MODEL_NAMES[model]))
    argv = [sys.executable, qo.__file__, "do", "new", "--view", vid] + cl + (["--repo", repo] if repo else []) \
        + ["--agent", agent, "--t0", "%.3f" % time.time()]
    return argv, "", " · ".join((repo or say("view_grid_norepo"), agent.capitalize()))


def bolt_prestart(vid, st):
    """The 「新会话」 box is open (T992): the start's steps that need no record —
    admission, the authority's --finish, the worktree and its fill — begun now,
    for the box's repo, held 120 s for its ↵ (dash-raw-session.sh --prestart,
    FLEET_PRESTART_HOLD) and given back untaken. One a box: a repo changed with
    ←→ starts none (the dispatch's own prestart, beside its record, then)."""
    repo = bolt_repo(st)
    if not repo or st.get("prestart") or bolt_model(st) or (conf_word("FLEET_PRESTART_ON") or "1").strip() == "0":
        return
    fleet = view_fleet(vid)
    if not fleet:
        return
    try:
        import tempfile
        d = tempfile.mkdtemp(prefix="fleet-prestart.")
        node = (conf_word("FLEET_NEW_NODE") or "here-first").strip()
        env = dict(os.environ, FLEET_PRESTART_HOLD="120",
                   FLEET_START_NODE=node if node in ("here-first", "auto", "local") else "here-first")
        argv = ["bash", str(Path(__file__).absolute().parent / "dash-raw-session.sh"), "--prestart", d, "--repo", repo,
                "--agent", bolt_agent(st), fleet]
        with open(os.path.join(d, "err"), "w") as err:
            subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=err,
                             start_new_session=True, env=env)
        st["prestart"] = (repo, bolt_agent(st), d)
    except OSError:
        return


def bolt_prestart_env(st):
    """FLEET_PRESTART for the box's ↵ — the prestart made for this very repo and agent."""
    got = st.get("prestart")
    if got and got[0] == bolt_repo(st) and got[1] == bolt_agent(st) and not bolt_model(st) and os.path.isdir(got[2]):
        return {"FLEET_PRESTART": got[2]}
    return {}


def bolt_stub(vid, client, argv, where, extra_env=None, qo=None):
    """The 「新会话」 box's ↵ with a stub (T992): its window in the 看台 at once,
    then `do new --stub` in its own session (esc-proof, as bolt_run), and the
    popup closes. False: no stub (FLEET_STUB=0, a browser 看台, tmux said no) —
    the caller runs the old road."""
    if vid.startswith("wt-") or not fleet_stub.on(conf_word("FLEET_STUB")):
        return False
    fleet = view_fleet(vid)
    if not fleet:
        return False
    t0 = float(argv[argv.index("--t0") + 1]) if "--t0" in argv else time.time()
    got = fleet_stub.start(tm, "%s@view-%s" % (fleet, vid), where, t0, lang=ui_lang())
    if not got:
        return False
    _, d = got
    fleet_stub.shown(tm, d, t0)
    # The road goes on in a fork of this very process (T992: its code is loaded —
    # `do new` as an interpreter of its own was ~0.25 s before the record);
    # FLEET_STUB_FORK=0 (or no module handle) runs `do new` as before.
    if qo is not None and conf_word("FLEET_STUB_FORK") != "0" and argv[2:4] == ["do", "new"]:
        try:
            pid = os.fork()
        except OSError:
            pid = -1
        if pid == 0:
            rc = 1
            try:
                os.setsid()
                null = os.open(os.devnull, os.O_RDWR)
                for fd in (0, 1, 2):
                    os.dup2(null, fd)
                os.environ.update(extra_env or {})
                rc = main(argv[2:] + ["--stub", d], qo)
            except BaseException:  # noqa: BLE001 — the stub says what is left to say
                pass
            os._exit(rc if isinstance(rc, int) else 0)
        if pid > 0:
            return True
    try:
        subprocess.Popen(argv + ["--stub", d], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                         stderr=subprocess.DEVNULL, start_new_session=True, env=dict(os.environ, **(extra_env or {})))
    except OSError as error:
        fleet_stub.status(tm, d, "✗ " + str(error))
    return True


def bolt_run(argv, done):
    """Run it in its own session (esc closes the popup; the job goes on and says
    how it ended itself) and hand (rc, its last line) to `done`. Its output goes
    to an unlinked file, never a pipe a closed popup would break."""
    tag = notice_tag()

    def run():
        import tempfile
        try:
            with tempfile.TemporaryFile() as out:
                p = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=out, stderr=subprocess.STDOUT,
                                     start_new_session=True, env=dict(os.environ, FLEET_NOTICE_TAG=tag))
                rc = p.wait(timeout=fenv("FLEET_VIEW_NEW_SECS", 60) + 30)
                out.seek(0)
                lines = out.read().decode("utf-8", "replace").strip().splitlines()
            done.append((rc, lines[-1] if lines else ""))
        except (OSError, subprocess.TimeoutExpired) as error:
            rc, lines = 1, [str(error)]
            done.append((1, str(error)))
        # its output is not thrown away (T675): a failure nobody recorded is put in
        # the record, its last lines — what the popup showed, if it was still up
        if rc != 0 and not notice_seen(tag):
            try:
                import fleet_notice
                fleet_notice.notify("error", " · ".join(lines[-3:]) or say("view_new_exit_fmt", rc),
                                    source="⚡", draw_it=False, tag=tag)
            except Exception:
                pass
    threading.Thread(target=run, daemon=True).start()


class Line:
    """The bottom line's editor (fleet-ask.py's way, cut to what a short answer
    needs): type, ⌫, ⌃U clears, ↵ submits, Esc cancels."""
    def __init__(self, text=""):
        self.text = text

    def key(self, ch):
        if ch in (curses.KEY_BACKSPACE, "\x7f", "\b"):
            self.text = self.text[:-1]
        elif ch == "\x15":
            self.text = ""
        elif isinstance(ch, str) and ch.isprintable():
            self.text += ch


def tty_gone(fd=0):
    """The panel's terminal is gone (task EQBE): its tty revoked or closed —
    termios answers EIO / EBADF — or its other side hung up: select says
    readable while not one byte is waiting (FIONREAD 0). Never reads a key."""
    import fcntl
    import select as _select
    import struct
    try:
        termios.tcgetattr(fd)
        if not _select.select([fd], [], [], 0)[0]:
            return False
        n = struct.unpack("i", fcntl.ioctl(fd, termios.FIONREAD, b"\0\0\0\0"))[0]
    except (termios.error, OSError, ValueError):
        return True
    return n == 0


def panel_key(screen, timeout_ms, completed=None, inputs=None):
    read = screen.get_wch if inputs is None else lambda: inputs.read(screen)
    if completed is None:
        screen.timeout(timeout_ms)
        return read()
    deadline = time.monotonic() + timeout_ms / 1000
    while True:
        remaining = deadline - time.monotonic()
        if completed or remaining <= 0:
            raise curses.error()
        screen.timeout(min(50, max(1, int(remaining * 1000))))
        try:
            return read()
        except curses.error:
            if completed or time.monotonic() >= deadline:
                raise


# --- the popup -------------------------------------------------------------------------

# --- one key, ⌘P (T685, 操作者 2026-10-20; after issue #3328) --------------------------------
# #3328 kept ⌘↓ ⌘↑ ⌘[ ⌘] ⌘N ⌘T ⌘Q ⌘K as forwards to the panel; T685 gave them back to
# iTerm2 (fleet_keys.RETIRED): an older profile's code is swallowed, nothing opens.
# The one message below says so once per login.
KEYS_NOTICE = "keys-notice-T685"
# T762 moved ⚡ 新会话 and $ 命令行 to the top (⌘P ↑ ↵ no longer reaches ⚡ from the
# list's top): the footer says so for a week from the first ⌘P that drew it
ORDER_NOTICE, ORDER_NOTICE_SECS = "panel-order-T762", 7 * 86400


def order_notice(now=None):
    """「新会话、命令行在最上面」 for ORDER_NOTICE_SECS after this login first saw
    the new order; "" after that (or when the file cannot be kept)."""
    now = time.time() if now is None else now
    path = conf_dir() / ORDER_NOTICE
    try:
        first = float(path.read_text().split()[0])
    except (OSError, ValueError, IndexError):
        first = now
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("%d\n" % now)
        except OSError:
            return ""
    return say("view_order_moved") if now - first < ORDER_NOTICE_SECS else ""


def keys_notice(vid, client=""):
    """The one message after the update that left ⌘P the only key (T685; #3328
    before): on this 看台's client, once per login — 「fleet 只用 ⌘P，其余都在面板里」."""
    path = conf_dir() / KEYS_NOTICE
    if path.exists():
        return 0
    fleet = view_fleet(vid)
    if not fleet:
        return 2
    if client:
        clients = [client]
    else:
        _, out = tm("list-clients", "-t", "=%s@view-%s" % (fleet, vid), "-F", "#{client_name}")
        clients = [c for c in out.splitlines() if c]
    if not clients:
        return 1
    for c in clients:
        toast(c, say("view_keys_moved"), "info", secs=8)
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("%d\n" % time.time())
    except OSError:
        pass
    return 0


def _keys():
    import fleet_keys
    return fleet_keys


# PAL_SEL (conf/fleet-palette.conf) in the dark theme and its Tokyo Night Day
# counterpart, each with its nearest 256-colour cell.
SEL_RGB = {"dark": ((0x41, 0x48, 0x68), 60), "light": ((0xb7, 0xc1, 0xe3), 146)}


def view_theme():
    """dark | light: FLEET_VIEW_THEME, else the terminal's COLORFGBG (a light
    background is 7 or 15), else dark."""
    want = os.environ.get("FLEET_VIEW_THEME", "")
    if want in SEL_RGB:
        return want
    bg = os.environ.get("COLORFGBG", "").rpartition(";")[2]
    return "light" if bg in ("7", "15") else "dark"


def sel_color(cs):
    """The selected row's background: PAL_SEL's nearest 256-colour cell (never a
    redefined colour — it would outlive the popup on the terminal), else blue."""
    return SEL_RGB[view_theme()][1] if cs.COLORS >= 256 else cs.COLOR_BLUE


def popup(screen, qo, vid, client, forward="", land_at="", pre=None):
    # Scope paste mode to this popup's terminal, including exceptions/close.
    sys.stdout.write("\x1b[?2004h")
    sys.stdout.flush()
    try:
        return _popup(screen, qo, vid, client, forward, land_at, pre)
    finally:
        try:
            sys.stdout.write("\x1b[?2004l")
            sys.stdout.flush()
        except OSError:
            pass        # the popup's terminal is already gone (closed under us)


def _popup(screen, qo, vid, client, forward="", land_at="", pre=None):
    # raw: ⌃\ is a key here (the home shell), never SIGQUIT
    import fleet_panel as panel
    inputs = panel.Input()
    curses.raw()
    curses.curs_set(0)
    styles = {"bold": curses.A_BOLD, "lit": curses.A_REVERSE}
    selected_pairs = {}
    curses.mousemask(curses.ALL_MOUSE_EVENTS)
    try:
        curses.use_default_colors()
        grey = 8 if curses.COLORS > 8 else curses.COLOR_WHITE
        styles["dim"] = curses.A_NORMAL
        if color_on():
            curses.init_pair(2, grey, -1)
            curses.init_pair(3, curses.COLOR_CYAN, -1)
            curses.init_pair(4, curses.COLOR_RED, -1)
            styles["red"] = curses.color_pair(4) | curses.A_BOLD
            styles["dim"] = curses.color_pair(2)
            # Keep foregrounds and state glyphs; selection changes background only —
            # the palette's PAL_SEL (plan B, T486 v14 §1).
            sel_bg = sel_color(curses)
            for n, fg in [(-1, -1), (8, grey)] + [(n, n if n < curses.COLORS else n % 8) for n in GLYPH_COLORS.values()]:
                pair = 32 + n + 1
                curses.init_pair(pair, fg, sel_bg)
                selected_pairs[n] = curses.color_pair(pair)
            for n in sorted(set(GLYPH_COLORS.values())):
                c = n if n < curses.COLORS else (curses.COLOR_WHITE if n == 8 else n % 8)
                curses.init_pair(10 + n, c, -1)
                styles["c%d" % n] = curses.color_pair(10 + n)
    except curses.error:
        pass

    def attr(style):
        if "lit" in style and selected_pairs:
            fg = next((int(k[1:]) for k in style if k.startswith("c") and k[1:].isdigit()),
                      8 if "dim" in style else -1)
            return selected_pairs.get(fg, selected_pairs[-1]) | (curses.A_BOLD if "bold" in style else 0)
        a = 0
        for k in style:
            a |= styles.get(k, 0)
        return a
    # the first frame never waits on the hub (issue #3311): a stale hub_ok made this
    # read run hub_fresh's --ensure / --refresh (3-5 s) before anything was drawn.
    # The cache is drawn as it is (a stale one wears the 失联 banner) and the hub
    # check is the Refresh thread's first read, at once. FLEET_VIEW_REFRESH=0 (no
    # Refresh) keeps the old blocking read.
    bg = fenv("FLEET_VIEW_REFRESH", 2) > 0
    # the panel's clock (issue #3551; T890): from the connector's start (the key's
    # popup — `pre["t0"]`, or FLEET_PANEL_T0 when it fell back to this process),
    # else the process start (Linux) or the module's import. The resident road
    # (fleet-panel-server.py) writes attach · read · frame, this process's own
    # boot · read · frame; both `total`, in timing/panel.ndjson
    pre = pre or {}
    clock = fleet_timing.Clock("panel", panel_t0(pre, qo))
    clock.mark("attach" if pre else "boot")
    items, items_at = pre.get("items"), pre.get("ts") or 0.0
    if items is None:
        items_at = rows_age_at(vid)
        items = entries(vid, hub=not bg)
    clock.mark("read")
    fleet = view_fleet(vid)
    if pre:     # the keypress's own (FLEET_PANEL_CTX): no tmux read before the frame
        cur, vsh = pre.get("cur") or "", pre.get("vsh") or ""
    else:
        cur = current(vid)
        _, vsh = tm("display-message", "-p", "-t", "=%s@view-%s:" % (fleet, vid), "#{@view_shell}")
        view_lang_env(vid)
    # opened in a session's shell (⌃\): its session is the lit row — ↵ is back on it
    if ":" in vsh:
        cur = vsh.split(":", 1)[1]
    cmds = panel_commands()
    query, opened, msg, show_legend = "", set(), order_notice(), False
    last_input, pending_items = 0.0, None
    fast_errs = 0       # key reads that failed at once in a row (tty_gone, EQBE)
    msg_until = 0      # a line that goes by itself (the language row's, 3 s — L3)
    # the ⚡ row (issue #3327): its cells, read off the screen's thread (⌘T's rules);
    # `busy` while a ↵ runs, its outcome landing in `job`
    bolt, busy, job = bolt_new(), None, []
    # the box's defaults start from the session in view (T670, EPIC T651 C2)
    page, follow_list, ask_focus = None, True, 0
    box = 2         # the 「新会话」 box's lit item: 0 仓库 · 1 Agent · 2 开 (T652)

    def grid_load():
        # the session in view's repo is asked here, off the first frame's road (T890)
        bolt["g"] = grid_read(vid, view_repo(vid, cur, items))
        bolt["ready"] = True
        # the box's repo's authority, asked before its ↵ needs it (T992)
        try:
            authority_prefetch(fleet, vid, bolt_repo(bolt))
        except Exception:  # noqa: BLE001 — a prefetch never breaks the panel
            pass
        # a box already open (⌘N opens it before this read lands): its prestart now
        if mode == "compose":
            try:
                bolt_prestart(vid, bolt)
            except Exception:  # noqa: BLE001
                pass
    # started once the first frame is up (T890: a thread's start waits for the
    # thread to run — tens of ms on a busy machine, before anything was drawn)
    loader = threading.Thread(target=grid_load, daemon=True)

    selected_target = land_at
    # the session tree's ▸ / ▾ this view chose (tree_toggle writes them)
    folds = tree_folds_load(fleet)

    def listing():
        return panel_rows(items, query, opened, cmds, bolt, busy, cur, selected_target, folds)

    key_of = panel.key_of

    def bolt_at():
        return next((i for i, e in enumerate(shown) if e.get("cmd") == "new"), -1)
    if land_at or cur:
        # the cursor lands on a row a shut ▸ hides: its ancestors open (tree_reveal)
        folds = tree_reveal(folds, fleet, items, land_at or cur, cur, selected_target)
    shown = listing()
    # --at (task Q1A8's landing): the cursor on that session, else as always
    at = next((i for i, e in enumerate(shown) if land_at and e.get("target") == land_at and e["kind"] == "sess"),
              next((i for i, e in enumerate(shown) if e.get("target") == cur and e["kind"] == "sess"),
                   next((i for i, e in enumerate(shown) if e["kind"] == "sess"),
                        next((i for i, e in enumerate(shown) if pickable(e)), 0))))
    top = 0
    # The popup door's --freeze contains background output. Repair after resize
    # only: a periodic last-row scroll otherwise repaints the frame at rest.
    heal = qo.Heal(periodic=False)
    # a list the resident panel read moments ago is not read again at once
    fresh = Refresh(vid, first=(max(0.0, fenv("FLEET_VIEW_REFRESH", 2) - (time.time() - items_at)) if pre and items_at
                                else 0) if bg else None)
    # One full page in the list's place (plan B, T486 v14 §2): the actions, a
    # choice, a question or the composer. Escape steps back a level — a question
    # asked from the actions page returns to it (`stack`) — and from the first
    # level restores the list's search/selection/scroll, its row the lit one.
    mode, mrow, mitems, mat, mtitle, pend, line = "", None, [], 0, "", None, Line()
    stack = []
    # another machine's action runs off the screen's thread (a hub write waits up
    # to its op's answer): its line lands here, then the list is read again
    landed = []

    def close_page():
        nonlocal mode, mrow, mitems, mat, pend, page, query, opened, at, top, shown, follow_list
        if page:
            query, opened, _, _ = page.snapshot
            shown = listing()
            query, opened, at, top = page.restore(shown)
            if not any(key_of(e) == page.origin for e in shown):
                at = row_gone_at(shown, at)
        mode, mrow, mitems, mat, pend, page = "", None, [], 0, None, None
        stack.clear()
        follow_list = True

    def back():
        nonlocal mode, mrow, mitems, mat, mtitle, pend, ask_focus
        if stack:
            mode, mrow, mitems, mat, mtitle, pend = stack.pop()
            ask_focus = 0
            if page:
                page.scroll, page.follow = 0, True
            return
        close_page()

    def anchor(row):
        nonlocal page, ask_focus
        if page is None:
            page = panel.Page(row, query, opened, at, top)
        else:
            page.retarget(row)
        ask_focus = 0

    def actions_page(row):
        """The lit session's actions page (Tab, [ ]): 进入 · 打开 PR · 改名… · 换成
        Codex/Claude · 回收… — a grey, unnumbered one says why it cannot run."""
        nonlocal mrow, mitems, mat, mtitle, mode
        anchor(row)
        mrow = act_row(fleet, row)
        miss = (bolt["g"].get("missing") or {}) if not mrow.get("far") else {}
        mitems = [(a["id"], label, a, why) for a, label, why in page_of(mrow, miss)]
        mat = next((i for i, m in enumerate(mitems) if not m[3]), 0)
        mtitle = mrow.get("text") or mrow.get("name") or ""
        mode = "menu"
        stack.clear()
        page.scroll, page.follow = 0, True

    def page_step(d):
        """[ ] on the actions page: the list's previous / next session's page."""
        rows_ = [e for e in shown if e["kind"] == "sess" and e.get("target")]
        i = next((n for n, e in enumerate(rows_) if key_of(e) == page.origin), -1)
        if i < 0 or not rows_:
            return
        actions_page(rows_[(i + d) % len(rows_)])

    def compose(row):
        """The 「新会话」 box (T652): opens on 开, both values chosen."""
        nonlocal mode, box
        anchor(row)
        # Resolve the defaults once; later list/search changes cannot silently
        # change its destination. Async grid loading is handled below.
        if bolt["ready"] and bolt["repo"] is None:
            bolt["repo"] = bolt_repo(bolt)
        if bolt["ready"]:
            bolt_prestart(vid, bolt)
        mode, box = "compose", 2
        page.scroll, page.follow = 0, True

    def valid_row(r):
        # Frozen origin, fresh eligibility. Never use the currently selected row
        # for an open page; a vanished/replaced origin is a refusal.
        if not r.get("target") or (r.get("gone") and r["target"].startswith(("landed:", "id:"))):
            return r
        if r.get("gone"):
            return None
        latest = pending_items if pending_items is not None else items
        e = next((e for e in latest if e.get("kind") == "sess" and e.get("target") == r["target"]
                  and bool(e.get("far")) == bool(r.get("far")) and not e.get("gone")), None)
        if e is None or e.get("lost"):
            return None
        now = act_row(fleet, e)
        if now.get("gone") or (r.get("fid") and now.get("fid") != r["fid"]):
            return None
        return now

    def entry_progress(r):
        # Curses owns the popup. A notice growing tmux's status row while this
        # synchronous entry waits used to resize underneath its stale frame.
        h, w = screen.getmaxyx()
        text = ('Waking session…' if ui_lang() == 'en' else '正在唤醒…') if r.get('state') == 'parked' or r.get('cold') else ('Opening session…' if ui_lang() == 'en' else '正在进入…')
        panel.put(screen, max(0, h - 2), 0, text + ' ' * w, w, qo.clip, 0)
        screen.refresh()

    def run(a, r, ans):
        """Do it, say how it went, read the list again (a pin, a rename, a reap
        shows at once); back on the list."""
        nonlocal items, shown, msg, mode, pend, line, msg_until
        checked = valid_row(r)
        if checked is None or (r.get("target") and not a.get("rowless") and
                               not any(x[0]["id"] == a["id"] for x in menu_of(checked))):
            msg = say("view_overlay_gone")
            return False
        r = checked
        if (r.get("far") and not r.get("lost") and a["id"] not in ("enter", "shell")) or a.get("thread"):
            def far_run():
                landed.append(act_run(qo, vid, fleet, a, r, ans, client)[1])
            threading.Thread(target=far_run, daemon=True).start()
            close_page()
            msg = say("view_act_sent_fmt", a["label"](r).rstrip("…"))
            return False
        if a['id'] == 'enter':
            entry_progress(r)
        rc, said, went = act_run(qo, vid, fleet, a, r, ans, client, wait=False)
        heal.resized(screen)
        msg_until = time.time() + 3 if a["id"] == "lang" and rc == 0 else 0
        if rc == 4 and r.get("gone") and not ans:
            # a restore that asks first (#543): its question on the bottom line,
            # y reopen the PR · r restore anyway · any other key cancels
            mode, pend, line = "ask", (a, r, "", "key", said + " · " + say("view_ask_restore")), Line()
            return False
        close_page()
        if went:
            return True     # the 看台 is on it now: the popup closes
        msg = said
        items = entries(vid)
        shown = listing()
        return False

    def pick(a, r, value=None):
        """An action picked (or one of its options): ask what it needs, else do it."""
        nonlocal mode, mitems, mat, mtitle, pend, line, ask_focus
        ask_focus = 0
        if page:
            page.scroll, page.follow = 0, True
        ask = act_ask(a, r)
        if mode == "menu" and (ask in ("choice", "text", "key") or (value is not None and (a.get("then") or {}).get(value))):
            stack.append((mode, mrow, mitems, mat, mtitle, pend))     # esc comes back here
        if value is not None:
            then = (a.get("then") or {}).get(value)
            if then:
                mode, pend, line = "ask", (a, r, value + ":", "text", then[1](r)), Line()
                return False
            return run(a, r, value)
        if ask == "choice":
            ch = a["choices"](r, fleet)
            if not ch:
                return run_none(a, r)
            mode, mitems, mat, mtitle, pend = "choice", [(v, l, a, "") for v, l in ch], 0, a["label"](r), (a, r)
            return False
        if ask in ("text", "key"):
            dflt = a.get("default")
            mode, pend, line = "ask", (a, r, "", ask, a["prompt"](r)), Line(dflt(r) if dflt else "")
            return False
        return run(a, r, "")

    def run_none(a, r):
        nonlocal msg
        close_page()
        msg = say("view_act_failed_fmt", a["label"](r), say("view_act_nothing"))
        return False

    # ⌘N (T670, EPIC T651 C2) — a key only when the person names it since T685
    # (new=cmd+n): straight into the 「新会话」 box, both values chosen — ↵ opens;
    # esc closes the popup (there is no list it came from)
    if forward == "dispatch" and bolt_at() >= 0:
        at = bolt_at()      # ⌘T, when the person named it: the panel lit on ⚡
    direct = forward == "new" and bolt_at() >= 0
    if direct:
        at = bolt_at()
        compose(shown[at])

    while True:
        if msg_until and time.time() > msg_until:
            msg, msg_until = "", 0
        if landed:
            msg = landed.pop(0)
            items = entries(vid)
            shown = listing()
        if job:
            # the ⚡ row's ↵ ended: opened ⇒ the 看台 is on it, the popup closes
            rc, said = job.pop(0)
            busy = None
            if rc == 0:
                return 0
            msg = said or say("view_new_failed")
            shown = listing()
        new = fresh.poll() if clock.written else None
        if new is not None and new == items:
            # the same list read again: only its age moves — no redraw of the
            # rows, nothing held back while the person types (task EQBE)
            items_at, pending_items = time.time(), None
        elif new is not None:
            pending_items = new
        if pending_items is not None and time.monotonic() - last_input >= 1.2 and not page:
            # Defer structural updates during typing/clicking. Keep the selected
            # identity visible after applying the newest pending snapshot.
            lit_row = shown[at] if 0 <= at < len(shown) else {}
            selected_target = lit_row.get("target", "") if lit_row.get("kind") == "sess" else ""
            lit = key_of(lit_row) if lit_row else (None, None)
            items, items_at = pending_items, time.time()
            pending_items = None
            shown = listing()
            at = refreshed_selection(shown, lit, at)
            follow_list = True
        if msg and not msg_until:
            msg_until = time.time() + 3
        heal.tick(screen)
        height, width = screen.getmaxyx()
        screen.erase()
        ban = banner(items)
        off = 2 if ban else 1
        body = max(1, height - 2 - off)
        sel = [i for i, e in enumerate(shown) if pickable(e)]
        if sel and at not in sel:
            at = min(sel, key=lambda i: abs(i - at))
        top = panel.clamp_top(top, len(shown), body)
        if follow_list:
            top = panel.reveal(top, at, body)
            if at + 1 < len(shown) and shown[at + 1]["kind"] == "ask" and at + 1 >= top + body:
                top += 1
        follow_list = False
        remote_unknown = hub_stale() or (os.environ.get("CCQUOTA_FLEET") == "1" and hub_age() is None)
        count = session_count(items, query, remote_unknown)
        aged = age_mark(items_at, fresh, bool(ban))
        count_x = max(2, width - 2 - qo.cells(count) - qo.cells(aged))
        if page and mode == "compose":
            # the 「新会话」 box's own first line stands where 搜索会话 stood (T774),
            # as ✦ 消息's page puts its title there; esc gives the search back
            panel.put(screen, 0, 0, compose_title(qo.cells), width - 1, qo.clip, attr(("bold",)))
        else:
            panel.put(screen, 0, 0, row_lead("›") + (query or say("view_search_ph")), count_x - 1, qo.clip)
            panel.put(screen, 0, count_x, count, width - count_x - 1, qo.clip, attr(("bold",)))
            if aged:
                cx = count_x + qo.cells(count)
                panel.put(screen, 0, cx, aged, max(0, width - cx - 1), qo.clip, attr(("dim",)))
        if ban:
            try:
                screen.addnstr(1, 0, qo.clip(cmd_line(ban, qo.cells), width - 1), width - 1, attr(("red",)) or curses.A_BOLD)
            except curses.error:
                pass
        # Column thresholds use physical terminal width; writes still reserve the last cell.
        for y, segs in enumerate(paint(shown[top:top + body], at - top, width, qo.cells, qo.clip) if not page else [], off):
            x = 0
            for text, style in segs:
                if x >= width - 1:
                    break
                try:
                    panel.put(screen, y, x, text, width - 1 - x, qo.clip, attr(style))
                except curses.error:
                    pass
                x += qo.cells(text)
        lit_e = shown[at] if 0 <= at < len(shown) else {}
        foot = (say("view_task_starting_fmt", busy["title"]) if busy else msg) or (legend() if show_legend else "")
        fstyle = ("dim",)
        if not foot and not page and lit_e.get("kind") == "sess":
            # what the plan-B row no longer carries, or why a search listed it
            foot, red = (match_why(lit_e, query), False) if query.strip() else ("", False)
            if not foot:
                foot, red = note_of(lit_e)
            fstyle = ("red",) if red else fstyle
        panel.put(screen, height - 2, 0, fill(cmd_line(foot, qo.cells), width - 1, qo.cells, qo.clip) if foot else foot, width - 1, qo.clip, attr(fstyle))
        keys = say("view_keys_sending") if busy else say("view_keys_short")
        if not busy and not page and epic_folds(lit_e) and not query.split():
            keys = say("view_keys_epic") + "  " + keys
        elif not busy and not page and lit_e.get("kind") == "sess" and not query.split():
            # the session tree: a parent's → / ←, a child's opener and its g
            if lit_e.get("tree_twisty"):
                keys = say("view_keys_epic") + "  " + keys
            if lit_e.get("tree_opener"):
                keys = say("view_keys_tree_child_fmt", lit_e.get("tree_opener_title") or "") + "  " + keys
        hits, controls = {}, {}
        if page:
            # the page (plan B): its object on top — the session line as the list
            # draws it, or ⚡ 新任务 — a rule, then one item a line, list-styled
            w = width - 1
            head = page.row if mode != "compose" else None
            if mode == "compose":
                hsegs = []      # its title is row 0's (T774)
            elif head and head.get("kind") == "sess":
                hsegs = row_segs(head, width, qo.cells, qo.clip)
            else:
                hsegs = [(cmd_line((head or {}).get("text") or mtitle, qo.cells), ("bold",))]
            x = 0
            for text, style in hsegs:
                panel.put(screen, off, x, text, w - x, qo.clip, attr(style))
                x += qo.cells(text)
            pg = off + (1 if hsegs else 0)     # the rule, then the page's lines
            panel.put(screen, pg, 0, "─" * w, w, qo.clip, attr(("dim",)))
            lines, selected, cursor = [], None, None
            if mode in ("menu", "choice"):
                n = 0
                for i, (_, label, _, why) in enumerate(mitems):
                    if why:
                        lines.append((" " * TEXT_X + label + "  " + why, ("dim",)))
                        continue
                    n += 1
                    lines.append((row_lead(str(n) if n < 10 else "") + label, ("lit",) if i == mat else ()))
                if mode == "menu" and head and head.get("kind") == "sess":
                    # the window's ID under its actions (EPIC T497 C3): segments, aliases, hub
                    lines.extend(id_page(head, w))
                    lines.extend(link_page(head))
                selected = mat
                keys = say("view_page_keys_fmt", "1–%d" % min(9, max(1, n))) if mode == "menu" else \
                    say("view_choice_keys_fmt", "1–%d" % min(9, max(1, n)))
            elif mode == "ask":
                # what is asked (the action's name), then the line: a text's
                # `prompt› words▏`, a key's whole question (y/n)
                lines.append(("  " + pend[0]["label"](pend[1]).rstrip("…"), ()))
                if pend[3] == "text":
                    lead = "  " + pend[4]
                    controls[len(lines)] = 0
                    lines.append((lead + line.text + "▏", ("lit",) if ask_focus == 0 else ()))
                    if ask_focus == 0:
                        cursor = len(lines) - 1, qo.cells(lead + line.text)
                else:
                    prompt = panel.Editor(pend[4])
                    for a0, b0 in prompt.rows(max(2, w - 2), qo.cells):
                        controls[len(lines)] = 0
                        lines.append(("  " + prompt.text[a0:b0], ("lit",) if ask_focus == 0 else ()))
                for k, label in ((1, say("view_confirm")), (2, say("view_cancel"))):
                    controls[len(lines)] = k
                    lines.append(("  " + label, ("lit",) if ask_focus == k else ()))
                selected = max(i for i, k in controls.items() if k == ask_focus)
                keys = say("view_ask_keys_back") if stack else say("view_ask_keys")
            elif mode == "compose":
                # the 「新会话」 box (T652): 仓库 ‹›, Agent ‹›, 开 — nothing to type
                if bolt["ready"] and bolt["repo"] is None:
                    bolt["repo"] = bolt_repo(bolt)
                # the agent is not pinned: untouched, it is the box's repo's own (T670)
                cells, note = bolt_cells(bolt, "")
                if box not in bolt_order(bolt):
                    box = 2     # a 模型 cell the hub no longer offers: back on 开
                for k, label in zip(bolt_order(bolt), [c[0] for c in cells] + [say("view_new_open")]):
                    controls[len(lines)] = k
                    lines.append((" " * TEXT_X + label, ("lit",) if box == k else ()))
                selected = next(i for i, k in controls.items() if k == box)
                if note:
                    lines.append((" " * TEXT_X + note, ("dim",)))
                keys = say("view_compose_keys")
            area = max(1, body - 1 - (pg - off))
            page.scroll = panel.clamp_top(page.scroll, len(lines), area)
            if page.follow and selected is not None:
                page.scroll = panel.reveal(page.scroll, selected, area)
            page.follow = False
            for k, (text, style) in enumerate(lines[page.scroll:page.scroll + area]):
                y = pg + 1 + k
                text = qo.clip(text, w)
                panel.put(screen, y, 0, text + " " * max(0, w - qo.cells(text)), w, qo.clip, attr(style))
                hits[y] = page.scroll + k
            if cursor and page.scroll <= cursor[0] < page.scroll + area:
                try:
                    curses.curs_set(1)
                    screen.move(pg + 1 + cursor[0] - page.scroll, min(w - 1, cursor[1]))
                except curses.error:
                    pass
            else:
                curses.curs_set(0)
        else:
            curses.curs_set(0)
        panel.put(screen, height - 1, 0, cmd_line(keys, qo.cells), width - 1, qo.clip, attr(("dim",)))
        screen.refresh()
        if not clock.written:
            clock.mark("frame")
            clock.done()
            loader.start()
            after_frame(vid, client, items, pre)
        timeout_ms = min(heal.timeout(False) or 1000, fresh.wait_ms(), 200 if busy or not bolt["ready"] else 1000,
                         max(50, int((msg_until - time.time()) * 1000)) if msg_until else 1000)
        t_key = time.monotonic()
        try:
            ch = panel_key(screen, timeout_ms, job if busy else None, inputs)
        except curses.error:
            # a read that fails at once, again and again, is a terminal that is gone
            # (its popup closed, the tty revoked): the panel ends — it spun at 100 %
            # CPU for hours under no one's screen (task EQBE)
            fast_errs = fast_errs + 1 if time.monotonic() - t_key < timeout_ms / 4000.0 else 0
            if fast_errs >= 50 and tty_gone():
                return 1
            continue
        fast_errs = 0
        if ch is None:
            continue
        if ch == curses.KEY_RESIZE:
            # A resize queued during a slow entry is not an acknowledgement
            # of its result. Preserve the explanation until an actual key.
            heal.resized(screen)
            follow_list = False
            if page:
                page.follow = False
            continue
        last_input = time.monotonic()
        if isinstance(ch, tuple) and ch[0] == "paste":
            if page:
                if mode == "ask" and ask_focus == 0 and pend[3] == "text":
                    line.text += " ".join(ch[1].split())[:400]
                # Pasting onto a button never activates it.
                continue
            # Search paste is a single edit; no newline/Tab may run a command.
            query += " ".join(ch[1].split())[:4000]
            shown = listing()
            at = next((i for i, e in enumerate(shown) if e["kind"] == "sess"),
                      next((i for i, e in enumerate(shown) if e.get("cmd") == "new"), 0))
            top, follow_list = 0, True
            continue
        msg, msg_until = "", 0
        if ch in ("\x1b", "\x03"):
            if page and not (direct and mode == "compose" and not stack):
                back()
                continue
            return 0
        if busy:
            continue
        if ch == "\x1c":
            # ⌘\ · ⌃\ (EPIC T651 C3): the home shell from every page — the list, a row's
            # Tab page, the new-session box; a session's own is its Tab page's 命令行
            if open_home_shell(qo, vid, client) == 0:
                return 0
            msg = say("view_shell_failed_fmt", here_label(view_row(vid)))
            continue
        if ch == curses.KEY_MOUSE:
            try:
                _, mx, my, _, buttons = curses.getmouse()
            except curses.error:
                continue
            wheel = -1 if buttons & getattr(curses, "BUTTON4_PRESSED", 0) else 1 if buttons & getattr(curses, "BUTTON5_PRESSED", 0) else 0
            if page:
                # the page takes the whole list area; a click elsewhere is nothing
                if wheel:
                    page.scroll += wheel
                    continue
                i = hits.get(my)
                if i is None:
                    continue
                if mode in ("menu", "choice"):
                    if i >= len(mitems) or mitems[i][3]:
                        continue
                    mat = i
                elif mode == "compose":
                    # a click lights a value (again: its next one); a click on 开 opens
                    if i not in controls:
                        continue
                    if controls[i] in BOLT_FOCUS:
                        if box == controls[i]:
                            bolt["focus"] = BOLT_FOCUS[box]
                            bolt_step(bolt, "", 1)
                        box = controls[i]
                        continue
                    box = 2
                elif mode == "ask":
                    ask_focus = controls.get(i, ask_focus)
                ch = "\n" if buttons & (curses.BUTTON1_CLICKED | curses.BUTTON1_RELEASED | curses.BUTTON1_DOUBLE_CLICKED) else None
            elif off <= my < off + body:
                if wheel:
                    top = panel.clamp_top(top + wheel, len(shown), body)
                    continue
                i = top + my - off
                tw = shown[i] if i < len(shown) and shown[i]["kind"] == "sess" else {}
                if tw.get("tree_twisty") and not query.split() and \
                        buttons & (curses.BUTTON1_CLICKED | curses.BUTTON1_RELEASED) and \
                        0 <= mx - name_col(width) - qo.cells(tw.get("tree_prefix") or "") < 2:
                    # a click on a parent's ▸ / ▾ (the session tree) folds it — its
                    # twisty sits after its tree prefix
                    at, follow_list = i, False
                    folds = tree_toggle(folds, fleet, tw["tree_key"], tw["tree_twisty"] == "shut", items)
                    shown = listing()
                    at = tree_at_row(shown, tw["tree_key"], at)
                    continue
                if i < len(shown) and epic_folds(shown[i]) and not query.split() and \
                        buttons & (curses.BUTTON1_CLICKED | curses.BUTTON1_RELEASED) and \
                        0 <= mx - name_col(width) < 2:
                    # a click on the driver's ▸ / ▾ folds it (T507)
                    at, follow_list = i, False
                    epic_toggle(items, fleet, shown[i]["target"], not shown[i].get("expanded"))
                    shown = listing()
                    continue
                if i < len(shown) and pickable(shown[i]):
                    at = i
                    follow_list = False
                    # Single click selects; double click enters or opens composer.
                    ch = "\n" if buttons & curses.BUTTON1_DOUBLE_CLICKED else None
                else:
                    continue
            else:
                continue
        if page:
            if mode in ("menu", "choice"):
                live_i = [i for i, m in enumerate(mitems) if not m[3]]
                digit = isinstance(ch, str) and len(ch) == 1 and ch in "123456789"
                if ch in ("\t", curses.KEY_BTAB, curses.KEY_UP, curses.KEY_DOWN, "\x10", "\x0e") and live_i:
                    d = 1 if ch in ("\t", curses.KEY_DOWN, "\x0e") else -1
                    k = live_i.index(mat) if mat in live_i else 0
                    if ch in ("\t", curses.KEY_BTAB):
                        mat = live_i[(k + d) % len(live_i)]
                    else:
                        mat = live_i[max(0, min(len(live_i) - 1, k + d))]
                    page.follow = True
                elif mode == "menu" and ch in ("[", "]"):
                    page_step(-1 if ch == "[" else 1)
                elif (ch in ("\n", "\r", curses.KEY_ENTER) or digit) and live_i:
                    if digit:
                        if int(ch) > len(live_i):
                            continue
                        mat = live_i[int(ch) - 1]
                    if mat not in live_i:
                        continue
                    v, _, a, _ = mitems[mat]
                    if pick(a, mrow) if mode == "menu" else pick(a, pend[1], v):
                        return 0
                continue
            if mode == "ask":
                a, r, pre, kind, _ = pend
                if ch in ("\t", curses.KEY_BTAB, curses.KEY_UP, curses.KEY_DOWN):
                    d = 1 if ch in ("\t", curses.KEY_DOWN) else -1
                    ask_focus = (ask_focus + d) % 3 if ch in ("\t", curses.KEY_BTAB) else max(0, min(2, ask_focus + d))
                    page.follow = True
                elif ch in ("\n", "\r", curses.KEY_ENTER) and ask_focus == 2:
                    back()
                elif kind == "key" and ask_focus == 0 and isinstance(ch, str) and ch in (a.get("keys") or ""):
                    if a.get("yes") and ch not in "yY":
                        back()
                    elif run(a, r, ch):
                        return 0
                elif ch in ("\n", "\r", curses.KEY_ENTER):
                    text = ("y" if a.get("yes") else "") if kind == "key" else line.text.strip()
                    if not text:
                        back()
                    elif run(a, r, pre + text):
                        return 0
                elif ask_focus == 0 and kind == "text":
                    line.key(ch)
                continue
            if mode == "compose":
                # the 「新会话」 box (T652): Tab / ↑↓ walk the three, ←→ change the
                # lit value, ↵ on a value goes to 开, ↵ on 开 opens
                if ch in ("\t", curses.KEY_BTAB, curses.KEY_UP, curses.KEY_DOWN, "\x10", "\x0e"):
                    order = bolt_order(bolt)
                    at_box = order.index(box) if box in order else len(order) - 1
                    box = order[(at_box + (1 if ch in ("\t", curses.KEY_DOWN, "\x0e") else -1)) % len(order)]
                elif box in BOLT_FOCUS and ch in (curses.KEY_LEFT, curses.KEY_RIGHT, " "):
                    bolt["focus"] = BOLT_FOCUS[box]
                    bolt_step(bolt, "", -1 if ch == curses.KEY_LEFT else 1)
                elif box in BOLT_FOCUS and ch in ("\n", "\r", curses.KEY_ENTER):
                    box = 2
                elif box == 2 and ch in ("\n", "\r", curses.KEY_ENTER, " "):
                    if not bolt["ready"]:
                        msg = say("view_grid_loading")
                        continue
                    repo = bolt_repo(bolt)
                    if repo and repo not in bolt["g"].get("repos", []):
                        msg = say("view_draft_repo_gone")
                        continue
                    missing = bolt["g"].get("missing") or {}
                    if not bolt_model(bolt) and bolt_agent(bolt) in missing:
                        msg = str(missing[bolt_agent(bolt)]) or say("view_draft_agent_gone")
                        continue
                    argv, title, where = bolt_argv(qo, vid, client, bolt)
                    # a model start (task J7BN) is not `do new`: no stub, its job says how it ended
                    if not bolt_model(bolt) and bolt_stub(vid, client, argv, where, bolt_prestart_env(bolt), qo):
                        # the new session's window is on the screen (T992): the
                        # road goes on behind it, the popup closes now
                        return 0
                    busy = {"title": title, "where": where}
                    bolt_run(argv, job)
                continue
            continue
        if ch in (curses.KEY_UP, "\x10", curses.KEY_DOWN, "\x0e"):
            # as drawn, both ways round (T762) — no row is skipped or jumped to
            at = nav_step(shown, at, 1 if ch in (curses.KEY_DOWN, "\x0e") else -1)
            follow_list = True
            continue
        tw = shown[at] if 0 <= at < len(shown) and shown[at]["kind"] == "sess" and not query.split() else {}
        arrow = tree_arrow(tw, ch == curses.KEY_RIGHT) if ch in (curses.KEY_LEFT, curses.KEY_RIGHT) else None
        if arrow:
            # the session tree: → opens a parent, ← shuts it; ← on a child goes up
            # to the row it hangs under and shuts that — ↵ only ever opens
            folds = tree_toggle(folds, fleet, arrow[0], arrow[1], items)
            shown = listing()
            at = tree_at_row(shown, arrow[0], at)
            continue
        if ch == "g" and tw.get("tree_opener") and not query:
            # g on a child (the session tree): the cursor on the session that opened it
            at = tree_at_row(shown, tw["tree_opener"], at)
            follow_list = True
            continue
        if ch in (curses.KEY_LEFT, curses.KEY_RIGHT) and 0 <= at < len(shown) and shown[at]["kind"] == "sess" \
                and not query.split() and (epic_folds(shown[at]) or (shown[at].get("fold") and ch == curses.KEY_LEFT)):
            # an EPIC (T507): → opens the driver, ← shuts it; ← on a member goes up
            # to its driver and shuts it — ↵ still goes to the session
            tgt = shown[at]["target"] if epic_folds(shown[at]) else shown[at]["fold"]
            epic_toggle(items, fleet, tgt, ch == curses.KEY_RIGHT)
            shown = listing()
            at = next((i for i, x in enumerate(shown) if x["kind"] == "sess" and x.get("target") == tgt), at)
            continue
        if ch in (curses.KEY_LEFT, curses.KEY_RIGHT) and 0 <= at < len(shown) and shown[at]["kind"] == "sec":
            # → opens a folding heading (已结束), ← shuts it — as ↵ toggles it
            # (issue #3666: only ↵ did, the arrows fell through to nothing)
            opened = sec_fold(opened, shown[at]["sec"], ch == curses.KEY_RIGHT)
            shown = listing()
            continue
        if ch == "\t":
            if lit_e.get("cmd") == "new":
                compose(lit_e)
                continue
            if lit_e.get("cmd") == "lang":
                # the language row's options (issue #3329): 中文 · English · 跟系统走
                anchor(lit_e)
                a = ACTION["lang"]
                mitems = [(v, label, a, "") for v, label in a["choices"]({}, fleet)]
                mode, mat, mtitle, pend = "choice", 0, a["label"]({}), (a, {})
                continue
            if 0 <= at < len(shown) and shown[at]["kind"] == "sess":
                actions_page(sched_run(items, shown[at]))
            continue
        if ch in ("\n", "\r", curses.KEY_ENTER):
            if not (0 <= at < len(shown)):
                continue
            e = shown[at]
            if e["kind"] == "sec":
                opened ^= {e["sec"]}
                shown = listing()
                continue
            if e["kind"] == "cmd":
                # ⚡ (issue #3327): words ⇒ a task, none ⇒ a blank session — off the
                # screen's thread, the row its progress until it opens
                if e["act"] == "new":
                    compose(e)
                    continue
                if e["act"] == "lang":
                    run(ACTION["lang"], {}, "")     # flips it; the list redraws in it
                    continue
                if e["act"] == "notices":
                    # ✦ 消息 (T675, T701): the page, then the list again (its count read
                    # anew) — or, when the page went to a message's session, closed
                    if notices_pick(screen, vid, client):
                        return 0
                    heal.resized(screen)
                    shown = listing()
                    continue
                if e["act"] == "pin":
                    # the session in view (issue #3517): its own 置顶 item
                    anchor(e)
                    if pick(ACTION["pin"], act_row(fleet, e["row"])):
                        return 0
                    continue
                if e["act"] == "quit":
                    # 退出 fleet (T685): y / n first
                    anchor(e)
                    if pick(ACTION["quit"], e["row"]):
                        return 0
                    continue
                if e["act"] == "reapall":
                    # 已结束 · 还开着 (issue #3731): y/N first, then all of them
                    anchor(e)
                    pick(ACTION["reapall"], e["row"])
                    continue
                if e["act"] == "history":
                    # 已关闭's 「更早的 X 个」 (issue #3731): the history list here
                    if history_pick(screen, fleet) == 0:
                        return 0
                    heal.resized(screen)
                    items = entries(vid)
                    shown = listing()
                    continue
                rc, msg, went = act_run(qo, vid, fleet, ACTION[e["act"]], e["row"], "", client)
                if went:
                    return 0
                continue
            # a schedule's own row: ↵ goes to its newest run, as ↵ on that run would
            e = sched_run(items, e)
            if e.get("sched_parent"):
                continue
            target = e.get("target") or ""
            if not target:
                continue
            if e.get("ledger") or e.get("gone"):
                # Read the retained ID/segments and available actions. Merely
                # opening this page never selects Continue task or restore.
                actions_page(e)
                continue
            msg = lost_msg(e) or ""
            if msg:
                continue
            entry_progress(e)
            rc = go(qo, vid, target, "popup", client, e)
            heal.resized(screen)
            if rc == 0:
                return 0
            msg = far_miss(vid, e, rc)
            continue
        if ch == "\x14":
            # ⌃T (issue #3517): 置顶 / 取消置顶 the lit session, as its Tab menu would
            e = shown[at] if 0 <= at < len(shown) else {}
            if e.get("kind") != "sess" or not e.get("target") or e.get("gone") or e.get("sched_parent"):
                continue
            anchor(e)
            if pick(ACTION["pin"], act_row(fleet, e)):
                return 0
            continue
        if ch == "?" and not query:
            # an empty query: `?` is the legend, not a letter (with text it is one)
            show_legend = not show_legend
            continue
        if ch in (curses.KEY_BACKSPACE, "\x7f", "\b"):
            query = query[:-1]
        elif isinstance(ch, str) and ch.isprintable():
            query += ch
        else:
            continue
        show_legend = False
        lit = shown[at].get("target") if 0 <= at < len(shown) else None
        if not query and lit and 0 <= at < len(shown) and shown[at].get("tree_hidden"):
            # back from a search on a row a shut ▸ hides: open its ancestors
            folds = tree_reveal(folds, fleet, items, lit, cur, selected_target)
        shown = listing()
        # typed words: the best session hit is lit; none hit — the language row
        # when they name it (语言 · lang …, issue #3329; 消息 …, T675), else ⚡
        at = next((i for i, e in enumerate(shown) if e["kind"] == "sess"),
                  next((i for i, e in enumerate(shown) if query and (e.get("cmd") in ("lang", "pin", "notices") or e.get("hit"))),
                       next((i for i, e in enumerate(shown) if e.get("cmd") == "new"),
                            next((i for i, e in enumerate(shown) if pickable(e)), 0))))
        if not query:
            at = next((i for i, e in enumerate(shown) if e["kind"] == "sess" and e.get("target") in (lit, cur)), at)
        elif 0 <= at < len(shown) and shown[at].get("tree_hidden"):
            # a search lit a row a shut ▸ hides: its ancestors open (drawn flat now)
            folds = tree_reveal(folds, fleet, items, shown[at]["target"], cur, selected_target)
        top, follow_list = 0, True


# --- the entry --------------------------------------------------------------------------

def opt(argv, name):
    return argv[argv.index(name) + 1] if name in argv[:-1] else ""


def main(argv, qo):
    me = os.path.normpath(os.path.abspath(qo.__file__)) if getattr(qo, "__file__", None) else ""
    if argv[:1] == ["view-keys"]:
        # --socket <label>: a caller outside the server (attach --thin over ssh)
        if opt(argv, "--socket"):
            _SOCK[0] = opt(argv, "--socket")
            os.environ.pop("TMUX", None)
        return view_keys(me, "--if-stale" in argv, browser="--browser" in argv)
    if argv[:1] == ["go"] and len(argv) >= 3:
        vid = view_id(argv[1])
        return go(qo, vid, argv[2], opt(argv, "--how") or "go", opt(argv, "--client")) if vid else 2
    vid = view_id(opt(argv, "--view"))
    if not vid:
        return 2
    client = opt(argv, "--client")
    if argv[:1] == ["do"] and len(argv) >= 2:
        return do(qo, argv[1], vid, client, opt(argv, "--target"),
                  {k: opt(argv, "--" + k) for k in ("repo", "agent", "prompt", "draft", "t0", "stub")})
    if argv[:1] == ["view-peers"]:
        if opt(argv, "--socket"):
            _SOCK[0] = opt(argv, "--socket")
            os.environ.pop("TMUX", None)
        return view_peers(vid)
    if argv[:1] == ["view-shell"] and len(argv) >= 5 and argv[1] in ("here", "far", "home"):
        rest = [a for i, a in enumerate(argv) if a != "--view" and argv[i - 1] != "--view"]
        return shell_pane(vid, *rest[1:5])
    if argv[:1] == ["view-order"]:
        order_save(vid, entries(vid))
        return 0
    if argv[:1] in (["view-menu"], ["view-act"]):
        flags = ("--view", "--client", "--text")
        rest = [x for i, x in enumerate(argv[1:], 1) if x not in flags + ("--yes",) and argv[i - 1] not in flags]
        if argv[0] == "view-menu":
            return cli_menu(vid, rest[0]) if rest else 2
        if len(rest) < 2:
            return 2
        return cli_act(qo, vid, rest[0], rest[1], opt(argv, "--text") if "--text" in argv[:-1] else None,
                       "--yes" in argv, client)
    if argv[:1] == ["view-panel"]:
        # the popup's lines with its ⚡ / ⏻ rows (issues #3180, #3327): kind · cmd · text
        q = " ".join(a for i, a in enumerate(argv[1:], 1) if a not in ("--view", "--client")
                     and argv[i - 1] not in ("--view", "--client"))
        for e in panel_rows(entries(vid), q, {"ended", "gone"}, bolt=bolt_new(grid_read(vid)), cur=current(vid)):
            print("\t".join((e["kind"], e.get("cmd") or e.get("target") or e.get("group") or e["kind"], e.get("text") or "")))
        return 0
    if argv[:1] == ["view-gone"]:
        # read the 已回收 list now and wait (the selftest, a person's evidence)
        return 0 if gone_read(view_fleet(vid), wait=True) else 1
    if argv[:1] == ["view-rows"]:
        rest = [a for i, a in enumerate(argv[1:], 1) if a not in ("--view", "--client")
                and argv[i - 1] not in ("--view", "--client")]
        gl = glyphs()
        for e in visible(entries(vid), " ".join(rest), {"ended", "gone"}):
            print("\t".join((e["kind"], e.get("target") or e.get("of") or e.get("cmd") or e.get("sec") or e.get("group") or "",
                             e.get("word") or "", e.get("text") or "", e.get("right") or "", e.get("foot") or "",
                             gl.get(e.get("sym") or "", "") if e["kind"] == "sess" else "",
                             e.get("group") or "", " ".join(e.get("tags") or ()))))
        return 0
    if argv[:1] == ["view-notice"]:
        if opt(argv, "--socket"):
            _SOCK[0] = opt(argv, "--socket")
            os.environ.pop("TMUX", None)
        return keys_notice(vid, client)
    os.environ.setdefault("ESCDELAY", "25")
    return curses.wrapper(popup, qo, vid, client, opt(argv, "--forward"), opt(argv, "--at"))
