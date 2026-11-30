#!/bin/bash
# selftest-proc-count-selftest.sh — the process counter in bin/selftest-lib.sh
# (st_proc_count · st_proc_quiet · st_proc_over · st_proc_budget · st_proc_sure ·
# st_proc_exact) is a BOUND: whatever else forks on the host, a reading is never
# below what the command itself created, so `reading ≤ budget` is proof — and a
# reading over a budget fails a test only when the host was quiet around it.
#
#   A. noise    — a command that forks exactly K no-ops, measured 40 times beside a
#                 neighbour that forks a burst whenever the command finishes (a
#                 watcher reacting to what it wrote), and 40 times beside one that
#                 forks bursts on its own clock: no reading is below K. (The first
#                 version subtracted a second measured interval, the one right
#                 after the command; a burst landing there came OFF its count.)
#   B. quiet    — while a neighbour forks a small burst every 0.6 s, st_proc_quiet
#                 says NO, twice. (The least of four 0.4 s samples found the gap
#                 between two bursts and said yes.)
#   C. formula  — on a scripted pid counter: one reading is after − before − the
#                 probe's own 2 and nothing else; the least of the tries; a wrapped
#                 counter is no reading; the quiet window's arithmetic.
#   D. verdict  — on a scripted counter and scripted quiet windows: a reading at or
#                 under the budget is «within» with no quiet asked; over it is
#                 «over for sure» only on three runs with a quiet window before and
#                 after each; one run inside the budget ends it as «within»; a host
#                 that is never quiet is «cannot tell» after three windows, and
#                 nothing was run for it.
#   E. the host — real forks, no noise: K no-ops never read below K; on a host that
#                 really is quiet they read exactly K (which pins the probe's cost
#                 on this OS and shell), a budget of K − 1 is «over for sure» and a
#                 budget of K is «within». A busy host: reported, not asserted.
#
# The neighbour (noise.py) is bounded four ways: a fixed number of forks it never
# exceeds, one child alive at a time (each is reaped before the next), a kernel
# alarm armed before its first fork, and a process cap on its own shell; the test
# kills it on EXIT / INT / TERM as well. PROC_COUNT_LIB=<file> runs the legs
# against another copy of the library (the old one reds on A).
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
LIB="${PROC_COUNT_LIB:-$BIN/selftest-lib.sh}"
# shellcheck source=bin/selftest-lib.sh
. "$LIB"
st_need python3

WORK=$(mktemp -d "${TMPDIR:-/tmp}/proc-count.XXXXXX") || exit 2
NOISE=''
noise_stop() {
  [ -n "$NOISE" ] || return 0
  kill "$NOISE" 2>/dev/null; wait "$NOISE" 2>/dev/null
  NOISE=''
}
bye() { noise_stop; rm -rf "$WORK"; }
trap bye EXIT
trap 'exit 130' INT TERM

cat > "$WORK/noise.py" <<'PYEOF'
# noise.py <max forks> <burst> <gap secs> <deadline secs> <count file> [<fifo>]
# Forks <burst> no-op children one after another (each reaped before the next:
# never more than one alive), sleeps <gap>, and again — until <max forks> were
# made or <deadline> passed. With a <fifo> it waits for a byte on it before each
# burst (<gap> is then how long after the byte the burst starts). The alarm is the
# kernel's: it ends this process whatever became of the test that started it.
import os, signal, sys, time
cap, burst, gap, secs, out = int(sys.argv[1]), int(sys.argv[2]), float(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
signal.alarm(secs)
end = time.time() + secs
made = 0
fifo = os.open(sys.argv[6], os.O_RDWR) if len(sys.argv) > 6 else -1
with open(out, "w") as f:
    f.write("0\n")
while made < cap and time.time() < end:
    if fifo >= 0:
        os.read(fifo, 1)
        time.sleep(gap)
    for _ in range(min(burst, cap - made)):
        pid = os.fork()
        if pid == 0:
            os._exit(0)
        os.waitpid(pid, 0)
        made += 1
    with open(out + ".tmp", "w") as f:
        f.write("%d\n" % made)
    os.rename(out + ".tmp", out)
    if fifo < 0:
        time.sleep(gap)
PYEOF
# noise_start <max forks> <burst> <gap> <deadline> [<fifo>]: the neighbour, once it is up
noise_start() {
  local n i=0
  rm -f "$WORK/made"
  n=$(ps -u "$(id -u)" 2>/dev/null | wc -l | tr -d ' ')
  ( case "$n" in ''|*[!0-9]*) ;; *) ulimit -u $((n + 64)) 2>/dev/null || true ;; esac
    exec python3 "$WORK/noise.py" "$1" "$2" "$3" "$4" "$WORK/made" ${5:+"$5"} ) >/dev/null 2>&1 &
  NOISE=$!
  while [ ! -s "$WORK/made" ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
  [ -s "$WORK/made" ] || st_fail "the noise generator never started"
}
made() { cat "$WORK/made" 2>/dev/null || echo 0; }

