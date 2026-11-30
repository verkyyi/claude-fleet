#!/bin/bash
# fleet-wait-reeval-blind-selftest.sh — a process snapshot nobody can read changes
# no window (bin/fleet-wait-reeval.sh, fleet_window_wait / fleet_window_reeval in
# bin/fleet-lib.sh, bin/fleet-wait-reeval-batch.py, bin/fleet_ps.py).
#
# bg / tool / human are read off the machine's shared snapshot (fleet_ps), which is
# unreadable for a moment of every refresh. The re-ask used to take that moment as
# an answer — «a tool call is running», «no job» — so an idle window whose turn in
# the pass fell into it went done -> looping (tool), and back a minute later.
# On an ISOLATED tmux socket, its own FLEET_CONF_DIR and its own snapshot directory:
#   A. the fixture — the two ways the snapshot is made unreadable really are
#   B. blind for the whole pass — nothing is written, nothing logged, on all three
#      roads (FLEET_WAIT_REEVAL_BATCH 0 · 1 · report): a done window stays done, a
#      held `tool` and a held `bg` (its job really running) stay as they are
#   C. the edge and the judges are as before — a Stop under a blind snapshot still
#      reads `tool`, fleet_window_tool_busy still answers busy
#   D. blind for a moment (the refresh) — the pass waits it out and reads the truth
#      in that same pass: no flap on an idle window, and a call really in flight is
#      `looping (tool)` at once (the latency bound: one pass)
#   E. readable again — a held `tool` with no call clears in one pass, logged once
#   F. cost — a pass over a readable snapshot starts no more processes than before
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
REAL_TMUX="$(command -v tmux 2>/dev/null)"
st_need python3
[ -n "$REAL_TMUX" ] || { printf 'fleet-wait-reeval-blind-selftest: tmux absent — SKIP\n'; exit 0; }
st_tally count

WORK="$(mktemp -d "${TMPDIR:-/tmp}/fleetblind.XXXXXX")" || exit 2
SOCK="$WORK/s"
tf() { "$REAL_TMUX" -S "$SOCK" "$@"; }
trap 'tf kill-server 2>/dev/null; pkill -f "snapshot-fleetblind-$$" 2>/dev/null; pkill -f "$WORK/fleet-mcp.py" 2>/dev/null; rm -rf "$WORK"' EXIT
trap 'exit 130' INT TERM HUP
mkdir -p "$WORK/path" "$WORK/conf" "$WORK/proj" "$WORK/sessions" "$WORK/root/bin"
st_tmux_socket "$WORK/path" "$SOCK" strip
PATH="$WORK/path:$PATH"; export PATH
export FLEET_PS_CACHE_DIR="$WORK/ps-cache"
export FLEET_CONF_DIR="$WORK/conf" FLEET_SKIP_GLOBAL_CONF=1
export CLAUDE_PROJECTS_DIR="$WORK/proj" FLEET_CC_SESSIONS_DIR="$WORK/sessions"
export FLEET_CLAUDE_COMM="fakeclaude-fleetblind-$$"
unset TMUX TMUX_PANE FLEET_MOD FLEET_WAIT_REEVAL FLEET_WAIT_REEVAL_BATCH FLEET_PS_COMMAND
for f in "$BIN"/* "$BIN"/.[!.]*; do [ -e "$f" ] && ln -s "$f" "$WORK/root/bin/${f##*/}"; done
RB="$WORK/root/bin"
LOGF="$WORK/conf/logs/reconcile.log"
HELD="$WORK/conf/logs/held-report.log"
mkdir -p "$WORK/conf/logs"; : > "$LOGF"

# An agent with a Bash-tool job under it (fleet-wait-reeval-selftest.sh C's).
FAKE="$WORK/$FLEET_CLAUDE_COMM.sh"
cat > "$FAKE" <<SH
#!/bin/bash
sh -c ': /shell-snapshots/snapshot-fleetblind-$$; sleep 120; :' &
sleep 120 &
wait
SH
chmod +x "$FAKE"
# The fleet's MCP server with one call in flight (a live child).
cat > "$WORK/fleet-mcp.py" <<'PY'
import subprocess, sys
child = subprocess.Popen(['sleep', '120'])
open(sys.argv[1], 'w').write(str(child.pid))
child.wait()
PY
# A `ps` that cannot answer: every refresh of the snapshot fails.
printf '#!/bin/sh\nexit 1\n' > "$WORK/noproc"; chmod +x "$WORK/noproc"

