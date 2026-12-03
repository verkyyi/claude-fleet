"""Small, stdlib-only primitives shared by the Fleet Hub and its SSH bridge."""

import contextlib
import hashlib
import json
import math
import os
from pathlib import Path
import re
import signal
import sqlite3
import subprocess
import time
import unicodedata
import uuid

PROTOCOL = 1
MAX_REQUEST = 65536
MAX_RESPONSE = 2 * 1024 * 1024
SCOPES = {"fleet:read", "worker:start", "worker:message", "worker:stop", "worker:resume", "worker:answer",
          "worker:reap", "config:write", "gh:read", "gh:comment"}
# One scope per write action; a lifecycle tool is never reachable through worker:start.
SCOPE_OF = {"worker_start": "worker:start", "config_set": "config:write",
            "worker_message": "worker:message", "worker_stop": "worker:stop",
            "worker_resume": "worker:resume", "worker_answer": "worker:answer",
            "worker_reap": "worker:reap", "gh_comment": "gh:comment",
            # worker_switch (issue #2102) closes the session and resumes the same
            # conversation on another subscription: a stop's authority, no new grant.
            "worker_switch": "worker:stop",
            # worker_rename (issue #2358) changes the window's display name only:
            # a message's authority, the lowest a person who can talk to it holds.
            "worker_rename": "worker:message",
            # worker_reap_policy (issue #2368) says WHEN the fleet may close the
            # session on its own: a reap's authority — `done:1m` is a reap soon.
            "worker_reap_policy": "worker:reap",
            # worker_pin (issue #3517) puts the session at the top of its person's
            # lists: display only, a rename's authority.
            "worker_pin": "worker:message",
            # worker_transfer (issue #4184) closes the session and continues its
            # task in the other agent, in the same pane: a switch's authority.
            "worker_transfer": "worker:stop"}
# The tools that name a WORKER (a worker_id), not a fleet. worker_answer and
# worker_reap (issue #1487, EPIC #1479 C8) are what a sidebar on another machine
# runs on a row here: answer the pane's open prompt (fleet-answer.sh /
# fleet-permission.sh) and reap the row (dash-reap.sh --yes).
# worker_switch (issue #2102): retired with the account pick (T550) — the node
# answers it 「已不用：订阅由池子挑」 (kept one version for an older hub / client).
WORKER_ACTIONS = ("worker_message", "worker_stop", "worker_resume", "worker_answer", "worker_reap",
                  "worker_switch", "worker_rename", "worker_reap_policy", "worker_pin", "worker_transfer")
# worker_switch's optional `account`: a label in the accounts dir, one argv word.
ACCOUNT_RE = re.compile(r"[A-Za-z0-9._@-]{1,64}")
# A session ID (@fleet_id): canonical lower-case UUID.
FID_SHAPE = re.compile(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}")
# worker_rename's `name` (issue #2358): a window name — 1 to 64 characters, no
# control character (a tab or newline would split the inventory's columns), not
# blank. One argv word on the node; never parsed by a shell or tmux.
NAME_RE = re.compile(r"[^\x00-\x1f\x7f]{1,64}")
# worker_reap_policy's `policy` (issue #2368): bin/fleet_reap_policy.py's grammar —
# the ONE parser, never a second copy — and no longer than the inventory's
# `reap` column carries (48, [A-Za-z0-9:.+-]).
REAP_POLICY_RE = re.compile(r"[A-Za-z0-9:.+-]{1,48}")


def reap_policy_ok(policy):
    if not (isinstance(policy, str) and REAP_POLICY_RE.fullmatch(policy)):
        return False
    import importlib.util
    spec = importlib.util.spec_from_file_location(
        "fleet_reap_policy", Path(__file__).resolve().with_name("fleet_reap_policy.py"))
    grammar = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(grammar)
    return grammar.parse(policy) is not None
# worker_answer's `answer` (issue #1487): `yes` / `no` for a permission prompt
# (fleet-permission.sh --allow / --deny), else the picks of an AskUserQuestion —
# one option number per question in order, `1,3` toggling several in a
# multiSelect (fleet-answer.sh --answer's grammar). Nothing else: each word
# becomes an argv word of a script that types into a pane.
ANSWER_RE = re.compile(r"yes|no|[1-9][0-9]{0,2}(?:,[1-9][0-9]{0,2}){0,15}(?: [1-9][0-9]{0,2}(?:,[1-9][0-9]{0,2}){0,15}){0,7}")
# GitHub reads through the fleet's machine (issue #1274): tool → fleet-control-read.sh
# gh kind. Synchronous like fleet_status; gated by gh:read, never by fleet:read alone.
GH_READS = {"gh_issue_view": "issue", "gh_pr_view": "pr", "gh_pr_checks": "checks"}
MAX_MESSAGE = 4000
# The tool dirs every control adapter must see, whatever started it (issue
# #1460). The SSH forced command (fleet_hub.REMOTE_COMMAND) exports exactly
# this PATH; the local `rpc` path — ccquota's agent reading fleet_status for its
# heartbeat under launchd, whose default PATH is /usr/bin:/bin:/usr/sbin:/sbin —
# completes the PATH it inherited with the same dirs (tool_path). Without that a
# Homebrew tmux was not found, fleet-control-read.sh died `tmux: command not
# found`, every fleet_status read UNAVAILABLE, and the hub showed 0 sessions on
# a machine running 22. Same dirs the daemon plists carry (launchd/*.plist.tmpl).
TOOL_DIRS = ("$HOME/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin")


# A session's reap policy (issue #1902) — tokenledger's reapPolicyRE, letter for letter.
REAP_RE = re.compile(r"(?:(?:merged|done|idle)(?::[1-9][0-9]{0,6}[smhd]?)?|loop-end|keep|at:[0-9][0-9TZ:+-]{0,31})")

def tool_path(inherited, home=None):
    """`inherited` PATH with every TOOL_DIRS entry present. The missing ones are
    prepended in TOOL_DIRS order; the ones already there keep their place, so a
    whole PATH comes back unchanged and launchd's default becomes the forced
    command's. $HOME/.local/bin is skipped when no home is known."""
    have = [d for d in (inherited or "").split(os.pathsep) if d]
    want = []
    for d in TOOL_DIRS:
        if d.startswith("$HOME"):
            if not home:
                continue
            d = home.rstrip("/") + d[len("$HOME"):]
        want.append(d)
    return os.pathsep.join([d for d in want if d not in have] + have)
