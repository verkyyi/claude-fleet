#!/bin/bash
# hub-sessions-inv-selftest.sh — the refresh loop reads this machine's window
# inventory only when it can have changed (issue #3544).
#
# A watched fleet-hub-sessions.sh --loop refreshes every 2 s, and each round ran
# `fleet-control-read.sh workers` per fleet (~25 processes) to map the hub's rows
# onto local windows. The inventory only changes on a spawn, a close or a state
# change, each of which touches $FLEET_CONF_DIR/global/hub-nudge. Legs:
#   A. kept       — nudge older than the loop: ONE inventory read for a whole
#                   loop of rounds, and every round's map still holds its rows
#   B. nudged     — a nudge mid-loop: the next round reads again
#   C. one-shot   — two bare --refresh read twice (never reused)
#   D. no nudge   — no hub-nudge file: every round reads, as before
#   E. TTL 0      — FLEET_HUB_SESSIONS_INV_TTL=0: every round reads
#   F. borrowed   — rows the node controller read after the last nudge
#                   (control/read-cache/workers-<fleet>.rows): the loop reads the
#                   inventory ZERO times; rows from before the nudge, older than
#                   the TTL, or with the cache switched off are never taken
#   G. lent       — the loop's own read is left there for the controller, with the
#                   round's start as its time; no controller cache dir ⇒ not written
#   H. controller — bin/fleet_control.py takes the loop's rows under ITS rule
#                   (age < 15 s, the read begun after the last nudge), keeps the
#                   reader's time as observed_at, never restarts their age, and
#                   reads for itself after a nudge or with the cache off
# Drives bin/fleet-hub-sessions.sh with a counting stand-in for
# bin/fleet-control-read.sh (a shadow bin/ of symlinks; nothing else changed).
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_need python3

WORK="$(mktemp -d "${TMPDIR:-/tmp}/hubinv-selftest.XXXXXX")" || exit 2
S="hubi$$"
G="$WORK/.claude-dash/global"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT INT TERM
unset CCQUOTA_HUB_URL CCQUOTA_VIEWER_TOKEN FLEET_NODE_ALIASES FLEET_HUB_SESSIONS_USER \
      FLEET_HUB_SESSIONS_STALE FLEET_HUB_SESSIONS_CLIENT TMUX TMUX_PANE FLEET_HUB_URL FLEET_CERT \
      XDG_CONFIG_HOME FLEET_ACCOUNTS_DIR CODEX_HOME FLEET_HUB_SESSIONS_INV_TTL
export TMPDIR="$WORK" FLEET_SKIP_GLOBAL_CONF=1 FLEET_CONF_DIR="$WORK/conf" CCQUOTA_FLEET=1
mkdir -p "$G" "$WORK/conf/fleets/$S" "$WORK/conf/global" "$WORK/bin" "$WORK/sbin" "$WORK/main"
printf 'FLEET_REPO=acme/app\nFLEET_MAIN=%s/main\n' "$WORK" > "$WORK/conf/fleets/$S/conf"
printf '#!/bin/sh\nexit 1\n' > "$WORK/bin/tmux"; chmod +x "$WORK/bin/tmux"   # nobody watching: EVERY
export PATH="$WORK/bin:$PATH"
printf '{"machines": [], "sessions": [], "nodes": []}\n' > "$WORK/sessions.json"
# the fetch counts the loop's rounds (into $ROUNDS, a lane's own): D and E hold
# reads == rounds, so a slow runner's fewer rounds never read as a kept inventory
printf '#!/bin/sh
[ -z "${ROUNDS:-}" ] || echo x >> "$ROUNDS"
cat %s/sessions.json
' "$WORK" > "$WORK/fetch.sh"; chmod +x "$WORK/fetch.sh"
export FLEET_HUB_SESSIONS_CMD="$WORK/fetch.sh" FLEET_HUB_SESSIONS_EVERY=1

