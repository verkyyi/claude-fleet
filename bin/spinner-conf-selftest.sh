#!/bin/bash
# spinner-conf-selftest.sh — a login's settings reach the resident spinner
# (bin/tmux-spinner.sh → bin/tmux-spinner.py, and what it hosts and starts:
# bin/fleet_state_snapshot.py, bin/fleet-render-watch.py, bin/fleet_pending_tool.py,
# bin/fleet_park_wake.py, bin/fleet_session_gate.py) on a managed machine too.
#
# A managed login's ~/.claude/fleet is a link to the root-owned runtime: there is
# no fleet.conf beside bin/, the login cannot write one, and its own settings are
# $FLEET_CONF_DIR/fleet.conf. The spinner's entry read the install's file only,
# and everything it execs is Python reading the environment: every switch hosted
# in the spinner (FLEET_STATE_SNAPSHOT, FLEET_PARK_HELD_SECS, …) was unreachable.
#
# Every leg runs in a sandbox: a faked runtime (bin/ of links in a READ-ONLY
# directory, no fleet.conf), a faked login home whose ~/.claude/fleet links to
# it, its own FLEET_CONF_DIR, and — for the legs with a real spinner — a tmux
# socket directory of its own. Nothing outside $WORK is read or written.
#
#   A  managed: the login's fleet.conf reaches the entry's environment — the
#      named keys, and ONLY those (a FLEET_AGENT / FLEET_HOST in the same file
#      is exported to nothing); fleet.settings is read too, fleet.conf wins
#   B  unmanaged: the install's fleet.conf alone exports what it always did,
#      every assignment; with a login file beside it the login's value wins
#   C  a conf that is not shell to its end (a syntax error, an `exit`, an unset
#      name under -u) is left out with one line and the loop still starts; the
#      other files still load
#   D  the real spinner on a real tmux server, managed layout: with
#      FLEET_STATE_SNAPSHOT=0 in the login's fleet.conf no snapshot is written;
#      the line taken out and the spinner started again, one is — a changed
#      setting takes effect at the next start
#   E  the real spinner with a broken login conf: it starts, stamps its
#      heartbeat and attaches
#   F  census: a FLEET_* name the spinner's Python reads is exported by the
#      entry or listed here as a seam / path / handoff — a new knob cannot be
#      added out of a login's reach
#   G  what the entry costs at start: its `ulimit` capture and one rehearsal a
#      conf file, held as a budget (st_proc_budget)
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_need python3

WORK=$(mktemp -d /tmp/spconf.XXXXXX) || exit 2
WORK="$(cd "$WORK" && pwd -P)"
FLEET=spconf
SPIN=''
REAL_TMUX="$(command -v tmux 2>/dev/null || true)"
cleanup() {
  [ -z "$SPIN" ] || kill "$SPIN" 2>/dev/null
  wait 2>/dev/null
  [ -z "$REAL_TMUX" ] || TMUX_TMPDIR="$WORK/tmux" "$REAL_TMUX" -L "$FLEET" kill-server 2>/dev/null
  chmod -R u+w "$WORK" 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT
unset TMUX TMUX_PANE
for v in $(env | sed -n 's/^\(FLEET_[A-Za-z0-9_]*\)=.*/\1/p; s/^\(SPIN_[A-Za-z0-9_]*\)=.*/\1/p; s/^\(STUCK_[A-Za-z0-9_]*\)=.*/\1/p'); do unset "$v"; done
export FLEET_ALLOW_TMUX_DESTROY=1

# ---- the layouts ----------------------------------------------------------------
# layout <name> → $WORK/<name>/{root/current/bin (links, read-only), home, conf}
layout() {
  local d="$WORK/$1" f
  mkdir -p "$d/root/current/bin" "$d/home/.claude" "$d/conf" "$d/shim" "$d/tmp"
  for f in "$BIN"/*; do [ -f "$f" ] && ln -s "$f" "$d/root/current/bin/${f##*/}"; done
  # nothing in a sandbox asks the hub or sweeps anything
  rm -f "$d/root/current/bin/fleet-client-where.sh" "$d/root/current/bin/fleet-daemon-watch.sh"
  printf '#!/bin/sh\nprintf '\''{"state":"none"}\\n'\''\n' > "$d/root/current/bin/fleet-client-where.sh"
  ln -s "$d/root/current" "$d/home/.claude/fleet"
  # a stand-in for python3: what the entry would have exec'd, and with what
  printf '#!/bin/sh\nenv > "$SPCONF_OUT.env"\nprintf '\''%%s\\n'\'' "$@" > "$SPCONF_OUT.argv"\n' > "$d/shim/python3"
  chmod +x "$d/shim/python3"
}
seal() { chmod a-w "$WORK/$1/root/current/bin" "$WORK/$1/root/current" "$WORK/$1/root"; }   # root's, as a login sees it