REPO_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,99}(/[A-Za-z0-9_.-]{1,100})?")
GH_FIELDS_RE = re.compile(r"[A-Za-z]{1,40}(,[A-Za-z]{1,40}){0,29}")
# Durable worker identity (issue #834): the fleet UUID plus the binding the fleet
# itself keys every ledger row on — the numeric @issue of a worker, or the
# scratch-<N> slug of an @raw scratch worktree. It survives /fleet-handoff (same
# window, new native session), an account migration (new window, @issue re-bound),
# renumber-windows and a tmux server restart. Window IDs and @wid handles do not.
# A multi-repo fleet prefixes the window's repo slug (issue #1018, the #789
# spelling): two hosted repos can both have an issue-12. A one-repo fleet's keys
# stay bare.
WORKER_KEY_RE = r"(?:[A-Za-z0-9][A-Za-z0-9._-]{0,127}:)?(?:issue|scratch)-[1-9][0-9]{0,9}"
IDENTITY_RE = r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
# A worker_id is `<fleet UUID>/<fleet_id>` (issue #1646 — the session's lifelong
# identity, its window's @fleet_id) or, for one version, the old `<fleet UUID>/<key>`.
WORKER_ID_RE = re.compile(r"(" + IDENTITY_RE + r")/(" + WORKER_KEY_RE + r"|" + IDENTITY_RE + r")")
# FLEET_AUTOFILL / FLEET_AUTOFILL_MAX_PER_TICK left with the dispatcher (issue #3120).
CONFIG_KEYS = {"FLEET_MAX_SESSIONS": (0, 256)}


class Fault(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code

    def as_dict(self):
        return {"code": self.code, "message": str(self)}


def canonical(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


def digest(value):
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def identifier(value):
    try:
        if str(uuid.UUID(value)) == value:
            return value
    except (ValueError, TypeError, AttributeError):
        pass
    raise Fault("INVALID_ARGUMENT", "Expected a canonical UUID")


def parse_worker_id(value):
    """Return (fleet_id, key) for a canonical worker id, or raise. The `key` half
    is an identity (is_identity) for the `<fleet UUID>/<fleet_id>` form."""
    match = isinstance(value, str) and WORKER_ID_RE.fullmatch(value)
    if not match:
        raise Fault("INVALID_ARGUMENT", "worker_id must be <fleet UUID>/<fleet_id>, <fleet UUID>/[<repo>:]issue-<N> or <fleet UUID>/[<repo>:]scratch-<N>")
    return identifier(match.group(1)), match.group(2)


def is_identity(key):
    """A worker_id's second half is a session identity (issue #1646), not a key."""
    return isinstance(key, str) and re.fullmatch(IDENTITY_RE, key) is not None


def repo_slug(repo):
    """fleet_slug: owner/name → owner-name, anything outside [A-Za-z0-9._-] dropped."""
    return re.sub(r"[^A-Za-z0-9._-]", "", repo.replace("/", "-"))


def repo_named(repo, want):
    """fleet_repo_for_slug's match rule: owner/name, its slug, or the bare name."""
    return bool(repo) and want in (repo, repo_slug(repo), repo.split("/", 1)[-1])


def worker_key(issue, scratch, worktree, repo=""):
    """The durable key of one window: issue-<N>, scratch-<N> (strict: the worktree
    basename must end in scratch-<digits>, as fleet_scratch_key), or None. `repo`
    is the adapter's column 9 (issue #1018): the window's owner/name (the key
    becomes <slug>:issue-<N> — in every fleet since issue #1939; an older adapter
    leaves it empty and the key bare), `?` when that repo is unknown — None,
    never a guess."""
    key = None
    if issue is not None:
        key = "issue-%d" % issue
    elif scratch:
        base = (worktree or "").rstrip("/").rsplit("/", 1)[-1]
        found = re.fullmatch(r"(?:.*-)?scratch-([1-9][0-9]{0,9})", base)
        if found:
            key = "scratch-" + found.group(1)
    if key and repo:
        slug = repo_slug(repo) if repo != "?" else ""
        key = slug + ":" + key if re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}", slug) else None
    return key


def worker_identity(fleet_id, key):
    return fleet_id + "/" + key if key else None


# An EPIC driver's cell (issue #1958): `[<owner/name>]#<N>[:<landed>/<members>]`;
# a batch on hub tasks (#4957) names its parent `#T<n>` / `#<code>` (EPIC T644 C7).
EPIC_RE = re.compile(r"(?:[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#(?:[1-9][0-9]{0,9}|T[1-9][0-9]{0,9}|[A-HJKMNP-TV-Z][0-9A-HJKMNP-TV-Z]{3,25})"
                     r"(?::[0-9]{1,4}/[0-9]{1,4})?")
# A batch nobody drives (issue #1916): `<owner/name>#<N>` — always with its repo.
EPIC_STALE_RE = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+#[1-9][0-9]{0,9}")


def epic_stale_cell(cell):
    """Column 22's cell → [{epic, age, title}], what is left of it valid: each
    entry `<owner/name>#<N>\x1f<age s>\x1f<title>`, entries \x1e-joined; at most
    20, a title at most 200 characters with no control character. Junk is dropped,
    never a protocol error."""
    out = []
    for entry in (cell or "").split("\x1e")[:20]:
        ref, _, rest = entry.partition("\x1f")
        age, _, title = rest.partition("\x1f")
        if not EPIC_STALE_RE.fullmatch(ref) or not age.isdigit():
            continue
        out.append(dict(epic=ref, age=int(age), title=re.sub(r"[\x00-\x1f\x7f]", " ", title)[:200]))
    return out


ORPHAN_ID_RE = re.compile(r"[0-9a-f]{12}")
ORPHAN_STATES = ("MERGED", "BLOCKED", "FAILED", "STOPPED", "REAPED", "WAITING", "IDLE")


NOTICE_KINDS = ("notice", "session", "alert")
NOTICE_LEVELS = ("error", "warn", "info")


def notices_cell(cell):
    """Column 33's cell (T701) → {mark, rows: [{id, ts, level, kind, sub, wid, text}]}:
    the login's read mark and its messages not seen yet (bin/fleet_notice.py cell),
    `mark` RS then entries `id US ts US level US kind US sub US wid US text`; at most
    10, a text at most 200 characters with no control character. Junk is dropped,
    never a protocol error; None when there is no mark."""
    parts = (cell or "").split("\x1e")
    if not parts or not re.fullmatch(r"[0-9]{1,11}", parts[0]):
        return None
    out = []
    for entry in parts[1:11]:
        p = entry.split("\x1f")
        if len(p) != 7:
            continue
        rid, ts, level, kind, sub, wid, text = p
        if not ORPHAN_ID_RE.fullmatch(rid) or not ts.isdigit() or level not in NOTICE_LEVELS \
                or kind not in NOTICE_KINDS:
            continue
        out.append(dict(id=rid, ts=int(ts), level=level, kind=kind,
                        sub=sub if re.fullmatch(r"[a-z]{0,16}", sub) else "",
                        wid=wid if re.fullmatch(r"[A-Za-z0-9_.:/#-]{0,120}", wid) else "",
                        text=re.sub(r"[\x00-\x1f\x7f]", " ", text)[:200]))
    return dict(mark=int(parts[0]), rows=out)


def orphan_rep_cell(cell):
    """Column 31's cell (issue #3369) → [{id, ts, repo, child, state, pr, summary}]:
    the login's unread orphaned child reports (bin/fleet-orphan-reports.py cell),
    each `id\x1fts\x1frepo\x1fchild\x1fstate\x1fpr\x1fsummary`, \x1e-joined; at most
    10, a summary at most 300 characters with no control character. Junk is
    dropped, never a protocol error."""
    out = []
    for entry in (cell or "").split("\x1e")[:10]:
        p = entry.split("\x1f")
        if len(p) != 7:
            continue
        rid, ts, repo, child, state, pr, summ = p
        if not ORPHAN_ID_RE.fullmatch(rid) or not ts.isdigit() or state not in ORPHAN_STATES \
                or not re.fullmatch(r"[A-Za-z0-9_.:/#-]{1,100}", child):
            continue
        out.append(dict(id=rid, ts=int(ts),
                        repo=repo if re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo) else "",
                        child=child, state=state, pr=pr if pr.isdigit() else "",
                        summary=re.sub(r"[\x00-\x1f\x7f]", " ", summ)[:300]))
    return out


