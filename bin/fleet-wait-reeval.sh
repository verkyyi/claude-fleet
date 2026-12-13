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
# A process snapshot that cannot be read changes nothing: bg / tool / human come off
# the machine's shared snapshot (fleet_ps), unreadable for a moment of every refresh.
# The probes ask again (fleet_ps_settled, ~2 s a read; a whole pass waits 20 s at
# most) and one that still cannot tell keeps its reason as the window shows it — see
# fleet_window_wait. The batch never answers off an unreadable snapshot either
# (`old`), so both paths hold the one rule.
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
#   fleet_window_bg_busy's acknowledged-park reads (@parked · @park_held ·
#   @park_wake · @park_start) answer only its reap form for a native probe: the
#   re-ask's `bg` question asks without <reap>, and a native agent is asked anyway.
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
#
# FLEET_WAIT_REEVAL_BATCH — who answers the probes for the windows that ARE asked
# (each cost 45–55 processes: a fresh look a probe a window):
#   0 (default)  fleet_window_reeval, a window at a time — the pass above, unchanged
#   1            ONE process a fleet (bin/fleet-wait-reeval-batch.py: one tmux read,
#                one process table, the probes' own functions) answers every asked
#                window: `same` costs nothing more, `change` runs the unchanged
#                fleet_window_reeval with the reasons it gave (the function re-reads
#                the state and issues every write, as before; `reap`: and asks its
#                own reap proof of a native agent that reads busy), `old` — whatever
#                that process cannot answer exactly, or no answer at all — is the row above
#   report       both: the batch answers, the old path runs anyway and decides, and
#                every window where the two differ is counted and logged
# Counters: $FLEET_CONF_DIR/global/wait-reeval.held-report (would_skip = windows the
# batch answered, did_work = windows where it and the old path disagreed, skipped /
# ran = windows that did not / did go the old way), rewritten once a tick that asked
# a window; a disagreement is one line `<epoch> tick=wait-reeval window=<id>
# what=<names>` in $FLEET_CONF_DIR/logs/held-report.log (names only: changed · state
# · wait · from). Not used inside tmux, for --window, --serve or --marks.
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
    -h|--help) sed -n '2,79p' "$0"; exit 0 ;;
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

