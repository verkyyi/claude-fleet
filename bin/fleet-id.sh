#!/bin/bash
# fleet-id.sh — a window's ID and its ledger (EPIC T497 C1; bin/fleet_id.py holds
# the rules and says them in full).
#
#   fleet-id.sh hook                         SessionStart (both agents): add the native
#                                            segment this start is, by §4.2's rules
#   fleet-id.sh open <ID> [--agent a] [--window @w [--socket L]] [--repo o/r] [--title t] [--key k]
#                         [--task Tn] [--prev ID] (legacy --parent is ignored)
#                                            the spawn's `opened`; prints the short code
#                                            and stamps it on --window as @task_short
#   fleet-id.sh native <ID> --agent a --native <sid> --source startup|resume|clear|compact [--hint handoff]
#   fleet-id.sh result <ID> --state s [--summary …] [--pr N] [--agent a]
#   fleet-id.sh progress <ID> --summary … [--state s] [--event e]
#                                            one progress word (EPIC T497 C12): the newest
#                                            is the ID's `progress` (get, family, the hub
#                                            mirror); a repeated --event writes nothing
#   fleet-id.sh start-word <ID> --word not_started|dropped --why …
#                                            the wrapper's 「未起来」/「已掉」 (T642): one
#                                            progress word, never twice in a row for one
#                                            cause; the agent's next SessionStart answers
#                                            `started` (WRITTEN · SAME)
#   fleet-id.sh of-task T<n>                 JSON: this machine's newest ID opened for that
#                                            record, its status row ({} when none here)
#   fleet-id.sh close  <ID> [--reason r]
#   fleet-id.sh get    <ID | code> [--json]  the ID, its segments (agent · native id ·
#                                            start–end · trigger · compactions), results
#   fleet-id.sh short  <ID>                  its short code, K3F9 (4+, letter first)
#   fleet-id.sh display <ID>                 the code a panel SHOWS, K5 (2+, unique among
#                                            the unfinished — ids/.open; EPIC T644 C4)
#   (fleet_id.py take <ID> / attempt <ID>    a task's window on the task's own ID, a redo
#                                            its next attempt — EPIC T644 C2, the spawners)
#   fleet-id.sh resolve <ID | code>        → the full ID; rc 1 none, rc 2 ambiguous
#                                            (the candidates on stderr — never a pick); a
#                                            2+ prefix is looked up among the unfinished
#                                            first, then the whole history (4+)
#   fleet-id.sh status <ID | code>         {state, label, result, conflict}: the one word a
#                                            reader shows (EPIC T497 C4 — S2 / S7 / S9)
#   fleet-id.sh route <ID | code>          who takes what was meant for it: `<ID>\t<how>`,
#                                            how = self · successor (down the prev chain) ·
#                                            unknown (no ledger here); rc 1 nobody
#   fleet-id.sh children <ID | code> [--json]   the IDs it spawned (their `parent`)
#   fleet-id.sh family <ID | code> [<member ID>…]   JSON: the IDs it spawned (and
#                                            the members named), every ID that
#                                            continued one of them down `prev` (a redo),
#                                            this machine's ledgers + the hub mirror's
#                                            (EPIC T497 C5 — an EPIC driver's batch)
#   fleet-id.sh parents [<ID>…]           read historical task relationships only
#                                            (--apply refuses PARENT_RETIRED)
#   fleet-id.sh backfill [--apply] [<ID>…]  backfill (EPIC T497 C17): a live window opened
#                                            before C1 whose ledger lacks `opened` or a native
#                                            segment gets them off its options (@cc_agent,
#                                            repo, worktree, task; @cc_session_id /
#                                            @codex_session_id as segment 1, trigger
#                                            migrated). Fill-only, idempotent; dry unless
#                                            --apply; pushed. FLEET_ID_BACKFILL_CMD: seam
#   fleet-id.sh await <ID | code> [--timeout s] [--interval s]
#                                            until it has a result or closes: MERGED /
#                                            SUCCEEDED 0 · FAILED / BLOCKED … 1 · TIMEOUT 3 ·
#                                            EXITED 4 (closed with no result)
#   fleet-id.sh history [<filter>] [--all] [--json]   one row per ID: code · 状态 ·
#                                            result · closed at · title (closed ones, or --all)
#   fleet-id.sh continue <ID> [--seg N] [--exec]   「从这一段继续」: a NEW window, a new
#                                            ID whose prev is this one (S8)
#   fleet-id.sh reopen <ID> [--exec]         「恢复这个窗口」: the SAME ID, its newest segment
#                                            (either: --check = `ok` or why not, nothing opened;
#                                            --rebuild = make a reaped scratch worktree again)
#   fleet-id.sh push [<ID>…]                 hand the ledgers (all, or these) to the hub's
#                                            mirror in (ID, seq) order from where it is
#                                            (EPIC T497 C2, fleet_id.py push): rc 0 · 3 no
#                                            hub here (nothing sent) · 75 the hub did not
#                                            answer (the next push, or the cleanup tick, resumes)
#   fleet-id.sh pull [--full | <ID>…]       fill this machine's ID cache ($ids/.cache, EPIC
#                                            T644 C7) from the hub: every record of the owner
#                                            that changed since the last pull (a full pass
#                                            hourly, or --full), or the IDs named. Readers
#                                            (the panel, get, children, family, resolve) read
#                                            the cache, never the hub: rc 0 · 3 no hub here ·
#                                            75 the hub did not answer (the cache stays)
#   fleet-id.sh live [--dry] [--json]       tell the hub which IDs this login's windows
#                                            carry now (task BCYB, POST /v1/node/ids/live):
#                                            it closes this machine's open IDs the list
#                                            leaves out (quiet 10 min: hub:gone, a probe's
#                                            hub:probe), the reserved IDs of ended tasks
#                                            (hub:task-over), and reopens one of its closes
#                                            named again. --dry says what it would close.
#                                            The cleanup tick runs it after push. rc 0 ·
#                                            3 no hub · 75 no fleet server answered / the
#                                            hub did not answer (nothing changed)
#   fleet-id.sh migrate [--apply] [--only T1,T2] [--json]
#                                            the old T records onto IDs (EPIC T497 C6, design
#                                            §5): each record's verdict by one rule — 已终态 ⇒
#                                            照抄结果 · worker's window there ⇒ 活着 (that ID,
#                                            the T number its alias) · its machine says no
#                                            window ⇒ 已退出 / 已取消 · never claimed ⇒ 已关闭 ·
#                                            没开起来 · the machine silent ⇒ 等节点回答 (never
#                                            moved). Dry by default; --apply writes (audited)
#   fleet-id.sh clear <ID | code> [--timeout s] [--by who]
#                                            run /clear in that session (T592): only while
#                                            its turn is over, confirmed by a new segment
#                                            on its ledger — bin/fleet-clear-send.sh (rc 0
#                                            cleared · 1 none here · 2 ambiguous · 3 not
#                                            idle · 4 unconfirmed · 5 a person typing)
#   fleet-id.sh switch [status|on|off]       the hub's ID switch (on/off: the operator's
#                                            machines); written down in ids/.switch. Shown
#                                            only: since C8 the gate is «the window has an
#                                            ID» whatever the word
#
# `_post METHOD PATH` (the body on stdin → `<http code>\n<body>`) is push's one
# road to the hub: the node token is read here, per call (fleet_node_pair), never
# handed to python or put in an environment. FLEET_ID_HUB_POST is its seam;
# FLEET_ID_PUSH=0 keeps the spawn, the hook and result/close from pushing.
#
# The ledger is $FLEET_CONF_DIR/ids/<ID>.ndjson: the session's own record — its
# segments, results, parent and close (EPIC T497; the task record is only a ticket).
# The hook never fails and never prints; FLEET_ID_HOOK=0 turns it off.
set -uo pipefail
BIN=${0%/*}; case "$BIN/" in */./*|*/../*|*//*) BIN= ;; /*) [ -d "$BIN" ] || BIN= ;; *) BIN= ;; esac
[ -n "$BIN" ] || BIN="$(cd "$(dirname "$0")" && pwd)"
case "${1:-}" in
  hook) exec python3 "$BIN/fleet_id.py" hook ;;
  clear) shift; exec bash "$BIN/fleet-clear-send.sh" "$@" ;;
  ''|-h|--help) sed -n '2,/^set -uo/p' "$0" | sed '$d'; exit 0 ;;
esac
# shellcheck source=/dev/null
[ -f "$BIN/../fleet.conf" ] && . "$BIN/../fleet.conf"
# shellcheck source=/dev/null
. "$BIN/fleet-lib.sh"

# Every live window's ID on this login's fleets: a window opened before its ledger
# is still an ID a short code may name, and one a new code must not collide with.
# `scanned` = a tmux server answered: only then is an ID with no window known to be
# gone (C4's status / route); with none, the ledger alone says (FLEET_ID_LIVE unset).
# FLEET_ID_LIVE_CMD is the selftest's seam (prints the live IDs).
# The same scan says which of them hold no agent (T642: FLEET_AGENT_FMT — the
# wrapper gone, the pane dead, the recovery page) → FLEET_ID_NOAGENT, what
# start_word reads as 「窗口在、agent 不在」. FLEET_ID_NOAGENT_CMD is its seam.
live='' scanned='' noagent=''
case "$1" in
  open|short|display|resolve|get|native|result|progress|start-word|of-task|close|status|route|children|family|await|history|continue|reopen|live)
    rows=''
    if [ -n "${FLEET_ID_LIVE_CMD:-}" ]; then live=$(eval "$FLEET_ID_LIVE_CMD") && scanned=1
      [ -z "${FLEET_ID_NOAGENT_CMD:-}" ] || noagent=$(eval "$FLEET_ID_NOAGENT_CMD")
    elif [ -n "${TMUX:-}" ]; then rows=$(fleet_lw "#{@fleet_id} $FLEET_AGENT_FMT" 2>/dev/null) && scanned=1
    else
      while IFS= read -r s; do
        [ -n "$s" ] || continue
        tmux -L "$s" list-sessions >/dev/null 2>&1 && scanned=1
        rows="$rows"$'\n'"$(fleet_lw "#{@fleet_id} $FLEET_AGENT_FMT" tmux -L "$s" 2>/dev/null)"
      done <<EOF
$(fleet_sockets 2>/dev/null)
EOF
    fi
    if [ -n "$rows" ]; then
      live=$(printf '%s\n' "$rows" | awk 'NF == 2 {print $1}')
      noagent=$(printf '%s\n' "$rows" | awk 'NF == 2 && $2 == "0" {print $1}')
    fi
    # A cold park (fleet_park_cold.py) is an open session with no window: live,
    # with no agent — so the hub keeps its ID and a wake can reopen it. Only the
    # hub's report counts it: reopen / continue / close read the same list as
    # "a window carries this ID", and a cold park's wake IS its reopen (BREAK-IT
    # park-cold-reopen-refused — every cold park answered «still open in a window»).
    if [ -n "$scanned" ] && [ "$1" = live ]; then
      for _cold in "${FLEET_GATE_DIR:-$FLEET_CONF_DIR/session-gate}"/*/cold.json; do
        [ -f "$_cold" ] || continue
        _cold=${_cold%/cold.json}; _cold=${_cold##*/}
        fleet_is_fid "$_cold" || continue
        live="$live"$'\n'"$_cold"; noagent="$noagent"$'\n'"$_cold"
      done
      unset _cold
    fi ;;
esac
cmd=$1; shift
case "$cmd" in
  _post)
    pair=$(fleet_node_pair 2>/dev/null) || exit 3
    url=${pair%%	*}; tok=${pair#*	}
    body=$(cat)
    resp=$(printf 'header = "Authorization: %s"\n' "$(fleet_node_auth "$1" "$url$2" "$tok")" | \
      "${FLEET_HUB_CURL:-curl}" -sS --max-time "${FLEET_HUB_TIMEOUT:-10}" -K - -o - -w '\n%{http_code}' \
        -X "$1" -H 'Content-Type: application/json' ${body:+--data-binary "$body"} "$url$2" 2>/dev/null) || { printf '0\n'; exit 0; }
    printf '%s\n%s\n' "$(printf '%s\n' "$resp" | tail -n 1)" "$(printf '%s\n' "$resp" | sed '$d')"
    exit 0 ;;
  push)
    if [ -z "${FLEET_ID_HUB_POST:-}" ]; then
      sess=$(fleet_current_session 2>/dev/null) || sess=''
      if [ -n "$sess" ]; then fleet_hub_on "$sess" || exit 3; fi
      fleet_node_pair >/dev/null 2>&1 || exit 3
    fi
    wins=''
    if [ -n "${TMUX:-}" ]; then wins=$(fleet_lw '#{@fleet_id}	#{window_id}' 2>/dev/null | sed 's/	/		/')
    else
      while IFS= read -r s; do
        [ -n "$s" ] || continue
        wins="$wins"$'\n'"$(fleet_lw '#{@fleet_id}	#{window_id}' tmux -L "$s" 2>/dev/null | sed "s/	/	$s	/")"
      done <<EOF
$(fleet_sockets 2>/dev/null)
EOF
    fi
    FLEET_ID_WINDOWS="$wins" FLEET_ID_LIVE="$live" exec python3 "$BIN/fleet_id.py" push "$@" ;;
  live)
    # BCYB: only a scan a tmux server answered says which IDs are gone — none ⇒
    # nothing sent (a fleet that is down is not a fleet with no windows)
    [ -n "$scanned" ] || { echo "fleet-id: no fleet server answered — nothing reported" >&2; exit 75; }
    if [ -z "${FLEET_ID_HUB_POST:-}" ]; then
      fleet_node_pair >/dev/null 2>&1 || exit 3
    fi
    FLEET_ID_LIVE="$live" exec python3 "$BIN/fleet_id.py" live "$@" ;;
  pull)
    if [ -z "${FLEET_ID_HUB_POST:-}" ]; then
      fleet_node_pair >/dev/null 2>&1 || exit 3
    fi
    exec python3 "$BIN/fleet_id.py" pull "$@" ;;