SESS=fleetblind
tf -f /dev/null new-session -d -s "$SESS" -n keeper "exec sleep 300" || st_fail "cannot start isolated tmux"
win() {   # <name> <state> [wait] [command] <@issue> → window id
  local w
  w=$(tf new-window -d -P -F '#{window_id}' -t "$SESS" -n "$1" "${4:-exec sleep 300}")
  tf set-window-option -t "$w" @claude_state "$2"
  tf set-window-option -t "$w" @issue "$5"
  [ -z "${3:-}" ] || tf set-window-option -t "$w" @claude_wait "$3"
  tf set-window-option -t "$w" @human_wait off      # the browser look is not this test's
  tf set-window-option -t "$w" @claude_state_ts 4242
  printf '%s' "$w"
}
opt() { tf display-message -p -t "$1" "#{$2}"; }
sw()  { printf '%s %s' "$(opt "$1" @claude_state)" "$(opt "$1" @claude_wait)"; }
opts() { for _w in "$@"; do tf show-options -w -t "$_w"; done; }
publish() { python3 "$BIN/fleet_ps.py" --publish >/dev/null || st_fail "fixture census unavailable"; }
# blind_for <secs> — the snapshot as a refresh leaves it mid-write: no rows, and
# <secs> to go before a reader may refresh it itself (its 5 s, minus what is left).
blind_for() {
  python3 - "$FLEET_PS_CACHE_DIR" "$1" <<'PY'
import json, os, sys, time
d, left = sys.argv[1], float(sys.argv[2])
tmp = os.path.join(d, '.blind')
with open(tmp, 'w') as f:
    json.dump({'v': 1, 'at': time.time() - (5 - left)}, f)
os.chmod(tmp, 0o644)
os.replace(tmp, os.path.join(d, '%d.json' % os.geteuid()))
PY
}
pass_() { bash "$RB/fleet-wait-reeval.sh" "$@"; }

DONE=$(win idle 'done' '' '' 201)
TOOL=$(win held looping tool '' 202)
BGW=$(win job looping bg "exec bash $FAKE" 203)
for _ in $(seq 1 50); do pgrep -f "snapshot-fleetblind-$$" >/dev/null 2>&1 && break; sleep 0.1; done
publish

# --- A. the fixture ---------------------------------------------------------------
blind_for 4
python3 "$BIN/fleet_ps.py" pid= >/dev/null 2>&1 && st_fail "A: a snapshot mid-refresh must be unreadable"
FLEET_PS_COMMAND="$WORK/noproc" python3 "$BIN/fleet_ps.py" pid= --fresh >/dev/null 2>&1 \
  && st_fail "A: a ps that fails must leave the snapshot unreadable"
CHECKS=$((CHECKS + 2))

# --- B. blind for the whole pass: nothing moves, on every road --------------------
before=$(opts "$DONE" "$TOOL" "$BGW")
for mode in 0 1 report; do
  blind_for 5
  out=$(FLEET_PS_COMMAND="$WORK/noproc" _FLEET_PS_SETTLE_TRIES=2 FLEET_WAIT_REEVAL_BATCH=$mode pass_ -- "$SESS")
  st_eq "B[$mode]: an idle window is not read as waiting on a tool call" 'done ' "$(sw "$DONE")"
  st_eq "B[$mode]: a held tool reason stays" 'looping tool' "$(sw "$TOOL")"
  st_eq "B[$mode]: a held job (really running) is neither dropped nor renamed" 'looping bg' "$(sw "$BGW")"
  st_eq "B[$mode]: the pass says nothing changed" "changed=0 windows=3 fleets=1" "$out"
  st_eq "B[$mode]: every window option is byte for byte the same" "$before" "$(opts "$DONE" "$TOOL" "$BGW")"
  st_eq "B[$mode]: no via=reeval line" '' "$(cat "$LOGF")"
done
st_eq "B: report mode found the two roads agreeing" '' "$(cat "$HELD" 2>/dev/null)"