said() {   # <sess> <win> <what fleet_window_reeval printed> — count, print + log a change
  changed=$((changed + 1))
  [ -n "$QUIET" ] || printf 'reeval: %s:%s %s\n' "$1" "$2" "$3"
  [ -n "$DRY" ] || { mkdir -p "${LOG%/*}" 2>/dev/null
    printf '%s  %-10s %s via=reeval\n' "$(date +%H:%M:%S)" "$1:$2" "$3" >> "$LOG" 2>/dev/null; }
  return 0
}
one() {   # <sess> <win> — reeval one window, print + log a change
  local out
  out=$(fleet_window_reeval "$1" "$2" "$DRY") || return 1
  said "$1" "$2" "$out"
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
# The probes' process reads are asked again while the snapshot refreshes
# (fleet_ps_settled); a snapshot that stays unreadable costs the whole pass at most
# 20 s of waiting, then every window keeps the reasons it shows.
_FLEET_PS_SETTLE_BY=$((SECONDS + 20))

# --- the batch (see the header): FLEET_WAIT_REEVAL_BATCH = 1 | report -----------------
WB=${FLEET_WAIT_REEVAL_BATCH:-0}
case "$WB" in 1|report) ;; *) WB=0 ;; esac
[ -z "$MARKS" ] && [ -z "${TMUX:-}" ] || WB=0
if [ "$WB" != 0 ]; then
  WB_TICK=wait-reeval
  WB_PID='' WB_SESS='' WB_EPOCH='' WB_REL='' WB_KIND='' WB_NW='' WB_NOW='' WB_LINE='' WB_OUT=''
  wb_ans=0 wb_diff=0 wb_skip=0 wb_ran=0 wb_last=''

  # wb_open <sess> <first index> — start the fleet's one process and read its hello.
  wb_open() {
    local j=$2 wl='' k pid ep rel rest
    wb_close
    WB_SESS=$1
    while [ "$j" -lt "$n" ] && [ "${C_SESS[j]}" = "$1" ]; do
      [ "${C_ASK[j]}" = 0 ] || wl="$wl ${C_WID[j]}"
      j=$((j + 1))
    done
    # shellcheck disable=SC2086  # window ids, one word each
    exec 7< <(exec python3 "$BIN/fleet-wait-reeval-batch.py" serve --session "$1" \
                --tool-wait "${FLEET_TOOL_WAIT:-1}" --human-wait "${FLEET_HUMAN_WAIT:-1}" \
                --human-secs "${FLEET_HUMAN_WAIT_SECS:-1800}" -- $wl 2>/dev/null </dev/null) || return 1
    WB_OPEN=1
    IFS='|' read -r -t 30 -u 7 k pid ep rel rest || return 1
    [ "$k" = H ] && [ "$rest" = . ] || return 1
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    case "$ep" in ''|*[!0-9]*) return 1 ;; esac
    WB_PID=$pid; WB_EPOCH=$ep; WB_REL=$rel
  }
  WB_OPEN=''
  # wb_close — the process ends by itself after its last answer; one we gave up on
  # mid-way (it did not answer in time) is told to go.
  wb_close() {
    [ -n "$WB_OPEN" ] || return 0
    [ -z "$WB_PID" ] || [ -z "${WB_GAVE_UP:-}" ] || kill -TERM "$WB_PID" 2>/dev/null
    exec 7<&-
    WB_OPEN='' WB_PID='' WB_GAVE_UP=''
  }
  # wb_read <win> → WB_KIND (same | change | reap | old; '' = no answer) WB_NW WB_NOW WB_LINE
  wb_read() {
    local k w rest
    WB_KIND='' WB_NW='' WB_NOW='' WB_LINE=''
    [ -n "$WB_PID" ] || return 1
    if ! IFS='|' read -r -t 60 -u 7 k w WB_KIND WB_NW rest; then
      WB_KIND=''; WB_GAVE_UP=1; wb_close; return 1
    fi
    case "$rest" in *'|.') rest=${rest%'|.'} ;; *) k='' ;; esac
    if [ "$k" != V ] || [ "$w" != "$1" ]; then WB_KIND=''; WB_GAVE_UP=1; wb_close; return 1; fi
    case "$WB_KIND" in same|change|reap|old) ;; *) WB_KIND=''; WB_GAVE_UP=1; wb_close; return 1 ;; esac
    case "$WB_NW" in -|*[!a-z,]*) WB_NW='' ;; esac
    WB_NOW=${rest%%'|'*}; WB_LINE=${rest#*'|'}   # neither holds a `|` (the batch asks the old way then)
    return 0
  }
  wb_next() { [ -z "$WB_PID" ] || kill -USR1 "$WB_PID" 2>/dev/null || :; }
  wb_again() { [ -n "$WB_PID" ] && kill -USR2 "$WB_PID" 2>/dev/null && wb_read "$1"; }
  # the batch's reasons, said as fleet_window_wait says them
  wb_wait() { [ -n "$WB_NW" ] || return 1; printf '%s\n' "$WB_NW"; }
  # wb_given <sess> <win> — fleet_window_reeval itself, its one question answered by
  # the batch: the state is re-read, every write is the function's own.
  wb_given() {
    local out
    out=$(fleet_window_wait() { wb_wait; }
          fleet_window_reeval "$1" "$2" "$DRY") || return 1
    said "$1" "$2" "$out"
  }
  # wb_old <sess> <win> — one(), keeping what the function said in WB_OUT (rc 1: nothing)
  wb_old() {
    WB_OUT=$(fleet_window_reeval "$1" "$2" "$DRY") || { WB_OUT=''; return 1; }
    said "$1" "$2" "$WB_OUT"
  }
  # wb_differs <old rc> [again] → WB_WHAT: how the batch's answer differs from what
  # the old path did ('' = it does not) — names only. The batch's target is where
  # its change ends, or the state as it stands; the old path's is what it wrote.
  # `again`: the batch was asked once more after the old path ran, so it agrees
  # when it now finds (or would make) the window what the old path left.
  wb_differs() {
    local bt ot
    WB_WHAT=''
    if [ "$WB_KIND" = change ]; then bt=${WB_LINE#* -> }; else bt=$WB_NOW; fi
    if [ "$1" != 0 ]; then                 # the old path changed nothing
      [ "$WB_KIND" = same ] || WB_WHAT=changed
      return 0
    fi
    ot=${WB_OUT#* -> }
    if [ -n "${2:-}" ]; then [ "$bt" != "$ot" ] || return 0
    else
      [ "$WB_KIND" = change ] || { WB_WHAT=changed; return 0; }
      [ "$WB_LINE" != "$WB_OUT" ] || return 0
    fi
    [ "${bt%% *}" = "${ot%% *}" ] || WB_WHAT=state
    [ "${bt#* }" = "${ot#* }" ] || WB_WHAT="${WB_WHAT:+$WB_WHAT,}wait"
    [ -n "$WB_WHAT" ] || WB_WHAT=from
    return 0
  }
  # wb_note <win> <names> — one line, names only, in a log that stays bounded
  wb_note() {
    local f="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/logs/held-report.log" sz
    wb_diff=$((wb_diff + 1)); wb_last=$1
    mkdir -p "${f%/*}" 2>/dev/null || return 0
    printf '%s tick=%s window=%s what=%s\n' "${WB_EPOCH:-$(date +%s)}" "$WB_TICK" "$1" "$2" >> "$f" 2>/dev/null || return 0
    sz=$(wc -c < "$f" 2>/dev/null) || return 0
    if [ "${sz:-0}" -gt 262144 ]; then
      tail -c 131072 "$f" 2>/dev/null | sed 1d > "$f.$$" 2>/dev/null && mv -f "$f.$$" "$f" 2>/dev/null || rm -f "$f.$$" 2>/dev/null
    fi
  }
  # wb_count — the counters, added to and rewritten by one rename
  wb_count() {
    local f="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/global/$WB_TICK.held-report" k v w
    local ws=0 dw=0 sk=0 rn=0 first='' ldw='' now=${WB_EPOCH:-}
    [ $((wb_ans + wb_ran)) -gt 0 ] || return 0
    [ -n "$now" ] || now=$(date +%s)
    if [ -f "$f" ]; then
      while read -r k v w; do
        case "$v" in ''|*[!0-9]*) continue ;; esac
        case "$k" in
          would_skip) ws=$v ;; did_work) dw=$v ;; skipped) sk=$v ;; ran) rn=$v ;; first) first=$v ;;
          last_did_work) case "$w" in @*) ldw="$v $w" ;; esac ;;
        esac
      done < "$f" 2>/dev/null
    fi
    [ -z "$wb_last" ] || ldw="$now $wb_last"
    mkdir -p "${f%/*}" 2>/dev/null || return 0
    {
      printf 'would_skip %s\ndid_work %s\nskipped %s\nran %s\n' \
        "$((ws + wb_ans))" "$((dw + wb_diff))" "$((sk + wb_skip))" "$((rn + wb_ran))"
      printf 'first %s\nlast %s\n' "${first:-$now}" "$now"
      [ -z "$ldw" ] || printf 'last_did_work %s\n' "$ldw"
      printf 'release %s\n' "${WB_REL:-unknown}"
    } > "$f.$$" 2>/dev/null && mv -f "$f.$$" "$f" 2>/dev/null || rm -f "$f.$$" 2>/dev/null
    return 0
  }

  i=0
  while [ "$i" -lt "$n" ]; do
    if [ "${C_ASK[i]}" != 0 ]; then
      s=${C_SESS[i]}; w=${C_WID[i]}
      [ "$s" = "$WB_SESS" ] || wb_open "$s" "$i" || { WB_GAVE_UP=1; wb_close; }
      wb_read "$w" || :
      if [ "$WB" = 1 ]; then
        case "$WB_KIND" in
          same)   wb_ans=$((wb_ans + 1)); wb_skip=$((wb_skip + 1)) ;;
          change) wb_ans=$((wb_ans + 1)); wb_skip=$((wb_skip + 1)); wb_given "$s" "$w" || : ;;
          reap)   wb_ran=$((wb_ran + 1)); wb_given "$s" "$w" || : ;;
          *)      wb_ran=$((wb_ran + 1)); one "$s" "$w" || : ;;
        esac
      else
        wb_ran=$((wb_ran + 1))
        wb_old "$s" "$w"; orc=$?
        case "$WB_KIND" in
          same|change)
            wb_ans=$((wb_ans + 1))
            wb_differs "$orc"
            # a difference may be the second between the two looks: ask the batch
            # once more, off fresh reads, before calling it one
            if [ -n "$WB_WHAT" ] && wb_again "$w"; then
              case "$WB_KIND" in same|change) wb_differs "$orc" again ;; *) WB_WHAT='' ;; esac
            fi
            [ -z "$WB_WHAT" ] || wb_note "$w" "$WB_WHAT" ;;
        esac
      fi
      wb_next
    fi
    i=$((i + 1))
  done
  wb_close
  wb_count
  printf 'changed=%s windows=%s fleets=%s\n' "$changed" "$windows" "$fleets"
  exit 0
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