# entry <layout> <shell> [VAR=value…] → runs the entry with the stand-in python3;
# $OUT.env / $OUT.argv / $OUT.err hold what it did, ENTRY_RC its exit
entry() {
  local d="$WORK/$1" sh=$2; shift 2
  OUT="$d/out"; rm -f "$OUT.env" "$OUT.argv" "$OUT.err"
  env -i PATH="$d/shim:/usr/bin:/bin" HOME="$d/home" FLEET_CONF_DIR="$d/conf" FLEET_NODE_ACCOUNT=alice \
      TMPDIR="$d/tmp" SPCONF_OUT="$OUT" "$@" "$sh" "$d/home/.claude/fleet/bin/tmux-spinner.sh" 2> "$OUT.err"
  ENTRY_RC=$?
}
names() { sed -n 's/^\(FLEET_[A-Za-z0-9_]*\)=.*/\1/p; s/^\(STUCK_[A-Za-z0-9_]*\)=.*/\1/p' "$OUT.env" 2>/dev/null | sort | tr '\n' ' '; }
value() { sed -n "s/^$1=//p" "$OUT.env" 2>/dev/null; }

SHELLS="/bin/sh"
[ -x /bin/dash ] && SHELLS="$SHELLS /bin/dash"
[ -x /bin/bash ] && SHELLS="$SHELLS /bin/bash"

# ---- A: managed ------------------------------------------------------------------
layout managed
cat > "$WORK/managed/conf/fleet.conf" <<'EOF'
# ---- [common] ----
FLEET_HOST=1
if [ "${FLEET_SHELL:-0}" != 1 ]; then
FLEET_AGENT=codex
FLEET_MACHINE_TASKS=off
FLEET_TASK_AUTHORITY=hub
FLEET_STATE_SNAPSHOT=0
FLEET_STATE_COMPARE_SECS=17
FLEET_PARK_HELD_SECS=7
FLEET_GATE_LOCATE_NATIVE=0
FLEET_STUCK_WORKING_SECS=300
fi  # ---- [node] end ----
EOF
printf 'FLEET_PARK_HELD_SECS=99\nFLEET_STATE_FULL_SECS=41\n' > "$WORK/managed/conf/fleet.settings"
seal managed
[ ! -e "$WORK/managed/home/.claude/fleet/fleet.conf" ] || st_fail "A: the faked runtime has a fleet.conf"
for sh in $SHELLS; do
  ST_LEG="A managed ($sh)"
  entry managed "$sh"
  [ -s "$OUT.env" ] || st_fail "the entry never reached the loop (rc $ENTRY_RC): $(cat "$OUT.err")"
  st_eq "the switch the login wrote" 0 "$(value FLEET_STATE_SNAPSHOT)"
  st_eq "a knob of the state service" 17 "$(value FLEET_STATE_COMPARE_SECS)"
  st_eq "fleet.conf wins over fleet.settings" 7 "$(value FLEET_PARK_HELD_SECS)"
  st_eq "fleet.settings is read" 41 "$(value FLEET_STATE_FULL_SECS)"
  st_eq "the timer sweep's switch" 0 "$(value FLEET_GATE_LOCATE_NATIVE)"
  st_eq "the stuck threshold the loop reads" 300 "$(value STUCK_SECS)"
  # the daemon's own two names, the named keys the files set, the two derived — nothing else
  st_eq "exactly these names reach the loop" \
    "FLEET_CONF_DIR FLEET_GATE_LOCATE_NATIVE FLEET_NODE_ACCOUNT FLEET_PARK_HELD_SECS FLEET_STATE_COMPARE_SECS FLEET_STATE_FULL_SECS FLEET_STATE_SNAPSHOT FLEET_STUCK_WORKING_SECS STUCK_CHECK_SECS STUCK_SECS " \
    "$(names)"
  st_eq "the loop is exec'd as before" "$WORK/managed/home/.claude/fleet/bin/tmux-spinner.py" "$(cat "$OUT.argv")"
  st_eq "nothing said on a healthy conf" "" "$(grep -v '^tmux-spinner: nofile=' "$OUT.err")"
