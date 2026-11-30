#!/bin/bash
# capacity-read-selftest.sh — the capacity read probes the machine once, and says
# what it said before.
#
# `bin/fleet-control-read.sh capacity` is what every login's heartbeat carries to
# the hub: this login's session count, its cap, and the admission gate's own
# verdict (bin/fleet-lib.sh fleet_machine_admit) with the room it leaves. It runs
# about every 20 s per login. One call used to take the same readings three
# times over — the gate ran fleet_machine_headroom, the verb ran it again, and
# each pass re-read the memory probe, a session's cost (a ps over every process)
# and the reservations twice, and the gate ran one awk a comparison: 60 external
# commands (~145 processes with their subshells) a read on a managed login, 108
# with three reservations and three spawns in flight. The verb now takes each
# reading ONCE and hands it to the three passes through the gate's own seams
# (_FLEET_ADMIT_PRE_MEM / _TOTAL / _COST, and _FLEET_ADMIT_PRE_ROWS / _INFLIGHT
# beside them): 17 commands (~60 processes). Nothing is kept from one call to the
# next: a spawn still asks the gate live.
#
#   A. golden  — the verb's output for every verdict (admit · memory pressure ·
#                the floor · the old avail% rule · CPU busy · the hard load cap ·
#                load with no busy reading · a container's CPU · a person's pod ·
#                the advice rule and FLEET_ADMIT_ROOM=hold · the guide · a hold made or
#                cleared by this very read · reservations of every state ·
#                in-flight spawns · the machine's one reading (machine.json) ·
#                the session caps · the gate off · the drill switch ·
#                garbled knobs) is BYTE FOR BYTE what the implementation before
#                the change printed, with the hold file and the reservations it
#                left behind — pinned below, taken from the old script on this
#                fixture (CAP_GOLDEN_WRITE=<file> rewrites the pin's source;
#                CAP_READ_BIN=<dir> reads another tree's script, which is how the
#                pin was taken and how old is compared with new by hand).
#   B. once    — one read runs the memory probe and the ps ONCE (it was 2 and 2);
#                a seam left unset probes every time, as every other caller of
#                these functions does; a seam that is set is what the pass reads.
#   C. live    — nothing outlives a read: the reading moves, the next read's
#                verdict moves with it, and no seam is exported.
#   D. budget  — a managed login's whole read stays ≤ 12 external commands (it
#                was 60, then 17); reservations and in-flight spawns on the books
#                add one look at each file a read, not one a pass.
#   E. procs   — the TRUE count, subshells included (the pid counter's advance
#                across one read): ≤ 28 processes (it was 67). Asserted on a
#                quiet host.
#   F. files   — a read leaves its job lock (a hold: the hold file too), as before.
#
# Real tmux on an isolated socket (the -S shim) for the session count, every
# probe a stub. tmux or python3 absent → SKIP. Exit 0 = pass.
set -uo pipefail
unset FLEET_ADMIT FLEET_ADMIT_MEM_FREE_PCT FLEET_ADMIT_PRESSURE FLEET_ADMIT_LOAD_PER_CORE \
      FLEET_LOADGEN_LOAD_PER_CORE FLEET_MEM_PROBE_CMD FLEET_LOAD_PROBE_CMD \
      FLEET_ADMIT_RESERVE_MB FLEET_ADMIT_HYST_MB FLEET_ADMIT_SESSION_MB FLEET_ADMIT_SESSION_MB_MIN \
      FLEET_ADMIT_SESSION_GROWTH FLEET_ADMIT_SETTLE_SECS FLEET_MEM_TOTAL_MB FLEET_MEM_PS_CMD \
      FLEET_GLOBAL_MAX_SESSIONS FLEET_MAX_SESSIONS FLEET_MACHINE_MAX_SESSIONS \
      FLEET_CPU_BUSY_PROBE_CMD FLEET_ADMIT_CPU_BUSY FLEET_MAX_CPU_BUSY FLEET_ADMIT_LOAD_HARD_PER_CORE \
      FLEET_ADMIT_ROOM FLEET_ADMIT_GUIDE FLEET_ADMIT_FORCE_FULL FLEET_ADMIT_OWNER FLEET_USER_POD \
      FLEET_ADMIT_POD_CPU FLEET_ADMIT_CPU_THROTTLE FLEET_ADMIT_CPU_SHARE FLEET_MACHINE_TASKS \
      FLEET_INFLIGHT_TTL FLEET_JOB_PID FLEET_JOB_KEY FLEET_JOB_LOCK_DIR FLEET_NODE_STATE \
      _FLEET_ADMIT_PRE_MEM _FLEET_ADMIT_PRE_TOTAL _FLEET_ADMIT_PRE_COST _FLEET_ADMIT_PRE_ROWS \
      _FLEET_ADMIT_PRE_INFLIGHT TMUX TMUX_PANE FLEET_SESSION CCQUOTA_FLEET 2>/dev/null

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_need python3
st_real_tmux
LIBDIR="${CAP_READ_BIN:-$BIN}"
READ="$LIBDIR/fleet-control-read.sh"

st_sandbox "${TMPDIR:-/tmp}/capread-selftest.XXXXXX" physical
trap '"$REAL_TMUX" -S "$WORK/s" kill-server 2>/dev/null; kill "${LIVE:-}" 2>/dev/null; rm -rf "$WORK"' EXIT INT TERM
S="cap$$"
U=$(id -u)
# The machine every leg runs on: 16000 MB and three agents of 400/200/100 MB
# (median 200 × growth 3 ⇒ ~600 MB a session, floor 2400) — never this box's own.
PSSTUB="printf '101 1 $U 409600 01:00 claude\\n102 1 $U 204800 01:00 claude\\n103 1 $U 102400 02:00 claude\\n'"
# the advice rule's machine (fleet-admit-selftest.sh I): 16384 MB, ~882 MB a session
M2PS="printf '101 1 $U 301056 01:00 claude\\n102 1 $U 301056 01:00 claude\\n'"
export TMPDIR="$WORK/t" FLEET_SKIP_GLOBAL_CONF=1 FLEET_CONF_DIR="$WORK/conf" HOME="$WORK/home"
export FLEET_MEM_TOTAL_MB=16000 FLEET_MEM_PS_CMD="$PSSTUB" FLEET_ADMIT_CPU_READING=-
mkdir -p "$WORK/conf/fleets/$S" "$WORK/home" "$WORK/bin" "$WORK/t"
: > "$WORK/conf/fleets/$S/conf"
st_tmux_socket "$WORK/bin" "$WORK/s" strip
export PATH="$WORK/bin:$PATH"
tm() { tmux "$@"; }