# the shadow bin/: every file the real one has, the inventory read counting itself
for f in "$BIN"/*; do ln -s "$f" "$WORK/sbin/${f##*/}"; done
rm -f "$WORK/sbin/fleet-control-read.sh"
export READS="$WORK/reads"   # the stand-in counts into $READS: a lane below has its own
cat > "$WORK/sbin/fleet-control-read.sh" <<EOF
#!/bin/bash
[ "\${1:-}" = workers ] && { echo x >> "\$READS"; printf '@7\t42\t\t%s/wt\tworking\n' '$WORK'; }
exit 0
EOF
chmod +x "$WORK/sbin/fleet-control-read.sh"
HUBS="$WORK/sbin/fleet-hub-sessions.sh"

CHECKS=0
reads() { [ -f "$READS" ] && grep -c . "$READS" || echo 0; }
rounds() { [ -f "$ROUNDS" ] && grep -c . "$ROUNDS" || echo 0; }
age() { python3 -c 'import os, sys, time; t = time.time() - int(sys.argv[2]); os.utime(sys.argv[1], (t, t))' "$1" "$2"; }
NUDGE="$WORK/conf/global/hub-nudge"

# lane <leg> — the loop legs (A, B, D, E: seconds of loop each) run at once, each
# a subshell with its own TMPDIR (so its own .claude-dash), conf dir, nudge file
# and read count; its count of checks comes back in a file, a FAIL as its exit.
lane() {
  ( L="$WORK/lane-$1"; mkdir -p "$L/.claude-dash/global" "$L/conf/global"
    cp -R "$WORK/conf/fleets" "$L/conf/fleets"
    export TMPDIR="$L" FLEET_CONF_DIR="$L/conf" READS="$L/reads" ROUNDS="$L/rounds"
    G="$L/.claude-dash/global"; NUDGE="$L/conf/global/hub-nudge"; CHECKS=0
    "leg_$1"; echo "$CHECKS" > "$L/checks" ) > "$WORK/lane-$1.log" 2>&1 &
  eval "lane_pid_$1=\$!"
}

leg_A() {
# --- A: kept across a loop's rounds -----------------------------------------------
: > "$NUDGE"; age "$NUDGE" 60
rm -f "$READS"
FLEET_HUB_SESSIONS_LOOP_SECS=5 bash "$HUBS" --loop >/dev/null 2>&1
n=$(reads)
CHECKS=$((CHECKS+1)); [ "$n" = 1 ] || st_fail "A: a loop of ~5 rounds with no nudge read the inventory $n times, want 1"
CHECKS=$((CHECKS+1)); grep -q "^$S	@7	42	" "$G/hubsess.inv.$S" 2>/dev/null \
  || st_fail "A: the kept inventory does not hold the window row" "$(cat "$G/hubsess.inv.$S" 2>/dev/null)"

}

leg_B() {
# --- B: a nudge mid-loop is read at the next round --------------------------------
: > "$NUDGE"; age "$NUDGE" 60   # as A left it: a nudge older than the loop
rm -f "$READS" "$G/hubsess.inv.$S"
( sleep 2.5; : > "$NUDGE" ) &
FLEET_HUB_SESSIONS_LOOP_SECS=5 bash "$HUBS" --loop >/dev/null 2>&1
wait
n=$(reads)
CHECKS=$((CHECKS+1)); [ "$n" -ge 2 ] && [ "$n" -le 3 ] || st_fail "B: a nudge mid-loop — the inventory was read $n times, want 2 (once at the start, once after the nudge)"

}

# --- C: a one-shot --refresh never reuses ------------------------------------------
leg_C() {
: > "$NUDGE"; age "$NUDGE" 60
rm -f "$READS"
bash "$HUBS" --refresh >/dev/null 2>&1; bash "$HUBS" --refresh >/dev/null 2>&1
n=$(reads)
CHECKS=$((CHECKS+1)); [ "$n" = 2 ] || st_fail "C: two bare --refresh read the inventory $n times, want 2"

}

