#!/bin/bash
# fleet-wait-reeval-prefilter-selftest.sh — a quiet idle window costs the re-ask tick nothing.
#
# bin/fleet-wait-reeval.sh runs on every reconcile tick and used to hand EVERY idle
# window to fleet_window_reeval (bin/fleet-lib.sh): fleet_window_wait's four probes
# — fleet_window_loop, fleet_window_bg_busy, fleet_window_tool_busy,
# fleet_window_human — about a dozen commands a window, thousands a minute on a
# login with fifty quiet windows. The tick now reads the window options and ONE
# process table (fleet_ps) for the whole pass, and one awk says which windows are
# provably quiet; the others go through the unchanged fleet_window_reeval. A window
# wrongly called quiet would stay `done` while it waits — so this holds the filter
# to the probes themselves:
#
#   A. lint     — static. What each probe READS (tmux formats, process patterns,
#                 settings, helpers) is pinned here; a probe that reads something new
#                 reds this leg until the pre-filter is re-derived. Every process
#                 pattern and tmux read the probes key on is in the tick's own text.
#   B. superset — one window per reason on an isolated socket (a Loop, a Bash-tool
#                 job, a fleet tool call, a report for a person, a Playwright
#                 browser, a stale @claude_wait, a native-probe agent) and quiet
#                 ones: every window the REAL fleet_window_wait answers for is marked
#                 `ask` (`--marks`); the quiet ones, and only they, are `quiet`.
#   C. same     — a whole tick with the pre-filter on and forced off
#                 (FLEET_WAIT_REEVAL_PREFILTER=0): the same lines printed, the same
#                 log, the same @claude_state / @claude_wait / @claude_state_ts on
#                 every window — dry and for real.
#   D. open     — the process table unreadable, a row the scan cannot read, an awk
#                 that dies: no window is called quiet, and the tick is the old one's.
#   E. budget   — 50 more quiet idle windows add ≤ 2 commands to a tick (the shared
#                 counter, st_exec_counter in bin/selftest-lib.sh).
#
# Real tmux on an isolated socket (the -S shim), a fake `claude`. Exit 0 = pass.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
TICK="$BIN/fleet-wait-reeval.sh"
LIB="$BIN/fleet-lib.sh"

# --- A. lint ------------------------------------------------------------------------
# A probe's body, comment lines dropped.
body() {
  awk -v f="$1" '$0 ~ "^" f "\\(\\) \\{" { on = 1 } on { print } on && /^}/ { exit }' "$LIB" \
    | grep -v '^[[:space:]]*#'
}
# What it reads: tmux formats, index() literals, FLEET_* settings, fleet helpers,
# python helpers, the MCP server's name.
reads() {
  body "$1" | grep -oE '#\{[@a-z_]+\}|index\([^,]+, "[^"]+"\)|FLEET_[A-Z_]+|_?fleet_[a-z_]+|[a-z_]+\.py|fleet-mcp' \
    | sed -E 's/index\([^,]+, //; s/\)$//' | LC_ALL=C sort -u | tr '\n' ' '
}
pin() {   # <probe> <its pinned reads>
  st_eq "A: $1 reads something the pre-filter in fleet-wait-reeval.sh was not derived from — re-derive its superset (header of that script), then update this pin" \
    "$2 " "$(reads "$1")"
}
pin fleet_window_wait 'fleet_current_session fleet_window_bg_busy fleet_window_human fleet_window_loop fleet_window_tool_busy fleet_window_wait'
pin fleet_window_loop '#{@handoff_manifest} #{@loop} _fleet_tmux fleet_loop_mark.py fleet_socket fleet_window_loop'
pin fleet_window_bg_busy '"/shell-snapshots/snapshot-" #{@cc_agent} _fleet_tmux fleet_agent_get fleet_agent_or_default fleet_current_session fleet_pane_claude_pid fleet_ps fleet_socket fleet_window_bg_busy fleet_worker_life.py'
pin fleet_window_tool_busy '"Z" #{pane_pid} FLEET_TOOL_WAIT _fleet_tmux fleet-mcp fleet_current_session fleet_ps fleet_window_tool_busy'
pin fleet_window_human '"--remote-debugging-pipe" "--type=" "playwright" #{@claude_state_ts} #{@claude_state} #{@human_wait} #{pane_pid} FLEET_HUMAN_WAIT FLEET_HUMAN_WAIT_SECS _fleet_tmux fleet_current_session fleet_ps fleet_window_human'
# The probes' process patterns are the awk's, byte for byte ("Z" only narrows —
# a zombie is no call — so the filter does not read it).
awkp=$(awk '/^PF_AWK=/ { on = 1 } on { print } on && /^  }\047$/ { exit }' "$TICK")
[ -n "$awkp" ] || st_fail "A: no PF_AWK program in fleet-wait-reeval.sh"
for lit in '"/shell-snapshots/snapshot-"' '"fleet-mcp.py"' '"--remote-debugging-pipe"' '"playwright"' '"--type="'; do
  st_has "A: the pre-filter's awk keys on $lit" "$awkp" "index(\$0, $lit)"