# one fleet: home + two sessions with an agent + one on its recovery page (no slot)
tm -f /dev/null new-session -d -s "$S" -n home -x 120 -y 30 -c "$WORK" 'sleep 3000' || st_fail "cannot start the isolated tmux server"
tm set-option -w -t "$S:home" @fleet_role home
for n in one two gone; do
  id=$(tm new-window -d -P -F '#{window_id}' -t "$S:" -n "$n" -c "$WORK" 'sleep 3000')
  tm set-option -w -t "$id" @fleet_role worker
  [ "$n" != gone ] || tm set-option -w -t "$id" @claude_state exited
done

G="$WORK/t/.claude-dash/global"
sleep 3000 >/dev/null 2>&1 & LIVE=$!   # a spawn still running: its reservation is live
DEAD=2147483646                       # no such process: its reservation is void
old() { touch -t 202001010000 "$@"; }
fresh() { rm -rf "$WORK/t"; mkdir -p "$G/admit-reserve" "$G/spawn-inflight"; }
# what a read leaves behind: the hold file, the reservations, the in-flight markers
left() {
  local h=0; [ ! -e "$G/admit-held" ] || h=1
  printf 'held=%s reserve=%s inflight=%s' "$h" \
    "$(find "$G/admit-reserve" -type f 2>/dev/null | grep -c .)" "$(find "$G/spawn-inflight" -type f 2>/dev/null | grep -c .)"
}
# cap <name> [VAR=val …] → one line: name, rc, the verb's stdout, what it left.
# A fresh state dir each call unless KEEP=1 (the caller laid one out).
cap() {
  local name="$1" out rc; shift
  [ "${KEEP:-0}" = 1 ] || fresh
  out=$(env "$@" bash "$READ" capacity 2>"$WORK/err"); rc=$?
  [ ! -s "$WORK/err" ] || st_fail "A $name: the read wrote to stderr" "$(cat "$WORK/err")"
  printf '%s\trc=%s\t%s\t%s\n' "$name" "$rc" "$out" "$(left)"
}
# gate <name> [VAR=val …] → the gate's own words, the whole line a spawn is refused with
gate() {
  local name="$1"; shift
  [ "${KEEP:-0}" = 1 ] || fresh
  printf '%s\t%s\t%s\n' "$name" "$(env "$@" bash -c '. "$1/fleet-lib.sh"; out=$(fleet_machine_admit); printf "rc=%s\t%s" "$?" "$out"' _ "$LIBDIR" 2>&1)" "$(left)"
}
M='FLEET_MEM_PROBE_CMD=echo'      # … "$M 1 66 5 6": the memory reading
L='FLEET_LOAD_PROBE_CMD=echo'     # … "$L 0.50": load/core, and no CPU-busy reading
B='FLEET_CPU_BUSY_PROBE_CMD=echo' # … "$B 0.40": the CPU-busy share
mjson() {   # <mem_probe> <total> <load> <busy> [age-secs] — the machine's one reading
  mkdir -p "$WORK/conf/cluster"
  printf '{\n"v": 1,\n"ts": %s,\n"mem_probe": "%s",\n"mem_total_mb": "%s",\n"load_per_core": "%s",\n"cpu_busy": "%s",\n"load_population": ""\n}\n' \
    "$(( $(date +%s) - ${5:-0} ))" "$1" "$2" "$3" "$4" > "$WORK/conf/cluster/machine.json"
}

