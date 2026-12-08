#!/bin/bash
# Automatic done-raw window cleanup. Keeps worktree/branch/transcript for restore.
# Also the finished sessions no PR will ever close (issue #1832): `cleaned:done-no-pr`
# / `skip:<why>` on stdout, one line a window — fleet-cleanup-idle.py no_pr().
set -uo pipefail
BIN=${0%/*}; case "$BIN/" in */./*|*/../*|*//*) BIN= ;; /*) [ -d "$BIN" ] || BIN= ;; *) BIN= ;; esac
[ -n "$BIN" ] || BIN="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$BIN/fleet-lib.sh"

# --now <ID> [--after <s>] [--fg] (T680): the moment a session's result lands
# (fleet-report-parent.sh, fleet-id.sh result — fleet_reap_soon) its window is
# watched, not left for the next tick: every FLEET_REAP_NOW_EVERY s (10) one pass
# over THAT window only (--only), its task grace <after> (60) past its last turn,
# so «做完» → closed is about a minute once the turn ends. Every gate of the
# task route still holds (history first, worktree kept, never while working,
# looping or holding a job). Ends when the window closes or is gone, or after
# FLEET_REAP_NOW_MAX s (1200) — the ordinary tick takes over then. One watcher an
# ID (a pid file under $FLEET_CONF_DIR/reap-now); detached unless --fg, cwd / —
# by fleet-detach.py, never nohup (it exits in a pane of a daemon-started server).
if [ "${1:-}" = --now ]; then
  fid=${2:-}; after=60; fg=0
  if [ "$#" -ge 2 ]; then shift 2; else shift "$#"; fi
  while [ "$#" -gt 0 ]; do
    case "$1" in --after) shift; after=${1:-60} ;; --fg) fg=1 ;; esac
    [ "$#" -gt 0 ] && shift
  done
  fleet_is_fid "$fid" || { echo "usage: fleet-cleanup-idle.sh --now <fleet_id> [--after s] [--fg]" >&2; exit 2; }
  case "$after" in ''|*[!0-9]*) after=60 ;; esac
  [ "${FLEET_REAP_NOW:-1}" != 0 ] || exit 0
  cdir="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}"
  if [ "$fg" != 1 ]; then
    mkdir -p "$cdir/logs" 2>/dev/null
    ( cd / && python3 "$BIN/fleet-detach.py" bash "$BIN/fleet-cleanup-idle.sh" --now "$fid" --after "$after" --fg \
        >>"$cdir/logs/reap-now.log" 2>&1 </dev/null & ) >/dev/null 2>&1
    exit 0
  fi
  # now_find → sess / win of the window carrying <ID>, empty when none here
  now_find() {
    sess='' win=''
    while IFS= read -r s; do
      [ -n "$s" ] || continue
      w=$(fleet_win_for_fid "$fid" "$s" 2>/dev/null) && { sess=$s; win=$w; break; }
    done <<NOW_EOF
$(fleet_sockets)
NOW_EOF
  }
  # Only a task session's close is this watcher's (the task route); anything
  # else — no window here, a keyed issue worker, a no-repo session — is the tick's.
  now_find
  [ -n "$win" ] || { printf '%s now %s no window here\n' "$(date -u +%FT%TZ)" "$fid"; exit 0; }
  case "$(tmux -L "$(fleet_socket "$sess")" display-message -p -t "$win" '#{@task_flow}|#{@task}' 2>/dev/null)" in
    1\|T[1-9]*) ;; *) exit 0 ;;
  esac
  mkdir -p "$cdir/reap-now" 2>/dev/null || exit 0
  lk="$cdir/reap-now/$fid.pid"
  if [ -f "$lk" ] && kill -0 "$(cat "$lk" 2>/dev/null)" 2>/dev/null; then exit 0; fi
  echo $$ > "$lk"
  trap 'rm -f "$lk"' EXIT
  every="${FLEET_REAP_NOW_EVERY:-10}"; max="${FLEET_REAP_NOW_MAX:-1200}"
  case "$every" in ''|*[!0-9]*|0) every=10 ;; esac
  case "$max" in ''|*[!0-9]*) max=1200 ;; esac
  end=$(( $(date +%s) + max ))
  export FLEET_REAP_MIN_AGE="${FLEET_REAP_MIN_AGE:-300}"
  while [ "$(date +%s)" -lt "$end" ]; do
    now_find
    [ -n "$win" ] || { printf '%s now %s gone\n' "$(date -u +%FT%TZ)" "$fid"; exit 0; }
    out=$( export FLEET_SESSION="$sess"
      fleet_load_conf "$sess"
      repo=$(fleet_window_repo "$sess" "$win") && [ -n "$repo" ] || exit 0
      fleet_load_repo_conf "$sess" "$repo" || exit 0
      [ "${FLEET_CLEANUP:-1}" != 0 ] || exit 0
      python3 "$BIN/fleet-cleanup-idle.py" --session "$sess" --socket-name "$(fleet_socket "$sess")" \
        --main "${FLEET_MAIN:-}" --repo "$repo" --base "${FLEET_BASE_BRANCH:-master}" \
        ${FLEET_FORGE:+--forge "$( [ "$FLEET_FORGE" = none ] && echo none || echo github )"} \
        --only "$win" --grace "$after" --limit 1 )
    [ -z "$out" ] || printf '%s now %s %s\n' "$(date -u +%FT%TZ)" "$fid" "$out"
    case "$out" in *reaped-*|*cleaned:*) exit 0 ;; esac
    sleep "$every"
  done
  printf '%s now %s timeout — the tick takes over\n' "$(date -u +%FT%TZ)" "$fid"
  exit 0
fi

# --make-room <MB> [--dry-run]: safely park new wrappers until about <MB> of
# observed RSS has been released. Unknown/old wrappers stay for the ordinary
# lifecycle; this pressure path never archives. Resolve each window's own repo
# (or explicit no-repo) and recheck the single park gate through --fold --only.
# Keep the CLI and summary shape for existing admission callers.
if [ "${1:-}" = --make-room ]; then
  need=${2:-}; dry=''
  [ "${3:-}" = --dry-run ] && dry=--dry-run
  case "$need" in ''|*[!0-9]*) echo "usage: fleet-cleanup-idle.sh --make-room <MB> [--dry-run]" >&2; exit 2 ;; esac
  [ "${FLEET_ADMIT_MAKE_ROOM:-1}" != 0 ] || { echo "made-room 0MB of ${need}MB, 0 folded (FLEET_ADMIT_MAKE_ROOM=0)"; exit 0; }
  plan=''
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    rows=$(FLEET_ADMIT_MAKE_ROOM_IDLE_SECS="${FLEET_ADMIT_MAKE_ROOM_IDLE_SECS:-600}" python3 "$BIN/fleet-cleanup-idle.py" --session "$s" --socket-name "$(fleet_socket "$s")" --plan-room 2>/dev/null)
    [ -n "$rows" ] && plan="$plan$(printf '%s\n' "$rows" | awk -v s="$s" '{ print $0 "\t" s }')"$'\n'
  done <<MR_EOF
$(fleet_sockets)
MR_EOF
  freed=0; n=0; parked_n=0
  # tier, then the oldest last turn first
  while IFS=$'\t' read -r tier ts mb win s; do
    [ -n "$win" ] || continue
    [ "$freed" -lt "$need" ] || break
    out=$( export FLEET_SESSION="$s"
      fleet_load_conf "$s"
      if [ "$(tmux -L "$(fleet_socket "$s")" display-message -p -t "$win" '#{@norepo}' 2>/dev/null)" = 1 ]; then
        repo=''; FLEET_MAIN=''
      else
        repo=$(fleet_window_repo "$s" "$win") && [ -n "$repo" ] || exit 0
        fleet_load_repo_conf "$s" "$repo" || exit 0
      fi
      python3 "$BIN/fleet-cleanup-idle.py" --session "$s" --socket-name "$(fleet_socket "$s")" \
        --main "${FLEET_MAIN:-}" --repo "$repo" --base "${FLEET_BASE_BRANCH:-master}" \
        --only "$win" --fold ${dry:+"$dry"} 2>/dev/null )
    [ -z "$out" ] || printf '%s\n' "$out"
    case "$out" in *parked-room:*)
      parked_n=$((parked_n + 1)); m=${out##*mb=}; m=${m%%[!0-9]*}
      case "$m" in ''|*[!0-9]*) m=0 ;; esac
      freed=$((freed + m)) ;;
    *folded:*)
      n=$((n + 1)); m=${out##*mb=}; m=${m%%[!0-9]*}
      case "$m" in ''|*[!0-9]*) m=0 ;; esac  # unknown bytes are not measured savings
      freed=$((freed + m)) ;;
    esac
    : "$tier$ts$mb"
  done <<MR_EOF
$(printf '%s' "$plan" | sort -t$'\t' -k1,1n -k2,2n)
MR_EOF
  echo "made-room ${freed}MB of ${need}MB, $n folded, $parked_n parked"
  exit 0
fi

FLEET_SESSION="${1:?session required}"; shift
fleet_load_conf "$FLEET_SESSION"
# FLEET_CLEANUP is switched per repo (issue #978) — in the loop below.
export FLEET_SESSION
export FLEET_REAP_MIN_AGE="${FLEET_REAP_MIN_AGE:-300}"
export FLEET_REAP_IDLE_DONE_MIN="${FLEET_REAP_IDLE_DONE_MIN:-30}"
# One pass per hosted repo (issues #791, #1941), each with THAT repo's MAIN/base,
# sharing the caller's --limit. The pass only considers windows stamped with its
# repo; a window whose repo is unknown or none is never closed here.
limit=4; rest=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --limit) shift; limit="${1:-4}" ;;
    *) rest+=("$1") ;;
  esac
  shift
done
case "$limit" in ''|*[!0-9]*) limit=4 ;; esac
# C1: parking is login-wide, before any per-repo close. A login with zero repos
# still owns conversations; do not require a repo to release their idle agents.
# Conf assignments are shell-local unless explicitly exported to Python.
export FLEET_SESSION_PARK_IDLE FLEET_SESSION_PARK_IDLE_UNATTENDED FLEET_SESSION_PARK_PRESENCE
export FLEET_PARK_MEM_PCT FLEET_GATE_WAKE_SECS FLEET_SESSION_REAP_PARKED
export FLEET_BG_STALE_SECS
# One memory reading a tick. Every pass below asks «is memory tight?» (mem_state in
# fleet-cleanup-idle.py), and each asked by starting a bash that sources fleet-lib.sh
# for fleet_mem_probe — once per hosted repo plus one, every minute. The passes of
# one tick run back to back, so they take this tick's reading through the seam they
# already read (FLEET_PARK_MEM_FREE; set by the caller = left alone). An unreadable
# probe is the empty word: «not tight», as a probe that printed nothing always was.
# The reading itself comes off the machine's one published reading when there is
# one (_fleet_mem_probe_v: no process), and its second field is cut here, not by
# an awk: `fleet_mem_probe | awk` was a subshell, the probe and an awk a tick.
if [ -z "${FLEET_PARK_MEM_FREE+x}" ]; then
  if [ "${FLEET_REAP_QUIET:-1}" != 0 ] && [ "${FLEET_REAP_HERE:-1}" != 0 ]; then
    FLEET_PARK_MEM_FREE=''; _fleet_mp=''; _fleet_mem_probe_v
    while read -r _mp_a _mp_b _mp_rest; do
      [ -n "$_mp_a" ] || continue
      FLEET_PARK_MEM_FREE=$_mp_b; break
    done <<MEM_PROBE_EOF
$_fleet_mp
MEM_PROBE_EOF
  else
    FLEET_PARK_MEM_FREE=$(fleet_mem_probe 2>/dev/null | awk 'NF{print $2; exit}')
  fi
  export FLEET_PARK_MEM_FREE
fi
_sock=$(fleet_socket "$FLEET_SESSION")
# idle_count <text> park|reap: the lines of <text> that open with one of that
# kind's tokens → REPLY. What `printf | grep -c` answered, without its processes.
idle_count() {
  local l n=0
  while IFS= read -r l; do
    case "$2:$l" in
      park:parked-web:*|reap:reaped-idle*|reap:reaped-task*|reap:cleaned:done-no-pr*) n=$((n + 1)) ;;
    esac
  done <<IDLE_COUNT_EOF
$1
IDLE_COUNT_EOF
  REPLY=$n
}
# idle_norm <repo>: norm_repo of fleet-cleanup-idle.py (owner/name from a remote
# URL or owner/name) → REPLY, no process.
idle_norm() {
  local v="${1:-}"
  case "$v" in git@*:*) v=${v#git@*:} ;; esac
  case "$v" in http://*/*|https://*/*) v=${v#*://}; v=${v#*/} ;; esac
  case "$v" in *.git) v=${v%.git} ;; esac
  while :; do case "$v" in */) v=${v%/} ;; *) break ;; esac; done
  REPLY=$v
}
# One file a tick for the passes' @reap_why notes (stamp_why in fleet-cleanup-idle.py):
# the parking pass writes the note it would stamp (`set|unset <window> [<note>]`), a
# repo pass names each window it stamps itself (`own <window>`), and why_flush
# applies the parking pass's note to the windows no repo pass named — so the two
# no longer write each other's answer back every minute, and a window is left with
# the note it was left with before. Emptied at the start: a killed tick's leftovers
# are never applied to a later one.
WHYF=''
if [ "${FLEET_REAP_QUIET:-1}" != 0 ]; then
  WHYF="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/reap-why.$FLEET_SESSION"
  : 2>/dev/null > "$WHYF" || WHYF=''
