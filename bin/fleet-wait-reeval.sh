#!/bin/bash
# fleet-wait-reeval.sh — re-ask every IDLE window "are you still waiting?" (issue #1376).
#
# Re-check the current session's native loop/bg/tool/human reasons for windows
# stamped done or looping with @claude_wait. Old children-only waits clear here;
# working/needs and reasonless looping observations are never rewritten.
# Called by fleet-reconcile-tick.sh and the install-apply reeval step.
#
# Usage: fleet-wait-reeval.sh [--dry-run] [--quiet] [--marks] [--] [<session>...]
#        fleet-wait-reeval.sh [--dry-run] --window <win> [<session>]
# No session = every live fleet (fleet_sockets); inside a pane the current one.
# Prints one reeval line per change plus changed/windows/fleets counts. Logs to
# logs/reconcile.log with via=reeval. FLEET_WAIT_REEVAL=0 disables the pass.
# Legacy --parent-of remains a no-op for callers started before retirement.
# Always exits 0 except on a usage error (2).
#
# The pre-filter: a quiet window costs no process. fleet_window_reeval asks four
# probes (fleet_window_loop / _bg_busy / _tool_busy / _human), about a dozen
# commands a window, and on a quiet one every answer is "no" and nothing is
# written. So the pass reads what those answers depend on ONCE — the window
# options in its one list-windows, the process table in one fleet_ps — and one awk
# says which windows are provably quiet; only the others are handed, unchanged, to
# fleet_window_reeval, in the same pass. A window is asked (never skipped) when ANY
# of these holds — a superset of every probe's "yes":
#   @claude_wait set (a reason to re-ask, or to clear) · @loop / @handoff_manifest
#   set · @human_wait anything but empty / `off` · its agent's bg_probe is not `pid`
#   (a native probe keeps its own inventory) · no numeric pane pid · under its pane:
#   a Bash-tool shell (`/shell-snapshots/snapshot-`), a fleet-mcp.py with a child,
#   or (unless @human_wait is `off`) a Playwright browser.
# The process table unreadable, a row the scan cannot parse, an awk that did not
# finish ⇒ every window is asked, as before. FLEET_WAIT_REEVAL_PREFILTER=0 turns
# the pre-filter off (every window asked). --marks prints `mark: <sess>:<win>
# ask|quiet` per idle window and asks nothing (bin/fleet-wait-reeval-prefilter-selftest.sh).
set -uo pipefail
BIN=$(cd "$(dirname "$0")" && pwd)
. "$BIN/fleet-lib.sh"

DRY='' QUIET='' WIN='' PARENT_OF='' MARKS=''
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1 ;;
    --quiet) QUIET=1 ;;
    --marks) MARKS=1 ;;
    --window) WIN=${2:-}; shift ;;
    --parent-of) PARENT_OF=1; [ "$#" -gt 1 ] && shift ;;
    --) shift; break ;;
    -h|--help) sed -n '2,33p' "$0"; exit 0 ;;
    -*) printf 'fleet-wait-reeval: unknown option %s\n' "$1" >&2; exit 2 ;;
    *) break ;;
  esac
  shift
done

if [ "${FLEET_WAIT_REEVAL:-1}" = 0 ]; then
  printf 'changed=0 windows=0 fleets=0\n'; exit 0
fi

LOG="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/logs/reconcile.log"
changed=0 windows=0 fleets=0

one() {   # <sess> <win> — reeval one window, print + log a change
  local out
  out=$(fleet_window_reeval "$1" "$2" "$DRY") || return 1
  changed=$((changed + 1))
  [ -n "$QUIET" ] || printf 'reeval: %s:%s %s\n' "$1" "$2" "$out"
  [ -n "$DRY" ] || { mkdir -p "${LOG%/*}" 2>/dev/null
    printf '%s  %-10s %s via=reeval\n' "$(date +%H:%M:%S)" "$1:$2" "$out" >> "$LOG" 2>/dev/null; }
  return 0
}

