#!/bin/bash
# fleet-client-place.sh — open a session on a machine, from the client (issue
# #1777, EPIC #1776 C1).
#
#   fleet-client-place.sh <repo> <issue|scratch|home|restore:<key>|new> [--node <m>|auto]
#                         [--title <t>] [--name <n>] [--agent claude|codex]
#                         [--reap <policy>] [--body-file <f>] [--attach <file>]…
#                         [--new] [--task [--via <words>]] [--model deepseek|deepseek-pro]
#   fleet-client-place.sh --models
#
# --model (task J7BN): the session opens as a DeepSeek one (Claude Code on
# DeepSeek) — only through the hub, which places it in its region (its cn
# machines); never through this computer's own adapter: with no hub it is
# REFUSED NO_HUB (exit 4). --agent codex with it, or a restore, is usage (2).
# --models: the models the hub lets THIS person start a session on, one a line
# (deepseek, deepseek-pro) — nothing when none, exit 1 with no hub or a hub
# older than J7BN. ⌘P's 「新会话」 box offers its 模型 cell only when this names some.
#
# --task (issue #3325, new or a no-repo scratch): the start is a person's task —
# the hub writes its record T<n> first, then places it as before; the record's
# number comes back on stderr (`task: T<n>`) and in FLEET_PLACE_RESULT's `task`.
# --via names where it was asked (⌘P). A hub older than it, or no hub at all,
# opens it exactly as without.
#
# --attach (issue #2393, EPIC #2482 C1; new or scratch, repeatable): a file the
# writing area's text names. Its bytes go with the request (≤ 10 MiB each and
# together, ≤ 5) and land on the machine that opens the session — the text
# names it there. One that cannot go (too big, unreadable, a hub or machine that
# takes none) is said: `附件没带过去：…` on stderr and after the line's tab, and
# beside its path in the text — never a path the session cannot read, silently.
#
# `new` (issue #1953, the writing area ⌘N opens): a new task — --title (required)
# and --body-file are its title and words; the machine that takes it opens its
# session bound to the hub's task record (no issue is filed since #4898).
#
# <repo> `-` (issue #1956, the writing area's 「不关联仓库」): a scratch of no repo
# — opened in $HOME, `@norepo 1`, on any of this person's machines; only a
# scratch. A scratch's --body-file is its seed: the session starts working on it.
#
# `- home` (issue #2264, EPIC #2259 共同约定 2): the HOME session — `fleet claude`
# / `fleet codex`, a newcomer's first session. The same ask as `- scratch` (the
# hub's scratch + no_repo; the node takes one from its pool, #2233, or opens one
# cold): one name for the one primitive, so no caller writes a road of its own.
# It is also the person's CURRENT one (issue #2564, EPIC #2563 C1): until it is
# /exit-ed, the next `- home` for the same agent — from any of their computers —
# opens nothing and answers `RESUME <m> <worker_id>` (exit 0) instead: the hub
# checks its fleet's last inventory still lists it, not exited. `--new` opens
# another anyway and makes that the current one. A hub older than #2564 ignores
# both and opens a new one each time, as before.
#
# <issue> is a number (or issue-<N>); restore:<key> resumes a /fleet-history row
# (issue-<N> / scratch-<N>, a multi-repo fleet's <slug>: prefix allowed). A
# computer that runs only the `fleet` client has no fleet to open anything in:
# this asks the hub (POST /v1/fleet/client/place), which opens it on a machine —
# the one named, or the one placement picks — through the same placement and
# node operations a node's own `ccquota place` uses.
#
# Who may ask is this client's CURRENT lease: the request carries the lease id
# and is signed (HMAC-SHA256) under the lease's action key, which
# fleet-client-lease.py keeps 0600 in FLEET_CLIENT_KEY_FILE (never on an argv);
# the person is the connection certificate (`fleet-client@claude-fleet`), or
# FLEET_HUB_TOKEN / hub.json's token. A lease taken over or lapsed opens nothing.
#
# Prints ONE line, the one fleet_hub_place prints (machine names the way a client
# names them), and returns its code:
#   0  REMOTE <m> <op> done <worker_id>\t<reason>   opened there
#   0  RESUME <m> <worker_id>\t<message>            `- home`: the current one (#2564)
#   3  HELD <m>\t<message>                          the issue is leased elsewhere
#   4  REFUSED <code>\t<message>                    no machine can take it — every
#                                                   machine's reason, as the hub said it
#   4  REFUSED ALL_DECLINED\t<message>              every machine tried said no (#1610)
#   4  REFUSED NOT_HERE\t<message>                  no lease here (the home's --run)
#                                                   and this machine never starts that
#                                                   agent (a Codex-only pod and Claude):
#                                                   the client asks the hub itself
#      (REFUSED WAKING — the person's pod is waking, #5794 — is asked again for
#      FLEET_CLIENT_PLACE_WAKE seconds, 180, before it is the answer)
#   5  DECLINED <m> <op> <exit>\t<line>             that machine's spawn said no
#   6  UNKNOWN <m> <op>\t<message>                  no final state within the wait
#                                                   (FLEET_CLIENT_PLACE_WAIT, 60 s)
#   1  the hub could not be asked (stderr says why)
#   2  usage
# An auto issue / scratch start a machine declines is tried by the hub on the
# next machine (issue #1610): each such machine is one stderr line, and the
# printed line carries an optional third field `after <m>:<op>:<exit>,…`.
# The hub is asked in rounds of at most 20 s (a place, then status polls of its
# operation), so no request outlives a proxy's patience.
#
# A 401 `not your client…` (issue #2464) — the lease was taken under an identity
# the hub no longer matches, e.g. right after the hub was redeployed — is not the
# end: the lease is released and acquired again ONCE (fleet-client-lease.py, the
# same identity — FLEET_CLIENT_IDENTITY — and the same device, client.where.json),
# stderr says `fleet-client-place: lease re-acquired once`, and the place is asked
# again. A second 401 exits 1 with the hub's words. FLEET_CLIENT_LEASE_CMD is the
# selftests' seam (as in fleet-shell.sh).
#
# No hub (no URL, or no lease to sign with): on a computer with a fleet, it opens
# here through the node's own adapter (fleet-control-read.sh — `LOCAL <host>`
# lines, the same codes); on one without, ONE line —
# 「这台电脑没有 fleet，也连不上入口」 — and exit 1. A hub with no lease here (the
# home's `fleet-thin.py --run`) is said as that, never as 「连不上入口」: another
# machine / a --model start is `REFUSED NO_LEASE` (exit 4), no fleet is
# 「…也没有客户端租约去问入口」 (exit 1) — BREAK-IT `cli-node-no-lease`.
#
# FLEET_PLACE_TIMING=<file> (issue #2238): a done start's node timing points —
# the hub's `timing`, epoch ms — written there as JSON; an older hub or node
# writes nothing.
#
# FLEET_PLACE_WHY=<file> (issue #2480): a start that did not open (REFUSED /
# DECLINED / UNKNOWN), why THIS computer was not chosen — its candidates in the
# hub's placement, each exclusion in a person's words with what opens it
# (compute off → fleet host on; the fleet's tmux down → fleet up) — one line per
# login here, written there; without the variable, stderr lines.
#
# FLEET_PLACE_RESULT=<file> (issue #2236): a done start's session, as JSON —
# {worker_id, window, window_id, key, filed, machine}, each only when the hub
# said it — so the caller switches to it at once instead of waiting for the
# list to carry its row. A warm start names window_id + key (#2234); an older
# hub or node, fewer fields (the line's worker_id is still there). A RESUME
# writes {worker_id, machine, resume: true, also_open: [<device>…]} — also_open
# the person's other devices that have it open now (#2564).
#
# State: the lease id in $FLEET_CLIENT_DIR/client.lease (default $TMPDIR, the
# client server's), the key in FLEET_CLIENT_KEY_FILE (default <dir>/client.key).
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"