fi
why_flush() {
  [ -n "$WHYF" ] && [ -s "$WHYF" ] || return 0
  local kind w v own=$'\n'
  while IFS=$'\t' read -r kind w v; do
    [ "$kind" = own ] && own="$own$w"$'\n'
  done < "$WHYF"
  while IFS=$'\t' read -r kind w v; do
    case "$w" in @*[!0-9]*|@|'') continue ;; @[0-9]*) ;; *) continue ;; esac
    case "$own" in *$'\n'"$w"$'\n'*) continue ;; esac
    case "$kind" in
      set) case "$v" in ''|*[!a-z0-9:-]*) continue ;; esac
           tmux -L "$_sock" set-option -w -t "$w" @reap_why "$v" 2>/dev/null ;;
      unset) tmux -L "$_sock" set-option -wu -t "$w" @reap_why 2>/dev/null ;;
    esac
  done < "$WHYF"
  : > "$WHYF"
}
out=$(FLEET_REAP_WHY_FILE="$WHYF" python3 "$BIN/fleet-cleanup-idle.py" --session "$FLEET_SESSION" \
  --socket-name "$_sock" --park-only --limit "$limit" ${rest[@]+"${rest[@]}"})
rc=$?
[ -z "$out" ] || printf '%s\n' "$out"
[ "$rc" = 75 ] && { why_flush; exit 75; }
idle_count "$out" park; limit=$(( limit - REPLY ))
# Resolve every window's repo ONCE first — @repo is the only field the per-repo
# pass reads. fleet_window_repo stamps it from the window's @worktree; a worktree
# window it answers by the fleet's ONLY repo (a worktree with no origin) is
# stamped here too, so adding a second repo later cannot orphan it (#1941).
#
# The same read says which hosted repos HAVE a window (load round 5). A per-repo
# pass closes only windows stamped with its repo, so the pass of a repo no window
# carries has nothing of its own to decide — and a login hosting ten repos started
# ten of them a minute. What every pass did whatever its repo — the no-repo
# sessions, a dead park's heal, an error stop's line — the first pass that RAN
# does — a pass that said `full` in the hand-off file: it looked at every window
# as a whole pass (a repo with FLEET_CLEANUP=0 or no conf, a pass that stopped at
# its --limit, a pass cut down to parking only because its main checkout is not a
# git directory do not count). So: repo passes run as they always did until one
# was full; after it a pass runs only for a repo some window carries, and leaves
# the no-repo sessions alone (--skip-norepo). Skipped only on a reading that is
# certain: an @repo this cannot compare byte for byte, an empty list, no hand-off
# file, or FLEET_REAP_QUIET=0 → every pass, as before.
#
# A window stamped @norepo 1, or with no @worktree, is not asked at all:
# fleet_window_repo answers nothing for the first and stamps nothing (its rule 2),
# and what it answers for the second is thrown away below (only a worktree window
# is stamped here) — yet asking was a subshell and a tmux for every no-repo
# session, and a walk of every hosted repo's conf for `home`, every minute.
skip_ok=1; have=$'\n'; stamped=0
[ "${FLEET_REAP_QUIET:-1}" != 0 ] || skip_ok=0
quiet=$skip_ok
[ -n "$WHYF" ] || skip_ok=0
# why_full: a repo pass of this tick said `full` — it looked at every window
why_full() {
  [ -n "$WHYF" ] && [ -s "$WHYF" ] || return 1
  local kind
  while IFS=$'\t' read -r kind _; do
    [ "$kind" = full ] && return 0
  done < "$WHYF"
  return 1
}
WFMT='#{window_id}|#{@repo}|#{@norepo}|#{@worktree}'
wins=$(tmux -L "$_sock" list-windows -t "$FLEET_SESSION" -F "$WFMT" 2>/dev/null)
while IFS='|' read -r w wr wn wt; do   # '|', not a space: an empty @repo must not collapse
  [ -n "$w" ] && [ -z "$wr" ] || continue
  [ "$quiet" = 1 ] && { [ "$wn" = 1 ] || [ -z "$wt" ]; } && continue
  r=$(fleet_window_repo "$FLEET_SESSION" "$w")
  [ -n "$r" ] && [ -n "$wt" ] && tmux -L "$_sock" set-option -w -t "$w" @repo "$r" 2>/dev/null && stamped=1