def agent_status_cell(raw):
    """@agent_status's JSON (bin/fleet-status-7501.py) → {status_kind, status_msg},
    each only when present and well-formed (issue #2536), and `agent_exited: True`
    when the agent's own last word is `exited` / `error` (the relay's, as the
    reapers read it — fleet-reap-live.py SELF_STATES): no agent runs there, so
    the hub's pod roll counts nothing on it as live work, whatever @claude_state
    still says (BREAK-IT pod-roll-held-by-resumable). Absent otherwise."""
    out = {}
    try:
        st = json.loads(raw) if raw else None
    except ValueError:
        return out
    if not isinstance(st, dict):
        return out
    k, m = st.get("kind"), st.get("msg")
    if isinstance(k, str) and re.fullmatch(r"[A-Za-z0-9_.+-]{1,32}", k):
        out["status_kind"] = k
    if isinstance(m, str) and m.strip():
        out["status_msg"] = re.sub(r"[\x00-\x1f\x7f]+", " ", m).strip()[:200]
    if st.get("state") in ("exited", "error"):
        out["agent_exited"] = True
    return out


def inventory_row(parts):
    """One row of `fleet-control-read.sh workers`, split on tabs → (the first 9
    columns, the optional extras), or None when it is not a row. The ONE reader of
    that shape (issue #1698): fleet_control.py's inventory and `fleet-remote-view.sh
    sessions` (the shell's road while the hub is silent) both parse through it, so
    a column added to the adapter cannot leave one of them a field behind — a
    second copy missed #1607's `busy=` and glued @origin_wid onto the name.
    Columns 10-12 (issues #1423, #1475): the window name, its @origin_wid and what
    it needs of its person (@claude_needs). Optional — a 9-column adapter is still
    whole — and the name takes every column between, joined back with the tabs it
    held, so an odd window name can never make the inventory unreadable (the
    adapter ships beside this file, so the trailing columns are always known).
    Column 13 (issue #1646): the session's lifelong identity (@fleet_id); the last
    three are then origin_wid, needs and identity. Column 14 (issue #1607):
    `busy=<looping|bg|>` — prefixed, so it is never a stray piece of a name.
    Column 15 (issue #1750): `born=<epoch>`, the session's birth (@born, else
    window_created) — the ruler every machine's list orders its rows by; prefixed
    the same way, and an adapter older than it simply has none.
    Column 16 (issue #1783): `cfg=<broken|stale|renew|ok|unknown>`, whether the
    session's configuration is the one a fresh session gets on its machine now — the
    other machines' sidebars draw 配置旧 off it (会坏·需重开 for broken, #2076).
    Column 17 (issue #1921): `title=<issue title>`, the bound issue's title off
    the node's own issue cache — what the other machines' sidebars and a
    session's top bar show instead of the window name's slug; empty = none (a
    scratch, or a title the node's cache does not hold), and the reader falls
    back to the name.
    Column 18 (issue #1902): `reap=<policy>`, the session's @reap_policy (empty =
    its kind's default) — the other machines' sidebars draw 常驻 etc. off it.
    Column 19 (issue #1951): `detail=<question>`, what a session in `needs` asks
    (@claude_needs_detail) — the client's bar and notification say it; empty = none.
    Column 20 (issue #1957): `role=` — sent empty since issue #4341 (no session
    wears a role); read as nothing.
    Column 21 (issue #1958): `epic=<owner/name>#<N>[:<landed>/<members>]` — the
    window that drives a running EPIC, so every machine's list draws the batch as
    ONE row named after its parent, badged landed/members; empty elsewhere.
    Column 22 (issue #1916): `epicstale=` — the batches on the node's login that
    nobody drives (a stale heartbeat, the EPIC still open, no window wearing its
    @epic): `epic_stale`, a list (epic_stale_cell), on every row alike — it is the
    login's, and a batch nobody drives has no window of its own; absent when empty.
    Column 23 (issue #2235): `backfill=failed` — a session started from the warm
    pool whose issue could not be filed / bound after every try; the sidebars mark
    its row 「单子没建上」. Absent otherwise.
    Columns 24-28 (issue #2431): the measurement bus — `ctxleft=` (% left),
    `ctxband=` (ok|watch|handoff), `ctxts=` (the reading's epoch), `model=`,
    `effort=` → ctx_left / ctx_band / ctx_ts / model / effort, what `fleet ls`
    prints; an empty or malformed value is absent, an adapter older than it has
    none.
    Column 29 (issue #2536, EPIC #2535 C1): `agentstatus=<json>` — the agent's
    own OSC 7501 report (@agent_status) → `status_kind` (permission | question |
    auth, while it is blocked) and `status_msg` (its words, ≤200 characters);
    both absent when it said nothing, or nothing but its state.
    Column 30 (issue #2505): `test=1` — a session the TEST identity's client
    placed (@test_identity): the person's list hides it, `fleet ls` marks it 测试.
    Absent otherwise. With no 7501 report, a `needs` row's subtype and `detail`
    fill status_kind / status_msg (issue #2538).
    Column 31 (issue #3369): `orphanrep=` — the login's unread results of
    sessions whose spawner was gone (orphan_rep_cell): `orphan_reports`, a list,
    on every row alike (like epic_stale); absent when empty. The sidebar and the
    hub's overview list them for the person.
    Column 32 (issue #3517): `pin=1` — the window is pinned (@pin): `pin: true`,
    so every other machine's list draws it in its 置顶 group. Absent otherwise.
    Column 33 (T701): `notices=` — the login's read mark and messages not seen yet
    (notices_cell): `notices`, on every row alike; absent when empty. Another home's
    ⌘P 消息 and message row read them (bin/fleet-hub-sessions.sh notices_<fleet>).
    Column 34 (E101): `reapwhy=<code>[:<epoch>]` — why the idle reaper has not
    closed this finished window (@reap_why): `reap_why`, which the hub's list turns
    into its card's 「为什么还没收」 line; absent when empty.
    Column 35 (task PQ41): `origin=web` — a session the person's web page opened
    (@session_origin): `origin: "web"`, the hub's list row's origin; absent on a
    terminal's.
    Column 36 (task HHV0): `cantalk=1` → `can_talk: true`, else `can_talk: false`
    (the web may only read it: an older Claude Code / mod / Codex); an older
    node's row has none: absent.
    Then (task DDBQ): `source=agent|schedule|api` → `source`, who opened a
    session no person opened; absent on a person's.
    Last (task PV5W): `from=<ID>` → `from`, the @fleet_id of the session whose
    spawn / task tool opened it — the hub's list draws it under that session.
    Display only; absent when it has none."""
    parts = list(parts)
    extra = {}
    if len(parts) >= 37 and parts[-1].startswith("from="):
        value = parts.pop()[5:]
        if FID_SHAPE.fullmatch(value):
            extra["from"] = value
    # Who opened it (task DDBQ): the very last column, only on a session no person
    # opened; absent ⇒ a person's.
    if len(parts) >= 37 and parts[-1].startswith("source="):
        value = parts.pop()[7:]
        if value in ("agent", "schedule", "api"):
            extra["source"] = value
    # Native turn/state activity, never the inventory polling time.
    if len(parts) >= 40 and parts[-1].startswith("activity="):
        value = parts.pop()[9:]
        if value.isdigit() and 0 < int(value) < 10**11:
            extra["activity_at"] = int(value)
    # Optional native task facts follow the park census. False is observed;
    # absence means an older node, never evidence that no recurring plan exists.
    if len(parts) >= 39 and parts[-1].startswith("nativewait="):
        wait = parts.pop()[11:]
        if re.fullmatch(r"[a-z,]*", wait):
            extra["native_wait"] = wait
    if len(parts) >= 38 and parts[-1].startswith("loop="):
        value = parts.pop()[5:]
        if value in ("0", "1"):
            extra["loop"] = value == "1"
    # Column 37 (RBQG): read-only park census; absent from older adapters.
    if len(parts) >= 37 and parts[-1].startswith("park="):
        raw = parts.pop()[5:]
        if raw == "":
            # the column is there but empty: not an agent session (the home
            # shell, a guide) — it has nothing to sum, and is not an older
            # adapter's missing cell (2026-12-03: it blanked the whole census)
            extra["park_na"] = True
            raw = "null"
        try:
            p = json.loads(raw)
            if (all(k in p for k in ("rss_mb", "saved_mb", "why", "eligible"))
                    and p.get("state") in ("awake", "parked")
                    and (p["eligible"] is None or type(p["eligible"]) is bool)
                    and all(p.get(k) is None or (isinstance(p[k], (int, float)) and math.isfinite(p[k]) and p[k] >= 0)
                            for k in ("rss_mb", "saved_mb"))):
                extra["park"] = p
        except (ValueError, TypeError, AttributeError):
            pass
    if len(parts) >= 36 and parts[-1].startswith("cantalk="):
        extra["can_talk"] = parts.pop()[8:] == "1"

    if len(parts) >= 35 and parts[-1].startswith("origin="):
        if parts.pop()[7:] == "web":
            extra["origin"] = "web"
    if len(parts) >= 34 and parts[-1].startswith("reapwhy="):
        w = parts.pop()[8:]
        if REAP_WHY_RE.fullmatch(w):
            extra["reap_why"] = w
    if len(parts) >= 33 and parts[-1].startswith("notices="):
        nt = notices_cell(parts.pop()[8:])
        if nt:
            extra["notices"] = nt
    if len(parts) >= 32 and parts[-1].startswith("pin="):
        if parts.pop()[4:] == "1":
            extra["pin"] = True
    if len(parts) >= 31 and parts[-1].startswith("orphanrep="):
        orep = orphan_rep_cell(parts.pop()[10:])
        if orep:
            extra["orphan_reports"] = orep
    if len(parts) >= 30 and parts[-1].startswith("test="):
        if parts.pop()[5:] == "1":
            extra["test"] = True
    if len(parts) >= 29 and parts[-1].startswith("agentstatus="):
        extra.update(agent_status_cell(parts.pop()[12:]))
    if len(parts) >= 28 and parts[-1].startswith("effort=") and parts[-2].startswith("model=") \
            and parts[-3].startswith("ctxts=") and parts[-4].startswith("ctxband=") \
            and parts[-5].startswith("ctxleft="):
        ef, md, ts, bd, lf = (parts.pop().split("=", 1)[1] for _ in range(5))
        if re.fullmatch(r"[0-9]{1,3}", lf):
            extra["ctx_left"] = int(lf)
        if bd in ("ok", "watch", "handoff", "est", "reset"):
            extra["ctx_band"] = bd
        if re.fullmatch(r"[0-9]{9,11}", ts):
            extra["ctx_ts"] = int(ts)
        if re.fullmatch(r"[A-Za-z0-9 ._()+-]{1,64}", md):
            extra["model"] = md
        if re.fullmatch(r"[a-z]{1,16}", ef):
            extra["effort"] = ef
    if len(parts) >= 23 and parts[-1].startswith("backfill="):
        if parts.pop()[9:] == "failed":
            extra["backfill"] = "failed"
    if len(parts) >= 22 and parts[-1].startswith("epicstale="):
        st = epic_stale_cell(parts.pop()[10:])
        if st:
            extra["epic_stale"] = st
    if len(parts) >= 21 and parts[-1].startswith("epic="):
        e = parts.pop()[5:]
        if EPIC_RE.fullmatch(e):
            extra["epic"] = e
    if len(parts) >= 20 and parts[-1].startswith("role="):
        parts.pop()
    if len(parts) >= 19 and parts[-1].startswith("detail="):
        extra["detail"] = parts.pop()[7:][:120] or None
    if len(parts) >= 18 and parts[-1].startswith("reap="):
        r = parts.pop()[5:]
        extra["reap"] = r if r and REAP_RE.fullmatch(r) else None
    if len(parts) >= 17 and parts[-1].startswith("title="):
        extra["title"] = parts.pop()[6:] or None
    if len(parts) >= 16 and parts[-1].startswith("cfg="):
        c = parts.pop()[4:]
        extra["cfg"] = c if c in ("stale", "renew", "ok", "broken") else None
    if len(parts) >= 15 and parts[-1].startswith("born="):
        b = parts.pop()[5:]
        extra["born"] = int(b) if b.isdigit() else None
    if len(parts) >= 14 and parts[-1].startswith("busy="):
        extra["busy"] = parts.pop()[5:] or None
    if len(parts) >= 13:
        ident = parts[-1] if re.fullmatch(IDENTITY_RE, parts[-1]) else None
        extra.update(name="\t".join(parts[9:-3]), origin_wid=parts[-3] or None, needs=parts[-2] or None,
                     identity=ident)
    elif len(parts) >= 12:
        extra.update(name="\t".join(parts[9:-2]), origin_wid=parts[-2] or None, needs=parts[-1] or None)
    elif len(parts) >= 10:
        # the #1423 shape (name, origin_wid), from an adapter older than #1475
        extra.update(name="\t".join(parts[9:-1]) if len(parts) > 10 else parts[9],
                     origin_wid=(parts[-1] or None) if len(parts) > 10 else None)
    parts = parts[:9]
    if len(parts) != 9 or not re.fullmatch(r"@[0-9]+", parts[0]):
        return None
    # 「在问你」带原话 (issue #2538): a session the hooks alone saw asking (no
    # OSC 7501 report — FLEET_STATUS_7501=0, an older agent) still says WHAT it
    # asks: its @claude_needs subtype and @claude_needs_detail fill the pair.
    if "status_kind" not in extra and extra.get("needs") in NEEDS_KIND:
        extra["status_kind"] = NEEDS_KIND[extra["needs"]]
    if "status_msg" not in extra and extra.get("detail"):
        extra["status_msg"] = extra["detail"]
    return parts, extra


