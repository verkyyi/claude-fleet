#!/usr/bin/env python3
"""fleet-topbar.py — a session's top line, drawn ON the machine as a thin client's
看台's status line (issue #2763, EPIC #2999 C1; fleet-remote-view.sh attach
--thin). It says THIS session only, in the ⌘P panel's own glyphs (issue #3194,
EPIC #3178): going round the sessions, and what the others are doing, is the
panel's. (It began as the old client's stage line, issue #1904 — that client and
its record, switch-bar.json, went with issue #3008.)

    fleet-topbar.py render --node view=<id> s=<fleet> reg=<dir> g=<dir> sock=<socket> cw= w= [pc=] [pd=] [vt=]
        the line, as tmux format — see render_node below (vt=: keep_title)
    fleet-topbar.py fit <cols> <record.json> [down=] [rr=] [now=] [ups=1]
        the plain text of layout() for a record (selftest)
    fleet-topbar.py inbox --node cw= [vl=]
        the message row under the line (T701) — see render_inbox below
    fleet-topbar.py inbox-text <cols> [now=] [g=<cache dir>]
        its plain text, `-` when the row is folded (selftest)
    fleet-topbar.py inline-text <cols> [now=] [g=<cache dir>]
        a one-line 看台's line while a message is live (task EQBE), `-` none (selftest)

The left is tokenman's brand and the session's name (task ZDYN): 「tokenman ·
修缓存」, the same in every state — the session's state, its #N and its question
are the ⌘P panel's, where they are seen anyway. The name is clipped with `…`. The right is the window's resources, at
three widths: a phone (~45 columns) has 「62%」; from 80 「PR #N」 and 「62% Opus
5.5 high」; from 140 the PR's checks, 「剩余 62% · Opus 5.5 · high」 and 「⌘P」.
On every width 「今天 12.3 万」 after the context when the hub recorded pool
tokens for the session today (issue #3377, the record's tokens_today — none ⇒
nothing, never 0). The whole line grey while its machine is out of reach or on
the relay — the only time the machine is written. The line says the session and
nothing else (T701): every reminder is the message row's, a second status line
that is there only while a message not seen yet is live (bin/fleet_notice.py's book).
"""
import json
import base64
import os
import re
import subprocess
import sys
import time
import unicodedata
from pathlib import Path

BIN = Path(__file__).absolute().parent

sys.path.insert(0, str(BIN))
import fleet_view as FV   # noqa: E402 — the ⌘P panel: its glyph table is the one table (#3194)

# colours: the 看台 line's own (the old client's stage palette)
FG, DIM, HL, OK, WARN, BAD = "#a9b1d6", "#565f89", "#7aa2f7", "#9ece6a", "#e0af68", "#f7768e"
BG_DOWN = "#3b4261"
# the brand on the line's left (task ZDYN): extras/web-console/src/shared/brand.ts's
# name, extras/fleet-theme/theme.css's clay (--fleet-clay) and ink (--fleet-ink)
BRAND = "tokenman"
BRAND_CLAY, BRAND_INK = "#d9765a", "#f3ede6"

# the design's three widths: a phone (~45) has the %; from MID the PR, the model
# and effort; from WIDE the PR's checks, 「剩余」 and the ⌘P hint
MID, WIDE = 80, 140


def read_record(path):
    try:
        rec = json.loads(path.read_text())
    except (OSError, ValueError):
        return None
    return rec if isinstance(rec, dict) else None


def cells(text):
    """Cells as the panel counts them (fleet-quickopen.py char_cells): wide /
    full-width 2, a riding mark or zero-width 0, else 1 — so » and ∙ (ambiguous
    width) are one cell, as the panel draws them."""
    return sum(0 if unicodedata.category(c) in ("Mn", "Me", "Cf") else
               2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in text)


def clip(text, room):
    """`text` in at most `room` cells, ending in `…` when cut; "" for no room."""
    if cells(text) <= room:
        return text
    if room < 2:
        return ""
    out, used = "", 0
    for c in text:
        w = cells(c)
        if used + w > room - 1:
            break
        out, used = out + c, used + w
    return out + "…"


# @remote_via's route word for the hub relay: fleet-connect.py route_label's, a value
# the 看台's registry row carries (`auto 中转`), matched here — never drawn
RELAY_WORD = "\u4e2d\u8f6c"


def trouble_text(rec, down, route, via, pin, tries, cols):
    """The machine — only when something is wrong with reaching it: 「mac-a 连不上」
    (lost, or this machine's connection to it dropped; a pinned route reconnecting
    adds 「第 N 次重连」 from MID) or 「mac-a 经中转」 (on the hub relay). '' when all
    is well: the machine is otherwise never written (#3194)."""
    node = rec.get("node") or "?"
    if rec.get("lost") or down:
        n = int(tries) if str(tries).isdigit() else 0
        return say("topbar_down_fmt", node) + (" · " + say("topbar_retry_fmt", n)
                                               if down and pin and n and cols >= MID else "")
    if route == "relay" or (via or "").partition(" ")[2] == RELAY_WORD:
        return say("topbar_relay_fmt", node)
    return ""


