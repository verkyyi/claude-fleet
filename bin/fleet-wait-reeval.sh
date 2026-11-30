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
#        fleet-wait-reeval.sh --serve <win|pane> [--] [<session>]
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
# A window that carries a Loop mark is read the same way (a login whose sessions ever
# ran /loop keeps the mark on most of them: a `done` one whose Loop lapsed, a
# `looping` one between two rounds — each was handed to the four probes every tick,
# ~45 processes a window by pid delta, for the answer it already shows). ONE
# `fleet_loop_mark.py windows` a fleet gives fleet_window_loop's own answer for each
# (the same options, the same status()), and a window is quiet only when its state
# already says exactly what the probes would: `done` with no @claude_wait and no
# pending Loop, or `looping` with @claude_wait `loop` and a pending one — and, as
# above, nothing under its pane. Any other wait (bg, tool, human, a mix, a stale
# one), a Loop that appeared or lapsed, a batch that failed ⇒ asked.
# The process table unreadable, a row the scan cannot parse, an awk that did not
# finish ⇒ every window is asked, as before. FLEET_WAIT_REEVAL_PREFILTER=0 turns
# the pre-filter off (every window asked). --marks prints `mark: <sess>:<win>
# ask|quiet` per idle window and asks nothing (bin/fleet-wait-reeval-prefilter-selftest.sh).
#
# --serve <win|pane>: ONE shell for a caller that re-asks the same window many times
# (fleet_task_notify.py settle: every 5 s for two minutes after a task's Stop wrote
# `looping`; it started a new bash and sourced the whole library for each ask). Each
# line on stdin is one ask; the answer is one line `<rc><TAB><what
# fleet_window_reeval printed>` — the function's own exit status and words, and its
# writes. An ask the pre-filter proves changes nothing is answered `1` without the
# probes; every other one IS fleet_window_reeval. Nothing is logged or counted (the
# function was called bare before too). Ends when stdin closes.
set -uo pipefail
# its own directory with no process when $0 is already what `cd … && pwd` prints
# — absolute, no `//`, `/./`, `/../`: how the tick and launchd spell it
BIN=${0%/*}; case "$BIN/" in */./*|*/../*|*//*) BIN= ;; /*) [ -d "$BIN" ] || BIN= ;; *) BIN= ;; esac
[ -n "$BIN" ] || BIN=$(cd "$(dirname "$0")" && pwd)
. "$BIN/fleet-lib.sh"

DRY='' QUIET='' WIN='' PARENT_OF='' MARKS='' SERVE=''
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1 ;;
    --quiet) QUIET=1 ;;
    --marks) MARKS=1 ;;
    --window) WIN=${2:-}; shift ;;
    --serve) SERVE=${2:-}; shift ;;
    --parent-of) PARENT_OF=1; [ "$#" -gt 1 ] && shift ;;
    --) shift; break ;;
    -h|--help) sed -n '2,53p' "$0"; exit 0 ;;
    -*) printf 'fleet-wait-reeval: unknown option %s\n' "$1" >&2; exit 2 ;;
    *) break ;;
  esac
  shift
done

if [ -z "$SERVE" ] && [ "${FLEET_WAIT_REEVAL:-1}" = 0 ]; then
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

if [ -n "$WIN" ] && [ -z "$SERVE" ]; then
  sess=${1:-}
  [ -n "$sess" ] || sess=$(fleet_current_session)
  [ -n "$sess" ] || { printf 'fleet-wait-reeval: no session\n' >&2; exit 2; }
  windows=1 fleets=1
  one "$sess" "$WIN" || :
  printf 'changed=%s windows=%s fleets=%s\n' "$changed" "$windows" "$fleets"
  exit 0
fi

if [ -n "$SERVE" ]; then sessions=''
elif [ $# -gt 0 ]; then sessions="$*"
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

# pf_loop <sess> <win> → PF_LOOP: `a` a Loop is pending, `n` none, '' unknown (ask).
# fleet_window_loop's answer for every window of the fleet, read once a pass by ONE
# python (fleet_loop_mark.py windows — its window() over one list-windows); only a
# fleet with a marked idle window pays it.
PF_LSESS='' PF_LMAP='' PF_LOOP=''
pf_loop() {
  local out k w v
  if [ "$PF_LSESS" != "$1" ]; then
    PF_LSESS=$1; PF_LMAP=''
    if [ -n "${TMUX:-}" ]; then out=$(python3 "$BIN/fleet_loop_mark.py" windows "$1" 2>/dev/null </dev/null) || out=''
    else out=$(python3 "$BIN/fleet_loop_mark.py" windows "$1" --socket-name "$(fleet_socket "$1")" 2>/dev/null </dev/null) || out=''; fi
    case "$out" in
      ok|*'
ok')
        while read -r k w v; do
          [ "$k" = L ] || continue
          case "$v" in active) PF_LMAP="$PF_LMAP|$w=a" ;; none) PF_LMAP="$PF_LMAP|$w=n" ;; esac
        done <<EOF
$out
EOF
        PF_LMAP="$PF_LMAP|" ;;
    esac
  fi
  case "$PF_LMAP" in
    *"|$2=a|"*) PF_LOOP=a ;;
    *"|$2=n|"*) PF_LOOP=n ;;
    *) PF_LOOP='' ;;
  esac
}

# Every fleet's idle windows first — C_SESS / C_WID, C_ASK 1 = hand it to the probes.
n=0; C_SESS=(); C_WID=(); C_ASK=()
procq=''
scan() {   # <sess> <fmt> <prefilter 0|1> [<one target>] — rc 1: no such fleet · 2: a row the pre-filter cannot read
  local sess="$1" pf="$3" wl wid st cw hw pp ag lp ask rc=0 q='' hoff want
  # Not fleet_lw: this is the session-scoped `list-windows -t <fleet>`, which tmux
  # answers with each window ONCE whatever view sessions are grouped onto it — the
  # double listing fleet_lw exists for is `list-windows -a`'s (issue #1489), and the
  # format reads no session name. fleet-view-session-selftest.sh A1 lints `-a` only;
  # its D leg holds fleet_lw to exactly this `-t` listing.
  if [ -n "${4:-}" ]; then   # --serve: the one window (or pane) asked about, read the probes' way
    wl=$(_fleet_tmux "$sess" display-message -p -t "$4" "$2" 2>/dev/null) || return 1
  else
    wl=$(_fleet_tmux "$sess" list-windows -t "$sess" -F "$2" 2>/dev/null) || return 1
  fi
  # Only the windows the decision can move: `done`, or a reasoned `looping`.
  while IFS='|' read -r wid st cw hw pp ag lp; do
    [ -n "$wid" ] || continue
    if [ "$pf" = 1 ]; then case "$wid" in @|@*[!0-9]*|[!@]*) rc=2 ;; esac; fi
    case "$st" in 'done') ;; looping) [ -n "$cw" ] || continue ;; *) continue ;; esac
    ask=1
    # want: what fleet_window_loop must answer for this window to be as it should —
    # `n` for a `done` with no reason, `a` for a `looping` whose one reason is the Loop
    want=''
    if [ "$pf" = 1 ]; then
      case "$st:$cw" in 'done:') want=n ;; looping:loop) want=a ;; esac
    fi
    if [ -n "$want" ]; then
      ask=0
      case "$hw" in ''|off) ;; *) ask=1 ;; esac
      case "$pp" in ''|*[!0-9]*) ask=1 ;; esac
      pf_probe "$ag"; [ "$PF_PROBE" = pid ] || ask=1
      if [ "$ask" = 0 ]; then
        if [ "$lp" = 1 ]; then [ "$want" = n ] || ask=1     # lp: 1 = no @loop, no manifest
        else pf_loop "$sess" "$wid"; [ "$PF_LOOP" = "$want" ] || ask=1; fi
      fi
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

# pf_join — the candidates' rows against ONE process table: C_ASK 0 for each window
# with nothing under its pane. awk reads a here-document (it was `printf |`: two
# more processes a pass for the same bytes).
pf_join() {
  local table verdict k i
  [ -n "$procq" ] && table=$(fleet_ps pid=,ppid=,command= 2>/dev/null) && [ -n "$table" ] || return 0
  verdict=$(awk "$PF_AWK" 2>/dev/null <<EOF
${procq}--
$table
EOF
  ) || verdict=''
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
  return 0
}

# --serve: one ask a line (see the header).
if [ -n "$SERVE" ]; then
  sess_arg=${1:-}; sess=$sess_arg
  [ -n "$sess" ] || sess=$(fleet_current_session 2>/dev/null)
  exec 3>&1 >/dev/null
  while IFS= read -r _; do
    {
      n=0; C_SESS=(); C_WID=(); C_ASK=(); procq=''; PF_LSESS=''; PF_LMAP=''
      ask=1
      if [ "$PF" = 1 ] && [ -n "$sess" ] && scan "$sess" "$WIDE_FMT" 1 "$SERVE" && [ "$n" = 1 ]; then
        pf_join; ask=${C_ASK[0]}
      fi
      if [ "$ask" = 0 ]; then rc=1; out=''
      else out=$(fleet_window_reeval "$sess_arg" "$SERVE" 3>&-); rc=$?; fi
      printf '%s\t%s\n' "$rc" "${out%%$'\n'*}" >&3
    } </dev/null
  done
  exit 0
fi

for sess in $sessions; do
  first=$n
  if [ "$PF" = 1 ]; then scan "$sess" "$WIDE_FMT" 1; rc=$?; else scan "$sess" "$BASE_FMT" 0; rc=$?; fi
  if [ "$rc" = 2 ]; then n=$first; scan "$sess" "$BASE_FMT" 0; rc=$?; fi   # unreadable: the old read, all asked
  [ "$rc" = 0 ] || { n=$first; continue; }
  fleets=$((fleets + 1))
done
windows=$n
pf_join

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