done
body fleet_window_tool_busy | grep -q 'fleet-mcp\\\.py\$/' || st_fail "A: fleet_window_tool_busy no longer finds its server by the name fleet-mcp.py"
# …and the options behind each probe's "nothing here" answer are in the one scan
# (@claude_state_ts only narrows fleet_window_human's hold, so it is not carried).
fmt=$(grep -E "^(BASE|WIDE)_FMT=" "$TICK")
for o in '#{@claude_state}' '#{@claude_wait}' '#{@human_wait}' '#{pane_pid}' '#{@cc_agent}' '#{==:#{@loop}#{@handoff_manifest},}'; do
  st_has "A: the tick's scan carries $o" "$fmt" "$o"
done
st_has "A: the tick asks the adapter table which agents keep a native inventory" \
  "$(grep -c 'fleet_agent_get "$(fleet_agent_or_default "$1" 2>/dev/null)" bg_probe' "$TICK")" 1
st_ok "A: the probes read what the pre-filter was derived from; their patterns are its own"

# --- the fixture --------------------------------------------------------------------
st_need python3
st_real_tmux
WORK="$(mktemp -d "${TMPDIR:-/tmp}/fleetpf.XXXXXX")" || exit 2
SOCK="$WORK/s"
tf() { "$REAL_TMUX" -S "$SOCK" "$@"; }
MARK="fleetpf-$$"
cleanup() {
  local p
  tf kill-server 2>/dev/null
  pkill -f "snapshot-$MARK" 2>/dev/null; pkill -f "$MARK/ms-playwright" 2>/dev/null
  for p in $(pgrep -f "$WORK/fbin/fleet-mcp.py" 2>/dev/null); do kill "$p" 2>/dev/null; done
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
mkdir -p "$WORK/path" "$WORK/conf" "$WORK/proj" "$WORK/sessions" "$WORK/fbin"
st_tmux_socket "$WORK/path" "$SOCK" strip
PATH="$WORK/path:$PATH"; export PATH
export FLEET_PS_CACHE_DIR="$WORK/ps-cache"
export FLEET_CONF_DIR="$WORK/conf" FLEET_SKIP_GLOBAL_CONF=1
export CLAUDE_PROJECTS_DIR="$WORK/proj" FLEET_CC_SESSIONS_DIR="$WORK/sessions"
export FLEET_CLAUDE_COMM="fakeclaude-$MARK"
unset TMUX TMUX_PANE FLEET_MOD FLEET_WAIT_REEVAL FLEET_WAIT_REEVAL_PREFILTER FLEET_TOOL_WAIT FLEET_HUMAN_WAIT FLEET_HUMAN_WAIT_SECS
LOGF="$WORK/conf/logs/reconcile.log"

# A fleet MCP server as fleet_window_tool_busy finds it (python + …/fleet-mcp.py):
# `call` runs one call as its child, `idle` has none, `probe`'s child is --probe.
cat > "$WORK/fbin/fleet-mcp.py" <<'PY'
import signal, subprocess, sys, time
mode = sys.argv[1] if len(sys.argv) > 1 else 'idle'
child = None
def bye(*_):
    if child is not None and child.poll() is None: child.kill()
    sys.exit(0)
signal.signal(signal.SIGTERM, bye); signal.signal(signal.SIGHUP, bye)
if mode == '--probe': time.sleep(120); sys.exit(0)
if mode == 'call': child = subprocess.Popen(['sleep', '120'])
elif mode == 'probe': child = subprocess.Popen([sys.executable, __file__, '--probe'])
time.sleep(120)
bye()
PY
# The fake agent: bg = a Bash-tool shell as its child; tool <mode> = an MCP server;
# browser = the Chrome a Playwright MCP server opened.
FAKE="$WORK/$FLEET_CLAUDE_COMM.sh"
cat > "$FAKE" <<SH
#!/bin/bash
case "\${1:-}" in
  bg)      sh -c ': /shell-snapshots/snapshot-$MARK; sleep 120; :' & ;;
  tool)    python3 "$WORK/fbin/fleet-mcp.py" "\${2:-idle}" & ;;
  browser) python3 -c 'import time; time.sleep(120)' --remote-debugging-pipe --user-data-dir=/tmp/$MARK/ms-playwright-mcp/mcp-chrome & ;;