cases() {
  # ---- admit ------------------------------------------------------------------
  cap admit-load-only "$M 1 66 5 6" "$L 0.50"
  cap admit-busy-under "$M 1 66 5 6" "$L 3.10" "$B 0.40"
  cap admit-busy-pct "$M 1 66 5 6" "$L 1.00" "$B 0.40" FLEET_ADMIT_CPU_BUSY=85%
  cap admit-cpu-off "$M 1 66 5 6" "$L 9.00" "$B 0.99" FLEET_ADMIT_LOAD_PER_CORE=0
  cap cpu-loadgen-knob "$M 1 66 5 6" "$L 1.30" FLEET_LOADGEN_LOAD_PER_CORE=1
  cap admit-pressure-off "$M 4 66 5 6" "$L 0.50" FLEET_ADMIT_PRESSURE=off
  cap admit-mem-unreadable 'FLEET_MEM_PROBE_CMD=true' "$L 0.50"
  cap admit-total-zero "$M 1 66 5 6" "$L 0.50" FLEET_MEM_TOTAL_MB=0
  cap admit-cost-pinned "$M 1 66 5 6" "$L 0.50" FLEET_ADMIT_SESSION_MB=2000
  cap admit-no-agents "$M 1 66 5 6" "$L 0.50" 'FLEET_MEM_PS_CMD=true'
  # ---- memory holds -----------------------------------------------------------
  cap mem-critical "$M 4 5 97 0" "$L 0.50"
  cap mem-warn "$M 2 40 5 0" "$L 0.50"
  cap mem-floor "$M 1 9 5 0" "$L 0.50"
  cap mem-old-rule "$M 1 9 5 0" "$L 0.50" FLEET_MEM_TOTAL_MB=0
  cap mem-and-cpu "$M 4 5 97 0" "$L 9.00" "$B 0.99"
  cap mem-level-only "$M 4" "$L 0.50"
  # ---- CPU holds --------------------------------------------------------------
  cap cpu-busy "$M 1 66 5 6" "$L 1.00" "$B 0.92"
  cap cpu-busy-knob "$M 1 66 5 6" "$L 1.00" "$B 0.60" FLEET_ADMIT_CPU_BUSY=0.5
  cap cpu-busy-max-knob "$M 1 66 5 6" "$L 1.00" "$B 0.60" FLEET_MAX_CPU_BUSY=50
  cap cpu-hard-cap "$M 1 66 5 6" "$L 6.00" "$B 0.40"
  cap cpu-hard-cap-knob "$M 1 66 5 6" "$L 3.10" "$B 0.40" FLEET_ADMIT_LOAD_HARD_PER_CORE=3
  cap cpu-hard-cap-off "$M 1 66 5 6" "$L 9.00" "$B 0.40" FLEET_ADMIT_LOAD_HARD_PER_CORE=0
  cap cpu-load-no-busy "$M 1 66 5 6" "$L 1.60"
  cap cpu-load-knob "$M 1 66 5 6" "$L 1.20" FLEET_ADMIT_LOAD_PER_CORE=1.1
  cap cpu-busy-empty "$M 1 66 5 6" "$L 1.60" 'FLEET_CPU_BUSY_PROBE_CMD=true'
  cap cpu-busy-over-one "$M 1 66 5 6" "$L 1.00" "$B 7"
  # a container's own CPU, and a person's pod where it is advice
  cap cgroup-throttled "$M 1 66 5 6" 'FLEET_ADMIT_CPU_READING=59 1.51 1.00 60'
  cap cgroup-share "$M 1 66 5 6" 'FLEET_ADMIT_CPU_READING=0 0.95 1.00'
  cap cgroup-under "$M 1 66 5 6" 'FLEET_ADMIT_CPU_READING=3 0.50 1.00 60'
  cap cgroup-pod-advice "$M 1 66 5 6" 'FLEET_ADMIT_CPU_READING=59 1.51 1.00 60' FLEET_USER_POD=1
  cap cgroup-pod-hold "$M 1 66 5 6" 'FLEET_ADMIT_CPU_READING=59 1.51 1.00 60' FLEET_USER_POD=1 FLEET_ADMIT_POD_CPU=hold
  # ---- the room estimate: advice, the strict rule, a hold this read makes or clears
  m2() { fresh; : > "$G/admit-held"; : > "$G/admit-reserve/guide.ok.1"
         KEEP=1 cap "$@" "$L 0.5" FLEET_MEM_TOTAL_MB=16384 "FLEET_MEM_PS_CMD=$M2PS"; }
  m2 room-advice "$M 1 25 0 0"
  m2 room-strict "$M 1 25 0 0" FLEET_ADMIT_ROOM=hold
  m2 room-recovered "$M 1 51 0 0" FLEET_ADMIT_ROOM=hold
  m2 room-below-floor "$M 1 14 0 0"
  cap hold-made-by-this-read "$M 1 18 5 0" "$L 0.50" FLEET_ADMIT_ROOM=hold
  fresh; : > "$G/admit-held"
  KEEP=1 cap hold-cleared-by-this-read "$M 1 30 5 0" "$L 0.50"
  fresh; : > "$G/admit-held"
  KEEP=1 cap hold-kept-under-cpu "$M 1 30 5 0" "$L 1.00" "$B 0.92"
  cap hyst-knob "$M 1 18 5 0" "$L 0.50" FLEET_ADMIT_ROOM=hold FLEET_ADMIT_HYST_MB=5000
  cap floor-knobs "$M 1 30 5 0" "$L 0.50" FLEET_ADMIT_MEM_FREE_PCT=25 FLEET_ADMIT_RESERVE_MB=9000
  # ---- reservations of every state, in-flight spawns --------------------------
  rsv() { fresh
          : > "$G/admit-reserve/a.ok.1"; : > "$G/admit-reserve/b.$LIVE.2"; : > "$G/admit-reserve/c.$DEAD.3"
          : > "$G/admit-reserve/d.name.4"; : > "$G/admit-reserve/e.ok.5"; old "$G/admit-reserve/e.ok.5"; }
  rsv; KEEP=1 cap reserve-mixed "$M 1 66 5 6" "$L 0.50"
  rsv; KEEP=1 cap reserve-mixed-tight "$M 1 22 5 6" "$L 0.50"
  rsv; KEEP=1 cap reserve-mixed-strict "$M 1 22 5 6" "$L 0.50" FLEET_ADMIT_ROOM=hold
  rsv; KEEP=1 cap reserve-settle-knob "$M 1 66 5 6" "$L 0.50" FLEET_ADMIT_SETTLE_SECS=999999999
  fresh; : > "$G/spawn-inflight/x.1"; : > "$G/spawn-inflight/x.2"; : > "$G/spawn-inflight/y.3"; : > "$G/spawn-inflight/z.4"
  old "$G/spawn-inflight/z.4"; : > "$G/admit-reserve/a.ok.1"
  KEEP=1 cap inflight-over-reserved "$M 1 22 5 6" "$L 0.50"
  # ---- the machine's one reading (machine.json) stands in for the probes ------
  mjson '1 66 5 6' 16000 0.50 0.400
  cap reading-admit FLEET_MACHINE_TASKS=off FLEET_MEM_TOTAL_MB=
  mjson '1 66 5 6' 16000 1.00 0.920
  cap reading-cpu-busy FLEET_MACHINE_TASKS=off FLEET_MEM_TOTAL_MB=
  mjson '2 40 5 0' 16000 0.50 0.400
  cap reading-mem-warn FLEET_MACHINE_TASKS=off FLEET_MEM_TOTAL_MB=
  mjson '1 18 5 0' 16000 0.50 0.400
  cap reading-room-advice FLEET_MACHINE_TASKS=off FLEET_MEM_TOTAL_MB=
  rm -rf "$WORK/conf/cluster"
  # ---- the session caps, the gate off, the drill, garbled knobs ---------------
  cap cap-at "$M 1 66 5 6" "$L 0.50" FLEET_GLOBAL_MAX_SESSIONS=2
  cap cap-over "$M 1 66 5 6" "$L 0.50" FLEET_GLOBAL_MAX_SESSIONS=1
  cap cap-garbled "$M 1 66 5 6" "$L 0.50" FLEET_GLOBAL_MAX_SESSIONS=many
  cap cap-and-tight "$M 4 5 97 0" "$L 0.50" FLEET_GLOBAL_MAX_SESSIONS=2
  cap gate-off "$M 4 5 97 0" "$L 9.00" FLEET_ADMIT=0
  cap drill "$M 1 66 5 6" "$L 0.50" FLEET_ADMIT_FORCE_FULL=1
  cap drill-tight "$M 4 5 97 0" "$L 0.50" FLEET_ADMIT_FORCE_FULL=1
  cap garbled-knobs "$M 1 66 5 6" "$L 1.00" "$B 0.60" FLEET_ADMIT_CPU_BUSY=lots FLEET_ADMIT_LOAD_PER_CORE=x \
    FLEET_ADMIT_LOAD_HARD_PER_CORE=y FLEET_ADMIT_MEM_FREE_PCT=z FLEET_ADMIT_PRESSURE=w
  cap float-mem "$M 1 66.5 5 6" "$L 0.50"
  cap zero-padded-mem "$M 01 066 5 6" "$L 0.50"
  # ---- the gate's full line, every wording (what a refused spawn prints) --------
  gate say-admit "$M 1 66 5 6" "$L 1.00" "$B 0.40"
  gate say-mem-critical "$M 4 5 97 0" "$L 0.50"
  gate say-mem-warn "$M 2 40 5 0" "$L 0.50"
  gate say-mem-old-rule "$M 1 9 5 0" "$L 0.50" FLEET_MEM_TOTAL_MB=0
  fresh; : > "$G/admit-held"; : > "$G/admit-reserve/guide.ok.1"; : > "$G/admit-reserve/b.$LIVE.2"; : > "$G/admit-reserve/d.name.4"
  KEEP=1 gate say-room-advice-held "$M 1 25 0 0" "$L 0.5" FLEET_MEM_TOTAL_MB=16384 "FLEET_MEM_PS_CMD=$M2PS"
  m2g() { fresh; : > "$G/admit-held"; : > "$G/admit-reserve/guide.ok.1"
          KEEP=1 gate "$@" "$L 0.5" FLEET_MEM_TOTAL_MB=16384 "FLEET_MEM_PS_CMD=$M2PS"; }
  m2g say-room-strict "$M 1 25 0 0" FLEET_ADMIT_ROOM=hold
  m2g say-room-advice "$M 1 25 0 0"
  m2g say-guide "$M 1 25 0 0" FLEET_ADMIT_ROOM=hold FLEET_ADMIT_GUIDE=1
  gate say-cpu-busy "$M 1 66 5 6" "$L 1.00" "$B 0.92"
  gate say-cpu-busy-pct-knob "$M 1 66 5 6" "$L 1.00" "$B 0.93" FLEET_ADMIT_CPU_BUSY=33.3333333%
  gate say-cpu-hard-cap "$M 1 66 5 6" "$L 6.00" "$B 0.40"
  gate say-cpu-hard-cap-knob "$M 1 66 5 6" "$L 3.10" "$B 0.40" FLEET_ADMIT_LOAD_HARD_PER_CORE=3
  gate say-cpu-load "$M 1 66 5 6" "$L 1.60"
  gate say-cpu-load-knob "$M 1 66 5 6" "$L 1.30" FLEET_LOADGEN_LOAD_PER_CORE=1
  gate say-cgroup-throttled "$M 1 66 5 6" 'FLEET_ADMIT_CPU_READING=59 1.51 1.00 60'
  gate say-cgroup-share "$M 1 66 5 6" 'FLEET_ADMIT_CPU_READING=0 0.95 1.00' FLEET_ADMIT_CPU_SHARE=0.8 FLEET_ADMIT_CPU_THROTTLE=40
  gate say-cgroup-pod "$M 1 66 5 6" 'FLEET_ADMIT_CPU_READING=59 1.51 1.00 60' FLEET_USER_POD=1
  gate say-drill "$M 1 66 5 6" "$L 0.50" FLEET_ADMIT_FORCE_FULL=1
  gate say-off "$M 4 5 97 0" "$L 9.00" FLEET_ADMIT=0
}
# Numbers no knob should hold (1.2.3, a lone dot): the answer is the awk's own
# string comparison, so it is not pinned — CAP_ODD=1 appends them to the
# CAP_GOLDEN_WRITE file, to compare one tree with another on one machine.
odd() {
  cap dotted-knobs "$M 1 66 5 6" "$L 1.00" "$B 0.60" FLEET_ADMIT_CPU_BUSY=0.5.5 FLEET_ADMIT_LOAD_PER_CORE=1.2.3 \
    FLEET_ADMIT_LOAD_HARD_PER_CORE=..
  cap dotted-load "$M 1 66 5 6" "$L 1.2.3" FLEET_ADMIT_LOAD_PER_CORE=.
  cap dotted-load-off "$M 1 66 5 6" "$L 9.00" "$B 0.99" FLEET_ADMIT_LOAD_PER_CORE=.
  cap dotted-busy "$M 1 66 5 6" "$L 1.00" "$B 0.9.9"
  cap dotted-hard "$M 1 66 5 6" "$L 6.0.1" "$B 0.40" FLEET_ADMIT_LOAD_HARD_PER_CORE=5.5.5
  cap dotted-share "$M 1 66 5 6" 'FLEET_ADMIT_CPU_READING=0 0.9.5 1.0.0' FLEET_ADMIT_CPU_SHARE=0.9.
  cap dotted-share-nolimit "$M 1 66 5 6" 'FLEET_ADMIT_CPU_READING=0 0.95'
  cap wordy-mem "$M warn lots" "$L 0.50"
  cap negative-mem "$M -1 -5" "$L 0.50"
  gate say-dotted-knobs "$M 1 66 5 6" "$L 1.00" "$B 0.60" FLEET_ADMIT_CPU_BUSY=0.5.5 FLEET_ADMIT_LOAD_PER_CORE=1.2.3
  gate say-dotted-load "$M 1 66 5 6" "$L 1.2.3" FLEET_ADMIT_LOAD_PER_CORE=1.2
  gate say-dotted-hard "$M 1 66 5 6" "$L 6.0.1" "$B 0.40" FLEET_ADMIT_LOAD_HARD_PER_CORE=5.5.5
  gate say-dotted-share "$M 1 66 5 6" 'FLEET_ADMIT_CPU_READING=0 0.9.5 1.0.0' FLEET_ADMIT_CPU_SHARE=0.9.
  gate say-wordy-mem "$M warn lots" "$L 0.50"
  gate say-busy-rounding "$M 1 66 5 6" "$L 1.00" "$B 0.925" FLEET_ADMIT_CPU_BUSY=1.5
}