# @reap_why's shape (E101): a code, and the epoch it counts down to
REAP_WHY_RE = re.compile(r"[a-z-]{1,16}(?::[0-9]{1,11})?")

# @claude_needs subtype → the OSC 7501 kind it says (issue #2538)
NEEDS_KIND = {"perm": "permission", "ask": "question", "auth": "auth", "error": "error"}


def fields(value, required, optional=()):
    if not isinstance(value, dict) or not set(required) <= value.keys() or value.keys() - set(required) - set(optional):
        raise Fault("INVALID_ARGUMENT", "Missing or unsupported request fields")


def name(value):
    if not isinstance(value, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,127}", value):
        raise Fault("INVALID_ARGUMENT", "Invalid name or SSH alias")
    return value


def check_number(value, what="issue"):
    if type(value) is not int or not 1 <= value <= 2147483647:
        raise Fault("INVALID_ARGUMENT", what + " must be a positive integer")


def check_repo(params):
    # Which hosted repo (issue #984): owner/name, slug or bare name — resolved
    # against the fleet's repos on the machine, never a path.
    repo = params.get("repo", "")
    if not isinstance(repo, str) or repo and not REPO_RE.fullmatch(repo):
        raise Fault("INVALID_ARGUMENT", "repo must be owner/name or a hosted repo's name")