done
st_ok "A: a managed login's fleet.conf / fleet.settings reach the loop — the named keys only (FLEET_AGENT, FLEET_HOST, FLEET_MACHINE_TASKS, FLEET_TASK_AUTHORITY exported to nothing)"

# ---- B: unmanaged ------------------------------------------------------------------
layout plain
printf 'FLEET_AGENT=claude\nFLEET_STUCK_WORKING_SECS=90\nFLEET_STATE_SNAPSHOT=0\nSPIN_HB_SECS=9\n' > "$WORK/plain/root/current/fleet.conf"
for sh in $SHELLS; do
  ST_LEG="B unmanaged ($sh)"
  entry plain "$sh"
  st_eq "the install's fleet.conf alone: every assignment exported, as before" \
    "FLEET_AGENT FLEET_CONF_DIR FLEET_NODE_ACCOUNT FLEET_STATE_SNAPSHOT FLEET_STUCK_WORKING_SECS STUCK_CHECK_SECS STUCK_SECS " "$(names)"
  st_eq "its values" "claude 90 0 9 90 10" \
    "$(value FLEET_AGENT) $(value FLEET_STUCK_WORKING_SECS) $(value FLEET_STATE_SNAPSHOT) $(value SPIN_HB_SECS) $(value STUCK_SECS) $(value STUCK_CHECK_SECS)"
  st_eq "nothing said" "" "$(grep -v '^tmux-spinner: nofile=' "$OUT.err")"
done
printf 'FLEET_STUCK_WORKING_SECS=45\nFLEET_HOST=1\n' > "$WORK/plain/conf/fleet.conf"
ST_LEG="B unmanaged, both files"
entry plain /bin/sh
st_eq "the login's value wins, as in every daemon" "45 45" "$(value FLEET_STUCK_WORKING_SECS) $(value STUCK_SECS)"
st_eq "the login's other keys are exported to nothing" "" "$(value FLEET_HOST)"
st_eq "the environment's value loses to a conf's, as before" 45 "$(entry plain /bin/sh FLEET_STUCK_WORKING_SECS=5; value FLEET_STUCK_WORKING_SECS)"
rm -f "$WORK/plain/conf/fleet.conf"
st_ok "B: an unmanaged install loads as it did; a login file beside the install's wins"

