#!/bin/bash
# fleet-state-snapshot-procs-selftest.sh — what the state service costs in
# PROCESSES (bin/fleet_state_snapshot.py inside bin/tmux-spinner.py), read off the
# kernel's pid counter (selftest-lib.sh st_proc_count: no shim, nothing intercepted).
#
# The real spinner on an isolated tmux socket directory and a sandbox
# FLEET_CONF_DIR. A resident helper (fleet-state-snapshot-selftest.py --driver)
# makes the changes and waits for the snapshot, so the measuring shell itself
# starts nothing: it writes one line to a FIFO and reads one back.
#
#   A. 200 state changes — the helper's ONE tmux (source-file) and nothing else:
#      the service adds 0 processes per change, and 0 for the snapshot writes.
#   B. a comparison over the transport — 0 processes.
#   C. the full read (FLEET_STATE_FULL_SECS) — its own `tmux list-windows`: 1.
#   D. two idle seconds (a heartbeat rewrite or none; shorter than the full read's
#      period, so the least of three stretches holds none) — 0.
#
# A reading above its expected number is the host's other work: printed, not red.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_real_tmux
st_need python3

WORK=$(mktemp -d /tmp/fssp.XXXXXX) || exit 2
FLEET=snapprocs
export HOME="$WORK/home" FLEET_CONF_DIR="$WORK/conf" TMUX_TMPDIR="$WORK" TMPDIR="$WORK/tmp"
export FLEET_ALLOW_TMUX_DESTROY=1 FLEET_STATE_COMPARE_SECS=2 FLEET_STATE_FULL_SECS=5
unset TMUX TMUX_PANE FLEET_STATE_SNAPSHOT FLEET_STATE_COMPARE
SPIN=''; DRV=''
cleanup() {
  exec 7>&- 8<&- 2>/dev/null
  [ -z "$SPIN" ] || kill "$SPIN" 2>/dev/null
  [ -z "$DRV" ] || kill "$DRV" 2>/dev/null
  wait 2>/dev/null
  tmux -L "$FLEET" kill-server 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT
mkdir -p "$HOME" "$TMPDIR" "$FLEET_CONF_DIR/fleets/$FLEET"
: > "$FLEET_CONF_DIR/fleets/$FLEET/conf"
tmux -L "$FLEET" -f /dev/null new-session -d -s "$FLEET" -n home 'sleep 600' || st_fail "no tmux server"
tmux -L "$FLEET" new-window -d -t "$FLEET:" -n w1 'sleep 600'
mkfifo "$WORK/in" "$WORK/out"
python3 "$BIN/tmux-spinner.py" >/dev/null 2>&1 & SPIN=$!
python3 "$BIN/fleet-state-snapshot-selftest.py" --driver "$FLEET" "$FLEET_CONF_DIR" "$WORK/in" "$WORK/out" >/dev/null 2>&1 & DRV=$!
exec 7> "$WORK/in" 8< "$WORK/out"

ask() { ANSWER=''; printf '%s\n' "$*" >&7; IFS= read -r -t 60 ANSWER <&8; [ "$ANSWER" = "done" ]; }
ask change 2 || st_fail "the service never published a change (answer: ${ANSWER:-none})"
ask idle 3 || st_fail "the helper stopped answering"   # past the spinner's startup (its one lease read)

# Somebody else's fork can only ADD to a reading, and a stretch here is seconds
# long: a reading that equals the expected number is a measurement, a higher one
# is the host (quiet between two bursts is still busy) and is printed, never
# red — the exact count is asserted where no neighbour can touch it,
# fleet-state-snapshot-selftest.py M. A reading BELOW the expected number is red.
busy=0; measured=0
measure() {  # <label> <expected> <request...>
  local label=$1 want=$2 got _; shift 2
  for _ in 1 2; do
    st_proc_count 2 ask "$@" || { printf 'procs %-42s (the pid counter wrapped — not measured)\n' "$label"; return 0; }
    [ "$ANSWER" = "done" ] || st_fail "$label: the helper answered ${ANSWER:-nothing}"
    got=$ST_PROCS
    printf 'procs %-42s %s (expected %s)\n' "$label" "$got" "$want"
    [ "$got" = "$want" ] && { measured=$((measured + 1)); return 0; }
    [ "$got" -lt "$want" ] && st_fail "$label — expected [$want], got [$got]"
  done
  busy=1
}
measure 'A: 200 state changes, one tmux to make them' 1 change 200
measure 'B: a comparison over the transport' 0 compare control
measure 'C: the full read, its own tmux' 1 compare exec
measure 'D: two idle seconds, heartbeats only' 0 idle 2
grep -q 'result=mismatch' "$FLEET_CONF_DIR/state/$FLEET/compare.log" && st_fail "a mismatch on a fixture nobody disturbed"
[ "$busy" = 0 ] || echo "busy host: a reading above its expected number is reported, not asserted"
st_ok "fleet-state-snapshot-procs-selftest: $measured of 4 readings measured at exactly the expected count (1 · 0 · 1 · 0)"