# The one comment a text may carry (T815): a whole line holding a batch's own
# marker — <!-- fleet:epic k=v … --> on an EPIC's charter, <!-- fleet:prev <ID> -->
# on a redo (fleet-epic-tick.py reads them). No other fleet: name passes, so the
# bridge's rails stay unforgeable. The hub's batchMarkRE, letter for letter.
BATCH_MARK = re.compile(r"^[ \t]*<!--[ \t]*fleet:(?:epic|prev)(?:[ \t]+[^\s<>]+)*[ \t]*-->[ \t]*$", re.M)


def check_text(text, what="text"):
    if not isinstance(text, str) or not 1 <= len(text) <= MAX_MESSAGE or not text.strip():
        raise Fault("INVALID_ARGUMENT", "%s must be 1-%d characters" % (what, MAX_MESSAGE))
    if "<!--" in BATCH_MARK.sub("", text) or any(ord(c) < 32 and c not in "\n\t" for c in text):
        # A comment marker could forge the bridge's no-relay / provenance
        # rails; control bytes could drive the pane once pasted.
        raise Fault("INVALID_ARGUMENT", what + " must not contain HTML comments or control characters")


MAX_ISSUE_TITLE = 256

ATTACH_MAX, ATTACH_COUNT_MAX = 10 << 20, 5