K=7
forks() {   # forks <n>: exactly n processes, one after another, nothing else
  local n=$1
  while [ "$n" -gt 0 ]; do /bin/sh -c :; n=$((n - 1)); done
}

# ---- A: a neighbour's burst never comes off the count -----------------------------------------
ST_LEG=A
mkfifo "$WORK/ping" || st_fail "no fifo"
exec 9<> "$WORK/ping"
forks_ping() { forks "$1"; printf x >&9; }   # …and tell the neighbour it is done (a write, no process)
beside() {   # beside <what> <cmd>...: 40 measurements of it beside the running neighbour, none below K
  local what=$1 m0 m1 low='' i=0; shift
  m0=$(made)
  while [ "$i" -lt 40 ]; do
    i=$((i + 1))
    st_proc_count 3 "$@" || continue
    if [ -z "$low" ] || [ "$ST_PROCS" -lt "$low" ]; then low=$ST_PROCS; fi
    [ "$ST_PROCS" -ge "$K" ] || st_fail "a command that forks exactly $K read $ST_PROCS beside $what (measurement $i of 40): a reading must never be below the command's own count"
  done
  m1=$(made)
  noise_stop
  [ -n "$low" ] || st_fail "no reading in 40 measurements beside $what"
  [ $((m1 - m0)) -ge 100 ] || st_fail "$what made only $((m1 - m0)) forks across the measurements — the leg measured nothing"
  st_ok "A: $K forks never read below $K across 40 measurements beside $what ($((m1 - m0)) forks of its own; the least reading: $low)"
}
noise_start 6000 25 0.001 25 "$WORK/ping"
beside "a neighbour that forks 25 when the command finishes" forks_ping "$K"
noise_start 12000 30 0.004 25
beside "a neighbour that forks 30 every few ms" forks "$K"
exec 9>&-

# ---- B: the gap between two bursts is not a quiet host ----------------------------------------
ST_LEG=B
noise_start 400 12 0.6 12
for i in 1 2; do
  if st_proc_quiet; then st_fail "st_proc_quiet said yes (window $i) while a neighbour forks 12 processes every 0.6 s"; fi
done
kill -0 "$NOISE" 2>/dev/null || st_fail "the neighbour was gone before the second window — the leg measured nothing"
noise_stop
st_ok "B: a burst every 0.6 s is not quiet (the last window saw ${ST_PROC_QUIET_N:-?} processes)"