esac
if [ "$cmd" = backfill ]; then
  fmt='#{@fleet_id}	#{window_id}	#{@cc_agent}	#{@repo}	#{@worktree}	#{@task}	#{@cc_session_id}	#{@codex_session_id}	#{@codex_thread_id}	#{@fleet_role}'
  if [ -n "${FLEET_ID_BACKFILL_CMD:-}" ]; then rows=$(eval "$FLEET_ID_BACKFILL_CMD")
  elif [ -n "${TMUX:-}" ]; then rows=$(fleet_lw "$fmt" 2>/dev/null | sed 's/^/	/')
  else
    rows=''
    while IFS= read -r s; do
      [ -n "$s" ] || continue
      rows="$rows"$'\n'"$(fleet_lw "$fmt" tmux -L "$s" 2>/dev/null | sed "s/^/$s	/")"
    done <<EOF
$(fleet_sockets 2>/dev/null)
EOF
  fi
  FLEET_ID_BACKFILL="$rows" exec python3 "$BIN/fleet_id.py" backfill "$@"
fi
if [ "$cmd" = open ]; then
  win=''; sock=''; prev=''; oargs=()
  for a in "$@"; do
    case "$prev" in
      --window) win=$a ;;
      --socket) sock=$a; prev=''; continue ;;
    esac
    [ "$a" = --socket ] || oargs+=("$a")
    prev=$a
  done
  short=$(FLEET_ID_LIVE="$live" python3 "$BIN/fleet_id.py" open ${oargs[@]+"${oargs[@]}"}) || exit 1
  tm=(tmux); [ -n "$sock" ] && tm+=(-L "$sock")
  [ -z "$win" ] || [ -z "$short" ] || "${tm[@]}" set-window-option -t "$win" @task_short "$short" 2>/dev/null || :
  printf '%s\n' "$short"
  [ "${FLEET_ID_PUSH:-1}" = 0 ] || ( bash "$BIN/fleet-id.sh" push "$1" </dev/null >/dev/null 2>&1 & )
  exit 0