# ---- C: a conf that is not shell to its end --------------------------------------------
layout broken
printf 'FLEET_STATE_FULL_SECS=41\n' > "$WORK/broken/conf/fleet.settings"
n=0
for bad in 'FLEET_STATE_SNAPSHOT=0
if [ 1 = 1 ; then (' 'FLEET_STATE_SNAPSHOT=0
exit 0' 'FLEET_STATE_SNAPSHOT=0
exit 3' 'FLEET_STATE_SNAPSHOT=0
FLEET_X=$SPCONF_NEVER_SET' 'FLEET_STATE_SNAPSHOT="0'; do
  n=$((n + 1))
  printf '%s\n' "$bad" > "$WORK/broken/conf/fleet.conf"
  for sh in $SHELLS; do
    ST_LEG="C broken conf $n ($sh)"
    entry broken "$sh"
    [ -s "$OUT.env" ] || st_fail "a broken login conf stopped the spinner from starting (rc $ENTRY_RC): $(cat "$OUT.err")"
    st_eq "the loop is exec'd" "$WORK/broken/home/.claude/fleet/bin/tmux-spinner.py" "$(cat "$OUT.argv")"
    st_eq "nothing of the broken file is kept" "" "$(value FLEET_STATE_SNAPSHOT)"
    st_eq "the other file still loads" 41 "$(value FLEET_STATE_FULL_SECS)"
    st_has "one line names the file" "$(cat "$OUT.err")" "tmux-spinner: $WORK/broken/conf/fleet.conf does not read to its end as shell"
  done
done
# the install's own file, broken: before, the entry died there (KeepAlive started it again, for ever)
rm -f "$WORK/broken/conf/fleet.conf"
printf 'FLEET_AGENT=claude\nif then (\n' > "$WORK/broken/root/current/fleet.conf"
for sh in $SHELLS; do
  ST_LEG="C broken install conf ($sh)"
  entry broken "$sh"
  [ -s "$OUT.env" ] || st_fail "a broken install conf stopped the spinner from starting (rc $ENTRY_RC): $(cat "$OUT.err")"
  st_eq "the login's file still loads" 41 "$(value FLEET_STATE_FULL_SECS)"
done
st_ok "C: $n broken confs × ${SHELLS}: left out with one line each, the loop starts, the other files load"

# ---- F: census ---------------------------------------------------------------------
ST_LEG="F census"
census=$(python3 - "$BIN" <<'PY'
import re, sys
from pathlib import Path
BIN = Path(sys.argv[1])
entry = (BIN / 'tmux-spinner.sh').read_text()
exported = set(re.findall(r'\bFLEET_[A-Z0-9_]+', entry[entry.index('\nexport FLEET_'):entry.index('# fleet-handoff-invariant.sh')]))
# not settings: a name here is never written in a conf
other = {
    # where things are (path) / what the daemon hands over (handoff)
    'FLEET_CONF_DIR', 'FLEET_LIVE_ROOT', 'FLEET_GATE_DIR', 'FLEET_CC_SESSIONS_DIR', 'FLEET_CC_PROJECTS_DIR',
    'FLEET_ALLOW_SENDKEYS', 'FLEET_DELIVER_NOTE', 'FLEET_NODE_ACCOUNT',
    # test seams
    'FLEET_CLAUDE_COMM', 'FLEET_WAKE_NATIVE_HOME', 'FLEET_GATE_NOW', 'FLEET_GATE_TMUX', 'FLEET_GATE_CODEX',
    'FLEET_GATE_ALERTS', 'FLEET_GATE_ACCEPT_CMD', 'FLEET_GATE_BG_CMD', 'FLEET_GATE_DIALOG_CMD', 'FLEET_GATE_EXIT_CMD',
    'FLEET_GATE_PARK_PROBE_CMD', 'FLEET_GATE_PERMISSION_CMD', 'FLEET_GATE_WIN_CMD',
}
found = {}
for name in ('tmux-spinner.py', 'fleet-render-watch.py', 'fleet_state_snapshot.py', 'fleet_pending_tool.py',
             'fleet_park_wake.py', 'fleet_session_gate.py'):
    for key in re.findall(r'\bFLEET_[A-Z0-9_]+', (BIN / name).read_text()):
        found.setdefault(key, name)
missing = sorted('%s (%s)' % (k, v) for k, v in found.items() if k not in exported | other)
unread = sorted(exported - set(found) - {'FLEET_STUCK_WORKING_SECS'})   # the entry turns that one into STUCK_SECS
print('missing=' + ' '.join(missing))
print('unread=' + ' '.join(unread))
print('both=' + ' '.join(sorted(exported & other)))
PY
) || st_fail "the census did not run"
st_eq "a FLEET_* name the spinner's Python reads that the entry does not export (bin/tmux-spinner.sh) and this test does not list as a seam: a managed login could not set it" \
  "missing=" "$(printf '%s\n' "$census" | sed -n 1p)"
st_eq "a name the entry exports that nothing of the spinner reads any more" "unread=" "$(printf '%s\n' "$census" | sed -n 2p)"
st_eq "a name both exported and listed as a seam" "both=" "$(printf '%s\n' "$census" | sed -n 3p)"
st_ok "F: every FLEET_* name the spinner's Python reads is exported by the entry or a listed seam"

# ---- G: what the entry costs at start -----------------------------------------------
# selftest-lib.sh st_proc_budget (the kernel's pid counter around one run; a
# neighbour's fork can only add, so «within» is proved on any host and «over» only
# on a quiet one). One run of entry() is its rm, the entry itself and the stand-in's
# `env` — 3 that are the harness's — plus what the entry makes: its `ulimit`
# capture and ONE rehearsal a conf file (a fork, no exec).
ST_LEG="G start cost"
budget() {   # <label> <layout> <max the entry may make besides itself>
  local rc=0
  st_proc_budget $(($3 + 3)) 8 entry "$2" /bin/sh || rc=$?
  case "$rc" in
    0) printf 'G: %s — the entry makes at most %s process(es) besides itself (budget %s)\n' "$1" "$((ST_PROCS - 3))" "$3" ;;
    1) st_fail "$1: the entry makes $((ST_PROCS - 3)) processes besides itself, over its budget of $3" ;;
    *) printf 'G: %s — busy host, not asserted (read %s with the harness'"'"'s 3; budget %s + 3)\n' "$1" "${ST_PROCS:-nothing}" "$3" ;;
  esac
}
layout bare; seal bare
budget "no conf file" bare 1
budget "a managed login with fleet.settings + fleet.conf" managed 3