esac
sleep 120 &
wait
SH
chmod +x "$FAKE"

SESS=fleetpf
tf -f /dev/null new-session -d -s "$SESS" -n home -x 120 -y 30 "exec sleep 300" || st_fail "cannot start isolated tmux"
NISS=100
win() {   # <name> [fake-agent args…] → window id (an issue worker: fleet_worker_life.py asks)
  local nm="$1" w; shift
  if [ $# -gt 0 ]; then w=$(tf new-window -d -P -F '#{window_id}' -t "$SESS:" -n "$nm" "exec bash $FAKE $*")
  else w=$(tf new-window -d -P -F '#{window_id}' -t "$SESS:" -n "$nm" "exec sleep 300"); fi
  NISS=$((NISS + 1)); tf set-option -w -t "$w" @issue "$NISS"
  printf '%s' "$w"
}
Q1=$(win quiet);        Q2=$(win agent idle);       Q3=$(win mcpidle tool idle)
HO=$(win browseroff browser)
BG=$(win bg bg);        TL=$(win tool tool call);   PR=$(win probing tool probe)
LP=$(win loop);         HR=$(win report);           HB=$(win browser browser)
CW=$(win stale);        CX=$(win native);           WK=$(win working);   LR=$(win screenloop)
ALL="$Q1 $Q2 $Q3 $HO $BG $TL $PR $LP $HR $HB $CW $CX $WK $LR"
NOW=$(date +%s)
stamp() {   # the fixture's stamps, as a Stop left them
  local w
  for w in $ALL; do
    tf set-option -w -t "$w" @claude_state 'done' \; set-option -w -t "$w" @claude_state_ts "$NOW" \; \
       set-option -wu -t "$w" @claude_wait
  done
  tf set-option -w -t "$HO" @human_wait off
  tf set-option -w -t "$LP" @loop "kind=wakeup next=$((NOW + 900)) ttl=900"
  tf set-option -w -t "$HR" @human_wait "$NOW"
  tf set-option -w -t "$CW" @claude_state looping \; set-option -w -t "$CW" @claude_wait children
  tf set-option -w -t "$CX" @cc_agent codex
  tf set-option -w -t "$WK" @claude_state working
  tf set-option -w -t "$LR" @claude_state looping
}
stamp
for _ in $(seq 1 60); do
  [ "$(pgrep -f "snapshot-$MARK" | grep -c .)" -ge 1 ] && [ "$(pgrep -f "$MARK/ms-playwright" | grep -c .)" -ge 2 ] \
    && [ "$(pgrep -f "$WORK/fbin/fleet-mcp.py" | grep -c .)" -ge 4 ] && break
  sleep 0.1
done
census() { python3 "$BIN/fleet_ps.py" --publish >/dev/null || st_fail "fixture census unavailable"; }
tick() { census; bash "$TICK" "$@"; }
mark() { printf '%s\n' "$MARKS" | sed -n "s/^mark: $SESS:$1 //p"; }

# --- B. superset --------------------------------------------------------------------
MARKS=$(tick --marks -- "$SESS")
st_eq "B: --marks counts the idle windows and changes none" "changed=0 windows=12 fleets=1" "$(printf '%s\n' "$MARKS" | tail -1)"
census
# shellcheck source=/dev/null
. "$LIB"
set +e
want() {   # <win> <the real probes' answer> <the mark>
  local real
  real=$(fleet_window_wait "$SESS" "$1" 2>/dev/null) || real=''
  st_eq "B: fleet_window_wait on $2's window" "$3" "$real"
  [ -z "$real" ] || st_eq "B: a window the probes answer for ($real) is asked" ask "$(mark "$1")"
  st_eq "B: $2's mark" "$4" "$(mark "$1")"
}
want "$Q1" 'a plain idle window' '' quiet
want "$Q2" 'an idle agent' '' quiet
want "$Q3" 'an agent whose MCP server is between calls' '' quiet
want "$HO" 'a browser kept open after the report said off' '' quiet
want "$BG" 'a Bash-tool job' bg ask
want "$TL" 'a fleet tool call in flight' tool ask
want "$PR" 'a server probing a new version (over-asked: any child counts)' '' ask
want "$LP" 'a pending Loop' loop ask
want "$HR" 'a report for a person' human ask
want "$HB" 'a Playwright browser' human ask
want "$CW" 'a stale @claude_wait (it must be cleared)' '' ask
st_eq "B: a native-probe agent is always asked" ask "$(mark "$CX")"
st_eq "B: a working window is no candidate" '' "$(mark "$WK")"
st_eq "B: a reasonless looping is no candidate" '' "$(mark "$LR")"
st_eq "B: with the pre-filter off every idle window is asked" 12 \
  "$(FLEET_WAIT_REEVAL_PREFILTER=0 tick --marks -- "$SESS" | grep -c ' ask$')"
st_ok "B: every window the real probes answer for is asked; 4 quiet ones are not"

# --- C. the same tick, on and off ---------------------------------------------------
snap() { local w; for w in $ALL; do tf display-message -p -t "$w" '#{window_id} #{@claude_state}|#{@claude_wait}|#{@claude_state_ts}'; done; }
mkdir -p "${LOGF%/*}"; : > "$LOGF"
on=$(tick -- "$SESS"); s_on=$(snap); l_on=$(cut -c9- "$LOGF")
stamp; : > "$LOGF"
off=$(FLEET_WAIT_REEVAL_PREFILTER=0 tick -- "$SESS"); s_off=$(snap); l_off=$(cut -c9- "$LOGF")
st_eq "C: a tick prints the same with the pre-filter on and off" "$off" "$on"
st_eq "C: …and it is the six changes of the fixture" "changed=6 windows=12 fleets=1" "$(printf '%s\n' "$on" | tail -1)"
st_has "C: the stale reason clears" "$on" "reeval: $SESS:$CW looping (children) -> done"
st_has "C: the tool call holds" "$on" "reeval: $SESS:$TL done -> looping (tool)"
st_eq "C: every window ends with the same state, reason and timestamp" "$s_off" "$s_on"
st_eq "C: the same lines are logged" "$l_off" "$l_on"
st_eq "C: six lines were logged" 6 "$(printf '%s\n' "$l_on" | grep -c 'via=reeval')"
st_eq "C: the job's window is held" "$BG looping|bg|$NOW" "$(printf '%s\n' "$s_on" | grep "^$BG ")"
st_eq "C: a quiet window is exactly as it was" "$Q2 done||$NOW" "$(printf '%s\n' "$s_on" | grep "^$Q2 ")"
st_ok "C: pre-filter on == off — output, log and every window's stamps"

# --- D. fail open -------------------------------------------------------------------
stamp
: > "$WORK/notadir"
m=$(census; FLEET_PS_CACHE_DIR="$WORK/notadir" bash "$TICK" --marks -- "$SESS")
st_eq "D: no process table ⇒ no window is called quiet" 0 "$(printf '%s\n' "$m" | grep -c ' quiet$')"
st_eq "D: …and all twelve are asked" 12 "$(printf '%s\n' "$m" | grep -c ' ask$')"
# a tmux whose list-windows carries a row the scan cannot read
mkdir -p "$WORK/junk"
cat > "$WORK/junk/tmux" <<SH
#!/bin/sh
"$WORK/path/tmux" "\$@"; rc=\$?
case " \$* " in *" list-windows "*) echo 'not a row|done|' ;; esac
exit \$rc
SH
chmod +x "$WORK/junk/tmux"
m=$(census; PATH="$WORK/junk:$PATH" bash "$TICK" --marks -- "$SESS")
st_eq "D: an unreadable row ⇒ no window is called quiet" 0 "$(printf '%s\n' "$m" | grep -c ' quiet$')"
st_eq "D: …and the pass is the old read's, row for row" \
  "$(census; PATH="$WORK/junk:$PATH" FLEET_WAIT_REEVAL_PREFILTER=0 bash "$TICK" --marks -- "$SESS")" "$m"