# ---- C: the formula, on a scripted counter ----------------------------------------------------
ST_LEG=C
REAL_PID=$(declare -f _st_pid); REAL_QUIET=$(declare -f st_proc_quiet)
pids() { printf '%s\n' "$@" > "$WORK/pids"; }
next_pid() {   # the next scripted pid (it runs in the probe's own subshell: the script is a file)
  local p
  { IFS= read -r p; cat > "$WORK/pids.n"; } < "$WORK/pids"
  mv "$WORK/pids.n" "$WORK/pids"; printf '%s\n' "${p:-0}"
}
eval '_st_pid() { next_pid; }'   # (eval: the library's own definition is put back after leg D)
RAN=0; ran() { RAN=$((RAN + 1)); }
pids 100 109  200 207  300 311
st_proc_count 3 ran; st_eq "three readings 7 · 5 · 9: the least" "0 5" "$? $ST_PROCS"
st_eq "…the command ran once a try" 3 "$RAN"
pids 100 102
st_proc_count 1 ran; st_eq "a command that creates nothing reads 0" "0 0" "$? $ST_PROCS"
pids 100 101  90000 12
st_proc_count 2 ran; st_eq "a counter that wrapped every time is no reading" "1 " "$? $ST_PROCS"
pids 90000 12  500 540
st_proc_count 2 ran; st_eq "…and a wrapped try is skipped, not counted" "0 38" "$? $ST_PROCS"
export ST_PROC_QUIET_SECS=0
ST_PROCS=keep
pids 100 103; st_proc_quiet; st_eq "quiet: nobody forked" "0 0" "$? $ST_PROC_QUIET_N"
pids 100 105; st_proc_quiet; st_eq "quiet: two processes in the window" "0 2" "$? $ST_PROC_QUIET_N"
pids 100 106; st_proc_quiet; st_eq "not quiet: three" "1 3" "$? $ST_PROC_QUIET_N"
pids 100 40;  st_proc_quiet; st_eq "not quiet: the counter wrapped" "1 " "$? $ST_PROC_QUIET_N"
st_eq "st_proc_quiet leaves ST_PROCS alone" keep "$ST_PROCS"
st_ok "C: a reading is after − before − 2, the least of the tries; a wrapped counter is no reading"

# ---- D: the verdict, on a scripted counter and scripted quiet windows -------------------------
ST_LEG=D
QUIETS=0
quiets() { printf '%s\n' "$@" > "$WORK/quiets"; QUIETS=0; }
next_quiet() {   # the next scripted window: y / n (none left: n)
  local q
  QUIETS=$((QUIETS + 1))
  q=$(sed -n "${QUIETS}p" "$WORK/quiets")
  [ "$q" = y ]
}
eval 'st_proc_quiet() { next_quiet; }'
# within: proved by the reading alone — no window is asked
RAN=0; pids 100 112  200 211; quiets
st_proc_budget 10 2 ran; st_eq "a reading of 9 against a budget of 10" "0 9" "$? $ST_PROCS"
st_eq "…asked no quiet window" 0 "$QUIETS"
# over for sure: 3 runs over the budget, a quiet window before and after each
RAN=0; pids 100 114  200 215  300 314  400 413  500 517; quiets y y y y
st_proc_budget 10 2 ran; st_eq "12 · 13 then 12 · 11 · 15 between quiet windows: over for sure, the least of the three" "1 11" "$? $ST_PROCS"
st_eq "…three bracketed runs after the two tries" 5 "$RAN"
st_eq "…four windows for three runs (the one after is the one before the next)" 4 "$QUIETS"
# a window that is not quiet takes its run out — and the next run needs its own window before
RAN=0; pids 100 115  200 215  300 315  400 415; quiets y n y y y y
st_proc_over 10 ran; st_eq "a run with no quiet window after it does not count" "0 13" "$? $ST_PROCS"
st_eq "…so it took four runs" 4 "$RAN"
st_eq "…and six windows" 6 "$QUIETS"
# one run inside the budget ends it: within, whatever the windows said
RAN=0; pids 100 114  200 215  300 310; quiets y y y y
st_proc_budget 10 1 ran; st_eq "12, then 13 and 8 between windows: within" "0 8" "$? $ST_PROCS"
RAN=0; pids 100 111; quiets y n
st_proc_over 10 ran; st_eq "st_proc_over says so itself (rc 2)" "2 9" "$? $ST_PROCS"
# a host that is never quiet: cannot tell, and the command was not run for it
RAN=0; pids 100 114; quiets
st_proc_budget 10 1 ran; st_eq "never quiet: cannot tell, the first reading kept" "2 12" "$? $ST_PROCS"
st_eq "…the command ran for the reading only" 1 "$RAN"
st_eq "…three windows were asked, no more (a busy host is not waited for)" 3 "$QUIETS"
# quiet before, never after: three runs, none counted
RAN=0; pids 100 120  200 222  300 319  400 421  500 523; quiets y n y n y n y n
st_proc_budget 10 1 ran; st_eq "quiet before and never after: cannot tell, the least reading seen" "2 17" "$? $ST_PROCS"
st_eq "…the reading's run and three more" 4 "$RAN"
# a quiet host whose counter wraps every time (pids handed out at random): eight runs and no ninth
RAN=0; pids 500 100  500 100  500 100  500 100  500 100  500 100  500 100  500 100  500 100; quiets y y y y y y y y y y
st_proc_over 10 ran; st_eq "no reading in eight runs: cannot tell" "1 " "$? $ST_PROCS"
st_eq "…eight runs is the end of it" 8 "$RAN"
# no reading at all
RAN=0; pids 500 100; quiets y y y y
st_proc_budget 10 1 ran; st_eq "a wrapped counter: cannot tell" "2 " "$? $ST_PROCS"
# the own count: three undisturbed readings; exact when they agree
RAN=0; pids 100 109  200 209  300 309; quiets y y y y
st_proc_exact ran; st_eq "three undisturbed readings of 7: exact" "0 7 7" "$? $ST_PROCS $ST_PROCS_HI"
RAN=0; pids 100 109  200 210  300 309; quiets y y y y
st_proc_exact ran; st_eq "7 · 8 · 7 is not exact" "1 7 8" "$? $ST_PROCS $ST_PROCS_HI"
RAN=0; pids 100 109  200 210  300 309; quiets y y y y
st_proc_sure ran; st_eq "…but it is three undisturbed readings" "0 7 8" "$? $ST_PROCS $ST_PROCS_HI"
RAN=0; pids 100 109  200 210; quiets y y n n n n n n n n
st_proc_sure ran; st_eq "one undisturbed reading is not three" "1 7 " "$? $ST_PROCS $ST_PROCS_HI"
st_ok "D: within by the reading alone; over only on three runs between quiet windows; else cannot tell"
eval "$REAL_PID"; eval "$REAL_QUIET"; unset ST_PROC_QUIET_SECS