usage() { sed -n '5,9p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

MODELS_ASK=''
if [ "${1:-}" = --models ]; then
  [ $# -eq 1 ] || usage
  MODELS_ASK=1; set -- - scratch
fi
[ $# -ge 2 ] || usage
REPO=$1; WHAT=$2; shift 2
REQUEST_ID=$(python3 -c 'import uuid; print(uuid.uuid4())') || exit 2
export FLEET_PLACE_REQUEST_ID="$REQUEST_ID"
NODE=auto; TITLE=''; NAME=''; AGENT=''; REAP=''; BODYF=''; DRAFTF=''; ATTACH=(); NEW=''; TASK=''; VIA=''; MODEL=''
while [ $# -gt 0 ]; do
  case "$1" in
    --node)  [ $# -ge 2 ] || usage; NODE=$2; shift 2 ;;
    --title) [ $# -ge 2 ] || usage; TITLE=$2; shift 2 ;;
    --name)  [ $# -ge 2 ] || usage; NAME=$2; shift 2 ;;
    --agent) [ $# -ge 2 ] && [ -n "$2" ] || usage; [ -z "$AGENT" ] || [ "$AGENT" = "$2" ] || usage; AGENT=$2; shift 2 ;;
    # when the fleet may close it on its own (issue #1902) — the new-session
    # question's answer; canonical here, held to its shape by the hub too
    --reap)  [ $# -ge 2 ] || usage; REAP=$2; shift 2 ;;
    --body-file) [ $# -ge 2 ] || usage; BODYF=$2; shift 2 ;;
    --draft-file) [ $# -ge 2 ] || usage; DRAFTF=$2; shift 2 ;;
    --attach) [ $# -ge 2 ] || usage; ATTACH+=("$2"); shift 2 ;;
    --new)   NEW=1; shift ;;
    --task)  TASK=1; shift ;;
    --via)   [ $# -ge 2 ] || usage; VIA=$2; shift 2 ;;
    --model) [ $# -ge 2 ] || usage; MODEL=$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]'); shift 2 ;;
    *) usage ;;
  esac
done
case "$REPO" in */*|-) ;; *) printf 'fleet-client-place: repo must be owner/name (or - for none)\n' >&2; exit 2 ;; esac
[ -n "$NODE" ] || NODE=auto
case "$AGENT" in ''|claude|codex) ;; *) printf 'fleet-client-place: --agent is claude or codex\n' >&2; exit 2 ;; esac
case "$MODEL" in ''|deepseek|deepseek-pro) ;; *) printf 'fleet-client-place: --model is deepseek or deepseek-pro\n' >&2; exit 2 ;; esac
if [ -n "$MODEL" ]; then
  # a DeepSeek model is a Claude Code session (the hub refuses it with codex)
  [ "${AGENT:-claude}" = claude ] || { printf 'fleet-client-place: --model %s is a Claude Code session, not --agent %s\n' "$MODEL" "$AGENT" >&2; exit 2; }
  case "$WHAT" in restore:*) printf 'fleet-client-place: --model is for a new start, not a restore\n' >&2; exit 2 ;; esac
  AGENT=claude
fi
if [ -n "$REAP" ]; then
  REAP=$(python3 "$BIN/fleet_reap_policy.py" norm "$REAP") || exit 2
fi
KIND=''; ISSUE=''; KEY=''; HOME_ASK=''
case "$WHAT" in
  scratch) KIND=scratch ;;
  home) [ "$REPO" = - ] || { printf 'fleet-client-place: a home session belongs to no repo (-)\n' >&2; exit 2; }
        KIND=scratch; HOME_ASK=1 ;;
  new) KIND=new ;;
  restore:?*) KIND=restore; KEY=${WHAT#restore:} ;;
  issue-[1-9]*) KIND=issue; ISSUE=${WHAT#issue-} ;;
  [1-9]*) KIND=issue; ISSUE=$WHAT ;;
esac
case "$ISSUE" in *[!0-9]*) KIND='' ;; esac
[ -n "$KIND" ] || { printf 'fleet-client-place: %s is not an issue number, scratch, home, restore:<key> or new\n' "$WHAT" >&2; exit 2; }
if [ -n "$TASK" ]; then
  { [ "$KIND" = new ] || { [ "$KIND" = scratch ] && [ "$REPO" = - ] && [ -z "$HOME_ASK" ]; }; } \
    || { printf 'fleet-client-place: --task goes with new, or a no-repo scratch\n' >&2; exit 2; }
fi
[ -z "$VIA" ] || [ -n "$TASK" ] || { printf 'fleet-client-place: --via goes with --task\n' >&2; exit 2; }
[ -z "$NEW" ] || [ -n "$HOME_ASK" ] || { printf 'fleet-client-place: --new goes with home\n' >&2; exit 2; }
if [ "$KIND" = new ]; then
  [ -n "$TITLE" ] || { printf 'fleet-client-place: new needs --title\n' >&2; exit 2; }
fi
[ "$REPO" != - ] || [ "$KIND" = scratch ] || { printf 'fleet-client-place: only a scratch belongs to no repo (-)\n' >&2; exit 2; }
[ -z "$BODYF" ] || [ "$KIND" = new ] || [ "$KIND" = scratch ] || { printf 'fleet-client-place: --body-file is for new or scratch\n' >&2; exit 2; }
[ -z "$BODYF" ] || [ -r "$BODYF" ] || { printf 'fleet-client-place: cannot read %s\n' "$BODYF" >&2; exit 2; }
if [ -n "$DRAFTF" ]; then
  { [ "$KIND" = scratch ] && [ -z "$BODYF$TASK$HOME_ASK" ] && [ "${#ATTACH[@]}" -eq 0 ] && [ -r "$DRAFTF" ]; } \
    || { printf 'fleet-client-place: draft needs a readable file and a plain scratch without body, task or attachments\n' >&2; exit 2; }
fi
[ "${#ATTACH[@]}" -eq 0 ] || [ "$KIND" = new ] || [ "$KIND" = scratch ] || { printf 'fleet-client-place: --attach is for new or scratch\n' >&2; exit 2; }

# --- the hub ----------------------------------------------------------------------
# ask_hub <retry 0|1> — rc 10 = not applicable here (no hub URL); rc 12 = a hub,
# but no lease / key to sign with here (the home's `--run` has none); rc 11 (only
# with retry 1) = 401 not your client.
ask_hub() {
FLEET_PLACE_MODELS_ASK="$MODELS_ASK" python3 - "$BIN" "$REPO" "$KIND" "$ISSUE" "$KEY" "$NODE" "$TITLE" "$NAME" "$AGENT" "$REAP" "$BODYF" "$1" "$HOME_ASK" "$NEW" "$TASK" "$VIA" "$DRAFTF" "$MODEL" ${ATTACH[@]+"${ATTACH[@]}"} <<'PY'
import os, sys

here, repo, kind, issue, key, node, title, name, agent, reap, bodyf, retry, home, new, task, via, draftf, model = sys.argv[1:19]
files = sys.argv[19:]
if files:
    import base64, hashlib
body = ""
draft = ""
if draftf:
    with open(draftf, encoding="utf-8") as f:
        draft = f.read()
    if not draft.strip() or len(draft) > 4000:
        sys.exit("fleet-client-place: draft must be 1-4000 characters")
if bodyf:
    with open(bodyf, encoding="utf-8") as f:
        body = f.read()

# The attachments (issue #2393): the hub's own bounds (fleet_attachment.go),
# checked here first so what cannot go is said before anything is sent.
ATTACH_FILE_MAX, ATTACH_TOTAL_MAX, ATTACH_COUNT_MAX = 10 << 20, 10 << 20, 5
attach, stayed = [], []
for f in files:
    try:
        with open(f, "rb") as fh:
            data = fh.read(ATTACH_FILE_MAX + 1)
    except OSError:
        stayed.append((f, "读不到"))
        continue
    if len(data) > ATTACH_FILE_MAX:
        stayed.append((f, "超过 10 MB"))
    elif len(attach) >= ATTACH_COUNT_MAX:
        stayed.append((f, "一条任务最多 5 个"))
    elif sum(a["size"] for a in attach) + len(data) > ATTACH_TOTAL_MAX:
        stayed.append((f, "合计超过 10 MB"))
    else:
        attach.append({"name": os.path.basename(f), "from": f, "sha256": hashlib.sha256(data).hexdigest(),
                       "data": base64.b64encode(data).decode("ascii"), "size": len(data)})
for f, why in stayed:
    # beside its path in the text: the session reads that it did not come
    body = body.replace("- " + f + "\n", "- %s（附件没带过去：%s）\n" % (f, why))
    if body.endswith("- " + f):
        body += "（附件没带过去：%s）" % why


def connect_module():
    spec = importlib.util.spec_from_file_location("fleet_connect", os.path.join(here, "fleet-connect.py"))
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


def read(path):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return ""


d = os.environ.get("FLEET_CLIENT_DIR") or os.environ.get("TMPDIR") or "/tmp"
lease = read(os.path.join(d, "client.lease"))
akey = read(os.environ.get("FLEET_CLIENT_KEY_FILE") or os.path.join(d, "client.key"))
if not lease or not akey:
    # no lease to sign with: 12 when there IS a hub (said as that below, never
    # 「连不上入口」 — BREAK-IT cli-node-no-lease), 10 when there is none
    # — read where fleet-connect.py's machine_conf_hub / load_hub_conf read, without
    # loading it (a cold local start stays light, #4430)
    import json, re
    _cfg = os.path.join(os.environ.get("XDG_CONFIG_HOME") or os.path.join(os.path.expanduser("~"), ".config"),
                        "claude-fleet")
    _hub = os.environ.get("FLEET_HUB_URL") or ""
    if not _hub:
        for _l in read(os.path.join(os.environ.get("FLEET_CONF_DIR") or _cfg, "fleet.conf")).splitlines():
            _m = re.match(r"\s*(?:export\s+)?FLEET_HUB_URL=(.*)$", _l)
            if _m:
                _hub = _m.group(1).split(" #")[0].strip().strip("\"'")
    if not _hub:
        try:
            _hub = (json.loads(read(os.path.join(_cfg, "hub.json")) or "{}") or {}).get("url") or ""
        except (ValueError, AttributeError):
            _hub = ""
    sys.exit(12 if _hub else 10)
import hashlib, hmac, importlib.util, json, re, subprocess, time, urllib.error, urllib.request
fc = connect_module()
# Every answer leaves one line in the client's place.log (issue #2896,
# docs/dev/CLIENT-LOGS.md): the line printed, plus every reason said on stderr —
# the hub's `No machine can take…` with each machine's reason included.
T0, SAID = time.time(), []


class Tee:
    def write(self, s):
        SAID.append(s)
        return sys.__stderr__.write(s)

    def flush(self):
        sys.__stderr__.flush()


sys.stderr = Tee()


def bye(code, line=""):
    cl = getattr(fc, "fleet_clientlog", None)
    if cl:
        w = line.split("\t", 1)
        head = w[0].split()
        what = {"issue": "issue-" + issue, "restore": "restore:" + key}.get(kind, ("home" if home else kind))
        said = " ".join(x.strip() for x in SAID if x.strip())
        cl.write("place", what, head[1] if len(head) > 1 and head[0] != "REFUSED" else node, "-",
                 str(int((time.time() - T0) * 1000)), "%s %d" % (head[0] if head else "error", code),
                 " | ".join(x for x in ("repo=" + repo, w[1] if len(w) > 1 else "", said) if x))
    sys.exit(code)


conf = fc.load_hub_conf()
hub = os.environ.get("FLEET_HUB_URL") or fc.machine_conf_hub() or conf.get("url") or ""
token = os.environ.get("FLEET_HUB_TOKEN") or conf.get("token") or ""
if not hub:
    sys.exit(10)

total = float(os.environ.get("FLEET_CLIENT_PLACE_WAIT") or 60)
deadline = time.time() + total
idem = os.environ["FLEET_PLACE_REQUEST_ID"]


def ask(payload):
    payload["ts"] = int(time.time())
    p = json.dumps(payload, ensure_ascii=False)
    body = {"lease": lease, "payload": p, "mac": hmac.new(akey.encode(), p.encode(), hashlib.sha256).hexdigest()}
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = "Bearer " + token
    else:
        ts = int(time.time())
        cert, sig = fc.ssh_sign("fleet-client %d" % ts, "fleet-client@claude-fleet")
        body.update(cert=cert, sig=sig, ts=ts)
    req = urllib.request.Request(hub.rstrip("/") + "/v1/fleet/client/place", data=json.dumps(body).encode(),
                                 method="POST", headers=headers)
    with urllib.request.urlopen(req, timeout=(payload.get("wait") or 0) + 15) as r:
        return json.loads(r.read() or b"{}")


def rnd():
    return max(0, min(20, int(deadline - time.time())))


if os.environ.get("FLEET_PLACE_MODELS_ASK") == "1":
    # --models (task J7BN): what this person may start a session on, one a line
    try:
        got = ask({"action": "models"}).get("models")
    except urllib.error.HTTPError as e:
        if e.code == 401 and retry == "1":
            sys.exit(11)
        sys.exit(1)     # a hub older than J7BN says 400: none to offer
    except (OSError, ValueError, fc.Refused):
        sys.exit(1)
    for m in got if isinstance(got, list) else []:
        if m in ("deepseek", "deepseek-pro"):
            print(m)
    sys.exit(0)
req = {"action": "place", "kind": kind, "node": node, "idempotency_key": idem, "wait": rnd()}
if repo == "-":
    req["no_repo"] = True   # issue #1956: a scratch of no repo
else:
    req["repo"] = repo
if issue:
    req["issue"] = int(issue)
if home:
    req["home"] = True      # issue #2564: back to the current one, unless --new
    if new:
        req["new"] = True
for k, v in (("key", key), ("title", title), ("name", name), ("agent", agent), ("reap", reap), ("body", body), ("draft", draft)):
    if v:
        req[k] = v
if kind != "restore":
    sys.path.insert(0, here)
    from fleet_dispatch import resolve
    default_agent = os.environ.get("FLEET_AGENT", "")
    if not agent:
        # Read the actual local configuration, then the team's public default.
        # Do not freeze an omitted choice to Claude before the hub sees it.
        try:
            # This helper belongs to a hosting machine. Client-only installs
            # keep the environment choice and read the team's public default.
            helper = os.path.join(here, "fleet-hook-conf.sh")
            if os.path.isfile(helper):
                configured = subprocess.run(["bash", helper, "FLEET_AGENT"],
                    capture_output=True, text=True, timeout=10).stdout.strip()
                default_agent = configured or default_agent
        except (OSError, subprocess.SubprocessError):
            pass
        if default_agent not in ("claude", "codex"):
            try:
                with urllib.request.urlopen(hub.rstrip("/") + "/v1/fleet/client-settings", timeout=5) as r:
                    default_agent = json.load(r).get("settings", {}).get("FLEET_AGENT", "")
            except (OSError, ValueError):
                default_agent = ""
    req["dispatch"] = resolve([agent] if agent else [], default=default_agent, request_id=req["idempotency_key"])
    req["agent"] = req["dispatch"]["resolved_agent"]
    if agent:
        req["coding_agent"] = agent
if model:
    req["model"] = model    # task J7BN: the hub places it in its region
if draft:
    req["action"] = "draft"
if attach:
    req["attachments"] = [{k: a[k] for k in ("name", "from", "sha256", "data")} for a in attach]
if task:
    req["task"] = True      # issue #3325: the hub writes the record T<n> first
    if via:
        req["via"] = via
tried = []   # issue #1610: the machines that declined before the answer, as the hub said them


def note_tried(o):
    for a in o.get("attempts") or []:
        if isinstance(a, dict) and a not in tried:
            tried.append(a)
            sys.stderr.write("fleet-client-place: %s declined (exit %s): %s — the hub tried the next machine\n"
                             % (a.get("machine", "?"), a.get("exit", "?"), " ".join(str(a.get("why") or "").split())))


try:
    out = ask(req)
    # the person's pod asleep (claude-fleet#5794): the hub wakes it and answers
    # REFUSED WAKING — said once, the same request (same idempotency key) asked
    # again every 5 s for at most FLEET_CLIENT_PLACE_WAKE seconds (180)
    wake_end, waking_said = time.time() + float(os.environ.get("FLEET_CLIENT_PLACE_WAKE") or 180), ""
    while (out.get("line") or "").startswith("REFUSED WAKING") and time.time() < wake_end:
        word = (out.get("line") or "").partition("\t")[2]
        if word and word != waking_said:
            waking_said = word
            sys.stderr.write("fleet-client-place: %s\n" % word)
        time.sleep(float(os.environ.get("FLEET_CLIENT_PLACE_WAKE_POLL") or 5))
        deadline = time.time() + total
        req["wait"] = rnd()
        out = ask(req)
    note_tried(out)
    carried = out.get("attached") or 0   # a status poll does not repeat it
    carried_note = out.get("attach_note") or ""
    while out.get("state") == "pending" and out.get("operation_id") and time.time() < deadline:
        out = ask({"action": "status", "operation_id": out["operation_id"], "wait": rnd()})
    # Over the person's working limit (claude-fleet#5795): the hub keeps this
    # start's place in their line while the same key asks again — so it does,
    # every FLEET_PLACE_QUEUE_POLL seconds, saying 「排队中（第 N 个）」 each time
    # the place changes, for at most FLEET_PLACE_QUEUE_WAIT (0 = ask once).
    queue_end = time.time() + float(os.environ.get("FLEET_PLACE_QUEUE_WAIT") or 600)
    queue_poll = max(1.0, float(os.environ.get("FLEET_PLACE_QUEUE_POLL") or 10))
    queue_said = ""
    while out.get("state") == "queued" and time.time() + queue_poll < queue_end:
        why = (out.get("line") or "").partition("\t")[2].strip()
        if why and why != queue_said:
            sys.stderr.write("fleet-client-place: %s\n" % why)
            sys.stderr.flush()
            queue_said = why
        time.sleep(queue_poll)
        deadline = time.time() + total
        out = ask(dict(req))   # the same idempotency_key: the same place in line
        note_tried(out)
        while out.get("state") == "pending" and out.get("operation_id") and time.time() < deadline:
            out = ask({"action": "status", "operation_id": out["operation_id"], "wait": rnd()})
except urllib.error.HTTPError as e:
    why, raw = "", e.read() or b"{}"
    # the certificate's principals are not the login the hub checks (#2457)
    hint = fc.principal_hint(raw.decode("utf-8", "replace"))
    if hint:
        sys.stderr.write("fleet-client-place: %s\n" % hint)
        bye(1)
    try:
        err = json.loads(raw).get("error") or {}
        why = (err.get("message") if isinstance(err, dict) else err) or ""
    except (ValueError, AttributeError):
        pass
    if e.code == 404 and not why:
        why = "this hub predates client placement (#1777)"
    # the lease is not one the hub holds for us (#2464): the caller takes it again once
    if e.code == 401 and retry == "1" and why.startswith("not your client"):
        sys.stderr.write("fleet-client-place: hub answered HTTP 401: %s\n" % why)
        bye(11)
    sys.stderr.write("fleet-client-place: hub answered HTTP %d%s\n" % (e.code, (": " + why) if why else ""))
    bye(1)
except fc.Refused as e:
    sys.stderr.write("fleet-client-place: %s\n" % e)
    bye(1)
except (OSError, ValueError) as e:
    sys.stderr.write("fleet-client-place: the hub could not be asked: %s\n" % e)
    bye(1)
line = out.get("line") or ""
if not line:
    sys.stderr.write("fleet-client-place: the hub's answer has no line\n")
    bye(1)
if task and isinstance(out.get("task"), str) and re.fullmatch(r"T[1-9][0-9]*", out["task"]):
    sys.stderr.write("task: %s\n" % out["task"])   # issue #3325: the record's number
# The node's timing points (issue #2238), for a caller that asked for them by
# naming a file (fleet-compose.py → compose.ndjson); the line stays ONE line.
tf = os.environ.get("FLEET_PLACE_TIMING") or ""
if tf and isinstance(out.get("timing"), dict):
    try:
        with open(tf, "w", encoding="utf-8") as f:
            json.dump(out["timing"], f)
    except OSError:
        pass
# The login the session landed under (issue #2430): the hub's `login`, else the
# chosen candidate's os_user (a hub older than #2430) — remembered against its
# fleet's UUID in the client's fleet → login map (fleet_fleet_login, the format's
# owner in the machine library), so opening it connects as THAT login.
def placed_login(o):
    pl = o.get("placement") if isinstance(o.get("placement"), dict) else {}
    fid = pl.get("fleet_id") or (o.get("worker_id") or "").split("/", 1)[0]
    lg = o.get("login") if isinstance(o.get("login"), str) else ""
    if not lg:
        for c in pl.get("candidates") or []:
            if isinstance(c, dict) and c.get("fleet_id") == fid and isinstance(c.get("os_user"), str):
                lg = c["os_user"]
                break
    return fid, lg
if out.get("state") in ("done", "resume"):
    fid, lg = placed_login(out)
    if re.fullmatch(r"[0-9A-Za-z-]{1,64}", fid or "") and re.fullmatch(r"[a-z0-9_][a-z0-9_.-]{0,31}", lg or ""):
        mp = os.path.join(os.environ.get("TMPDIR") or "/tmp/claude-fleet-%d" % os.getuid(), ".claude-dash", "global", "fleet_logins")
        try:
            os.makedirs(os.path.dirname(mp), exist_ok=True)
            with open(mp, "a", encoding="utf-8") as f:
                f.write("%s\t%s\n" % (fid, lg))
        except OSError:
            pass
rf = os.environ.get("FLEET_PLACE_RESULT") or ""
if rf and out.get("state") in ("done", "resume"):
    said = {k: out[k] for k in ("worker_id", "window", "window_id", "key", "filed", "machine", "task")
            if isinstance(out.get(k), str) and out[k]}
    if out.get("state") == "resume":
        said["resume"] = True
        said["also_open"] = [d for d in out.get("also_open") or [] if isinstance(d, str) and d]
    try:
        with open(rf, "w", encoding="utf-8") as f:
            json.dump(said, f)
    except OSError:
        pass
# Why THIS computer was not chosen (issue #2480): a start that did not open, its
# placement's candidates on this machine said in a person's words — `你这台
# （<m>/<login>）没被选：<why>——<what opens it>`, one line per login here. To the
# file FLEET_PLACE_WHY names (fleet-shell.sh home-session says it after its
# failure line), else stderr. Nothing when the hub sent no placement.
SELF_FIX = (
    ("compute off (只协调", "compute off（只协调）——在这台运行 fleet host on 打开（即 node.env CCQUOTA_FLEET_COMPUTE=1），"
                           "或在入口打开团队策略 fleet.compute_auto"),
    ("compute off (出口地区", None),
    ("tmux 服务没在跑", "这台 fleet 的 tmux 服务没在跑——在这台运行 fleet up 拉起"),
)


def self_why(why):
    for pre, say in SELF_FIX:
        if why.startswith(pre):
            return say or (why + "——出口地区不在支持范围；确要打开：fleet host on --force")
    return why


def self_lines(o):
    pl = o.get("placement") if isinstance(o.get("placement"), dict) else None
    if not pl:
        return []
    import socket
    host = (socket.gethostname() or "").split(".")[0].lower()
    me = os.environ.get("USER") or ""
    names = {host} | {a.split("=", 1)[1].lower() for a in (os.environ.get("FLEET_NODE_ALIASES") or "").split()
                       if a.lower().startswith(host + "=")}
    whys, here = {}, False
    for c in pl.get("candidates") or []:
        if not isinstance(c, dict) or str(c.get("machine") or "").split(".")[0].lower() not in names:
            continue
        here = True
        if c.get("eligible") or not c.get("excluded"):
            continue
        w = whys.setdefault(str(c.get("os_user") or "?"), [])
        s = self_why(str(c["excluded"]))
        if s not in w:
            w.append(s)
    out = []
    for lg in sorted(whys, key=lambda u: (u != me, u)):
        who = "你这台" if lg == me else "这台的另一个登录"
        say = "；".join(whys[lg])
        if lg != me:
            say = say.replace("在这台运行", "以 %s 登录在这台运行" % lg)
        out.append("%s（%s/%s）没被选：%s" % (who, host, lg, say))
    # Not when this person's sessions are meant to run elsewhere (issue #2953):
    # a newcomer's client (`solo`, what a fresh install writes) runs them on the
    # login the hub opened for it, and a candidate of this same login name on
    # another machine is that place — telling them to `fleet host on` HERE sent
    # the drill's newcomer after the wrong computer while mac-d said why.
    elsewhere = not os.path.exists(os.path.join(os.environ.get("FLEET_CONF_DIR") or os.path.expanduser("~/.config/claude-fleet"), "home-session.first")) or any(
        isinstance(c, dict) and me and str(c.get("os_user") or "") == me for c in pl.get("candidates") or [])
    if not here and not elsewhere and host and node in ("auto", "") and kind != "restore" \
            and (pl.get("candidates") or pl.get("reason")):
        out.append("你这台（%s）不在入口的候选里——没登记成节点，或没有能开它的 fleet（在这台运行 fleet host on）" % host)
    return out


if out.get("state") != "done" and int(out.get("exit") or 0) not in (0, 3):
    sl = self_lines(out)
    wf = os.environ.get("FLEET_PLACE_WHY") or ""
    if sl and wf:
        try:
            with open(wf, "w", encoding="utf-8") as f:
                f.write("\n".join(sl) + "\n")
            sl = []
        except OSError:
            pass
    for s in sl:
        sys.stderr.write("fleet-client-place: %s\n" % s)
# A status poll answers for the last machine only: the first answer's tries
# stay on the line (issue #1610).
# What did not go with it (issue #2393), said — on stderr and after the line's
# tab, so the writing area's toast shows it. A hub that predates attachments
# answers no `attached`.
if attach and int(out.get("exit") or 0) in (0, 6) and carried < len(attach):
    stayed += [(a["from"], carried_note or "入口还不收附件（升级入口）") for a in attach[carried:]]
if stayed:
    said = "附件没带过去：" + "；".join("%s（%s）" % (os.path.basename(f), why) for f, why in stayed)
    sys.stderr.write("fleet-client-place: %s\n" % said)
    line += "\t" + said
if tried and "\tafter " not in line:
    line += "\tafter " + ",".join("%s:%s:%s" % (a.get("machine", "?"), a.get("operation_id") or "-", a.get("exit", 1))
                                  for a in tried)
print(line.replace("\n", " "))
bye(int(out.get("exit") or 0), line.replace("\n", " "))
PY
}

# relet — release the lease the hub refused and acquire one again: the same
# identity (the environment) and device (the where in use here). rc 1 = no lease.
relet() {
  local d old='' wf line st id
  d=${FLEET_CLIENT_DIR:-${TMPDIR:-/tmp}}
  export FLEET_CLIENT_KEY_FILE="${FLEET_CLIENT_KEY_FILE:-$d/client.key}"
  { read -r old < "$d/client.lease"; } 2>/dev/null
  [ -s "$d/client.where.json" ] && wf="$d/client.where.json"
  # shellcheck disable=SC2086  # a command line, split as fleet-shell.sh splits it
  [ -z "$old" ] || ${FLEET_CLIENT_LEASE_CMD:-python3 $BIN/fleet-client-lease.py} release --lease "$old" >/dev/null 2>&1
  # shellcheck disable=SC2086
  line=$(${FLEET_CLIENT_LEASE_CMD:-python3 $BIN/fleet-client-lease.py} acquire ${wf:+--where-file "$wf"} 2>/dev/null) || return 1
  IFS=$'\t' read -r st id _ <<< "$line"
  [ "$st" = active ] && [ -n "$id" ] || return 1
  printf '%s\n' "$id" > "$d/client.lease.tmp" && mv -f "$d/client.lease.tmp" "$d/client.lease"
}

ef=$(mktemp "${TMPDIR:-/tmp}/fcp-err.XXXXXX" 2>/dev/null) || ef=/dev/null
ask_hub 1 2>"$ef"; rc=$?
if [ "$rc" = 11 ]; then
  if relet; then
    printf 'fleet-client-place: lease re-acquired once\n' >&2
    ask_hub 0; rc=$?
  else
    cat "$ef" >&2 2>/dev/null
    printf 'fleet-client-place: the hub no longer holds this lease and a new one could not be taken — restart the client (fleet)\n' >&2
    rc=1
  fi
else
  cat "$ef" >&2 2>/dev/null
fi
[ "$ef" = /dev/null ] || rm -f "$ef"
NOLEASE=''
[ "$rc" = 12 ] && { NOLEASE=1; rc=10; }
[ "$rc" = 10 ] || exit "$rc"
[ -z "$MODELS_ASK" ] || exit 1   # --models: no hub, nothing to offer

# --- no hub: this computer's own fleet, if it has one -------------------------------
# the client's library (issue #4825): fleet_login_fleet / fleet_node_is_self — a
# client-only computer has no fleet conf, so it answers 「没有 fleet」 below
# shellcheck source=fleet-client-core.sh
. "$BIN/fleet-client-core.sh" 2>/dev/null
# shellcheck source=fleet-client-lib.sh
. "$BIN/fleet-client-lib.sh" 2>/dev/null
T0=$(date +%s)
plog() {   # <line> <code> — the no-hub answer in place.log (issue #2896)
  command -v fleet_clientlog >/dev/null 2>&1 || return 0
  local w=${1%%$'\t'*} r='' what=$KIND m=$NODE
  case "$1" in *$'\t'*) r=${1#*$'\t'} ;; esac
  case "$KIND" in issue) what=issue-$ISSUE ;; restore) what=restore:$KEY ;; scratch) [ -n "$HOME_ASK" ] && what=home ;; esac
  case "$w" in LOCAL\ *|HELD\ *|DECLINED\ *) m=${w#* }; m=${m%% *} ;; esac
  fleet_clientlog place "$what" "$m" - "$(( ($(date +%s) - T0) * 1000 ))" "${w%% *} $2" "repo=$REPO${r:+ | $r}"
}
SESS=$(fleet_login_fleet 2>/dev/null) || SESS=''
if [ -z "$SESS" ] || [ ! -f "$BIN/fleet-control-read.sh" ]; then
  if [ -n "$NOLEASE" ]; then
    printf '这台电脑没有 fleet，也没有客户端租约去问入口（先敲 fleet 连上客户端）\n' >&2
    plog $'NOLEASE\t这台电脑没有 fleet，也没有客户端租约去问入口' 1
    exit 1
  fi
  printf '这台电脑没有 fleet，也连不上入口\n' >&2
  plog $'NOHUB\t这台电脑没有 fleet，也连不上入口' 1
  exit 1
fi
HOST=$(hostname -s 2>/dev/null); HOST=${HOST%%.*}
if [ -n "$NOLEASE" ] && { [ -n "$MODEL" ] || { [ "$NODE" != auto ] && ! fleet_node_is_self "$NODE"; }; }; then
  # a hub is there, this computer only holds no lease (the home's `--run` never
  # does): the hub places for a client's lease — say that, not 「连不上入口」
  want=${MODEL:+$MODEL 会话}; want=${want:-$NODE}
  printf 'REFUSED NO_LEASE\t这台 (%s) 没有客户端租约，入口不替它开到 %s：从客户端开（fleet 连上后再开，或 fleet claude|codex --node）\n' "$HOST" "$want"
  plog "REFUSED NO_LEASE"$'\t'"这台 (${HOST}) 没有客户端租约，入口不替它开到 ${want}" 4
  exit 4
fi
if [ -n "$NOLEASE" ] && [ -z "$MODEL" ] && [ -f "$BIN/fleet_exec_region.py" ] \
   && nh=$(python3 "$BIN/fleet_exec_region.py" refused "${AGENT:-claude}" 2>/dev/null) && [ -n "$nh" ]; then
  # this machine never starts that agent (a Codex-only pod and Claude, #5944) and
  # holds no lease to ask the hub for another machine: said as that, before any
  # adapter — the client then asks the hub itself (fleet-home-session.sh; BREAK-IT
  # cli-home-agent-not-here), never a DECLINED from this machine's spawner
  printf 'REFUSED NOT_HERE\t这台 (%s) 不开 %s 会话（%s）：由入口安排到别的机器\n' "$HOST" "${AGENT:-claude}" "$nh"
  plog "REFUSED NOT_HERE"$'\t'"这台 (${HOST}) 不开 ${AGENT:-claude} 会话（${nh}）" 4
  exit 4
fi
if [ -n "$MODEL" ]; then
  # a DeepSeek session is the hub's to place in its region (task J7BN) — never here
  printf 'REFUSED NO_HUB\t连不上入口：%s 会话只由入口安排到它的区域\n' "$MODEL"
  plog "REFUSED NO_HUB"$'\t'"连不上入口：${MODEL} 会话只由入口安排到它的区域" 4
  exit 4
fi
if [ "$NODE" != auto ] && ! fleet_node_is_self "$NODE"; then
  printf 'REFUSED NO_HUB\t连不上入口，开不到 %s；这台 (%s) 可以开\n' "$NODE" "$HOST"
  plog "REFUSED NO_HUB"$'\t'"连不上入口，开不到 ${NODE}；这台 (${HOST}) 可以开" 4
  exit 4
fi
ef=$(mktemp "${TMPDIR:-/tmp}/fcp-err.XXXXXX" 2>/dev/null) || ef=/dev/null
# the TEST identity's scratch (issue #2505), as the hub marks it: the adapter's
# $10 `test` after the policy ($9, said or empty)
TAIL=(); [ -n "$REAP" ] && TAIL=("$REAP")
[ "${FLEET_CLIENT_IDENTITY:-}" = test ] && TAIL=("$REAP" test)
case "$KIND" in
  issue)   out=$(bash "$BIN/fleet-control-read.sh" start "$SESS" "$ISSUE" "$AGENT" "$REPO" '' '' ${REAP:+'' "$REAP"} 2>"$ef"); src=$? ;;
  scratch) out=$(FLEET_CONTROL_DRAFT="${DRAFTF:+1}" bash "$BIN/fleet-control-read.sh" start "$SESS" scratch "$AGENT" "$REPO" '' '' "${NAME:-$TITLE}" ${TAIL[@]+"${TAIL[@]}"} \
                   < "${DRAFTF:-${BODYF:-/dev/null}}" 2>"$ef"); src=$? ;;
  restore) out=$(bash "$BIN/fleet-control-read.sh" resume "$SESS" "$KEY" 2>"$ef"); src=$? ;;
  new)     out=$(bash "$BIN/fleet-control-read.sh" start "$SESS" new "$AGENT" "$REPO" '' '' "$TITLE" ${REAP:+"$REAP"} \
                   < "${BODYF:-/dev/null}" 2>"$ef"); src=$? ;;
esac
why=$(tail -n1 "$ef" 2>/dev/null | tr '\t' ' ')
[ "$ef" = /dev/null ] || rm -f "$ef"
# the window it opened (issue #3097), as the hub's road says it: the adapter's
# last `@N` line (a spawn's --print), or a warm start's `warm\t@N\t…` receipt —
# so a 看台's ⌘T switches to it at once
if [ "$src" = 0 ] && [ -n "${FLEET_PLACE_RESULT:-}" ]; then
  _lw=$(printf '%s\n' "$out" | awk -F'\t' '$1 == "warm" && $2 ~ /^@[0-9]+$/ { w = $2 } $1 ~ /^@[0-9]+$/ { w = $1 } END { print w }')
  _lf=$(printf '%s\n' "$out" | awk '/^https:\/\/[^ ]*\/issues\/[0-9]+$/ { print; exit }')
  [ -n "$_lw$_lf" ] && python3 -c 'import json, sys
said = {k: v for k, v in (("window_id", sys.argv[2]), ("filed", sys.argv[3]), ("machine", sys.argv[4])) if v}
open(sys.argv[1], "w", encoding="utf-8").write(json.dumps(said))' "$FLEET_PLACE_RESULT" "$_lw" "$_lf" "$HOST" 2>/dev/null
fi
case "$src" in
  0) line=$(printf 'LOCAL %s\t%s' "$HOST" "$(printf '%s' "$out" | head -n1 | tr '\t' ' ')"); rc=0 ;;
  3) line=$(printf 'HELD %s\t%s' "$HOST" "$why"); rc=3 ;;
  *) line=$(printf 'DECLINED %s - %s\t%s' "$HOST" "$src" "$why"); rc=5 ;;
esac
printf '%s\n' "$line"
plog "$line" "$rc"
exit "$rc"