# ---- D, E: the real spinner ---------------------------------------------------------
if [ -z "$REAL_TMUX" ]; then
  echo "selftest: tmux not installed — D, E skipped"
  st_ok "spinner-conf-selftest: A B C F G (no tmux: D E skipped)"
  exit 0
fi
layout live
mkdir -p "$WORK/tmux" "$WORK/live/conf/fleets/$FLEET"
: > "$WORK/live/conf/fleets/$FLEET/conf"
seal live
tm() { TMUX_TMPDIR="$WORK/tmux" "$REAL_TMUX" -L "$FLEET" "$@"; }
tm -f /dev/null new-session -d -s "$FLEET" -n home 'sleep 600' || st_fail "D: no tmux server"
tm set-window-option -t "$FLEET:home" @claude_state working
SNAP="$WORK/live/conf/state/$FLEET/snapshot"
spin_start() {
  rm -f "$WORK/live/conf/logs/spinner.heartbeat"
  env -i PATH="$PATH" HOME="$WORK/live/home" FLEET_CONF_DIR="$WORK/live/conf" FLEET_NODE_ACCOUNT=alice \
      TMPDIR="$WORK/live/tmp" TMUX_TMPDIR="$WORK/tmux" PYTHONDONTWRITEBYTECODE=1 FLEET_ALLOW_TMUX_DESTROY=1 \
      /bin/sh "$WORK/live/home/.claude/fleet/bin/tmux-spinner.sh" > /dev/null 2> "$WORK/live/spin.err" &
  SPIN=$!
}
spin_stop() { kill "$SPIN" 2>/dev/null; wait "$SPIN" 2>/dev/null; SPIN=''; }
# attached: the spinner's control client is on the server (its transport is up)
attached() { tm list-clients -F '#{client_flags}' 2>/dev/null | grep -q control-mode; }
until_ok() { local n=$1; shift; while [ "$n" -gt 0 ]; do "$@" && return 0; sleep 0.1; n=$((n - 1)); done; return 1; }

ST_LEG="D live, switch off"
printf 'FLEET_HOST=1\nif [ "${FLEET_SHELL:-0}" != 1 ]; then\nFLEET_STATE_SNAPSHOT=0\nfi\n' > "$WORK/live/conf/fleet.conf"
spin_start
until_ok 100 attached || st_fail "the spinner never attached: $(cat "$WORK/live/spin.err")"
until_ok 100 test -s "$WORK/live/conf/logs/spinner.heartbeat" || st_fail "no heartbeat"
sleep 2   # a service that was on would have written by now (first read on the loop after its subscription)
[ ! -e "$SNAP" ] || st_fail "FLEET_STATE_SNAPSHOT=0 in the login's fleet.conf, and the state service wrote a snapshot: the login's setting did not reach the spinner"
kill -0 "$SPIN" 2>/dev/null || st_fail "the spinner is gone: $(cat "$WORK/live/spin.err")"
spin_stop
ST_LEG="D live, switch back on"
printf 'FLEET_HOST=1\n' > "$WORK/live/conf/fleet.conf"
spin_start
until_ok 150 test -s "$SNAP" || st_fail "the line taken out and the spinner started again, and still no snapshot: $(cat "$WORK/live/spin.err")"
spin_stop
st_ok "D: the real spinner under a managed layout follows the login's fleet.conf — off writes no snapshot, back on (a restart) writes one"

# shellcheck disable=SC2034  # read by selftest-lib.sh
ST_LEG="E live, broken conf"
rm -rf "$WORK/live/conf/state"
printf 'FLEET_STATE_SNAPSHOT=0\nif then (\n' > "$WORK/live/conf/fleet.conf"
spin_start
until_ok 100 attached || st_fail "a broken login conf kept the spinner from attaching: $(cat "$WORK/live/spin.err")"
until_ok 100 test -s "$WORK/live/conf/logs/spinner.heartbeat" || st_fail "no heartbeat with a broken conf"
until_ok 150 test -s "$SNAP" || st_fail "defaults do not stand with a broken conf (no snapshot)"
grep -q 'does not read to its end as shell' "$WORK/live/spin.err" || st_fail "the broken conf was not named: $(cat "$WORK/live/spin.err")"
spin_stop
st_ok "E: a broken login conf — the real spinner starts, attaches and stamps its heartbeat on defaults, and says which file"

st_ok "spinner-conf-selftest: A B C D E F G"