# ---- E: this host, no noise -------------------------------------------------------------------
ST_LEG=E
st_proc_count 5 forks "$K" || st_fail "no reading"
[ "$ST_PROCS" -ge "$K" ] || st_fail "$K forks read $ST_PROCS: a probe costs less than $ST_PROC_PROBE on this OS and shell"
st_proc_count 5 forks 0 || st_fail "no reading of a command that creates nothing"
st_proc_budget 100000 3 forks "$K"; st_eq "a budget nothing reaches is within" 0 "$?"
if st_proc_exact forks "$K"; then
  st_eq "on a quiet host $K forks read exactly $K" "$K" "$ST_PROCS"
  st_proc_budget "$((K - 1))" 3 forks "$K"; st_eq "a budget of $((K - 1)) for $K forks on a quiet host: over for sure" "1" "$?"
  st_proc_budget "$K" 3 forks "$K"; st_eq "a budget of $K: within" "0 $K" "$? $ST_PROCS"
  st_ok "E: this host is quiet — $K forks read $K, a budget of $((K - 1)) is red, a budget of $K is green"
else
  st_proc_budget "$((K - 1))" 3 forks "$K"; rc=$?
  [ "$rc" != 0 ] || st_fail "a budget of $((K - 1)) for $K forks passed (reading $ST_PROCS)"
  printf 'note E: this host is busy (%s processes of others in the last 1 s window) — %s forks read %s; the exact count and the red budget are not asserted here (D asserts both on a scripted host)\n' \
    "${ST_PROC_QUIET_N:-?}" "$K" "${ST_PROCS:-?}"
fi
printf 'PASS %s: a process count is a bound no neighbour can lower\n' "${0##*/}"