leg_D() {
# --- D: no nudge file — every round reads -----------------------------------------
rm -f "$NUDGE" "$READS" "$ROUNDS" "$G/hubsess.inv.$S"
FLEET_HUB_SESSIONS_LOOP_SECS=4 bash "$HUBS" --loop >/dev/null 2>&1
n=$(reads) r=$(rounds)
CHECKS=$((CHECKS+1)); [ "$r" -ge 2 ] && [ "$n" = "$r" ] || st_fail "D: no hub-nudge file — the inventory was read $n times in $r rounds, want every round (≥ 2)"
CHECKS=$((CHECKS+1)); [ ! -e "$G/hubsess.inv.$S" ] || st_fail "D: no hub-nudge file, yet an inventory was kept"

}

leg_E() {
# --- E: TTL 0 — every round reads --------------------------------------------------
: > "$NUDGE"; age "$NUDGE" 60
rm -f "$READS" "$ROUNDS"
FLEET_HUB_SESSIONS_INV_TTL=0 FLEET_HUB_SESSIONS_LOOP_SECS=4 bash "$HUBS" --loop >/dev/null 2>&1
n=$(reads) r=$(rounds)
CHECKS=$((CHECKS+1)); [ "$r" -ge 2 ] && [ "$n" = "$r" ] || st_fail "E: FLEET_HUB_SESSIONS_INV_TTL=0 — the inventory was read $n times in $r rounds, want every round (≥ 2)"

}

RC="control/read-cache"
row37() {   # a whole inventory row (37 columns) for window <id>, issue <n>
  printf '%s\t%s\t\t/x/wt\tworking\tclaude\tw1\t\tacme/app\tissue-%s\t\t\taaaaaaaa-0000-0000-0000-00000000000%s\tbusy=\tborn=1759000001\tcfg=ok\ttitle=\treap=\tdetail=\trole=\tepic=\tepicstale=\tbackfill=\tctxleft=\tctxband=\tctxts=\tmodel=\teffort=\tagentstatus=\ttest=\torphanrep=\tpin=\tnotices=\treapwhy=\torigin=\tcantalk=\tpark=\n' \
    "$1" "$2" "$2" "${1#@}"
}
lend() {   # <age of the read, s> — the controller's rows: read <age> ago, begun then
  mkdir -p "$FLEET_CONF_DIR/$RC"
  { echo "$(( $(date +%s) - $1 ))"; row37 @9 77; } > "$FLEET_CONF_DIR/$RC/workers-$S.rows"
  [ "$1" = 0 ] || age "$FLEET_CONF_DIR/$RC/workers-$S.rows" "$1"
}