# an awk that dies on the join
REAL_AWK=$(command -v awk)
mkdir -p "$WORK/noawk"
cat > "$WORK/noawk/awk" <<SH
#!/bin/sh
case "\$1" in *'cand['*) echo 'q 0'; exit 3 ;; esac
exec "$REAL_AWK" "\$@"
SH
chmod +x "$WORK/noawk/awk"
m=$(census; PATH="$WORK/noawk:$PATH" bash "$TICK" --marks -- "$SESS")
st_eq "D: a join that did not finish ⇒ no window is called quiet" 0 "$(printf '%s\n' "$m" | grep -c ' quiet$')"
st_ok "D: no process table, an unreadable row, a dead awk — every window is asked"

# --- E. the fork budget -------------------------------------------------------------
# The reason windows go: what is left is the cost of QUIET windows alone.
for w in $BG $TL $PR $LP $HR $HB $CW $CX $WK $LR; do tf kill-window -t "$w"; done
CNT="$WORK/cnt"; st_exec_counter "$CNT"
execs() {   # [VAR=value] → how many commands one whole tick ran (see st_exec_counter:
            # an exec through PATH — a $(…) subshell of builtins forks unseen)
  census; : > "$WORK/cnt.log"
  env ${1:+"$1"} CNT_LOG="$WORK/cnt.log" CNT_DIR="$CNT" PATH="$CNT:$PATH" bash "$TICK" --quiet -- "$SESS" > "$WORK/counted" 2>/dev/null \
    || st_fail "E: the counted tick exited $?"
  grep -c . "$WORK/cnt.log"
}
small=$(execs)
st_eq "E: the counted tick saw the four quiet windows" "changed=0 windows=4 fleets=1" "$(cat "$WORK/counted")"
small_off=$(execs FLEET_WAIT_REEVAL_PREFILTER=0)
i=0; mk=()
while [ "$i" -lt 50 ]; do
  mk+=(new-window -d -t "$SESS:" -n "q$i" 'exec sleep 300' ';')
  i=$((i + 1))
  [ $((i % 10)) = 0 ] && { tf ${mk[@]+"${mk[@]}"} display-message -p ok >/dev/null || st_fail "E: fixture"; mk=(); }