# --- C. the edge and the judges are as before -------------------------------------
blind_for 5
got=$(FLEET_PS_COMMAND="$WORK/noproc" _FLEET_PS_SETTLE_TRIES=2 bash -c \
  '. "$1/fleet-lib.sh" >/dev/null 2>&1; TMUX=; fleet_window_wait "$2" "$3"; echo "rc=$?"
   fleet_window_tool_busy "$2" "$3"; echo "busy=$?"' x "$RB" "$SESS" "$DONE" | tr '\n' ' ')
st_eq "C: a Stop (no reason held yet) and a judge still read an unreadable snapshot as a call" \
  'tool rc=0 busy=0 ' "$got"
st_eq "C: …and wrote nothing" "$before" "$(opts "$DONE" "$TOOL" "$BGW")"

# --- D. blind for a moment: the same pass reads the truth -------------------------
CALL=$(win call 'done' '' "python3 '$WORK/fleet-mcp.py' '$WORK/call.pid' & exec sleep 300" 204)
for _ in $(seq 1 50); do [ -s "$WORK/call.pid" ] && break; sleep 0.1; done
[ -s "$WORK/call.pid" ] || st_fail "D: the fake server never started its call"
tf set-window-option -t "$TOOL" @claude_state working      # leg E's; not re-asked here
before=$(opts "$DONE")     # (the job's window gets the job look's own @bg_stale stamp)
for mode in 0 1 report; do
  tf set-window-option -t "$CALL" @claude_state 'done' \; set-option -wu -t "$CALL" @claude_wait
  : > "$LOGF"
  blind_for 1.5
  out=$(FLEET_WAIT_REEVAL_BATCH=$mode pass_ --quiet -- "$SESS")
  st_eq "D[$mode]: an idle window does not flap across a refresh" 'done ' "$(sw "$DONE")"
  st_eq "D[$mode]: a running job keeps its reason through it" 'looping bg' "$(sw "$BGW")"
  st_eq "D[$mode]: a call in flight is seen in this pass" 'looping tool' "$(sw "$CALL")"
  st_eq "D[$mode]: only the call's window changed" "changed=1 windows=3 fleets=1" "$out"
  st_eq "D[$mode]: one line, the call's" "1 $SESS:$CALL" \
    "$(grep -c 'via=reeval' "$LOGF") $(awk '/done -> looping \(tool\) via=reeval/ { print $2 }' "$LOGF")"
  st_eq "D[$mode]: the idle window's options are byte for byte the same" "$before" "$(opts "$DONE")"
done
st_eq "D: report mode found the two roads agreeing" '' "$(cat "$HELD" 2>/dev/null)"
tf kill-window -t "$CALL"; pkill -f "$WORK/fleet-mcp.py" 2>/dev/null
tf set-window-option -t "$TOOL" @claude_state looping

# --- E. readable again: a stale reason clears in one pass -------------------------
: > "$LOGF"; publish
out=$(pass_ --quiet -- "$SESS")
st_eq "E: a held tool with no call clears" 'done ' "$(sw "$TOOL")"
st_eq "E: nothing else moved" "done |looping bg" "$(sw "$DONE")|$(sw "$BGW")"
st_eq "E: logged once" "1" "$(grep -c "$SESS:$TOOL *looping (tool) -> done via=reeval" "$LOGF")"
publish
st_eq "E: a second pass changes nothing" "changed=0 windows=3 fleets=1" "$(pass_ -- "$SESS")"

# --- F. cost: a readable pass starts no more processes than it did ----------------
# One asked window that changes nothing (a lapsed @human_wait is asked every tick),
# the fixture's own publish included: 50 processes before the settled read and 50
# with it (macOS, the least of 12 runs, three times over) — the waiting and the
# second read only ever happen after a failed one. 54 leaves room for another
# platform's ps / python; a retry on the readable road is 2 a probe and more.
tf kill-window -t "$BGW"; pkill -f "snapshot-fleetblind-$$" 2>/dev/null
tf set-window-option -t "$TOOL" @human_wait 1000
cost() { publish; bash "$RB/fleet-wait-reeval.sh" --quiet -- "$SESS"; }
BUDGET=54
st_proc_budget "$BUDGET" 5 cost; rc=$?
case "$rc" in
  0) st_eq "F: within the budget" ok ok; printf 'note F: %s processes a readable pass (budget %s)\n' "$ST_PROCS" "$BUDGET" ;;
  1) st_fail "F: a readable pass starts $ST_PROCS processes, budget $BUDGET" ;;
  *) printf 'note F: cannot tell on this host (least reading %s, budget %s) — nothing asserted\n' "${ST_PROCS:-none}" "$BUDGET" ;;
esac

printf 'fleet-wait-reeval-blind-selftest: OK (%d checks)\n' "$CHECKS"