fi
# 「从这一段继续」/「恢复这个窗口」 (EPIC T497 C4, design §4.4): the plan is the
# ledger's (fleet_id.py continue / reopen); --exec opens the window through the one
# spawner, dash-raw-session.sh — a new ID with --prev, or the same one with --fid.
# --check walks the same road and stops before the spawn: `ok` (rc 0), or the one
# reason it would refuse on stderr (rc 1) — the panel's 恢复 asks it first. The
# road includes the spawner's own transcript lookup, under the session's agent
# (not the fleet's FLEET_AGENT), which --exec then hands it as --agent.
# --rebuild: a conversation that is whole but whose scratch / issue worktree was
# reaped is reopened in that worktree made again AT THE SAME PATH (so the agent
# finds its own transcript). On its OWN branch when that branch is still here —
# the one a cold park's release recorded (fleet_park_cold.py released: branch +
# head; a branch since deleted is made again at that head), else the one its
# transcript last ran on — so nothing it committed is lost (a cold park's wake
# passes --rebuild: the release's way back). Otherwise on a `restore-<ID>` branch
# off its old branch when origin still has it, else off the repo's base — said on
# stderr; --check answers `ok rebuild <from>` (`ok rebuild own <branch>`).
if [ "$cmd" = continue ] || [ "$cmd" = reopen ]; then
  ex=0; rb=0; pargs=()
  for a in "$@"; do
    case "$a" in --exec) ex=1 ;; --check) ex=2 ;; --rebuild) rb=1 ;; *) pargs+=("$a") ;; esac
  done
  if [ -n "$scanned" ]; then plan=$(FLEET_ID_LIVE="$live" python3 "$BIN/fleet_id.py" "$cmd" ${pargs[@]+"${pargs[@]}"}) || exit 1
  else plan=$(python3 "$BIN/fleet_id.py" "$cmd" ${pargs[@]+"${pargs[@]}"}) || exit 1; fi
  [ "$ex" = 0 ] && { printf '%s\n' "$plan"; exit 0; }
  fields=$(printf '%s' "$plan" | python3 -c 'import json,sys; d=json.load(sys.stdin)
print("\t".join(str(d.get(k) or "-") for k in ("id","native","agent","worktree","repo","task","title","codex_home","seg","model")))')
  IFS=$'\t' read -r p_id p_native p_agent p_wt p_repo p_task p_title p_home p_seg p_model <<< "$fields"
  proof=$(python3 "$BIN/fleet_history_read.py" "$p_id" "$p_seg") || exit 1
  # resumable · gone (readable, its worktree reaped: <the branch it was on>) · else the reason
  pst=$(printf '%s' "$proof" | python3 -c 'import json,sys; p=json.load(sys.stdin)
if p.get("resumable"): print("resumable"); sys.exit()
if p.get("readable") and p.get("repo") and p.get("worktree"):
 br = ""
 with open(p["transcript"], errors="replace") as f:
  for line in f:
   try: d = json.loads(line)
   except ValueError: continue
   if not isinstance(d, dict): continue
   g = d.get("payload") if isinstance(d.get("payload"), dict) else {}
   br = d.get("gitBranch") or ((g.get("git") or {}).get("branch") if isinstance(g.get("git"), dict) else "") or br
 print("gone\t%s\t%s" % (br, p.get("reason", ""))); sys.exit()
print("refused\t-\t" + p.get("reason", "Native history is not verified; nothing started"))')
  case "$pst" in
    resumable) ;;
    gone$'\t'*) [ "$rb" = 1 ] || { printf '%s\n' "${pst##*$'\t'}" >&2; exit 1; } ;;
    *) printf '%s\n' "${pst##*$'\t'}" >&2; exit 1 ;;
  esac
  # The exact transcript, read the way the spawner will read it (its strict resume,
  # fleet_resume_transcript_exists): under the session's OWN agent — a Claude
  # session on a FLEET_AGENT=codex fleet is still looked for in its Claude project
  # dir — in the cwd it ran in (its worktree; $HOME or ~/home for a no-repo one), so --check
  # refuses with the reason instead of passing and the exec refusing after it.
  # Asked after the worktree's own refusals, before anything is made again.
  reopen_transcript_ok() {
    local r_agent=$p_agent r_cwd=$p_wt r_home=${FLEET_CODEX_HOME:-}
    [ "$r_agent" = - ] && r_agent=${FLEET_AGENT:-}
    [ "$p_home" = - ] || r_home=$p_home
    [ "$p_repo" = - ] && r_cwd=$(fleet_norepo_cwd "$p_native" "$r_home")
    [ "$r_cwd" = - ] && return 0
    FLEET_CODEX_HOME=$r_home fleet_resume_transcript_exists "$r_agent" "$r_cwd" "$p_native" && return 0
    printf 'fleet-id: %s has no %s transcript %s where it ran — nothing to resume\n' \
      "$p_id" "$(fleet_agent_or_default "$r_agent")" "$p_native" >&2
    exit 1
  }
  if [ "$pst" != resumable ]; then
    # --rebuild: the scratch worktree made again where it was (see above)
    o_br=${pst#gone$'\t'}; o_br=${o_br%%$'\t'*}
    case "${p_wt##*/}" in
      *-scratch-[0-9]*) r_slug="scratch-${p_wt##*-scratch-}" ;;
      *-issue-[0-9]*)   r_slug="issue-${p_wt##*-issue-}" ;;
      *) r_slug=- ;;
    esac
    case "${r_slug#*-}" in ''|*[!0-9]*)
      printf 'fleet-id: %s was not a scratch or issue worktree — it cannot be made again\n' "$p_wt" >&2; exit 1 ;; esac
    r_sess=${FLEET_SESSION:-$(fleet_current_session 2>/dev/null)}
    r_repo=$(fleet_target_repo "$r_sess" "$p_repo" 2>/dev/null) && fleet_load_repo_conf "$r_sess" "$r_repo" 2>/dev/null \
      && [ -d "${FLEET_MAIN:-}/.git" ] \
      || { printf 'fleet-id: %s is not a repo this fleet hosts any more — its worktree cannot be made again\n' "$p_repo" >&2; exit 1; }
    r_main=$FLEET_MAIN; r_from=${FLEET_BASE_BRANCH:-master}
    [ "$(fleet_worktree_dir "$r_main" "$r_slug")" = "$p_wt" ] \
      || { printf 'fleet-id: %s is no longer where %s keeps its worktrees — it cannot be made again\n' "$p_wt" "$p_repo" >&2; exit 1; }
    # its own branch: the release's record first, else the transcript's
    own_br='' own_head=''
    rel=$(python3 "$BIN/fleet_park_cold.py" released --fid "$p_id" 2>/dev/null) \
      && { own_br=${rel%%$'\t'*}; own_head=${rel#*$'\t'}; [ "$own_br" = - ] && own_br=''; }
    [ -n "$own_br" ] || [ -n "$own_head" ] || { [ -n "$o_br" ] && [ "$o_br" != HEAD ] && own_br=$o_br; }
    own=''
    if [ -n "$own_br" ] && git -C "$r_main" show-ref --verify --quiet "refs/heads/$own_br"; then own='branch'
    elif [ -n "$own_head" ] && git -C "$r_main" cat-file -e "$own_head^{commit}" 2>/dev/null; then own='head'
    fi
    if [ -n "$own" ]; then
      reopen_transcript_ok
      [ "$ex" = 2 ] && { printf 'ok rebuild own %s\n' "${own_br:-$own_head}"; exit 0; }
      git -C "$r_main" worktree prune >/dev/null 2>&1
      mkdir -p "$(dirname "$p_wt")" 2>/dev/null
      # --no-checkout + fleet_worktree_populate: the files as an APFS clone when it can
      { if [ "$own" = branch ]; then git -C "$r_main" worktree add --no-checkout "$p_wt" "$own_br" >/dev/null 2>&1
        elif [ -n "$own_br" ]; then git -C "$r_main" worktree add --no-checkout -b "$own_br" "$p_wt" "$own_head" >/dev/null 2>&1
        else git -C "$r_main" worktree add --no-checkout --detach "$p_wt" "$own_head" >/dev/null 2>&1
        fi && fleet_worktree_populate "$r_main" "$p_wt" --hook; } \
        || { printf 'fleet-id: could not make %s again on %s\n' "$p_wt" "${own_br:-$own_head}" >&2; exit 1; }
      fleet_worktree_setup "$r_main" "$p_wt"
      printf 'fleet-id: %s made again on its own %s %s\n' "$p_wt" \
        "$([ -n "$own_br" ] && echo branch || echo commit)" "${own_br:-$own_head}" >&2
    else
      if [ -n "$o_br" ] && git -C "$r_main" ls-remote --exit-code --heads origin "$o_br" >/dev/null 2>&1; then r_from=$o_br; fi
      reopen_transcript_ok
      [ "$ex" = 2 ] && { printf 'ok rebuild %s\n' "$r_from"; exit 0; }
      r_br="restore-${p_id%%-*}"
      FLEET_FETCH_BLOCKING=1 fleet_fetch_bounded "$r_main" "$r_from"   # a rebuild wants the branch as pushed
      fleet_worktree_create "$r_main" "$r_slug" "$r_from" --branch "$r_br" --reuse \
        || { printf 'fleet-id: could not make %s again off origin/%s\n' "$p_wt" "$r_from" >&2; exit 1; }
      printf 'fleet-id: %s made again off origin/%s on branch %s — the conversation is whole; what was not pushed from it before is not\n' \
        "$p_wt" "$r_from" "$r_br" >&2
    fi
  fi
  [ "$pst" != resumable ] || reopen_transcript_ok
  rargs=(--resume "$p_native" --strict-resume)
  [ "$p_home" = - ] || rargs+=(--codex-home "$p_home")
  # Continue the task and native segment, without old Parent ancestry.
  [ "$p_task" = - ] || rargs+=(--id-task "$p_task")
  # The session's own agent, whichever it is: a fleet whose FLEET_AGENT is codex
  # must still bring a Claude session back as Claude (and the spawner's transcript
  # lookup searches that agent's store, not the fleet default's).
  if fleet_agent_known "$p_agent"; then rargs+=(--agent "$p_agent"); fi
  [ "$p_title" = - ] || rargs+=(--name "$p_title")
  # the model it was opened on for life (task J7BN: deepseek[-pro]) — else the
  # fleet's default would answer the reopen
  # — or a Claude model picked at creation (opus|sonnet|haiku, an MCP open's)
  case "${p_model:--}" in deepseek|deepseek-pro|opus|sonnet|haiku) rargs+=(--model "$p_model") ;; esac
  if [ "$p_repo" != - ] && [ "$p_wt" != - ] && [ -d "$p_wt" ]; then rargs+=(--repo "$p_repo" --worktree "$p_wt")
  elif [ "$p_repo" = - ]; then rargs+=(--no-repo)
  else
    printf 'fleet-id: %s worked in %s (%s), which is gone — by hand: recreate it, then `claude --resume %s` there\n' \
      "$p_id" "$p_wt" "$p_repo" "$p_native" >&2
    exit 1
  fi
  if [ "$cmd" = continue ]; then rargs+=(--prev "$p_id"); else rargs+=(--fid "$p_id"); fi
  [ "$ex" = 2 ] && { printf 'ok\n'; exit 0; }
  # Outside tmux (a cold park's wake from the web's chat service, a daemon) the
  # spawner cannot find its fleet by itself: the caller's FLEET_SESSION names it.
  # Inside tmux nothing changes (BREAK-IT park-cold-wake-outside-tmux).
  if [ -z "${TMUX:-}" ] && [ -n "${FLEET_SESSION:-}" ]; then rargs+=("$FLEET_SESSION"); fi
  exec bash "${FLEET_ID_SPAWN:-$BIN/dash-raw-session.sh}" "${rargs[@]}"
fi
# A final result starts its window's close (T680, fleet_reap_soon): written first,
# then the watcher — the result's own exit code is the answer.
if [ "$cmd" = result ]; then
  rst='' prev=''
  for a in "$@"; do [ "$prev" = --state ] && rst=$a; prev=$a; done
  if [ -n "$scanned" ]; then FLEET_ID_LIVE="$live" FLEET_ID_NOAGENT="$noagent" python3 "$BIN/fleet_id.py" result "$@"
  else python3 "$BIN/fleet_id.py" result "$@"; fi
  rc=$?
  if [ "$rc" = 0 ] && fleet_is_fid "${1:-}"; then fleet_reap_soon "$1" "$rst"; fi
  exit "$rc"
fi
if [ -n "$scanned" ]; then FLEET_ID_LIVE="$live" FLEET_ID_NOAGENT="$noagent" exec python3 "$BIN/fleet_id.py" "$cmd" "$@"; fi
exec python3 "$BIN/fleet_id.py" "$cmd" "$@"