# --- A: golden ---------------------------------------------------------------------
cases > "$WORK/actual"
[ -z "${CAP_GOLDEN_WRITE:-}" ] || { cat "$WORK/actual"; [ "${CAP_ODD:-0}" != 1 ] || odd; } > "$CAP_GOLDEN_WRITE"
cat > "$WORK/golden" <<'GOLDEN'
admit-load-only	rc=0	{"sessions":2,"max_sessions":0,"admit":true,"room":14}	held=0 reserve=0 inflight=0
admit-busy-under	rc=0	{"sessions":2,"max_sessions":0,"admit":true,"room":14}	held=0 reserve=0 inflight=0
admit-busy-pct	rc=0	{"sessions":2,"max_sessions":0,"admit":true,"room":14}	held=0 reserve=0 inflight=0
admit-cpu-off	rc=0	{"sessions":2,"max_sessions":0,"admit":true,"room":14}	held=0 reserve=0 inflight=0
cpu-loadgen-knob	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"负载过高（负载 1.30/核）","room":13}	held=0 reserve=0 inflight=0
admit-pressure-off	rc=0	{"sessions":2,"max_sessions":0,"admit":true,"room":14}	held=0 reserve=0 inflight=0
admit-mem-unreadable	rc=0	{"sessions":2,"max_sessions":0,"admit":true}	held=0 reserve=0 inflight=0
admit-total-zero	rc=0	{"sessions":2,"max_sessions":0,"admit":true}	held=0 reserve=0 inflight=0
admit-cost-pinned	rc=0	{"sessions":2,"max_sessions":0,"admit":true,"room":5}	held=0 reserve=0 inflight=0
admit-no-agents	rc=0	{"sessions":2,"max_sessions":0,"admit":true,"room":16}	held=0 reserve=0 inflight=0
mem-critical	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"内存紧张","room":0}	held=1 reserve=0 inflight=0
mem-warn	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"内存紧张","room":4}	held=1 reserve=0 inflight=0
mem-floor	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"内存紧张","room":0}	held=1 reserve=0 inflight=0
mem-old-rule	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"内存紧张"}	held=1 reserve=0 inflight=0
mem-and-cpu	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"内存紧张","room":0}	held=1 reserve=0 inflight=0
mem-level-only	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"内存紧张"}	held=1 reserve=0 inflight=0
cpu-busy	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"负载过高（CPU 92%）","room":13}	held=0 reserve=0 inflight=0
cpu-busy-knob	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"负载过高（CPU 60%）","room":13}	held=0 reserve=0 inflight=0
cpu-busy-max-knob	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"负载过高（CPU 60%）","room":13}	held=0 reserve=0 inflight=0
cpu-hard-cap	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"负载过高（负载 6.00/核，上限 5.00）","room":13}	held=0 reserve=0 inflight=0
cpu-hard-cap-knob	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"负载过高（负载 3.10/核，上限 3.00）","room":13}	held=0 reserve=0 inflight=0
cpu-hard-cap-off	rc=0	{"sessions":2,"max_sessions":0,"admit":true,"room":14}	held=0 reserve=0 inflight=0
cpu-load-no-busy	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"负载过高（负载 1.60/核）","room":13}	held=0 reserve=0 inflight=0
cpu-load-knob	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"负载过高（负载 1.20/核）","room":13}	held=0 reserve=0 inflight=0
cpu-busy-empty	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"负载过高（负载 1.60/核）","room":13}	held=0 reserve=0 inflight=0
cpu-busy-over-one	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"负载过高（CPU 100%）","room":13}	held=0 reserve=0 inflight=0
cgroup-throttled	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"负载过高","room":13}	held=0 reserve=0 inflight=0
cgroup-share	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"负载过高","room":13}	held=0 reserve=0 inflight=0
cgroup-under	rc=0	{"sessions":2,"max_sessions":0,"admit":true,"room":14}	held=0 reserve=0 inflight=0
cgroup-pod-advice	rc=0	{"sessions":2,"max_sessions":0,"admit":true,"room":14}	held=0 reserve=0 inflight=0
cgroup-pod-hold	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"负载过高","room":13}	held=0 reserve=0 inflight=0
room-advice	rc=0	{"sessions":2,"max_sessions":0,"admit":true,"room":2}	held=1 reserve=1 inflight=0
room-strict	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"内存紧张","room":0}	held=1 reserve=1 inflight=0
room-recovered	rc=0	{"sessions":2,"max_sessions":0,"admit":true,"room":5}	held=0 reserve=1 inflight=0
room-below-floor	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"内存紧张","room":0}	held=1 reserve=1 inflight=0
hold-made-by-this-read	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"内存紧张","room":0}	held=1 reserve=0 inflight=0
hold-cleared-by-this-read	rc=0	{"sessions":2,"max_sessions":0,"admit":true,"room":4}	held=0 reserve=0 inflight=0
hold-kept-under-cpu	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"负载过高（CPU 92%）","room":2}	held=1 reserve=0 inflight=0
hyst-knob	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"内存紧张","room":0}	held=1 reserve=0 inflight=0
floor-knobs	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"内存紧张","room":0}	held=1 reserve=0 inflight=0
reserve-mixed	rc=0	{"sessions":2,"max_sessions":0,"admit":true,"room":12}	held=0 reserve=3 inflight=0
reserve-mixed-tight	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"内存紧张","room":0}	held=1 reserve=3 inflight=0
reserve-mixed-strict	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"内存紧张","room":0}	held=1 reserve=3 inflight=0
reserve-settle-knob	rc=0	{"sessions":2,"max_sessions":0,"admit":true,"room":12}	held=0 reserve=4 inflight=0
inflight-over-reserved	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"内存紧张","room":0}	held=1 reserve=1 inflight=3
reading-admit	rc=0	{"sessions":2,"max_sessions":0,"admit":true,"room":14}	held=0 reserve=0 inflight=0
reading-cpu-busy	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"负载过高（CPU 92%）","room":13}	held=0 reserve=0 inflight=0
reading-mem-warn	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"内存紧张","room":4}	held=1 reserve=0 inflight=0
reading-room-advice	rc=0	{"sessions":2,"max_sessions":0,"admit":true,"room":1}	held=0 reserve=0 inflight=0
cap-at	rc=0	{"sessions":2,"max_sessions":2,"admit":true,"room":14}	held=0 reserve=0 inflight=0
cap-over	rc=0	{"sessions":2,"max_sessions":1,"admit":true,"room":14}	held=0 reserve=0 inflight=0
cap-garbled	rc=0	{"sessions":2,"max_sessions":0,"admit":true,"room":14}	held=0 reserve=0 inflight=0
cap-and-tight	rc=0	{"sessions":2,"max_sessions":2,"admit":false,"admit_why":"内存紧张","room":0}	held=1 reserve=0 inflight=0
gate-off	rc=0	{"sessions":2,"max_sessions":0,"admit":true}	held=0 reserve=0 inflight=0
drill	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"演练","room":13}	held=0 reserve=0 inflight=0
drill-tight	rc=0	{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"演练","room":0}	held=0 reserve=0 inflight=0
garbled-knobs	rc=0	{"sessions":2,"max_sessions":0,"admit":true,"room":14}	held=0 reserve=0 inflight=0
float-mem	rc=0	{"sessions":2,"max_sessions":0,"admit":true}	held=0 reserve=0 inflight=0
zero-padded-mem	rc=0	{"sessions":2,"max_sessions":0,"admit":true,"room":14}	held=0 reserve=0 inflight=0
say-admit	rc=0		held=0 reserve=0 inflight=0
say-mem-critical	rc=1	machine memory tight — 暂停开新：内存紧张 (pressure critical, 5% free, floor 15%; room for 0 more at ~600 MB each: 800 MB available, 2400 MB kept back, 0 admitted not yet counted (0 still opening)): new sessions are held until it drops; running ones are untouched — retry later, or FLEET_ADMIT=0 to override	held=1 reserve=0 inflight=0
say-mem-warn	rc=1	machine memory tight — 暂停开新：内存紧张 (pressure warn, 40% free, floor 15%; room for 6 more at ~600 MB each: 6400 MB available, 2400 MB kept back, 0 admitted not yet counted (0 still opening)): new sessions are held until it drops; running ones are untouched — retry later, or FLEET_ADMIT=0 to override	held=1 reserve=0 inflight=0
say-mem-old-rule	rc=1	machine memory tight — 暂停开新：内存紧张 (pressure normal, 9% free, floor 15%): new sessions are held until it drops; running ones are untouched — retry later, or FLEET_ADMIT=0 to override	held=1 reserve=0 inflight=0
say-room-advice-held	rc=1	machine memory tight — 暂停开新：内存紧张 (pressure normal, 25% free, floor 15%; room for 0 more at ~882 MB each: 4096 MB available, 2457 MB kept back + 1024 MB until it recovers, 3 admitted not yet counted (2 still opening); at normal pressure it admits while 4096 − 2457 − 2 × 882 > 0, and that is -125): new sessions are held until it drops; running ones are untouched — retry later, or FLEET_ADMIT=0 to override	held=1 reserve=3 inflight=0
say-room-strict	rc=1	machine memory tight — 暂停开新：内存紧张 (pressure normal, 25% free, floor 15%; room for 0 more at ~882 MB each: 4096 MB available, 2457 MB kept back + 1024 MB until it recovers, 1 admitted not yet counted (0 still opening)): new sessions are held until it drops; running ones are untouched — retry later, or FLEET_ADMIT=0 to override	held=1 reserve=1 inflight=0
say-room-advice	rc=0		held=1 reserve=1 inflight=0
say-guide	rc=0		held=1 reserve=1 inflight=0
say-cpu-busy	rc=1	machine cpu busy — 暂停开新：负载过高 (CPU busy 92% over FLEET_ADMIT_CPU_BUSY=0.8; load 1.00/core): new sessions are held until it drops; running ones are untouched — retry later, or FLEET_ADMIT=0 to override	held=0 reserve=0 inflight=0
say-cpu-busy-pct-knob	rc=1	machine cpu busy — 暂停开新：负载过高 (CPU busy 93% over FLEET_ADMIT_CPU_BUSY=0.333333; load 1.00/core): new sessions are held until it drops; running ones are untouched — retry later, or FLEET_ADMIT=0 to override	held=0 reserve=0 inflight=0
say-cpu-hard-cap	rc=1	machine load extreme — 暂停开新：负载过高 (load 6.00/core over the hard cap FLEET_ADMIT_LOAD_HARD_PER_CORE=5.00, CPU busy 40%; base 5, processes ?, threads ?): new sessions are held until it drops; running ones are untouched — retry later, or FLEET_ADMIT=0 to override	held=0 reserve=0 inflight=0
say-cpu-hard-cap-knob	rc=1	machine load extreme — 暂停开新：负载过高 (load 3.10/core over the hard cap FLEET_ADMIT_LOAD_HARD_PER_CORE=3.00, CPU busy 40%; base 3, processes ?, threads ?): new sessions are held until it drops; running ones are untouched — retry later, or FLEET_ADMIT=0 to override	held=0 reserve=0 inflight=0
say-cpu-load	rc=1	machine load high — 暂停开新：负载过高 (1.60/core, over FLEET_ADMIT_LOAD_PER_CORE=1.5; no CPU-busy reading): new sessions are held until it drops; running ones are untouched — retry later, or FLEET_ADMIT=0 to override	held=0 reserve=0 inflight=0
say-cpu-load-knob	rc=1	machine load high — 暂停开新：负载过高 (1.30/core, over FLEET_ADMIT_LOAD_PER_CORE=1; no CPU-busy reading): new sessions are held until it drops; running ones are untouched — retry later, or FLEET_ADMIT=0 to override	held=0 reserve=0 inflight=0
say-cgroup-throttled	rc=1	container cpu busy — 暂停开新：负载过高 (1.51 of 1.00 cores used, 59% throttled over the last 60s; over FLEET_ADMIT_CPU_SHARE=0.9 or FLEET_ADMIT_CPU_THROTTLE=25%): new sessions are held until it drops; running ones are untouched — retry later, or FLEET_ADMIT=0 to override	held=0 reserve=0 inflight=0
say-cgroup-share	rc=1	container cpu busy — 暂停开新：负载过高 (0.95 of 1.00 cores used, 0% throttled; over FLEET_ADMIT_CPU_SHARE=0.8 or FLEET_ADMIT_CPU_THROTTLE=40%): new sessions are held until it drops; running ones are untouched — retry later, or FLEET_ADMIT=0 to override	held=0 reserve=0 inflight=0
say-cgroup-pod	rc=0		held=0 reserve=0 inflight=0
say-drill	rc=1	machine held by the drill — 暂停开新：演练 (FLEET_ADMIT_FORCE_FULL=1): this spawn reads the machine as full	held=0 reserve=0 inflight=0
say-off	rc=0		held=0 reserve=0 inflight=0
GOLDEN
if ! cmp -s "$WORK/golden" "$WORK/actual"; then
  st_fail "A: the capacity read is not byte for byte the pinned one" "$(diff "$WORK/golden" "$WORK/actual" | cat -v | head -20)"