# compat-1v: 下一批删 — old Stop hooks may invoke it, but no other Task is read.
if [ -n "$PARENT_OF" ]; then
  printf 'changed=0 windows=0 fleets=0\n'; exit 0
fi

if [ -n "$WIN" ]; then
  sess=${1:-}
  [ -n "$sess" ] || sess=$(fleet_current_session)
  [ -n "$sess" ] || { printf 'fleet-wait-reeval: no session\n' >&2; exit 2; }
  windows=1 fleets=1
  one "$sess" "$WIN" || :
  printf 'changed=%s windows=%s fleets=%s\n' "$changed" "$windows" "$fleets"
  exit 0
fi

if [ $# -gt 0 ]; then sessions="$*"
elif [ -n "${TMUX:-}" ]; then sessions=$(fleet_current_session)
else sessions=$(fleet_sockets 2>/dev/null); fi

# --- the pre-filter (see the header) ------------------------------------------------
PF=1; [ "${FLEET_WAIT_REEVAL_PREFILTER:-1}" != 0 ] || PF=0
BASE_FMT='#{window_id}|#{@claude_state}|#{@claude_wait}'
# …plus what each probe's "nothing here" answer reads. fleet_window_loop's is
# "#{@loop}#{@handoff_manifest} is empty": asked of tmux as 1 / 0, so no free text
# (a newline, a `|`) ever lands in a row.
WIDE_FMT="$BASE_FMT"'|#{@human_wait}|#{pane_pid}|#{@cc_agent}|#{==:#{@loop}#{@handoff_manifest},}'

# pf_probe <@cc_agent> → PF_PROBE: fleet_window_bg_busy's own bg_probe lookup, once
# per agent name a pass (no subshell per window).
PF_AGENTS='|' PF_PROBE=''
pf_probe() {
  case "$PF_AGENTS" in
    *"|$1="*) PF_PROBE=${PF_AGENTS#*"|$1="}; PF_PROBE=${PF_PROBE%%|*}; return 0 ;;
  esac
  PF_PROBE=$(fleet_agent_get "$(fleet_agent_or_default "$1" 2>/dev/null)" bg_probe 2>/dev/null) || PF_PROBE=''
  PF_AGENTS="$PF_AGENTS$1=$PF_PROBE|"
}

# The join: `W <candidate> <pane pid> <human off>` rows, `--`, then the process
# table (pid ppid command). Prints `q <candidate>` for each window with NONE of the
# probes' process conditions under its pane, then `ok` — no `ok`, no verdict.
# Wider than the probes on purpose (a zombie counts, any fleet-mcp.py with any
# child counts, the pane's own process counts, 256 hops): it may only over-ask.
# shellcheck disable=SC2016  # an awk program
PF_AWK='
  !tbl {
    if ($0 == "--") { tbl = 1; next }
    if (NF != 4 || $1 != "W" || $3 !~ /^[0-9]+$/ || ($3 in cand)) { bad = 1; next }
    cand[$3] = $2; hoff[$3] = $4; next
  }
  {
    if ($1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/) { bad = 1; next }
    rows++; par[$1] = $2; kid[$2] = 1
    if (index($0, "/shell-snapshots/snapshot-")) job[$1] = 1                   # fleet_window_bg_busy
    if (index($0, "fleet-mcp.py")) mcp[$1] = 1                                 # fleet_window_tool_busy
    if (index($0, "--remote-debugging-pipe") && index($0, "playwright") && !index($0, "--type="))
      brw[$1] = 1                                                              # fleet_window_human
  }
  # every window whose pane p runs under (p itself too) is asked
  function up(p, browser,   a, n) {
    a = p; n = 0
    while (n++ < 256) {
      if ((a in cand) && (!browser || hoff[a] != 1)) hit[a] = 1
      if (!(a in par)) break
      a = par[a]
    }
  }
  END {
    if (bad || !tbl || !rows) exit 1
    for (p in job) up(p, 0)
    for (p in mcp) if (p in kid) up(p, 0)
    for (p in brw) up(p, 1)
    for (a in cand) if (!(a in hit)) print "q", cand[a]
    print "ok"
  }'

# Every fleet's idle windows first — C_SESS / C_WID, C_ASK 1 = hand it to the probes.
n=0; C_SESS=(); C_WID=(); C_ASK=()
procq=''
scan() {   # <sess> <fmt> <prefilter 0|1> — rc 1: no such fleet · 2: a row the pre-filter cannot read
  local sess="$1" pf="$3" wl wid st cw hw pp ag lp ask rc=0 q='' hoff
  # Not fleet_lw: this is the session-scoped `list-windows -t <fleet>`, which tmux
  # answers with each window ONCE whatever view sessions are grouped onto it — the
  # double listing fleet_lw exists for is `list-windows -a`'s (issue #1489), and the
  # format reads no session name. fleet-view-session-selftest.sh A1 lints `-a` only;
  # its D leg holds fleet_lw to exactly this `-t` listing.
  wl=$(_fleet_tmux "$sess" list-windows -t "$sess" -F "$2" 2>/dev/null) || return 1
  # Only the windows the decision can move: `done`, or a reasoned `looping`.
  while IFS='|' read -r wid st cw hw pp ag lp; do
    [ -n "$wid" ] || continue
    if [ "$pf" = 1 ]; then case "$wid" in @|@*[!0-9]*|[!@]*) rc=2 ;; esac; fi
    case "$st" in 'done') ;; looping) [ -n "$cw" ] || continue ;; *) continue ;; esac
    ask=1
    if [ "$pf" = 1 ] && [ -z "$cw" ] && [ "$lp" = 1 ]; then   # lp: 1 = no @loop, no manifest
      ask=0
      case "$hw" in ''|off) ;; *) ask=1 ;; esac
      case "$pp" in ''|*[!0-9]*) ask=1 ;; esac
      pf_probe "$ag"; [ "$PF_PROBE" = pid ] || ask=1
      if [ "$ask" = 0 ]; then
        hoff=0; [ "$hw" != off ] || hoff=1
        q="${q}W $n $pp $hoff