def check_attachments(value):
    """A worker_start's attachments (issue #2393): [{id, name, sha256, size,
    from}] — the hub's checkAttachList, letter for letter. The name becomes a
    file name under $FLEET_CONF_DIR/attachments/<id>/, so one path element."""
    bad = Fault("INVALID_ARGUMENT", "attachments is a list of {id, name, sha256, size, from}")
    if not isinstance(value, list) or not 1 <= len(value) <= ATTACH_COUNT_MAX:
        raise bad
    for a in value:
        if not isinstance(a, dict) or set(a) != {"id", "name", "sha256", "size", "from"}:
            raise bad
        nm, frm = a["name"], a["from"]
        if not isinstance(a["id"], str) or not re.fullmatch(r"[0-9a-f]{32}", a["id"]) \
                or not isinstance(a["sha256"], str) or not re.fullmatch(r"[0-9a-f]{64}", a["sha256"]) \
                or type(a["size"]) is not int or not 0 <= a["size"] <= ATTACH_MAX \
                or not isinstance(frm, str) or not 1 <= len(frm.encode("utf-8")) <= 1024 \
                or any(ord(c) < 32 or ord(c) == 127 for c in frm):
            raise bad
        if not isinstance(nm, str) or not 1 <= len(nm.encode("utf-8")) <= 200 or nm in (".", "..") \
                or "/" in nm or "\\" in nm or any(ord(c) < 32 or ord(c) == 127 for c in nm):
            raise Fault("INVALID_ARGUMENT", "an attachment's name is one file name (1-200 bytes, no slash)")


def check_issue_title(value):
    """A new-issue start's title (issue #1953): one line of 1-256 characters
    (GitHub's bound), no control characters, no comment marker. The hub's
    checkIssueTitle, letter for letter."""
    if not isinstance(value, str) or not value.strip() or len(value) > MAX_ISSUE_TITLE:
        raise Fault("INVALID_ARGUMENT", "title must be one line of 1-%d characters" % MAX_ISSUE_TITLE)
    if "<!--" in value or any(ord(c) < 32 or ord(c) == 127 for c in value):
        raise Fault("INVALID_ARGUMENT", "title must not contain HTML comments or control characters")


MAX_SCRATCH_NAME = 64


def check_scratch_name(value):
    """A scratch start's optional name (issue #1541): None / blank is no name;
    otherwise ≤ 64 characters, no control characters, no `#` (tmux's format
    character) — the opener clips it again. The hub's checkScratchName."""
    if value is None:
        return
    if not isinstance(value, str):
        raise Fault("INVALID_ARGUMENT", "name must be a string")
    text = value.strip()
    if not text:
        return
    if len(text) > MAX_SCRATCH_NAME:
        raise Fault("INVALID_ARGUMENT", "name must be at most %d characters" % MAX_SCRATCH_NAME)
    if any(ord(c) < 32 or ord(c) == 127 or c == "#" for c in text):
        raise Fault("INVALID_ARGUMENT", "name must not contain control characters or #")


def check_answer(value):
    if not isinstance(value, str) or not ANSWER_RE.fullmatch(value):
        raise Fault("INVALID_ARGUMENT", "answer must be yes, no, or option numbers (`2`, `1,3`, one per question)")


def validate_gh_read(params):
    fields(params, ("fleet_id", "number"), ("repo", "fields"))
    check_number(params["number"], "number")
    check_repo(params)
    wanted = params.get("fields", "")
    if not isinstance(wanted, str) or wanted and not GH_FIELDS_RE.fullmatch(wanted):
        raise Fault("INVALID_ARGUMENT", "fields must be comma-separated gh --json field names")


TASK_REF_RE = re.compile(r"T[1-9][0-9]{0,17}")
AGENT_FILE_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.:-]{0,63}")