leg_F() {
# --- F: the loop takes rows the controller read after the last nudge ---------------
: > "$NUDGE"; age "$NUDGE" 60
rm -f "$READS" "$G/hubsess.inv.$S"; lend 0
FLEET_HUB_SESSIONS_LOOP_SECS=3 bash "$HUBS" --loop >/dev/null 2>&1
n=$(reads)
CHECKS=$((CHECKS+1)); [ "$n" = 0 ] || st_fail "F: the controller's rows were fresh, yet the loop read the inventory $n times, want 0"
CHECKS=$((CHECKS+1)); grep -q "^$S	@9	77	" "$G/hubsess.inv.$S" 2>/dev/null \
  || st_fail "F: the loop's inventory is not the controller's rows" "$(cat "$G/hubsess.inv.$S" 2>/dev/null)"
# read BEFORE the last nudge: never taken
rm -f "$READS" "$G/hubsess.inv.$S"; lend 30; : > "$NUDGE"; age "$NUDGE" 20
bash "$HUBS" --refresh >/dev/null 2>&1
FLEET_HUB_SESSIONS_LOOP_SECS=2 bash "$HUBS" --loop >/dev/null 2>&1
CHECKS=$((CHECKS+1)); [ "$(reads)" -ge 2 ] || st_fail "F: rows read before the last nudge were taken (the loop read $(reads) times)"
CHECKS=$((CHECKS+1)); ! grep -q '@9	77' "$G/hubsess.inv.$S" 2>/dev/null || st_fail "F: rows from before the nudge are in the loop's inventory"
# older than the TTL (the nudge older still): never taken
rm -f "$READS" "$G/hubsess.inv.$S"; : > "$NUDGE"; age "$NUDGE" 60; lend 20
FLEET_HUB_SESSIONS_LOOP_SECS=2 bash "$HUBS" --loop >/dev/null 2>&1
CHECKS=$((CHECKS+1)); [ "$(reads)" -ge 1 ] || st_fail "F: rows older than the TTL were taken"
# the cache switched off: never taken, never written
rm -f "$READS" "$G/hubsess.inv.$S"; lend 0
FLEET_CONTROL_READ_CACHE=0 FLEET_HUB_SESSIONS_LOOP_SECS=2 bash "$HUBS" --loop >/dev/null 2>&1
CHECKS=$((CHECKS+1)); [ "$(reads)" -ge 1 ] || st_fail "F: FLEET_CONTROL_READ_CACHE=0, yet the controller's rows were taken"
CHECKS=$((CHECKS+1)); grep -q '^@9	77	' "$FLEET_CONF_DIR/$RC/workers-$S.rows" || st_fail "F: FLEET_CONTROL_READ_CACHE=0, yet the loop rewrote the shared rows"
}

leg_G() {
# --- G: the loop's own read is left for the controller -----------------------------
: > "$NUDGE"; age "$NUDGE" 60
rm -f "$READS"; mkdir -p "$FLEET_CONF_DIR/$RC"
FLEET_HUB_SESSIONS_LOOP_SECS=3 bash "$HUBS" --loop >/dev/null 2>&1
f="$FLEET_CONF_DIR/$RC/workers-$S.rows"
CHECKS=$((CHECKS+1)); [ "$(reads)" = 1 ] || st_fail "G: the loop read the inventory $(reads) times, want 1"
CHECKS=$((CHECKS+1)); [ "$(sed -n 2p "$f" 2>/dev/null)" = "@7	42		$WORK/wt	working" ] \
  || st_fail "G: the shared rows are not the adapter's own lines" "$(cat "$f" 2>/dev/null)"
at=$(sed -n 1p "$f"); now=$(date +%s)
CHECKS=$((CHECKS+1)); [ "$at" -le "$now" ] && [ $((now - at)) -lt 15 ] || st_fail "G: the shared rows' time is $at, now $now"
CHECKS=$((CHECKS+1)); [ "$f" -nt "$NUDGE" ] || st_fail "G: the shared rows are not newer than the nudge"
# no controller cache dir: nothing is written (and none is made)
rm -rf "$FLEET_CONF_DIR/control" "$G/hubsess.inv.$S"
FLEET_HUB_SESSIONS_LOOP_SECS=2 bash "$HUBS" --loop >/dev/null 2>&1
CHECKS=$((CHECKS+1)); [ ! -e "$FLEET_CONF_DIR/$RC" ] || st_fail "G: no controller cache dir, yet the loop made one"
}