done
for w in $(tf list-windows -t "$SESS" -F '#{window_id} #{window_name}' | awk '$2 ~ /^q[0-9]+$/ { print $1 }'); do
  mk+=(set-option -w -t "$w" @claude_state 'done' ';')
done
tf ${mk[@]+"${mk[@]}"} display-message -p ok >/dev/null || st_fail "E: fixture stamps"
big=$(execs)
st_eq "E: the big tick saw every quiet window" "changed=0 windows=54 fleets=1" "$(cat "$WORK/counted")"
[ "$big" -le $((small + 2)) ] || st_fail "E: 50 more quiet windows cost $((big - small)) more commands ($small → $big): a process per quiet window is back" \
  "$(sort "$WORK/cnt.log" | uniq -c | sort -rn | head -8)"
[ "$big" -le 12 ] || st_fail "E: fork budget — a tick over 54 quiet windows ran $big commands, want ≤ 12" \
  "$(sort "$WORK/cnt.log" | uniq -c | sort -rn | head -8)"
[ "$small_off" -ge $((small + 4 * 8)) ] || st_fail "E: the counter no longer sees the probes ($small_off commands with the pre-filter off at 4 windows, $small on)"
# PF_BUDGET_BEFORE=1 (by hand, ~12 s): the same 54 windows with the pre-filter off.
[ -z "${PF_BUDGET_BEFORE:-}" ] || printf 'note E: pre-filter off at 54 quiet windows: %s commands\n' "$(execs FLEET_WAIT_REEVAL_PREFILTER=0)"
st_ok "E: fork budget — $big commands at 54 quiet windows ($small at 4; pre-filter off: $small_off at 4, $(( (small_off - small) / 4 )) a window)"

printf 'fleet-wait-reeval-prefilter-selftest: all green\n'