def ctx_parts(rec, cols, now):
    """The context reading (issue #2717), on every width: 「62%」 · from MID
    「62% Opus 5.5 high」 · from WIDE 「剩余 62% · Opus 5.5 · high」. The % by
    what is left (>50 green, 20–50 amber, <20 red; the handoff band adds ⚠), the
    whole of it grey with 「· N 分钟前」 once the reading is 5 minutes old. No
    ctx_left (nothing measured, an older node) ⇒ no parts."""
    band = rec.get("ctx_band")
    if band == "reset":
        return [(say("topbar_ctx_reset"), DIM, "")]
    estimated = band == "est"
    left = rec.get("ctx_left")
    if not isinstance(left, int) or isinstance(left, bool):
        return []
    ts = rec.get("ctx_ts")
    old = isinstance(ts, int) and not isinstance(ts, bool) and ts > 0 and now - ts >= 300
    pcol = DIM if old or estimated else BAD if band == "handoff" or left < 20 else WARN if left <= 50 else OK
    pct = ("≈" if estimated else "") + "%d%%" % left
    pct = (say("topbar_left_fmt", pct) if cols >= WIDE else pct) + (" ⚠" if band == "handoff" else "")
    out = [(pct, pcol, "")]
    model, effort = rec.get("model") or "", rec.get("effort") or ""
    sep = " · " if cols >= WIDE else " "
    tail = ""
    if model and cols >= MID:
        tail += sep + model + (sep + effort if effort else "")
    if old and cols >= MID:
        tail += " · " + say("topbar_ago_fmt", (now - ts) // 60)
    if tail:
        out.append((tail, DIM if old or estimated else FG, ""))
    return out


def pr_part(pr, cols):
    """「PR #3171」, from WIDE with its checks (✓ / … / ✗); a merged one
    「PR 已合并」. The producer's cell (tmux-dashboard-rows.sh): `#N<ci>` open,
    merged / live / deploy… / deploy✗, closed."""
    gl = FV.glyphs()
    if pr in FV.MERGED_PR:
        return (say("topbar_pr_merged") + ((" ✗" if gl is FV.GLYPHS else " x") if pr == "deploy✗" and cols >= WIDE else ""),
                BAD if pr == "deploy✗" else OK, "pr")
    if pr == "closed":
        return (say("topbar_pr_closed"), DIM, "pr")
    m = re.match(r"#([0-9]+)(.*)", pr)
    if not m:
        return (pr, DIM, "pr")
    ci = m.group(2)
    good, bad = ci.startswith("✓"), "✗" in ci or "✖" in ci or "!" in ci
    text = "PR #" + m.group(1)
    if cols >= WIDE:
        fancy = gl is FV.GLYPHS
        text += " " + (gl["done"] if good else ("✗" if fancy else "x") if bad else "…" if fancy else "...")
    return (text, OK if good else BAD if bad else WARN, "pr")


def upstream_text():
    """「上游连不上：连接被重置（4 次）」 while this machine's credential proxy keeps
    failing upstream (T657, fleet_upstream_stats.banner's threshold); '' otherwise."""
    try:
        import fleet_upstream_stats as US
        b = US.banner()
    except Exception:
        return ""
    return say("topbar_upstream_fmt", say("topbar_up_" + b[0]), b[1]) if b else ""


def brand_parts():
    """The line's left: tokenman's name, the same in every state and width (task
    ZDYN) — what the session is doing is the ⌘P panel's, never this line's. The
    wordmark's colours (extras/fleet-theme/wordmark.svg): the name in ink, bold,
    its o — the wordmark's Pac-Man — in clay. NO_COLOR: uncoloured."""
    color = FV.color_on()
    ink, clay = (BRAND_INK, BRAND_CLAY) if color else (None, None)
    return [(" ", None, ""), (BRAND[0], ink, "brand"), (BRAND[1], clay, "brand"),
            (BRAND[2:], ink, "brand"), (" ", None, "")]


def layout(rec, cols, down="", route="", now=None, via="", pin="", tries="", upstream="", launchd=""):
    """The line as a list of (text, colour, range) parts plus its background
    (None / BG_DOWN): tokenman · title …… PR · context (· 今天 N) (· 上游连不上)
    (· machine) (· ⌘P). The left is the brand and the session's name (task
    ZDYN): its state, its #N and its question are the ⌘P panel's. Grey while its machine is
    out of reach or on the relay — a connection's trouble, not the session's.
    Pure: the selftest reads `fit`."""
    now = int(time.time()) if now is None else now
    trouble = trouble_text(rec, down, route, via, pin, tries, cols)
    bg = BG_DOWN if trouble else None
    left = brand_parts()
    title = rec.get("title") or ""
    right = []
    if rec.get("pr") and cols >= MID:
        right.append([pr_part(rec["pr"], cols)])
    ctx = ctx_parts(rec, cols, now)
    if ctx:
        right.append(ctx)
    tok = rec.get("tokens_today")
    if isinstance(tok, int) and not isinstance(tok, bool) and tok > 0:
        # what the session used today on the pool (issue #3377): the hub's count,
        # never a 0 when none is recorded
        right.append([(say("topbar_today_fmt", FV.tokens_short(tok)), DIM, "")])
    park = rec.get("state")
    if park in ("parked", "waking"):
        # the parked window's line (task EQBE) — its saved screen carries no
        # 「已停放」 row of its own any more
        right.insert(0, [(say("topbar_waking" if park == "waking" else
                              "topbar_parked_wide" if cols >= MID else "topbar_parked"), HL, "park")])
    if upstream:
        right.append([(upstream, BAD, "upstream")])
    if trouble:
        right.append([(trouble, WARN, "machine")])
    if cols >= WIDE:
        right.append([("⌘P", DIM, "")])
    sep = " · " if cols >= MID else " "
    rtext = []
    for group in right:
        rtext += ([(sep, DIM, "")] if rtext else []) + group
    rtext.append((" ", None, ""))
    parts = list(left)
    if title:
        # the session's name after the brand (ZDYN): its title, clipped — never the
        # question it asks, never its state (both the panel's)
        room = cols - sum(cells(t) for t, _, _ in left) - sum(cells(t) for t, _, _ in rtext) - 4
        title = clip(title, max(0, room))
        if title:
            parts += [("· ", DIM, ""), (title, FG, "title"), (" ", None, "")]
    pad = cols - sum(cells(t) for t, _, _ in parts) - sum(cells(t) for t, _, _ in rtext)
    # Lowest priority: use only padding left by the NORMAL layout. Never shorten
    # a title or displace context, PR, usage, connection trouble or the key hint.
    tag = launchd + sep if launchd else ""
    if tag and pad >= cells(tag) + 1:
        parts += [(" " * (pad - cells(tag)), None, ""), (tag, WARN if launchd.startswith("⚠") else DIM, "")]
        return parts + rtext, bg
    parts.append((" " * max(1, pad), None, ""))
    return parts + rtext, bg


def fit(rec, cols, down="", route="", now=None, via="", pin="", tries="", upstream=""):
    parts, bg = layout(rec, cols, down, route, now, via, pin, tries, upstream)
    return "".join(t for t, _, _ in parts), bg


def tmux_text(text):
    return text.replace("#", "##")


def render(args, inbox=False):
    kv = dict(a.split("=", 1) for a in args if "=" in a)
    cols = int(kv["cw"]) if kv.get("cw", "").isdigit() else 80
    if "--node" not in args:
        print(__doc__.strip().split("\n\n")[1], file=sys.stderr)
        return 2
    return render_inbox(kv, cols) if inbox else render_node(kv, cols)


def paint(parts, bg):
    """The (text, colour, range) parts as tmux format, on `bg`: a grey line is
    plain text but for the brand, which keeps its own colours."""
    fg_all = FG if bg == BG_DOWN else None
    out = "#[bg=%s]" % bg if bg else ""
    if fg_all:
        out += "#[fg=%s]" % fg_all
    for text, colour, rng in parts:
        if not text:
            continue
        own = colour if rng == "brand" else None
        style = "fg=%s" % (own or fg_all or colour) if (colour or fg_all) else ""
        bold = ",bold" if rng == "brand" else ""
        seg = tmux_text(text)
        if rng:
            seg = "#[range=user|%s]%s#[norange]" % (rng, seg)
        if style:
            seg = "#[%s%s]%s#[nobold]" % (style, bold, seg)
        out += seg
    return out + "#[default]"


# --- the line drawn ON the machine (issue #2763, EPIC #2999 C1) ---------------------
# A thin client's 看台 (fleet-remote-view.sh attach --thin) wears its top line as
# its own status line: `render --node view=<id> s=<fleet session> reg=<registry dir>
# g=<the refresh loop's cache dir> sock=<socket> cw= w=<window> pc=<@peer_cur>
# pd=<pane_dead>`. No switch-bar.json and no task list here: the record is built
# off this machine's own books for the 看台's current window — the refresh loop's
# `remote_<session>` line for its worker id (the same columns cache_record reads;
# for another machine's window, C4, the far session's `@peer_cur`), else the
# window's own stamps (the measurement bus, the same ones `fleet ls` reads). The
# route comes from the 看台's registry row, another machine's link state from
# peerlink/state.json (C5). layout() and fit() are the client's, unchanged — a
# phone's 看台 keeps the % too (#3194: it used to drop the reading under 100 columns).

US = "\x1f"
NODE_FMT = "|".join(["#{@fleet_id}", "#{@peer_cur}", "#{@peer_node}", "#{@peer_login}",
                     # parked (task EQBE): the park page draws no row of its own
                     "#{?#{&&:#{@parked},#{@park_held}},#{?@park_waking,waking,parked},#{@claude_state}}", "#{@claude_needs}", "#{@issue}", "#{@ctx_left}",
                     "#{?#{&&:#{@ctx_est},#{==:#{@ctx_pct},}},#{?#{!=:#{@ctx_left},},est,reset},#{@ctx_band}}", "#{@ctx_ts}", "#{@model}", "#{@effort}", "#{@fleet_role}",
                     "#{window_name}", "#{@task}"])
TASK_RE = re.compile(r"T[1-9][0-9]{0,17}")


def ticket(issue, task, fid=""):
    """The number in the bar (issue #3325): the issue's #N when there is one, else
    the window's ID code as the panel shows it (EPIC T644 C4: 2 places, unique among
    the unfinished — fleet_id.shown), else the hub's task record T<n> (@task, an
    older window with no ID), else nothing."""
    if issue.isdigit():
        return "#" + issue
    fi = FV.fleet_id_mod()
    if fi is not None and fi.is_fid(fid or ""):
        try:
            return fi.shown(fid)
        except Exception:
            pass
    return task if TASK_RE.fullmatch(task or "") else ""


def reg_row(path):
    """A registry row's key=value columns (after the fifth) as a dict."""
    try:
        cols = path.read_text().split("\n", 1)[0].split("\t")
    except OSError:
        return {}
    return dict(c.split("=", 1) for c in cols[5:] if "=" in c)


def cache_lines(gdir, sess):
    try:
        with open(os.path.join(gdir, "remote_" + sess), encoding="utf-8", errors="replace") as f:
            return [l.rstrip("\n").split(US) for l in f if l.startswith("wid:")]
    except OSError:
        return []


def peer_down(conf_dir, node, login):
    """Whether the machine-to-machine link C5 keeps to <node> as <login> is
    down, off peerlink/state.json: its entry's phase is not `up`. `fails` is the
    link's LIFETIME count (fleet-peerlink.py never resets it on a rebuild), so
    an up link that once failed is up — reading it as down drew 「mac-a 连不上」
    on a healthy link (issue #3959); only an entry with no phase falls back to
    it. No file / no entry = not known = not down."""
    try:
        with open(os.path.join(conf_dir, "peerlink", "state.json")) as f:
            d = json.load(f)
    except (OSError, ValueError):
        return False
    links = d.get("links", d) if isinstance(d, dict) else d
    if isinstance(links, dict):
        links = [dict(v, key=k) if isinstance(v, dict) else {} for k, v in links.items()]
    for e in links if isinstance(links, list) else []:
        if not isinstance(e, dict):
            continue
        if (e.get("machine") or e.get("node")) == node and (not login or e.get("login") in (login, None)):
            if e.get("phase"):
                return e.get("phase") != "up"
            fails = e.get("fails") or e.get("failures") or 0
            return e.get("ok") is False or e.get("up") is False or (isinstance(fails, int) and fails > 0)
    return False


def stamp_ctx(p):
    """The window's own measurement-bus stamps as the record's ctx fields."""
    out = {}
    if p[7].isdigit() and int(p[7]) <= 100:
        out["ctx_left"] = int(p[7])
    if p[8] in ("ok", "watch", "handoff", "est", "reset"):
        out["ctx_band"] = p[8]
    if p[9].isdigit() and int(p[9]) > 0:
        out["ctx_ts"] = int(p[9])
    if re.fullmatch(r"[A-Za-z0-9 ._()+-]{1,64}", p[10]):
        out["model"] = p[10]
    if re.fullmatch(r"[a-z]{1,16}", p[11]):
        out["effort"] = p[11]
    return out


def line_ctx(p):
    """The cache line's columns 21-25 (left|band|ts|model|effort) as ctx fields."""
    p = p + [""] * (25 - len(p))
    return stamp_ctx([""] * 7 + p[20:25])


def asked(sock, win):
    """What a local window waiting on you asks, in one line: the agent's own
    words (@agent_status's msg, issue #2538), else the hooks' @claude_needs_detail.
    One read each — either may hold a `|` (and tmux does not pass every control
    byte through display-message, so they cannot share NODE_FMT's line)."""
    def opt(name):
        return subprocess.run(["tmux", "-S", sock, "display-message", "-p", "-t", win, "#{%s}" % name],
                              capture_output=True, text=True, stdin=subprocess.DEVNULL).stdout.strip()
    try:
        msg = (json.loads(opt("@agent_status") or "{}") or {}).get("msg")
    except (ValueError, AttributeError):
        msg = ""
    return FV.one_line(msg if isinstance(msg, str) and msg else opt("@claude_needs_detail"))


# The server's domain words, in one client: @launchd_info and @launchd_desktop
# (single-line values, written only by fleet-launchd-tmux.py / tmux-spinner.py) first,
# then the @launchd_warning pair — whose values may hold newlines — last.
# (`show-options -q` prints NOTHING for an unset option, so the two ride one
# display-message line that always ends in its newline.)
LAUNCHD_READ = ["display-message", "-p", "#{@launchd_info}\t#{@launchd_desktop}",
                ";", "show-options", "-gqv", "@launchd_warning", ";", "show-options", "-gqv", "@launchd_warning_ack"]

# What launchd_tag reads, kept by one_read for the render that asked: socket → the
# two show-options' output, byte for byte as launchd_tag's own call returns it.
_LAUNCHD = {}


def one_read(sock, win):
    """The line's two reads of its server in ONE tmux client: the launchd pair
    (launchd_tag) and the window's record (node_record). The line is drawn once per
    5 s per attached client and each read was a client of its own — a quarter of
    what a quiet render forks. tmux runs the list in order and stops at the first
    command that fails, so the pair comes first (with -q it only fails with the
    server, and then the record's read fails too), then a line no option can hold,
    then the record: a window that is gone still leaves the pair. No such line in
    the answer (no server, a tmux that would not take the list) ⇒ None, and each
    reader asks for itself as before. FLEET_TOPBAR_ONE_READ=0: always as before.
    No timeout, as the record's own read has none (the pair alone had 2 s: the same
    server answers both, and the record's read came first and waited for it)."""
    if os.environ.get("FLEET_TOPBAR_ONE_READ", "1") == "0":
        return None
    cut = "fleet-topbar-cut-" + os.urandom(12).hex()
    try:
        out = subprocess.run(["tmux", "-S", sock, *LAUNCHD_READ,
                              ";", "display-message", "-p", cut,
                              ";", "display-message", "-p", "-t", win, NODE_FMT],
                             capture_output=True, text=True, stdin=subprocess.DEVNULL).stdout
    except OSError:
        return None
    pair, found, record = out.partition(cut + "\n")
    if not found:
        return None
    _LAUNCHD[sock] = pair
    return record


def node_record(kv):
    """The record for the 看台's current window, and the route / down words."""
    reg = Path(kv.get("reg") or "")
    row = reg_row(reg / kv.get("view", "")) if kv.get("view") else {}
    sock, win, sess = kv.get("sock") or "", kv.get("w") or "", kv.get("s") or ""
    out = one_read(sock, win) if sock and win else ""
    if out is None:
        out = subprocess.run(["tmux", "-S", sock, "display-message", "-p", "-t", win, NODE_FMT],
                             capture_output=True, text=True, stdin=subprocess.DEVNULL).stdout
    # the name may hold a `|`: it is cut off the front, @task (the last) off the end
    head, _, task = out.rstrip("\n").rpartition("|") if out.count("|") >= 14 else (out.rstrip("\n"), "", "")
    p = head.split("|", 13)
    p += [""] * (14 - len(p))
    p.append(task)
    fid, peer, pnode, plogin = p[0], p[1][4:] if p[1].startswith("wid:") else p[1], p[2], p[3]
    wid = peer or ("%s/%s" % (row["fuid"], fid) if row.get("fuid") and fid else "")
    lines = cache_lines(kv.get("g") or "", sess)
    hit = None
    for line in lines:
        key = line[0][4:]
        if (wid and key == wid) or (not peer and fid and not row.get("fuid") and key.endswith("/" + fid)):
            hit = line
            break
    here = row.get("node") or ""
    if hit:
        line = hit
        q = line + [""] * (28 - len(line))
        state = q[5] or "idle"
        rec = {"state": state,
               "kind": ("perm" if q[9].startswith("perm") else "ask") if state == "needs" else "",
               "q": FV.one_line(q[27]) if state == "needs" else "",
               "key": ticket(q[3], "" if peer else p[14], q[0][4:].rpartition("/")[2]), "title": (q[16] or q[7]).strip(),
               "node": q[1].strip() or pnode or here, "lost": q[2] == "lost", "wid": q[0][4:]}
        rec.update(line_ctx(q))
    else:
        state = p[4] or "idle"
        rec = {"state": state,
               "kind": ("perm" if p[5].startswith("perm") else "ask") if state == "needs" else "",
               "key": ticket(p[6], p[14], wid.rpartition("/")[2] or fid), "title": p[13].strip(),
               "node": pnode or here, "lost": False, "wid": wid}
    if not peer:
        rec.update(stamp_ctx(p))   # this machine's own window: its stamps are the freshest reading
        if p[4] in ("parked", "waking"):
            rec["state"] = p[4]    # its own @parked beats the hub's copy (task EQBE)
        if rec["state"] == "needs":
            rec["q"] = asked(sock, win) or rec.get("q", "")
    rec["here"] = not peer     # this machine's own window: its proxy's upstream is its road (T657)
    down = ""
    if peer and (kv.get("pd") == "1" or peer_down(str(reg.parent), pnode, plogin)):
        down = "1"
    route = row.get("route") or ""
    src, _, rname = route.rpartition(":")
    via = "" if not rname or rname == "relay" else "%s %s" % ("manual" if src == "manual" else "auto", rname)
    return rec, down, "relay" if rname == "relay" else "", via


def upload_line(state, cols):
    """Space belongs to state/bytes/cancel first; filenames yield on a phone."""
    phase = state['phase']
    word = {'preparing': 'Preparing', 'uploading': 'Uploading', 'confirming': 'Confirming',
            'uploaded': 'Uploaded', 'failed': 'Failed', 'cancelled': 'Cancelled'}[phase]
    active = phase in ('preparing', 'uploading', 'confirming')
    done, total = state.get('done', 0), state.get('total', 0)
    percent = (' %d%%' % (100 * done // total)) if phase != 'preparing' and total else ''
    count = (' %s/%s' % (state['index'], state['count'])) if state.get('count', 0) > 1 else ''
    suffix = ' · Input paused · Ctrl+C cancel' if active else ' · Input resumed'
    detail = (' · %.1f / %.1f MB' % (done / 1000000, total / 1000000)) if phase != 'preparing' else ''
    fixed = '↑ ' + word + count + percent + detail + suffix
    if cells(fixed) > cols:
        detail = ''
        suffix = ' · Paused · ^C cancel' if active else ''
        fixed = '↑ ' + word + count + percent + suffix
    if cells(fixed) > cols:
        fixed = word[:4] + percent + ' Paused ^C cancel' if active else word + percent
    if cells(fixed) > cols and active:
        fixed = ('↑' + percent.strip() if phase == 'uploading' else word[:4]) + ' Pause ^C cancel'
    room = cols - cells(fixed) - 1
    name = clip(state.get('name', ''), max(0, room))
    if name and fixed.startswith('↑ ') and cells(fixed) + cells(name) + 1 <= cols:
        fixed = '↑ ' + name + ' ' + fixed[2:]
    return clip(fixed, cols)


def render_upload(kv, cols):
    try:
        state = json.loads(base64.b64decode(kv.get('up', ''), validate=True))
        if state['until'] <= time.time() or state['phase'] == 'clear' or state['window'] != kv.get('w'):
            return None
        if not re.fullmatch(r'[A-Za-z0-9-]+', state['id']): return None
        line = '#[fg=%s,bold]%s#[default]' % (HL, tmux_text(upload_line(state, cols)))
        # A cached #() output loses ownership immediately on switch/reconnect or
        # replacement by another attachment, even before Python next runs.
        # Generation is written only by cur, never by a status writer; even a
        # switch racing a last publish cannot resurrect the old view's line.
        if not re.fullmatch(r'[A-Za-z0-9-]+', state['generation']): return None
        guard = '#{&&:#{==:#{@view_upload_id},%s},#{==:#{@view_upload_gen},%s}}' % (
            state['id'], state['generation'])
        return own_window(state['window'], line, guard)
    except (ValueError, KeyError, TypeError):
        return None


def launchd_tag(kv):
    """Acknowledge the server's current domain without hiding it from doctor."""
    if not kv.get("sock"):
        return ""
    if kv["sock"] in _LAUNCHD:
        out = _LAUNCHD[kv["sock"]]   # read with the window's record (one_read)
    else:
        try:
            out = subprocess.run(["tmux", "-S", kv["sock"], *LAUNCHD_READ],
                                 capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=2).stdout
        except (OSError, subprocess.TimeoutExpired):
            return ""
    head, _, out = out.partition("\n")
    info, _, desktop = head.partition("\t")
    warning, _, ack = out.partition("\n")
    warning = warning.strip()
    if not warning or warning == ack.strip():
        if warning or not info.strip():
            return ""
        # a Background server the login allows (FLEET_TMUX_BACKGROUND=1): said, not
        # alarmed — and whether `fleet gui-run` has a desktop to run in now
        return say("topbar_launchd_bg_desk" if desktop.strip() == "1" else "topbar_launchd_bg_nodesk")
    if warning == "launchd: Background":
        return say("topbar_launchd_bg")
    domain = {"launchd: LoginWindow": "LW", "launchd: System": "SYS",
              "launchd: StandardIO": "IO"}.get(warning, "?")
    return "⚠ launchd:" + domain


def render_node(kv, cols):
    # this connection's language (issue #3329): the 看台's `@view_lang`, when the
    # door recorded one (`vl=1:<locale>`) — fleet-ui-lang.sh weighs it after the
    # person's own choice; set before the first word is looked up
    vl = kv.get("vl", "")
    if vl.startswith("1:"):
        os.environ["FLEET_VIEW_LANG"] = vl[2:]
    upload = render_upload(kv, cols)
    if upload is not None:
        print(upload)
        return 0
    settle_rows(kv)
    # an older 看台's one-time line (its format still says fl= / flu=; compat-1v: 下一批删)
    flu = kv.get("flu", "")
    if kv.get("fl") and flu.isdigit() and time.time() < int(flu):
        print("#[fg=%s,bold] i #[nobold]#[fg=%s]%s#[default]" % (HL, FG, tmux_text(kv["fl"])))
        return 0
    if kv.get("ib") == "inline":
        # the message on the line itself (task EQBE): one status line, never a
        # second row coming and going under it — the session area never moves
        N = notice_mod()
        m, n = N.line_state(None, kv.get("g") or None) if N is not None else (None, 0)
        if m is not None:
            print(paint(inline_parts(m, n, cols), None))
            return 0
    rec, down, rr, via = node_record(kv)
    keep_title(kv, rec.get("title") or "")
    parts, bg = layout(rec, cols, down, rr, None, via, upstream=upstream_text() if rec.get("here") else "",
                       launchd=launchd_tag(kv))
    print(own_window(kv.get("w", ""), paint(parts, bg)))
    return 0


# --- the terminal's title (task 看台标题) --------------------------------------------
# A 看台 dressed with `set-titles on` (rv_thin_dress) has tmux write
# `fleet · #{@view_title}` to its client's terminal — the tab says the session in
# view. The name is the one this line puts after the brand (layout's title, the
# same record), kept as a WINDOW option of the window drawn: tmux expands the
# title in the client's current window, so a switch shows that window's name at
# once and a late run for a window left behind writes only that window's. The
# line's format hands the kept value in (`vt=`); written only when it changes. No
# `vt=` (the title off, an older 看台's format) ⇒ nothing written.
TITLE_CELLS = 60
TITLE_DROP = re.compile("[\x00-\x1f\x7f-\x9f\u200b-\u200f\u2028-\u202e\u2060-\u2069\ufeff]")


def title_text(name):
    """`name` safe in a terminal title: no control byte (C0 · DEL · C1), no
    bidi / zero-width mark, one line, at most TITLE_CELLS cells."""
    return clip(FV.one_line(TITLE_DROP.sub(" ", name or ""), 400), TITLE_CELLS)


def keep_title(kv, name):
    if "vt" not in kv or not re.fullmatch(r"@[0-9]+", kv.get("w") or "") or not kv.get("sock"):
        return
    title = title_text(name)
    if title == kv["vt"]:
        return
    try:
        subprocess.run(["tmux", "-S", kv["sock"], "set-option", "-wq", "-t", kv["w"], "@view_title", title],
                       capture_output=True, stdin=subprocess.DEVNULL, timeout=5)
    except (OSError, subprocess.TimeoutExpired):
        pass


def inline_parts(m, n, cols, now=None):
    """The line while a message is live on a one-line 看台 (task EQBE): the brand
    on the left as always, then the message — its glyph, one line of it — and on
    the right how long it stays 「剩 12 秒」, how many more are unseen 「✦ N」 and
    the key that dismisses it 「⌃] x 关闭」. A click on the message opens ⌘P's
    消息 (its range is the message row's `inbox`)."""
    N = notice_mod()
    g = FV.msg_glyphs()
    now = time.time() if now is None else now
    left = brand_parts()
    right = [(say("topbar_notice_left_fmt", N.left_secs(m, now)) if N is not None else "", DIM, "")]
    if n > 1:
        right += [(" · ", DIM, ""), ("%s %d" % (g["inbox"], n), WARN, "inbox")]
    right += [(" · ", DIM, ""), (say("topbar_notice_dismiss" if cols >= MID else "topbar_notice_dismiss_short"), HL, "")]
    right.append((" ", None, ""))
    col = MSG_COL.get(m.get("cls"), FG)
    glyph = " %s " % g.get(m.get("cls"), "∙")
    text = m.get("text", "") + ((" — " + m["next"]) if m.get("next") and cols >= MID else "")
    if m.get("node") and cols >= WIDE:
        text += " · " + m["node"]
    room = cols - sum(cells(t) for t, _, _ in left) - cells(glyph) - sum(cells(t) for t, _, _ in right) - 2
    body = clip(FV.one_line(text), max(0, room))
    pad = cols - sum(cells(t) for t, _, _ in left) - cells(glyph) - cells(body) - sum(cells(t) for t, _, _ in right)
    return (left + [(glyph, col, "inbox"), (body, BAD if m.get("cls") in ("ask", "error") else FG, "inbox"),
                    (" " * max(1, pad), None, "")] + right)


# --- the message row (T701, bin/fleet_notice.py) -----------------------------------
# A 看台 dressed with it (`@view_inbox 1`, rv_thin_dress) carries status-format[1] =
# `inbox --node`: drawn only while tmux's `status` is 2. The top line's own tick is
# what opens and folds it (settle_rows): `ib=1 st=#{status} vs=#{session_id}` — 2
# while a message not seen yet is live, else on; written only when it changes, so
# the session area moves when the row comes and goes, never per message. A notice
# opens it at once too (fleet_notice.draw), opening ⌘P's 消息 folds it
# (fleet_notice.settle).

def notice_mod():
    try:
        import fleet_notice
        return fleet_notice
    except Exception:   # noqa: BLE001 — the line never dies for a reminder
        return None


def settle_rows(kv):
    if kv.get("ib") not in ("1", "inline") or not re.fullmatch(r"\$[0-9]+", kv.get("vs") or ""):
        return
    N = notice_mod()
    if N is None:
        return
    # a one-line 看台 (task EQBE) never keeps a second row — one an older draw opened folds
    want = "on" if kv.get("ib") == "inline" else (
        "2" if N.line_state(None, kv.get("g") or None)[0] is not None else "on")
    if kv.get("st") != want and kv.get("sock"):
        subprocess.run(["tmux", "-S", kv["sock"], "set-option", "-t", kv["vs"] + ":", "status", want],
                       capture_output=True, stdin=subprocess.DEVNULL, timeout=5)


MSG_COL = {"ask": BAD, "error": BAD, "warn": WARN, "orphan": WARN, "done": OK, "info": DIM}


def inbox_parts(m, n, cols, now=None):
    """The row as (text, colour) parts: the newest live message — its class's glyph,
    one line of it, its time — and 「✦ N · ⌘P」 at the right (a phone: 「✦ N」)."""
    N = notice_mod()
    g = FV.msg_glyphs()
    right = "%s %d" % (g["inbox"], n) + (" · ⌘P" if cols >= MID else "")
    stamp = "" if cols < MID or N is None else " · " + N.when(m["ts"], now)
    room = cols - 3 - cells(right) - 2 - cells(stamp)
    text = m.get("text", "") + ((" — " + m["next"]) if m.get("next") and cols >= MID else "")
    if m.get("node") and cols >= WIDE:
        text += " · " + m["node"]
    body = clip(FV.one_line(text), max(0, room))
    pad = max(1, cols - 3 - cells(body) - cells(stamp) - cells(right) - 1)
    col = MSG_COL.get(m.get("cls"), FG)
    return [(" %s " % g.get(m.get("cls"), "∙"), col), (body, BAD if m.get("cls") in ("ask", "error") else FG),
            (stamp, DIM), (" " * pad, None), (right, WARN), (" ", None)]


def render_inbox(kv, cols):
    vl = kv.get("vl", "")
    if vl.startswith("1:"):
        os.environ["FLEET_VIEW_LANG"] = vl[2:]
    N = notice_mod()
    m, n = N.line_state(None, kv.get("g") or None) if N is not None else (None, 0)
    if m is None:
        print("")
        return 0
    out = "#[range=user|inbox]"
    for text, colour in inbox_parts(m, n, cols):
        if text:
            out += ("#[fg=%s]%s" % (colour, tmux_text(text))) if colour else tmux_text(text)
    print(out + "#[norange]#[default]")
    return 0


# --- the line belongs to ONE window (issue #3532) ----------------------------------
# tmux keeps one `#()` job per client for the 看台's status line and draws its LAST
# output until a new run finishes (format.c format_job_get): on a window switch — a
# close moving the 看台 to another window, a go, a select — the first redraw showed
# the window just left, for as long as python took (0.1 s idle, seconds on a busy
# machine). So the output says which window it was made for: tmux expands it again
# at every redraw in the client's CURRENT window, and a line made for another
# window gives way at once to quick_fmt() — tmux's own format off the new window's
# stamps (glyph · #N · name), no process — until this run's line lands. No hook, no
# option written, no extra redraw: idle costs exactly what it did.

def branch_text(fmt):
    """A tmux format made safe as a #{?…} branch: `,` and `}` escaped (`#,` `#}` —
    expanded back once, styles' commas included); `##` stays the literal `#`."""
    return fmt.replace(",", "#,").replace("}", "#}")


def quick_fmt():
    """The stand-in line, pure tmux format: the brand (brand_parts, task ZDYN) and
    the new window's name; its right lands with this run's line."""
    out = ""
    for text, colour, _ in brand_parts():
        out += "#[fg=%s#,bold]%s#[nobold]" % (colour, text) if colour else text
    # a #{?…} branch itself (own_window's last): its own top-level commas escaped too
    return out + "#{?window_name,#[fg=%s]· #[fg=%s]#{=/64/…:window_name},}#[default]" % (DIM, FG)


def own_window(win, line, guard=''):
    """`line` for window `win` only: #{?<the client's window is win>,line,quick}."""
    if not re.fullmatch(r"@[0-9]+", win or ""):
        return line
    condition = '#{==:#{window_id},%s}' % win
    if guard:
        condition = '#{&&:%s,%s}' % (condition, guard)
    return "#{?%s,%s,%s}" % (condition, branch_text(line), quick_fmt())


_WORDS = {}


def say(key, *args):
    """A string off fleet-ui-lang.sh, the one table — read once per process
    (`dump`, as fleet_view.py does); a key it lacks prints itself.
    The dump is a shell run (~70 ms, seconds on a busy box) a 看台's line paid on
    every render — each 2 s and each window switch (issue #3532): kept per
    FV.words_key(), as the panel's own (#3514)."""
    if not _WORDS:
        kept = FV.dash_global() / ("topbar-words-" + FV.words_key())
        try:
            raw = kept.read_text(encoding="utf-8").split("\0")
        except (OSError, ValueError):
            raw = []
        if len(raw) < 2:
            try:
                out = subprocess.run(["sh", str(BIN / "fleet-ui-lang.sh"), "dump", "topbar_", "sidebar_portal"],
                                     capture_output=True, text=True, stdin=subprocess.DEVNULL,
                                     timeout=5).stdout
            except (OSError, subprocess.TimeoutExpired):
                out = ""
            raw = out.split("\0")
            if out:
                FV.atomic_write(kept, out)
        _WORDS.update({k: v.replace("\1", "%s") for k, v in zip(raw[0::2], raw[1::2])})
        _WORDS.setdefault("_", "")
    text = _WORDS.get(key, key)
    try:
        return text % args if args else text
    except (TypeError, ValueError):
        return text


def main(argv):
    if argv[:1] == ["render"]:
        return render(argv[1:])
    if argv[:1] == ["inbox"]:
        return render(argv[1:], inbox=True)
    if argv[:1] == ["fit"] and len(argv) >= 3:
        rec = read_record(Path(argv[2])) or {}
        kv = dict(a.split("=", 1) for a in argv[3:] if "=" in a)
        text, bg = fit(rec, int(argv[1]), kv.get("down", ""), kv.get("rr", ""),
                       int(kv["now"]) if kv.get("now", "").isdigit() else None,
                       upstream=upstream_text() if kv.get("ups") == "1" else "")
        print("%s\t%s" % ({None: "-", BG_DOWN: "grey"}[bg], text))
        return 0
    if argv[:1] == ["inbox-text"] and len(argv) >= 2:
        kv = dict(a.split("=", 1) for a in argv[2:] if "=" in a)
        now = float(kv["now"]) if kv.get("now") else None
        N = notice_mod()
        m, n = N.line_state(now, kv.get("g") or None) if N is not None else (None, 0)
        print("-" if m is None else "".join(t for t, _ in inbox_parts(m, n, int(argv[1]), now)))
        return 0
    if argv[:1] == ["inline-text"] and len(argv) >= 2:
        # the one-line 看台's line while a message is live (task EQBE), plain
        kv = dict(a.split("=", 1) for a in argv[2:] if "=" in a)
        now = float(kv["now"]) if kv.get("now") else None
        N = notice_mod()
        m, n = N.line_state(now, kv.get("g") or None) if N is not None else (None, 0)
        print("-" if m is None else "".join(t for t, _, _ in inline_parts(m, n, int(argv[1]), now)))
        return 0
    print(__doc__.strip().split("\n\n")[1], file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