leg_H() {
# --- H: the controller takes the loop's rows under its own rule ---------------------
mkdir -p "$WORK/cbin" "$WORK/hconf/global"
for f in "$BIN"/*; do ln -s "$f" "$WORK/cbin/${f##*/}"; done
rm -f "$WORK/cbin/fleet-control-read.sh"
row37 @7 42 > "$WORK/crow"
cat > "$WORK/cbin/fleet-control-read.sh" <<EOF
#!/bin/bash
[ "\${1:-}" = workers ] && { echo x >> '$WORK/creads'; cat '$WORK/crow'; }
exit 0
EOF
chmod +x "$WORK/cbin/fleet-control-read.sh"
out=$(HCONF="$WORK/hconf" CBIN="$WORK/cbin" CREADS="$WORK/creads" S="$S" PYTHONPATH="$BIN" python3 - <<'PY'
import json, os, time
from pathlib import Path
from fleet_control import Control
conf, S = Path(os.environ["HCONF"]), os.environ["S"]
reads = lambda: len(Path(os.environ["CREADS"]).read_text().split()) if Path(os.environ["CREADS"]).exists() else 0
nudge = conf / "global/hub-nudge"
def back(path, secs):
    t = time.time() - secs
    os.utime(path, (t, t))
nudge.write_text(""); back(nudge, 60)
c = Control(conf, os.environ["CBIN"])
fleet = dict(name=S, fleet_id="f" * 8, agent="claude", repo=None)
own = conf / "control/read-cache" / ("workers-%s.json" % S)
rows = c.rows_path(S)
a = c.workers(fleet, cache=True)
assert reads() == 1 and [w["window_id"] for w in a["workers"]] == ["@7"], (reads(), a)
assert rows.read_bytes().split(b"\n", 1)[1] == Path(os.environ["HCONF"]).parent.joinpath("crow").read_bytes(), "the rows it leaves are the adapter's stdout"
assert rows.stat().st_mtime_ns > nudge.stat().st_mtime_ns
c.workers(fleet, cache=True)
assert reads() == 1, "its own copy answers the second beat"
# the loop's rows, 5 s old, the controller's own copy gone: taken, with THEIR time
own.unlink()
at = int(time.time()) - 5
rows.write_bytes(b"%d\n" % at + Path(os.environ["HCONF"]).parent.joinpath("crow").read_bytes().replace(b"@7\t42", b"@8\t43").replace(b"issue-42", b"issue-43"))
b = c.workers(fleet, cache=True)
assert reads() == 1, "fresh shared rows, yet the adapter ran"
assert [w["window_id"] for w in b["workers"]] == ["@8"] and b["observed_at"] == float(at), b
assert not own.exists(), "borrowed rows were kept as the controller's own: their age would restart"
# an uncached read (an operation's) never borrows, and leaves nothing
before = rows.read_bytes()
c.workers(fleet)
assert reads() == 2 and rows.read_bytes() == before
rows.write_bytes(b"%d\n" % at + b"@8\t43\t\t/x\tworking\n")   # garbage rows: only a borrow could read them
own.unlink(missing_ok=True)
# a nudge after the read began: not taken
back(rows, 5); nudge.write_text("")
n = reads(); c.workers(fleet, cache=True)
assert reads() == n + 1, "rows read before the last nudge were taken"
# older than the TTL: not taken
own.unlink(); back(nudge, 60)
rows.write_bytes(b"%d\n" % (int(time.time()) - 20) + b"@8\t43\t\t/x\tworking\n")
n = reads(); c.workers(fleet, cache=True)
assert reads() == n + 1, "rows older than the TTL were taken"
# the cache off: neither read nor written
own.unlink(); rows.write_bytes(b"%d\n" % int(time.time()) + b"@8\t43\t\t/x\tworking\n")
os.environ["FLEET_CONTROL_READ_CACHE"] = "0"
n = reads(); c.workers(fleet, cache=True)
assert reads() == n + 1 and b"@8\t43" in rows.read_bytes(), "FLEET_CONTROL_READ_CACHE=0 used the shared rows"
print("ok")
PY
) || st_fail "H: the controller and the shared rows" "$out"
CHECKS=$((CHECKS+1)); [ "$out" = ok ] || st_fail "H: the controller leg said [$out]"
}

lane A; lane B; lane D; lane E; lane F; lane G
leg_C
leg_H
rc=0
for l in A B D E F G; do
  eval "wait \$lane_pid_$l" || rc=1
  cat "$WORK/lane-$l.log"
  [ -s "$WORK/lane-$l/checks" ] && CHECKS=$((CHECKS + $(cat "$WORK/lane-$l/checks")))
done
[ "$rc" = 0 ] || exit 1

echo "hub-sessions-inv selftest: PASS ($CHECKS checks)"