def validate_write(action, params, *, task_execution=None):
    if action == "worker_start":
        fields(params, (), ("issue", "kind", "name", "title", "body", "draft", "agent", "repo", "no_repo", "origin_wid",
                            "account_class", "reap", "attachments", "test", "task", "dispatch", "launch", "ticket_ref",
                            "as", "continuation", "model"))
        if "continuation" in params:
            from fleet_task_continuation import validate_continuation
            try:
                validate_continuation(params["continuation"])
                if task_execution is None or params.get("kind") not in ("scratch", "new"):
                    raise ValueError("continuation requires a controlled task start")
            except ValueError as exc:
                raise Fault("INVALID_ARGUMENT", str(exc)) from exc
        # as (issue T672): the agent file the start opens as — one the release
        # ships, found here by name (FLEET_CONTROL_AS → --as); the hub's rule.
        if "as" in params and not (isinstance(params["as"], str) and AGENT_FILE_RE.fullmatch(params["as"])):
            raise Fault("INVALID_ARGUMENT", "as must be an agent file's name")
        # model (task J7BN P1): the model chosen at creation. Accepted as a field
        # so a newer hub's start is never refused; only deepseek / deepseek-pro
        # travel on (the controller drops anything else with one log line).
        # compat-1v: 下一批删 — a hub from before C8 (EPIC T497) with its ID switch
        # off still sends its launch contract; nothing here reads it any more.
        if "ticket_ref" in params:
            ref = params["ticket_ref"]
            # a GitHub issue only: the hub's own tickets are gone (T477)
            if not params.get("dispatch") or ref != "gh:%s#%s" % (params.get("repo"), params.get("issue")):
                raise Fault("INVALID_ARGUMENT", "ticket_ref must match the accepted repo/issue")
        if "dispatch" in params:
            from fleet_dispatch import resolve
            try:
                d = resolve([params["agent"]] if params.get("agent") else [], accepted=params["dispatch"])
                if params.get("task", "") != d.get("task", ""):
                    raise ValueError("dispatch task does not match start")
            except (ValueError, TypeError) as e:
                raise Fault("INVALID_ARGUMENT", str(e)) from e
        # kind (issue #1541): "issue" (the default — a worker on an issue, `issue`
        # required) or "scratch" (a raw scratch session: no issue, an optional
        # name — dash-raw-session.sh opens it). Held to the hub's own rule
        # (tokenledger/hub/api/fleet_write.go), letter for letter.
        kind = params.get("kind", "issue")
        if "draft" in params:
            if kind != "scratch" or any(key in params for key in ("body", "task", "attachments")):
                raise Fault("INVALID_ARGUMENT", "draft belongs to a plain scratch without body, task or attachments")
            check_text(params["draft"], "draft")
        if kind != "new" and "title" in params:
            raise Fault("INVALID_ARGUMENT", "title belongs to a new-issue start (kind=new)")
        if kind not in ("new", "scratch") and "body" in params:
            raise Fault("INVALID_ARGUMENT", "body belongs to a new-issue or scratch start (kind=new / scratch)")
        # no_repo (issue #1956): a scratch of no repo — opened in $HOME, @norepo
        # (dash-raw-session.sh --no-repo). Only a scratch, only true, never with a repo.
        if "no_repo" in params:
            if params["no_repo"] is not True:
                raise Fault("INVALID_ARGUMENT", "no_repo must be true when given")
            if kind != "scratch":
                raise Fault("INVALID_ARGUMENT", "no_repo belongs to a scratch start (kind=scratch)")
            if params.get("repo"):
                raise Fault("INVALID_ARGUMENT", "no_repo names no repo")
        # test (issue #2505): a scratch the TEST identity's client placed — the
        # adapter's $10, dash-raw-session.sh --test-identity. Only a scratch, only true.
        if "test" in params:
            if params["test"] is not True:
                raise Fault("INVALID_ARGUMENT", "test must be true when given")
            if kind != "scratch":
                raise Fault("INVALID_ARGUMENT", "test belongs to a scratch start (kind=scratch)")
        if kind == "new":
            # issue #1953: the client's writing area — this machine files the
            # issue (a title, an optional body), then opens its worker.
            if "issue" in params:
                raise Fault("INVALID_ARGUMENT", "a new-issue start has no issue: the node files it")
            if "name" in params:
                raise Fault("INVALID_ARGUMENT", "name belongs to a scratch start (kind=scratch)")
            check_issue_title(params.get("title"))
            if params.get("body", "") != "":
                check_text(params["body"], "body")
        elif kind == "scratch":
            if "issue" in params:
                raise Fault("INVALID_ARGUMENT", "a scratch start has no issue")
            check_scratch_name(params.get("name"))
            if params.get("body", "") != "":
                check_text(params["body"], "body")   # its seed (issue #1956)
        elif kind == "issue":
            if "issue" not in params or "name" in params:
                raise Fault("INVALID_ARGUMENT", "Missing or unsupported request fields")
            check_number(params["issue"])
        else:
            raise Fault("INVALID_ARGUMENT", "kind must be issue, scratch or new")
        if params.get("agent", "") not in ("", "claude", "codex"):
            raise Fault("INVALID_ARGUMENT", "agent must be claude or codex")
        # task (issue #3325): the hub's task record this start belongs to — T<n>,
        # a new or scratch start only; stamped @task, and a no-repo one files no
        # desk ticket (the record is its ticket).
        if "task" in params:
            if not (isinstance(params["task"], str) and TASK_REF_RE.fullmatch(params["task"])):
                raise Fault("INVALID_ARGUMENT", "task is a task record's number (T<n>)")
            if kind not in ("new", "scratch") and "dispatch" not in params:
                raise Fault("INVALID_ARGUMENT", "task belongs to a new or scratch start")
        if "attachments" in params:
            # issue #2393: the writing area's files, downloaded by this node's
            # agent before the start — held to the hub's checkAttachList.
            if kind not in ("new", "scratch"):
                raise Fault("INVALID_ARGUMENT", "attachments belong to a new or scratch start")
            check_attachments(params["attachments"])
        check_repo(params)
        if "origin_wid" in params:
            # The parent on another machine (issue #1425): a worker_id, never
            # free text — it becomes an argv word and a window option.
            parse_worker_id(params["origin_wid"])
        # The asker's account class (issue #1540): which kind of subscription the
        # session runs on — one of three words, never free text (an argv word and
        # a window option on the machine that opens it).
        if params.get("account_class", "") not in ("", "any", "local", "pool"):
            raise Fault("INVALID_ARGUMENT", "account_class must be local, pool or any")
        # The reap policy (issue #1902): the hub's reapPolicyRE, letter for
        # letter — one argv word; dash-*-session.sh --reap canonicalizes it.
        if not isinstance(params.get("reap", ""), str) or not REAP_RE.fullmatch(params.get("reap", "") or "keep"):
            raise Fault("INVALID_ARGUMENT", "reap must be merged[:<dur>], done[:<dur>], loop-end, at:<time> or keep")
    elif action == "worker_move_in":
        validate_move_in(params)
    elif action == "gh_comment":
        fields(params, ("issue", "body"), ("repo",))
        check_number(params["issue"])
        check_repo(params)
        check_text(params["body"], "body")
    elif action in WORKER_ACTIONS:
        if action == "worker_stop" and task_execution is not None:
            fields(params, ("worker_id", "task", "start_operation_id", "generation", "attempt_id", "execution_endpoint"))
        elif action == "worker_answer":
            fields(params, ("worker_id", "answer"))
        elif action == "worker_rename":
            fields(params, ("worker_id", "name"))
            if not (isinstance(params["name"], str) and NAME_RE.fullmatch(params["name"])
                    and params["name"].strip()):
                raise Fault("INVALID_ARGUMENT", "name must be 1-64 characters with no control character")
        elif action == "worker_reap_policy":
            fields(params, ("worker_id", "policy"))
            if not reap_policy_ok(params["policy"]):
                raise Fault("INVALID_ARGUMENT", "policy must be merged[:<dur>] · done[:<dur>] · loop-end · "
                                                "at:<ISO|HH:MM|epoch> · keep")
        elif action == "worker_pin":
            # issue #3517: set, never toggle — a retried write lands the same way
            fields(params, ("worker_id", "pin"))
            if params["pin"] not in ("on", "off"):
                raise Fault("INVALID_ARGUMENT", "pin must be on or off")
        elif action == "worker_transfer":
            # issue #4184: the agent it continues in; the node refuses the one it runs
            fields(params, ("worker_id", "to"))
            if params["to"] not in ("claude", "codex"):
                raise Fault("INVALID_ARGUMENT", "to must be claude or codex")
        elif action == "worker_switch":
            fields(params, ("worker_id",), ("account",))
            if "account" in params and not (isinstance(params["account"], str)
                                            and ACCOUNT_RE.fullmatch(params["account"])):
                raise Fault("INVALID_ARGUMENT", "account must be an account label")
        else:
            fields(params, ("worker_id",), ("text",) if action == "worker_message" else ())
        if params["worker_id"] or not (action == "worker_stop" and task_execution is not None):
            parse_worker_id(params["worker_id"])
        if action == "worker_message":
            check_text(params.get("text"))
        if action == "worker_answer":
            check_answer(params["answer"])
    elif action == "config_set":
        fields(params, ("key", "value", "expected_revision"))
        key, value = params["key"], params["value"]
        if not isinstance(key, str) or key not in CONFIG_KEYS:
            raise Fault("FORBIDDEN", "Configuration key is not remotely writable")
        lo, hi = CONFIG_KEYS[key]
        if type(value) is not int or not lo <= value <= hi:
            raise Fault("INVALID_ARGUMENT", "Configuration value is outside its permitted range")
        if not isinstance(params["expected_revision"], str) or not re.fullmatch(r"[a-f0-9]{64}", params["expected_revision"]):
            raise Fault("INVALID_ARGUMENT", "expected_revision must come from config_get")
    else:
        raise Fault("INVALID_ARGUMENT", "Unsupported operation")