"
        ask=1   # until the process table says quiet
      fi
    fi
    C_SESS[n]=$sess; C_WID[n]=$wid; C_ASK[n]=$ask
    n=$((n + 1))
  done <<EOF
$wl
EOF
  [ "$rc" != 0 ] || procq="$procq$q"
  return "$rc"
}

for sess in $sessions; do
  first=$n
  if [ "$PF" = 1 ]; then scan "$sess" "$WIDE_FMT" 1; rc=$?; else scan "$sess" "$BASE_FMT" 0; rc=$?; fi
  if [ "$rc" = 2 ]; then n=$first; scan "$sess" "$BASE_FMT" 0; rc=$?; fi   # unreadable: the old read, all asked
  [ "$rc" = 0 ] || { n=$first; continue; }
  fleets=$((fleets + 1))
done
windows=$n

if [ -n "$procq" ] && table=$(fleet_ps pid=,ppid=,command= 2>/dev/null) && [ -n "$table" ]; then
  verdict=$(printf '%s--\n%s\n' "$procq" "$table" | awk "$PF_AWK" 2>/dev/null) || verdict=''
  case "$verdict" in
    ok|*'
ok')
      while read -r k i; do
        [ "$k" = q ] || continue
        case "$i" in ''|*[!0-9]*) continue ;; esac
        [ "$i" -lt "$n" ] && C_ASK[i]=0
      done <<EOF
$verdict
EOF
      ;;
  esac
fi

i=0
while [ "$i" -lt "$n" ]; do
  if [ -n "$MARKS" ]; then
    if [ "${C_ASK[i]}" = 0 ]; then printf 'mark: %s:%s quiet\n' "${C_SESS[i]}" "${C_WID[i]}"
    else printf 'mark: %s:%s ask\n' "${C_SESS[i]}" "${C_WID[i]}"; fi
  elif [ "${C_ASK[i]}" != 0 ]; then
    one "${C_SESS[i]}" "${C_WID[i]}" || :
  fi
  i=$((i + 1))
done
printf 'changed=%s windows=%s fleets=%s\n' "$changed" "$windows" "$fleets"
exit 0