fi
st_ok "A: $(grep -c . "$WORK/actual") readings, every verdict — byte for byte the pre-change read, and what it left behind"

# --- B: one probe of each kind a read; an unset seam probes every time ------------------
MEMLOG="$WORK/mem.log"; PSLOG="$WORK/ps.log"
MEMSTUB="echo m >> '$MEMLOG'; echo 1 66 5 6"
PSCOUNT="echo p >> '$PSLOG'; $PSSTUB"
n() { grep -c . "$1" 2>/dev/null || true; }
fresh; : > "$G/admit-reserve/a.ok.1"; : > "$MEMLOG"; : > "$PSLOG"
out=$(env "FLEET_MEM_PROBE_CMD=$MEMSTUB" "FLEET_MEM_PS_CMD=$PSCOUNT" "$L 0.50" bash "$READ" capacity)
st_eq "B: the counted read is the read" '{"sessions":2,"max_sessions":0,"admit":true,"room":14}' "$out"
st_eq "B: one read probes memory once (it was 2)" 1 "$(n "$MEMLOG")"
st_eq "B: one read takes the ps once (it was 2)" 1 "$(n "$PSLOG")"
# the lib alone, no seam: every pass probes for itself — a spawner, the doctor
: > "$MEMLOG"; : > "$PSLOG"
out=$(env "FLEET_MEM_PROBE_CMD=$MEMSTUB" "FLEET_MEM_PS_CMD=$PSCOUNT" "$L 0.50" bash -c '
  . "$1/fleet-lib.sh"; fleet_machine_admit; printf "%s|" "$?"; fleet_machine_headroom; fleet_machine_headroom' _ "$BIN")
st_eq "B: no seam — the gate and the room as ever" '0|12 600 10560 2400 1 0 200 3 0
12 600 10560 2400 1 0 200 3 0' "$out"
st_eq "B: no seam — each pass probes memory (gate, room, room)" 3 "$(n "$MEMLOG")"
st_eq "B: no seam — each pass takes the ps" 3 "$(n "$PSLOG")"
# a seam that is set is what the pass reads; `-` says «asked, none»; empty = ask
out=$(env "FLEET_MEM_PROBE_CMD=$MEMSTUB" "$L 0.50" bash -c '
  . "$1/fleet-lib.sh"
  fleet_admit_reserved; fleet_admit_pending
  _FLEET_ADMIT_PRE_ROWS="live	7	1	/x
ok	ok	1	/y
self	9	1	/z"; fleet_admit_reserved; fleet_admit_pending
  _FLEET_ADMIT_PRE_ROWS=-; fleet_admit_reserved; fleet_admit_pending
  _FLEET_ADMIT_PRE_ROWS=""; fleet_admit_reserved
  _FLEET_ADMIT_PRE_INFLIGHT=5; fleet_admit_reserved; fleet_admit_pending
  _FLEET_ADMIT_PRE_INFLIGHT=""; fleet_admit_pending' _ "$BIN" | paste -sd, -)
st_eq "B: the rows and in-flight seams — unset asks, set is read, - is none, empty asks" '1,0,2,1,0,0,1,5,5,0' "$out"
st_ok "B: one probe of each kind a read; an unset seam probes live, as before"

# --- C: nothing outlives a read ----------------------------------------------------------
printf '1 66 5 6\n' > "$WORK/reading"
fresh
r1=$(env "FLEET_MEM_PROBE_CMD=cat '$WORK/reading'" "$L 0.50" bash "$READ" capacity)
printf '4 5 97 0\n' > "$WORK/reading"
r2=$(env "FLEET_MEM_PROBE_CMD=cat '$WORK/reading'" "$L 0.50" bash "$READ" capacity)
printf '1 66 5 6\n' > "$WORK/reading"
r3=$(env "FLEET_MEM_PROBE_CMD=cat '$WORK/reading'" "$L 0.50" bash "$READ" capacity)
st_eq "C: the first read admits" '{"sessions":2,"max_sessions":0,"admit":true,"room":14}' "$r1"
st_eq "C: the reading moved — the next read holds" '{"sessions":2,"max_sessions":0,"admit":false,"admit_why":"内存紧张","room":0}' "$r2"
st_eq "C: and admits again when it drops (the hold's hysteresis cleared by the read)" "$r1" "$r3"
if grep -nE '^[^#]*export[^#]*_FLEET_ADMIT_PRE_' "$BIN/fleet-control-read.sh" "$BIN/fleet-lib.sh" >/dev/null; then
  st_fail "C: a _FLEET_ADMIT_PRE_ seam is exported — a child would read a stale machine"
fi
st_ok "C: no reading is kept between reads, no seam leaves the process"

# --- D: the fork budget ------------------------------------------------------------------
# every command on PATH → one counter: a line per exec, then the real one (a `$(…)`
# subshell is a process too and is NOT counted here — ~145 → ~60 a read with them).
# TODO: use the shared exec counter in bin/selftest-lib.sh once it lands there (the
# same shim as bin/inventory-forks-selftest.sh leg D, copied in place meanwhile).
CNT="$WORK/cnt"; mkdir -p "$CNT"
cat > "$CNT/.count" <<'COUNT'
#!/bin/sh
n=${0##*/}; echo "$n" >> "$CNT_LOG"
IFS=:
for d in $PATH; do
  [ "$d" = "$CNT_DIR" ] && continue
  [ -x "$d/$n" ] && [ ! -d "$d/$n" ] && exec "$d/$n" "$@"
done
exit 127
COUNT
chmod +x "$CNT/.count"
python3 - "$CNT" <<'PY'
import os, sys
cnt = sys.argv[1]; seen = set()
for d in os.environ["PATH"].split(":"):
    if not os.path.isdir(d) or os.path.realpath(d) == os.path.realpath(cnt): continue
    for f in os.listdir(d):
        p = os.path.join(d, f)
        if f in seen or f.startswith(".") or os.path.isdir(p) or not os.access(p, os.X_OK): continue
        seen.add(f); os.symlink(os.path.join(cnt, ".count"), os.path.join(cnt, f))
PY
execs() {   # [VAR=val …] → how many commands one whole read ran; its output in $WORK/counted
  [ -z "${CAP_FORK_LOG:-}" ] || [ ! -s "$WORK/cnt.log" ] || { cat "$WORK/cnt.log"; echo --; } >> "$CAP_FORK_LOG"
  : > "$WORK/cnt.log"
  env "$@" CNT_LOG="$WORK/cnt.log" CNT_DIR="$CNT" PATH="$CNT:$PATH" bash "$READ" capacity > "$WORK/counted" 2>/dev/null \
    || st_fail "D: the counted read exited $?"
  grep -c . "$WORK/cnt.log"
}
top() { sort "$WORK/cnt.log" | uniq -c | sort -rn | head -8; }
BUDGET="${CAP_FORK_BUDGET:-12}"
# what runs every 20 s: a managed login's read, its readings off machine.json
mjson '1 66 5 6' 16000 1.00 0.400
fresh
plain=$(execs FLEET_MACHINE_TASKS=off FLEET_MEM_TOTAL_MB=)
st_eq "D: the counted read is the read" '{"sessions":2,"max_sessions":0,"admit":true,"room":14}' "$(cat "$WORK/counted")"
[ "$plain" -le "$BUDGET" ] || st_fail "D: fork budget — a read ran $plain external commands, want ≤ $BUDGET (it was 60, then 17)" "$(top)"
# the books not empty — three reservations, three spawns in flight: each file's
# age is asked ONCE a read (a stat, two where GNU's spelling is tried first), not
# once a pass (it was 8 commands a file)
fresh; : > "$G/admit-reserve/a.ok.1"; : > "$G/admit-reserve/b.$LIVE.2"; : > "$G/admit-reserve/d.name.4"
: > "$G/spawn-inflight/x.1"; : > "$G/spawn-inflight/x.2"; : > "$G/spawn-inflight/y.3"
booked=$(execs FLEET_MACHINE_TASKS=off FLEET_MEM_TOTAL_MB=)
st_eq "D: the booked read is the read" '{"sessions":2,"max_sessions":0,"admit":true,"room":11}' "$(cat "$WORK/counted")"
[ "$booked" -le $((plain + 14)) ] || st_fail "D: 3 reservations + 3 in flight cost $((booked - plain)) more commands ($plain → $booked), want ≤ 14 (a find a book, 12 stats): the books are read once a pass again" "$(top)"
st_ok "D: fork budget — $plain external commands a read, ≤ $BUDGET ($booked with 3 reservations + 3 in flight)"

# --- E: the true process count -------------------------------------------------------------
# D's shim sees an exec through PATH; a `$(…)`, a pipeline stage or a `( )` that
# runs only builtins is a process it never sees, and those were three quarters
# of a read (67 processes where D counted 17 commands). So the kernel's own pid
# counter is read across one whole read (st_proc_budget: two no-op forks a probe,
# nothing intercepted). Others' forks only ever add to a reading, so the least of
# 5 within the budget proves it on any host; one over it is a failure only when
# three reads between quiet windows are all over, and is reported otherwise.
PROCS="${CAP_PROC_BUDGET:-28}"
fresh
st_proc_budget "$PROCS" 5 env FLEET_MACHINE_TASKS=off FLEET_MEM_TOTAL_MB= bash "$READ" capacity; verdict=$?
procs=$ST_PROCS
[ -n "$procs" ] || st_fail "E: the pid counter gave no reading"
if [ "$verdict" = 0 ]; then
  st_ok "E: true process count — $procs processes a read, subshells included, ≤ $PROCS (it was 67)"
elif [ "$verdict" = 1 ]; then
  st_fail "E: a managed login's read created $procs processes on a quiet host, want ≤ $PROCS (it was 67): a subshell a reading is back"
else
  st_ok "E: true process count — at most $procs processes a read (NOT asserted against $PROCS: the host is busy, others' forks are in the count)"
fi

# --- F: what a read leaves on disk -----------------------------------------------------------
# Leg A pins the three books (the hold file, the reservations, the in-flight
# markers). Everything else a read writes, pinned from the read before the
# change: the job lock it runs under (fleet_job_guard), and nothing more — no
# cache of its own, no log line; a hold adds the hold file and only that.
wrote() {   # [VAR=val …] → the files under the sandbox after one read on a fresh state
  fresh; rm -rf "${WORK:?}/conf/job-locks" "${WORK:?}/conf/global" "${WORK:?}/conf/logs" "${WORK:?}/home"; mkdir -p "$WORK/home"
  env "$@" bash "$READ" capacity >/dev/null 2>&1
  (cd "$WORK" && find ./conf ./home ./t -type f ! -name conf ! -name machine.json | LC_ALL=C sort | tr '\n' ' ')
}
st_eq "F: an admitting read leaves its job lock" './conf/job-locks/capacity.lock ' \
  "$(wrote FLEET_MACHINE_TASKS=off FLEET_MEM_TOTAL_MB=)"
st_eq "F: a holding read leaves its job lock and the hold" './conf/job-locks/capacity.lock ./t/.claude-dash/global/admit-held ' \
  "$(wrote "$M 4 5 97 0" "$L 0.50")"
rm -rf "$WORK/conf/cluster"
st_ok "F: a read leaves its job lock (and a hold its hold file) — no cache, no log"

printf 'capacity-read-selftest: all green\n'