# worker_move_in (issue #1426): a session moved here through the hub. Every
# value becomes an argv word of fleet-move-remote.sh movein (or a tmux window
# option), never shell input — and each is held to the hub's own rule
# (tokenledger/hub/api/fleet_move.go parseMoveIn), letter for letter.
MOVE_RES = {
    "move_id": re.compile(r"[0-9a-f]{32}"),
    "worker_key": re.compile(WORKER_KEY_RE),
    "branch": re.compile(r"[A-Za-z0-9][A-Za-z0-9._/-]{0,199}"),
    "sid": re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"),
    "state": re.compile(r"[a-z]{1,16}"),
    "origin": re.compile(r"[A-Za-z0-9][A-Za-z0-9._:#/-]{0,255}"),
    "handle": re.compile(r"[a-z][1-9]"),
    "from_node": re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,127}"),
}


def validate_move_in(params):
    fields(params, ("move_id", "worker_key", "repo", "branch", "sid", "name"),
           ("pushed", "raw", "state", "issue", "origin", "origin_wid", "handle", "from_node"))
    for key, rx in MOVE_RES.items():
        if key in params and (not isinstance(params[key], str) or not rx.fullmatch(params[key])):
            raise Fault("INVALID_ARGUMENT", key + " is not valid")
    branch = params["branch"]
    if ".." in branch or branch.endswith(".lock") or branch.endswith("/"):
        raise Fault("INVALID_ARGUMENT", "branch is not valid")
    if params.get("state") == "working":
        raise Fault("INVALID_STATE", "a working session is never moved; wait until it is idle")
    if not params["repo"]:
        raise Fault("INVALID_ARGUMENT", "repo must be owner/name")
    check_repo(params)
    label = params["name"]
    if not isinstance(label, str) or not 1 <= len(label) <= 80 or any(unicodedata.category(c) == "Cc" for c in label):
        raise Fault("INVALID_ARGUMENT", "name must be 1-80 printable characters")
    if "pushed" in params and type(params["pushed"]) is not bool:
        raise Fault("INVALID_ARGUMENT", "pushed must be true or false")
    if "raw" in params and (type(params["raw"]) is not int or params["raw"] not in (0, 1)):
        raise Fault("INVALID_ARGUMENT", "raw must be 0 or 1")
    if "issue" in params:
        check_number(params["issue"])
    if "origin_wid" in params:
        parse_worker_id(params["origin_wid"])


def private_dir(path):
    path = Path(path).absolute()
    path.mkdir(parents=True, exist_ok=True, mode=0o700)
    if path.is_symlink():
        raise Fault("INVALID_STATE", "State directory must not be a symlink")
    os.chmod(path, 0o700)
    return path


class Database:
    def __init__(self, root, schema):
        self.root = private_dir(root)
        self.path = self.root / "state.sqlite3"
        fd = os.open(self.path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        os.close(fd)
        os.chmod(self.path, 0o600)
        with self.connect() as db:
            db.executescript(schema)

    @contextlib.contextmanager
    def connect(self):
        db = sqlite3.connect(str(self.path), timeout=10)
        db.row_factory = sqlite3.Row
        try:
            with db:
                yield db
        finally:
            db.close()


def run(argv, *, payload=None, env=None, timeout=20):
    """Never run a caller-supplied shell command. Kill only our process group."""
    try:
        proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, env=env, start_new_session=True)
    except OSError as exc:
        raise Fault("UNAVAILABLE", "Cannot start control transport: " + str(exc)) from exc
    try:
        out, err = proc.communicate(payload, timeout=timeout)
    except subprocess.TimeoutExpired as exc:
        os.killpg(proc.pid, signal.SIGKILL)
        proc.communicate()
        raise Fault("TIMEOUT", "Control operation timed out; query its operation ID before retrying") from exc
    if len(out) > MAX_RESPONSE:
        raise Fault("PROTOCOL_ERROR", "Control response is too large")
    return proc.returncode, out, err


def read_request(stream):
    raw = stream.read(MAX_REQUEST + 1)
    if len(raw) > MAX_REQUEST:
        raise Fault("INVALID_ARGUMENT", "Request is too large")
    try:
        value = json.loads(raw)
    except (ValueError, UnicodeError) as exc:
        raise Fault("INVALID_ARGUMENT", "Expected one JSON request") from exc
    if not isinstance(value, dict):
        raise Fault("INVALID_ARGUMENT", "Expected a JSON object")
    return value


def operation(row):
    from fleet_task_exit_submit import exit_result
    return {"operation_id": row["id"], "fleet_id": row["fleet_id"],
            "action": row["action"], "status": row["status"],
            "created_at": row["created"], "updated_at": row["updated"],
            "result": exit_result(json.loads(row["result"])) if row["result"] else None}


def now():
    return time.time()