done <<EOF
$wins
EOF
if [ "$skip_ok" = 1 ]; then
  [ "$stamped" = 0 ] || wins=$(tmux -L "$_sock" list-windows -t "$FLEET_SESSION" -F "$WFMT" 2>/dev/null)
  [ -n "$wins" ] || skip_ok=0
  while IFS= read -r l; do
    [ -n "$l" ] || continue
    case "$l" in @[0-9]*\|*) ;; *) skip_ok=0; break ;; esac
    wr=${l#*|}; wr=${wr%%|*}
    case "$wr" in *[!A-Za-z0-9@:/._-]*) skip_ok=0; break ;; esac
    idle_norm "$wr"; have="$have$REPLY"$'\n'
  done <<EOF
$wins
EOF
fi
ran=0
while IFS= read -r repo; do
  [ -n "$repo" ] || continue
  [ "$limit" -gt 0 ] || break
  later=()
  if [ "$skip_ok" = 1 ] && [ "$ran" = 1 ]; then
    later=(--skip-norepo)
    case "$repo" in
      *[!A-Za-z0-9@:/._-]*) ;;   # a name this cannot compare: its pass runs
      *) idle_norm "$repo"
         case "$have" in *$'\n'"$REPLY"$'\n'*) ;; *) continue ;; esac ;;
    esac
  fi
  # 90 = no pass ran for this repo (its conf would not load, or its cleanup is off)
  out=$( fleet_load_repo_conf "$FLEET_SESSION" "$repo" || exit 90
    [ "${FLEET_CLEANUP:-1}" != 0 ] || exit 90
    forge=()
    if [ -n "${FLEET_FORGE:-}" ]; then
      if [ "$FLEET_FORGE" = none ]; then forge=(--forge none); else forge=(--forge github); fi
    fi
    FLEET_REAP_WHY_FILE="$WHYF" python3 "$BIN/fleet-cleanup-idle.py" --session "$FLEET_SESSION" \
      --socket-name "$_sock" --main "${FLEET_MAIN:-}" \
      --repo "$repo" --base "${FLEET_BASE_BRANCH:-master}" --window-repo --skip-park \
      ${forge[@]+"${forge[@]}"} ${later[@]+"${later[@]}"} \
      --limit "$limit" ${rest[@]+"${rest[@]}"} )
  rc=$?
  [ -z "$out" ] || printf '%s\n' "$out"
  [ "$rc" = 75 ] && { why_flush; exit 75; }
  [ "$rc" = 0 ] && why_full && ran=1
  idle_count "$out" reap; limit=$(( limit - REPLY ))
done <<EOF
$(fleet_repos "$FLEET_SESSION")
EOF
why_flush
exit 0
