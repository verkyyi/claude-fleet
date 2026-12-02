#!/bin/bash
# fleet-admit-selftest.sh — the machine-admission gate (issue #1090, EPIC #1291 C4).
# Every path that opens a new session asks fleet_session_cap_ok; since #1090 it
# also asks fleet_machine_admit whether the MACHINE has room (memory pressure,
# avail%, load/core). Hermetic: both probes are stubbed (FLEET_MEM_PROBE_CMD,
# FLEET_LOAD_PROBE_CMD), git/gh/tmux are faked on PATH — no real memory bomb, no
# tmux server.
#
#   A. fleet_machine_admit: each reading holds on its own, with a readable reason
#      (full + --short); normal readings admit; an unreadable probe admits;
#      every knob (off / 0 / critical) and FLEET_ADMIT=0.
#   B. fleet_session_cap_ok: tight → refuses with the memory reason; FLEET_ADMIT=0
#      → byte-identical to pre-#1090 (empty stdout, rc 0; the at-capacity message
#      unchanged and still first).
#   C. dash-issue-session.sh under a tight stub → exit RC_CAP (2), the reason on
#      stderr, NO window; FLEET_ADMIT=0 on the same stub spawns.
#   D. retry: the same spawn after the reading drops succeeds (a refused caller
#      tries again later; rc 2 says "not now", never "not this issue").
#   E. continuation paths never pass the gate: crash restore, handoff.
#   F. admission is the only gate by default (issue #1831): the per-session cost
#      (median agent RSS × growth, floored, or pinned), the room it leaves above
#      the kept-back floor, a RESERVATION per admission so a burst — sequential or
#      concurrent — admits exactly the room and no more, reservations + in-flight
#      markers age out, hysteresis after a hold, and the count caps default off.
#   G. a reservation is ONE spawn's (issue #2502): void once its owner is gone
#      without confirming a window, one per owner however often it is admitted,
#      confirm keeps it, release drops it, the doctor names who holds them.
#   H. the onboarding guide passes the room estimate (issue #3472): room 0 at
#      normal pressure above the floor admits it under the strict rule
#      (FLEET_ADMIT_ROOM=hold), never an ordinary spawn there; pressure, the
#      floor, load and a standing hold still bind.
#   I. the room estimate is advice at normal pressure (issue #3479, mac-d's
#      drill 35 numbers): room 0 above the floor + reserved admits an ordinary
#      spawn and notes it; the reserved sessions, pressure and the floor still
#      hold, and FLEET_ADMIT_ROOM=hold restores the strict rule.
#   K. the CPU-busy share decides before load/core (issue #4077, a 15-core Mac's
#      numbers: 3.1/core at 40 % CPU): load high + CPU idle admits, CPU really busy
#      holds naming CPU, the hard load cap still holds, no busy reading = the old
#      load rule, the ceiling knobs and FLEET_ADMIT_LOAD_PER_CORE=0.
#   L. the admission lock is taken over only from a holder that is gone: a LIVE
#      holder past the old 10 s (eight spawns queued on a slow runner) keeps it, a
#      dead holder's or a silent one's is taken (FLEET_ADMIT_LOCK_*_TICKS shrink
#      the waits here)
#   M. a reservation confirmed (renamed <sess>.<pid>.<r> -> <sess>.ok.<r>, outside
#      the lock) while another admission counts is still counted, once: a `find`
#      on PATH lists the old name and renames it before the count reads it
#   F/G pin the strict room arithmetic, so they run with FLEET_ADMIT_ROOM=hold.
set -uo pipefail
unset FLEET_ADMIT FLEET_ADMIT_MEM_FREE_PCT FLEET_ADMIT_PRESSURE FLEET_ADMIT_LOAD_PER_CORE \
      FLEET_LOADGEN_LOAD_PER_CORE FLEET_MEM_PROBE_CMD FLEET_LOAD_PROBE_CMD \
      FLEET_ADMIT_RESERVE_MB FLEET_ADMIT_HYST_MB FLEET_ADMIT_SESSION_MB FLEET_ADMIT_SESSION_MB_MIN \
      FLEET_ADMIT_SESSION_GROWTH FLEET_ADMIT_SETTLE_SECS FLEET_MEM_TOTAL_MB FLEET_MEM_PS_CMD \
      FLEET_GLOBAL_MAX_SESSIONS FLEET_MAX_SESSIONS FLEET_MACHINE_MAX_SESSIONS \
      FLEET_CPU_BUSY_PROBE_CMD FLEET_ADMIT_CPU_BUSY FLEET_MAX_CPU_BUSY FLEET_ADMIT_LOAD_HARD_PER_CORE 2>/dev/null

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
SPAWN="$BIN/dash-issue-session.sh"
st_sandbox "${TMPDIR:-/tmp}/admit-selftest.XXXXXX"

pass=0

# The machine every leg runs on: 16000 MB of RAM and three agents of 400/200/100 MB
# (median 200 × growth 3 ⇒ ~600 MB a session) — never this box's own ps.
U=$(id -u)
PSSTUB="printf '101 1 $U 409600 01:00 claude\\n102 1 $U 204800 01:00 claude\\n103 1 $U 102400 02:00 claude\\n'"
export FLEET_MEM_TOTAL_MB=16000 FLEET_MEM_PS_CMD="$PSSTUB"

# admit <mem-stub> <load-stub> [VAR=val …] → "<rc>|<stdout>". A fresh state dir
# each call (no hold, no reservation left from the last) unless KEEP=1.
admit() {
  local m="$1" l="$2"; shift 2
  [ "${KEEP:-0}" = 1 ] || rm -rf "$WORK/t"; mkdir -p "$WORK/t"
  env "$@" FLEET_MEM_PROBE_CMD="$m" FLEET_LOAD_PROBE_CMD="$l" TMPDIR="$WORK/t" \
    bash -c 'source "$1/fleet-lib.sh"; out=$(fleet_machine_admit ${2:+"$2"}); printf "%s|%s" "$?" "$out"' _ "$BIN" "${SHORT:-}"
}

# ===== A: fleet_machine_admit ==================================================
r=$(admit 'echo 1 66 5 6' 'echo 0.50');            [ "$r" = "0|" ] || st_fail "A normal readings must admit silently (got '$r')"
r=$(admit 'echo 4 5 97 0' 'echo 0.50')
case "$r" in 1\|*内存紧张*critical*5%\ free*) ;; *) st_fail "A critical pressure must hold with a readable reason (got '$r')" ;; esac
r=$(admit 'echo 2 40 5 0' 'echo 0.50');            case "$r" in 1\|*pressure\ warn*) ;; *) st_fail "A warn pressure holds by default (got '$r')" ;; esac
r=$(admit 'echo 1 9 5 0' 'echo 0.50');             case "$r" in 1\|*9%\ free,\ floor\ 15%*) ;; *) st_fail "A avail% under the floor holds (got '$r')" ;; esac
r=$(admit 'echo 1 66 5 6' 'echo 1.60')
case "$r" in 1\|*负载过高*1.60/core*FLEET_ADMIT_LOAD_PER_CORE=1.5*) ;; *) st_fail "A load over the default 1.5/core holds (#1831: 2 never fired) (got '$r')" ;; esac
r=$(admit 'echo 1 66 5 6' 'echo 1.30');            [ "$r" = "0|" ] || st_fail "A 1.3/core (a normal busy afternoon) must admit (got '$r')"
r=$(admit 'echo 1 66 5 6' 'echo 1.30' FLEET_LOADGEN_LOAD_PER_CORE=1)
case "$r" in 1\|*FLEET_ADMIT_LOAD_PER_CORE=1*) ;; *) st_fail "A load bound defaults to FLEET_LOADGEN_LOAD_PER_CORE when set (got '$r')" ;; esac
r=$(SHORT=--short admit 'echo 4 5 97 0' 'echo 0.5'); [ "$r" = "1|暂停开新：内存紧张" ] || st_fail "A --short memory tag (got '$r')"
r=$(SHORT=--short admit 'echo 1 66 5 6' 'echo 9');   [ "$r" = "1|暂停开新：负载过高（负载 9/核）" ] || st_fail "A --short load tag names the reading (got '$r')"
r=$(admit 'true' 'true');                          [ "$r" = "0|" ] || st_fail "A unreadable probes must admit (got '$r')"
# the drill switch (T672): full whatever the readings, even with the gate off
r=$(admit 'echo 1 66 5 6' 'echo 0.50' FLEET_ADMIT_FORCE_FULL=1 FLEET_ADMIT=0)
case "$r" in 1\|*暂停开新：演练*FLEET_ADMIT_FORCE_FULL=1*) ;; *) st_fail "A FLEET_ADMIT_FORCE_FULL=1 holds, naming the drill (got '$r')" ;; esac
r=$(SHORT=--short admit 'echo 1 66 5 6' 'echo 0.50' FLEET_ADMIT_FORCE_FULL=1); [ "$r" = "1|暂停开新：演练" ] || st_fail "A --short drill tag (got '$r')"
r=$(admit 'echo 2 40 5 0' 'echo 0.5' FLEET_ADMIT_PRESSURE=critical); [ "$r" = "0|" ] || st_fail "A PRESSURE=critical admits a warn (got '$r')"
r=$(admit 'echo 4 40 5 0' 'echo 0.5' FLEET_ADMIT_PRESSURE=off);      [ "$r" = "0|" ] || st_fail "A PRESSURE=off ignores the level (got '$r')"
r=$(admit 'echo 1 10 5 0' 'echo 0.5' FLEET_ADMIT_MEM_FREE_PCT=0 FLEET_ADMIT_RESERVE_MB=0); [ "$r" = "0|" ] || st_fail "A MEM_FREE_PCT=0 + RESERVE_MB=0 turn the floor off (got '$r')"
r=$(admit 'echo 1 10 5 0' 'echo 0.5' FLEET_ADMIT_MEM_FREE_PCT=0)
case "$r" in 1\|*2048\ MB\ kept\ back*) ;; *) st_fail "A with the % floor off the absolute FLEET_ADMIT_RESERVE_MB still keeps 2 GB back (got '$r')" ;; esac
r=$(admit 'echo 1 66 5 0' 'echo 9' FLEET_ADMIT_LOAD_PER_CORE=0);     [ "$r" = "0|" ] || st_fail "A LOAD_PER_CORE=0 turns the load bound off (got '$r')"
r=$(admit 'echo 4 5 97 0' 'echo 9' FLEET_ADMIT=0);                   [ "$r" = "0|" ] || st_fail "A FLEET_ADMIT=0 admits whatever the readings (got '$r')"
st_pass "A fleet_machine_admit: memory pressure / avail% / load each hold with a reason; knobs + FLEET_ADMIT=0"

# ===== K: CPU busy before load/core (issue #4077) ================================
# busy <cpu-stub> <load-stub> [VAR=val …]: admit with a CPU-busy stub beside the load one
busy() { local c="$1"; shift; admit 'echo 1 66 5 6' "$@" FLEET_CPU_BUSY_PROBE_CMD="$c"; }
r=$(busy 'echo 0.40' 'echo 3.10');                [ "$r" = "0|" ] || st_fail "K load 3.1/core with CPU 40 % busy must admit (got '$r')"
r=$(busy 'echo 0.92' 'echo 3.10')
case "$r" in 1\|*'machine cpu busy'*负载过高*'CPU busy 92% over FLEET_ADMIT_CPU_BUSY=0.8'*'load 3.10/core'*) ;; *) st_fail "K CPU 92 % busy must hold, naming the CPU reading (got '$r')" ;; esac
r=$(busy 'echo 0.92' 'echo 0.30');                case "$r" in 1\|*'CPU busy 92%'*) ;; *) st_fail "K CPU busy holds however low the load (got '$r')" ;; esac
r=$(SHORT=--short busy 'echo 0.92' 'echo 3.10');  [ "$r" = "1|暂停开新：负载过高（CPU 92%）" ] || st_fail "K --short names the CPU reading (got '$r')"
r=$(busy 'echo 0.40' 'echo 6.20')
case "$r" in 1\|*'machine load extreme'*'6.20/core over the hard cap FLEET_ADMIT_LOAD_HARD_PER_CORE=5'*'CPU busy 40%'*) ;; *) st_fail "K load past the 5/core hard cap holds even with CPU idle (got '$r')" ;; esac
r=$(SHORT=--short busy 'echo 0.40' 'echo 6.20');  [ "$r" = "1|暂停开新：负载过高（负载 6.20/核，上限 5.00）" ] || st_fail "K --short hard cap names the load (got '$r')"
r=$(busy 'echo 0.40' 'echo 6.20' FLEET_ADMIT_LOAD_HARD_PER_CORE=0); [ "$r" = "0|" ] || st_fail "K HARD_PER_CORE=0 turns the cap off (got '$r')"
r=$(busy 'true' 'echo 1.60')
case "$r" in 1\|*'machine load high'*'1.60/core, over FLEET_ADMIT_LOAD_PER_CORE=1.5; no CPU-busy reading'*) ;; *) st_fail "K no busy reading falls back to the load rule (got '$r')" ;; esac
r=$(busy 'echo 0.50' 'echo 3.10' FLEET_ADMIT_CPU_BUSY=0.45); case "$r" in 1\|*'FLEET_ADMIT_CPU_BUSY=0.45'*) ;; *) st_fail "K FLEET_ADMIT_CPU_BUSY sets the ceiling (got '$r')" ;; esac
r=$(busy 'echo 0.50' 'echo 3.10' FLEET_MAX_CPU_BUSY=45%);    case "$r" in 1\|*'FLEET_ADMIT_CPU_BUSY=0.45'*) ;; *) st_fail "K the ceiling defaults to FLEET_MAX_CPU_BUSY (a percent too) (got '$r')" ;; esac
r=$(busy 'echo 0.99' 'echo 9' FLEET_ADMIT_LOAD_PER_CORE=0);  [ "$r" = "0|" ] || st_fail "K LOAD_PER_CORE=0 turns every CPU reading off (got '$r')"
r=$(busy 'echo garbage' 'echo 3.10');             case "$r" in 1\|*'no CPU-busy reading'*) ;; *) st_fail "K an unreadable busy reading is no reading (got '$r')" ;; esac
# the reading the machine-reading task publishes is read like the others
mkdir -p "$WORK/mr/cluster"
printf '{\n"ts": %s,\n"load_per_core": "3.10",\n"cpu_busy": "0.400"\n}\n' "$(date +%s)" > "$WORK/mr/cluster/machine.json"
r=$(env FLEET_MACHINE_TASKS=off FLEET_CONF_DIR="$WORK/mr" FLEET_MEM_PROBE_CMD='echo 1 66 5 6' TMPDIR="$WORK/t" \
      bash -c 'source "$1/fleet-lib.sh"; printf "%s/%s" "$(_fleet_cpu_busy)" "$(_fleet_load_per_core)"; fleet_machine_admit; printf "|%s" "$?"' _ "$BIN")
[ "$r" = "0.400/3.10|0" ] || st_fail "K the daemon's machine reading carries cpu_busy and admits 3.1/core at 40 % (got '$r')"
r=$(bash -c 'source "$1/fleet-lib.sh"; _fleet_cpu_busy' _ "$BIN")
case "$r" in 0.[0-9][0-9][0-9]|1.000) ;; *) st_fail "K this machine's own busy reading is a share 0..1 (got '$r')" ;; esac
st_pass "K CPU busy decides before load/core: 3.1/core at 40 % admits, 92 % holds naming CPU, 5/core hard cap, fallback + knobs"

# ===== B: fleet_session_cap_ok =================================================
# A fake tmux with no windows = 0 sessions; FLEET_GLOBAL_MAX_SESSIONS decides the cap.
mkdir -p "$WORK/fakebin" "$WORK/c" "$WORK/t" "$WORK/main/.git" "$WORK/conf"
. "$BIN/selftest-repo-fixture.sh"
fx_repo "$WORK/conf" testsess acme/widgets FLEET_MAIN="$WORK/main" FLEET_BASE_BRANCH=master
NEWWIN_LOG="$WORK/newwins"
cat > "$WORK/fakebin/tmux" <<TMUXFAKE
#!/bin/bash
if [ "\${1:-}" = "-L" ] || [ "\${1:-}" = "-S" ]; then shift 2; fi
case "\${1:-}" in
  display-message) case "\$*" in *-p*) case "\$*" in *window_id*) echo @9 ;; *session_name*) echo testsess ;; *) echo '' ;; esac ;; esac ;;
  new-window) printf '%s\n' "\$*" >> "$NEWWIN_LOG"; echo @9 ;;
  *) : ;;
esac
exit 0
TMUXFAKE
cat > "$WORK/fakebin/git" <<'GITFAKE'
#!/bin/bash
if [ "${1:-}" = "-C" ]; then shift 2; fi
case "${1:-}" in rev-parse) case "$*" in *--abbrev-ref*) echo issue-77 ;; *--show-toplevel*) pwd -P ;; *) echo deadbeef ;; esac ;; esac
exit 0
GITFAKE
printf '#!/bin/bash\nexit 0\n' > "$WORK/fakebin/gh"
chmod +x "$WORK/fakebin/tmux" "$WORK/fakebin/git" "$WORK/fakebin/gh"

cap() { # [VAR=val …] → "<rc>|<stdout>"
  env PATH="$WORK/fakebin:$PATH" TMPDIR="$WORK/t" FLEET_LOAD_PROBE_CMD='echo 0.5' "$@" \
    bash -c 'source "$1/fleet-lib.sh"; out=$(fleet_session_cap_ok testsess); printf "%s|%s" "$?" "$out"' _ "$BIN"
}
r=$(cap FLEET_MEM_PROBE_CMD='echo 4 5 97 0')
case "$r" in 1\|*内存紧张*) ;; *) st_fail "B cap_ok must refuse on tight memory (got '$r')" ;; esac
r=$(cap FLEET_MEM_PROBE_CMD='echo 4 5 97 0' FLEET_ADMIT=0); [ "$r" = "0|" ] || st_fail "B FLEET_ADMIT=0 → cap_ok as before #1090 (got '$r')"
r=$(cap FLEET_MEM_PROBE_CMD='echo 1 66 5 6');               [ "$r" = "0|" ] || st_fail "B normal readings → cap_ok admits silently (got '$r')"
a=$(cap FLEET_MEM_PROBE_CMD='echo 4 5 97 0' FLEET_GLOBAL_MAX_SESSIONS=0 FLEET_MAX_SESSIONS=0 FLEET_ADMIT=0)
[ "$a" = "0|" ] || st_fail "B unlimited caps + FLEET_ADMIT=0 admit (got '$a')"
# At capacity, the count's message wins and is byte-identical with the gate on or off.
# One fresh in-flight marker = one session against a global cap of 1.
mkdir -p "$WORK/t/.claude-dash/global/spawn-inflight"; : > "$WORK/t/.claude-dash/global/spawn-inflight/x.1"
on=$(cap FLEET_MEM_PROBE_CMD='echo 4 5 97 0' FLEET_GLOBAL_MAX_SESSIONS=1)
off=$(cap FLEET_MEM_PROBE_CMD='echo 4 5 97 0' FLEET_GLOBAL_MAX_SESSIONS=1 FLEET_ADMIT=0)
case "$on" in 1\|fleet\ at\ capacity:*) ;; *) st_fail "B at the cap the count's message comes first (got '$on')" ;; esac
[ "$on" = "$off" ] || st_fail "B at the cap the refusal must not change with the gate" "on=$on
off=$off"
rm -f "$WORK/t/.claude-dash/global/spawn-inflight/x.1"
st_pass "B fleet_session_cap_ok: refuses on a tight machine; FLEET_ADMIT=0 and the at-capacity message unchanged"

# ===== C/D: dash-issue-session.sh — the one spawn choke point ==================
run_spawn() { # <mem-stub> [VAR=val …]
  local m="$1"; shift
  : > "$NEWWIN_LOG"
  env PATH="$WORK/fakebin:$PATH" TMPDIR="$WORK/c" FLEET_CONF_DIR="$WORK/conf" FLEET_C="$WORK/c" \
    FLEET_REPO=acme/widgets FLEET_MAIN="$WORK/main" FLEET_BASE_BRANCH=master \
    FLEET_MEM_PROBE_CMD="$m" FLEET_LOAD_PROBE_CMD='echo 0.5' "$@" \
    "$SPAWN" 77 --title "Admission probe" >"$WORK/spawn.out" 2>"$WORK/spawn.err"
}
run_spawn 'echo 4 5 97 0'; rc=$?
[ "$rc" = 2 ] || st_fail "C a tight machine must refuse with RC_CAP=2 (got rc=$rc)" "$(cat "$WORK/spawn.err")"
grep -q '暂停开新：内存紧张' "$WORK/spawn.err" || st_fail "C the refusal must say why on stderr" "$(cat "$WORK/spawn.err")"
[ -s "$NEWWIN_LOG" ] && st_fail "C a refused spawn must not open a window" "$(cat "$NEWWIN_LOG")"
st_pass "C dash-issue-session.sh refuses with RC_CAP + a readable reason: $(head -1 "$WORK/spawn.err" | cut -c1-90)…"

run_spawn 'echo 4 5 97 0' FLEET_ADMIT=0; rc=$?
[ "$rc" = 0 ] && [ -s "$NEWWIN_LOG" ] || st_fail "C FLEET_ADMIT=0 must spawn as before (rc=$rc)" "$(cat "$WORK/spawn.err")"
st_pass "C FLEET_ADMIT=0 spawns on the same tight reading"

run_spawn 'echo 1 66 5 6'; rc=$?
[ "$rc" = 0 ] && [ -s "$NEWWIN_LOG" ] || st_fail "D once the reading drops the retried spawn must go through (rc=$rc)" "$(cat "$WORK/spawn.err")"
st_pass "D the next attempt after the reading drops spawns"

# ===== F: admission is the only gate by default (issue #1831) ==================
hr() { rm -rf "$WORK/t"; mkdir -p "$WORK/t"; env "$@" TMPDIR="$WORK/t" bash -c 'source "$1/fleet-lib.sh"; fleet_machine_headroom' _ "$BIN"; }
# cost: median 200 × 3 = 600; the 512 floor wins under it; a pin wins over both.
[ "$(hr FLEET_MEM_PROBE_CMD='echo 1 50 0 0' | awk '{print $2, $7, $8}')" = "600 200 3" ] || st_fail "F cost = median 200 × growth 3 over 3 agents"
[ "$(hr FLEET_MEM_PROBE_CMD='echo 1 50 0 0' FLEET_ADMIT_SESSION_GROWTH=2 | awk '{print $2}')" = 512 ] || st_fail "F cost never under FLEET_ADMIT_SESSION_MB_MIN (400 → 512)"
[ "$(hr FLEET_MEM_PROBE_CMD='echo 1 50 0 0' FLEET_ADMIT_SESSION_MB=1000 | awk '{print $2}')" = 1000 ] || st_fail "F FLEET_ADMIT_SESSION_MB pins the cost"
[ "$(hr FLEET_MEM_PROBE_CMD='echo 1 50 0 0' FLEET_MEM_PS_CMD=true | awk '{print $2, $8}')" = "512 0" ] || st_fail "F no agent running → the floor"
# room: 16000 × 50% = 8000 avail, floor max(15% = 2400, 2048) → (8000 − 2400) / 600 = 9.
[ "$(hr FLEET_MEM_PROBE_CMD='echo 1 50 0 0' | awk '{print $1, $3, $4}')" = "9 8000 2400" ] || st_fail "F room = (avail − floor) / cost"
[ -z "$(hr FLEET_MEM_PROBE_CMD=true)" ] || st_fail "F unreadable memory → no headroom line"
st_pass "F cost (median × growth, floor, pin) and room above the kept-back floor"

# A burst against room for exactly 3: 10000 MB × 40% = 4000, floor 2048 → 1952 / 600 = 3.
capf() { env PATH="$WORK/fakebin:$PATH" TMPDIR="$WORK/t" FLEET_LOAD_PROBE_CMD='echo 0.5' FLEET_MEM_TOTAL_MB=10000 FLEET_ADMIT_ROOM=hold \
           FLEET_MEM_PROBE_CMD='echo 1 40 0 0' \
           bash -c 'source "$1/fleet-lib.sh"; out=$(fleet_session_cap_ok testsess); rc=$?
             [ "$rc" = 0 ] && [ "${NOCONFIRM:-0}" != 1 ] && fleet_admit_confirm >/dev/null   # the spawn opened its window
             printf "%s|%s" "$rc" "$out"' _ "$BIN"; }
rm -rf "$WORK/t"; mkdir -p "$WORK/t"; seq_rc=''
for i in 1 2 3 4 5; do r=$(capf); seq_rc="$seq_rc${r%%|*}"; done
[ "$seq_rc" = 00011 ] || st_fail "F a sequential burst admits exactly the room (3), then holds (got $seq_rc)"
r=$(capf); case "$r" in 1\|*room\ for\ 0\ more*3\ admitted\ not\ yet\ counted*) ;; *) st_fail "F the hold names the reservations (got '$r')" ;; esac
st_pass "F sequential burst: 3 admitted into room for 3, the 4th held — reason names the 3 reserved"
rm -rf "$WORK/t"; mkdir -p "$WORK/t"
for i in 1 2 3 4 5 6 7 8; do capf > "$WORK/par.$i" & done; wait
npass=0; for f in "$WORK"/par.*; do case "$(cat "$f")" in 0\|*) npass=$((npass + 1)) ;; esac; done
[ "$npass" = 3 ] || st_fail "F 8 CONCURRENT spawns into room for 3 must admit exactly 3 (got $npass)" "$(cat "$WORK"/par.*)"
st_pass "F concurrent burst: 8 at once into room for 3 → exactly 3 admitted (read + reserve under one lock)"
# Reservations age out after FLEET_ADMIT_SETTLE_SECS (the session now shows in avail).
touch -t 202001010000 "$WORK"/t/.claude-dash/global/admit-reserve/* 2>/dev/null
r=$(capf); [ "${r%%|*}" = 0 ] || st_fail "F a settled reservation no longer counts (got '$r')"
# In-flight spawn markers (#531) count when they outnumber the reservations.
rm -rf "$WORK/t"; mkdir -p "$WORK/t/.claude-dash/global/spawn-inflight"
for i in 1 2 3; do : > "$WORK/t/.claude-dash/global/spawn-inflight/x.$i"; done
r=$(capf); case "$r" in 1\|*3\ admitted\ not\ yet\ counted*) ;; *) st_fail "F 3 in-flight spawns fill room for 3 (got '$r')" ;; esac
st_pass "F reservations settle out; in-flight markers count when more"
# Hysteresis: after a hold, FLEET_ADMIT_HYST_MB more must free up before it reopens.
rm -rf "$WORK/t"; mkdir -p "$WORK/t"
r=$(KEEP=1 admit 'echo 4 5 0 0' 'echo 0.5' FLEET_MEM_TOTAL_MB=10000); [ "${r%%|*}" = 1 ] || st_fail "F setup: hold"
r=$(KEEP=1 admit 'echo 1 40 0 0' 'echo 0.5' FLEET_MEM_TOTAL_MB=10000 FLEET_ADMIT_HYST_MB=1500 FLEET_ADMIT_ROOM=hold)
case "$r" in 1\|*1500\ MB\ until\ it\ recovers*) ;; *) st_fail "F after a hold, room for 3 minus the hysteresis stays held (got '$r')" ;; esac
r=$(KEEP=1 admit 'echo 1 50 0 0' 'echo 0.5' FLEET_MEM_TOTAL_MB=10000 FLEET_ADMIT_HYST_MB=1500 FLEET_ADMIT_ROOM=hold); [ "$r" = "0|" ] || st_fail "F past the recovery line it reopens (got '$r')"
r=$(KEEP=1 admit 'echo 1 40 0 0' 'echo 0.5' FLEET_MEM_TOTAL_MB=10000 FLEET_ADMIT_HYST_MB=1500 FLEET_ADMIT_ROOM=hold); [ "$r" = "0|" ] || st_fail "F once reopened the plain line applies again (got '$r')"
st_pass "F hysteresis: held until the recovery line, then the plain line"
# The count caps default OFF: nothing set ⇒ no count refusal, only admission.
r=$(env TMPDIR="$WORK/t" bash -c 'source "$1/fleet-lib.sh"; fleet_session_count() { printf 50; }; fleet_inflight_count() { printf 0; }
  FLEET_ADMIT=0 fleet_session_cap_ok s; printf "%s" "$?"' _ "$BIN")
[ "$r" = "0" ] || st_fail "F 50 sessions and no cap set: cap_ok does not bind (got '$r')"
st_pass "F FLEET_GLOBAL_MAX_SESSIONS defaults to 0: 50 sessions, no count refusal"

# ===== G: a reservation is one spawn's, and dies with a spawn that opened nothing (#2502)
RD="$WORK/t/.claude-dash/global/admit-reserve"
rm -rf "$WORK/t"; mkdir -p "$WORK/t"; seq_rc=''
for i in 1 2 3 4 5; do r=$(NOCONFIRM=1 capf); seq_rc="$seq_rc${r%%|*}"; done
[ "$seq_rc" = 00000 ] || st_fail "G admissions whose spawns exited without a window must not fill the room (got $seq_rc)"
r=$(env TMPDIR="$WORK/t" bash -c 'source "$1/fleet-lib.sh"; fleet_admit_reserved' _ "$BIN")
[ "$r" = 0 ] || st_fail "G five unconfirmed admissions by gone owners count 0 (got $r)"
[ -z "$(ls "$RD" 2>/dev/null)" ] || st_fail "G a void reservation is deleted on sight" "$(ls "$RD")"
st_pass "G an admission whose spawn exits without confirming a window is void (5 in a row, room for 3: all admitted)"
# A LIVE owner's reservation counts; once it is gone unconfirmed, it does not.
rm -rf "$WORK/t"; mkdir -p "$RD"; sleep 30 & SP=$!
: > "$RD/x.$SP.1"
r=$(env TMPDIR="$WORK/t" bash -c 'source "$1/fleet-lib.sh"; fleet_admit_reserved; fleet_admit_holders' _ "$BIN")
case "$r" in 1*"live "*"s pid $SP sleep 30"*) ;; *) st_fail "G a running spawn's reservation counts, and the holders line names its command (got '$r')" ;; esac
kill "$SP" 2>/dev/null; wait "$SP" 2>/dev/null
r=$(env TMPDIR="$WORK/t" bash -c 'source "$1/fleet-lib.sh"; fleet_admit_reserved' _ "$BIN")
[ "$r" = 0 ] || st_fail "G the same reservation after its owner died unconfirmed counts 0 (got $r)"
st_pass "G a running spawn holds its reservation (holders: pid + command); dead + unconfirmed ⇒ void"
# One owner, one cost: a second admission in the same process (dash-new-session's
# exec into dash-issue-session) neither counts its own nor takes a second.
rm -rf "$WORK/t"; mkdir -p "$WORK/t"
r=$(env PATH="$WORK/fakebin:$PATH" TMPDIR="$WORK/t" FLEET_LOAD_PROBE_CMD='echo 0.5' FLEET_MEM_TOTAL_MB=10000 FLEET_MEM_PROBE_CMD='echo 1 40 0 0' \
  bash -c 'source "$1/fleet-lib.sh"; a=$(fleet_session_cap_ok s); x=$?; b=$(fleet_session_cap_ok s); y=$?
    printf "%s%s|%s|" "$x" "$y" "$(ls "$2" | wc -l | tr -d " ")"
    k=$(fleet_admit_confirm); printf "%s|" "$(ls "$2" | grep -c "\.ok\.")"
    fleet_admit_release "$k"; ls "$2" | wc -l | tr -d " "' _ "$BIN" "$RD")
[ "$r" = "00|1|1|0" ] || st_fail "G same owner: two admissions, one reservation; confirm → .ok; release by path (got '$r')"
st_pass "G one owner holds one reservation however often it is admitted; confirm keeps it, release drops it"
# The doctor lists who holds them (the row named a bare number before #2502).
grep -q 'fleet_admit_holders' "$BIN/fleet-doctor.sh" || st_fail "G the doctor's admit row must list the holders"
# Every spawner confirms the window it opened.
for f in dash-raw-session.sh dash-issue-session.sh dash-restore-session.sh; do
  grep -q 'fleet_admit_confirm' "$BIN/$f" || st_fail "G $f opens windows but never confirms its admission"
done
st_pass "G every spawner confirms its window; the doctor names the holders"

# ===== E: continuation paths do not pass the gate ==============================
for f in fleet-restore.sh fleet-handoff-cycle.sh; do
  [ -f "$BIN/$f" ] || continue
  grep -vE '^[[:space:]]*#' "$BIN/$f" \
    | grep -qE 'fleet_session_cap_ok|fleet_machine_admit|dash-issue-session\.sh|dash-raw-session\.sh' \
    && st_fail "E $f re-houses a RUNNING session and must not pass the admission gate"
done
st_pass "E crash restore / handoff never reach the admission gate"

# ===== H: the onboarding guide passes the room estimate (issue #3472) ===========
# mac-d, drill 34: pressure normal, 28 % free, floor 15 % — and «room for 0 more»
# at ~960 MB a session refused a newcomer's FIRST window three times. Here: 16000
# MB × 18 % = 2880 avail, floor 2400 → (2880 − 2400) / 600 = 0 room, above the floor.
r=$(admit 'echo 1 18 5 0' 'echo 0.5' FLEET_ADMIT_ROOM=hold)
case "$r" in 1\|*pressure\ normal*room\ for\ 0\ more*) ;; *) st_fail "H room 0 at normal pressure holds an ordinary spawn under the strict rule (got '$r')" ;; esac
r=$(admit 'echo 1 18 5 0' 'echo 0.5' FLEET_ADMIT_GUIDE=1); [ "$r" = "0|" ] || st_fail "H the guide passes room 0 at normal pressure above the floor (got '$r')"
r=$(admit 'echo 2 18 5 0' 'echo 0.5' FLEET_ADMIT_GUIDE=1)
case "$r" in 1\|*pressure\ warn*) ;; *) st_fail "H the kernel's pressure still holds the guide (got '$r')" ;; esac
r=$(admit 'echo 1 14 5 0' 'echo 0.5' FLEET_ADMIT_GUIDE=1)
case "$r" in 1\|*内存紧张*) ;; *) st_fail "H below the kept-back floor still holds the guide (got '$r')" ;; esac
r=$(admit 'echo 1 18 5 0' 'echo 0.5' FLEET_ADMIT_GUIDE=1 FLEET_ADMIT_GUIDE_PASS=0 FLEET_ADMIT_ROOM=hold)
case "$r" in 1\|*room\ for\ 0\ more*) ;; *) st_fail "H FLEET_ADMIT_GUIDE_PASS=0 turns the waiver off (got '$r')" ;; esac
r=$(admit 'echo 1 18 5 0' 'echo 9' FLEET_ADMIT_GUIDE=1)
case "$r" in 1\|*负载过高*) ;; *) st_fail "H the load bound still holds the guide (got '$r')" ;; esac
# a waived guide is no recovery: the hold an ordinary spawn left stays
rm -rf "$WORK/t"; mkdir -p "$WORK/t"
KEEP=1 admit 'echo 1 18 5 0' 'echo 0.5' FLEET_ADMIT_ROOM=hold >/dev/null
[ -e "$WORK/t/.claude-dash/global/admit-held" ] || st_fail "H the ordinary hold writes admit-held"
r=$(KEEP=1 admit 'echo 1 18 5 0' 'echo 0.5' FLEET_ADMIT_GUIDE=1); [ "$r" = "0|" ] || st_fail "H the guide passes under a hold (got '$r')"
[ -e "$WORK/t/.claude-dash/global/admit-held" ] || st_fail "H the guide's waiver must not clear the hold"
# the one place that asks for it: dash-raw-session, for the pinned guide seeded /fleet-onboard only
grep -q '\[ "\$NAME" = guide \] && \[ "\$PIN" = 1 \] && \[ "\$PROMPT" = /fleet-onboard \] && _admit_guide=1' "$BIN/dash-raw-session.sh" \
  && grep -q 'FLEET_ADMIT_GUIDE=\$_admit_guide fleet_session_cap_ok' "$BIN/dash-raw-session.sh" \
  || st_fail "H dash-raw-session must ask the waiver for the pinned /fleet-onboard guide's admission only"
[ "$(grep -lE '^[^#]*FLEET_ADMIT_GUIDE=' "$BIN"/*.sh | xargs -n1 basename | grep -v selftest | tr '\n' ' ')" = "dash-raw-session.sh " ] \
  || st_fail "H only dash-raw-session sets FLEET_ADMIT_GUIDE"
st_pass "H the onboarding guide passes room 0 at normal pressure above the floor; pressure/floor/load/hold still bind"

# ===== I: the room estimate is advice at normal pressure (issue #3479) =========
# mac-d, drill 35: the newcomer's SECOND ordinary session — pressure normal, 25 %
# free, floor 15 %, ~882 MB a session, «room for 0 more». Here: 16384 MB, agents
# of 294 MB (× 3 = 882), 25 % → 4096 avail, floor 2457; the hold an earlier
# refusal left (+1024 MB) and the guide's confirmed window (1 × 882) take room to
# (4096 − 2457 − 1024 − 882) / 882 = 0 — yet 4096 − 2457 − 882 = 757 MB above the floor.
M2PS="printf '101 1 $U 301056 01:00 claude\\n102 1 $U 301056 01:00 claude\\n'"
m2() { KEEP=1 admit "echo ${P:-1} ${A:-25} 0 0" 'echo 0.5' FLEET_MEM_TOTAL_MB=16384 FLEET_MEM_PS_CMD="$M2PS" "$@"; }
m2setup() { rm -rf "$WORK/t"; mkdir -p "$WORK/t/.claude-dash/global/admit-reserve"
  : > "$WORK/t/.claude-dash/global/admit-held"; : > "$WORK/t/.claude-dash/global/admit-reserve/guide.ok.1"; }
m2setup
r=$(m2 FLEET_ADMIT_ROOM=hold)
case "$r" in 1\|*pressure\ normal*room\ for\ 0\ more\ at\ ~882\ MB*4096\ MB\ available,\ 2457\ MB\ kept\ back*1024\ MB*1\ admitted*) ;;
  *) st_fail "I setup: the strict rule reproduces mac-d's refusal (got '$r')" ;; esac
m2setup; r=$(m2); [ "$r" = "0|" ] || st_fail "I room 0 at normal pressure, 757 MB above the floor + reserved: an ordinary spawn is admitted (got '$r')"
[ ! -e "$WORK/t/.claude-dash/global/admit-advice.log" ] || st_fail "I a bare read (the doctor, the capacity beat) notes nothing"
[ -e "$WORK/t/.claude-dash/global/admit-held" ] || st_fail "I advice is no recovery: the hold stays"
# the spawns still opening bind: two running unconfirmed → 4096 − 2457 − 2 × 882 < 0
# (a confirmed window is in `avail` and is not charged again — issue #3487, J)
sleep 30 & SPA=$!; sleep 30 & SPB=$!
: > "$WORK/t/.claude-dash/global/admit-reserve/second.$SPA.2"; : > "$WORK/t/.claude-dash/global/admit-reserve/third.$SPB.3"
r=$(m2); case "$r" in 1\|*pressure\ normal*room\ for\ 0\ more*3\ admitted\ not\ yet\ counted\ \(2\ still\ opening\)*4096\ −\ 2457\ −\ 2\ ×\ 882\ \>\ 0,\ and\ that\ is\ -125*) ;;
  *) st_fail "I a burst still stops at the floor once the spawns still opening fill it, and says the numbers it weighed (got '$r')" ;; esac
kill "$SPA" "$SPB" 2>/dev/null; wait "$SPA" "$SPB" 2>/dev/null
m2setup; r=$(P=2 m2); case "$r" in 1\|*pressure\ warn*) ;; *) st_fail "I the kernel's pressure still holds (got '$r')" ;; esac
m2setup; r=$(A=14 m2); case "$r" in 1\|*内存紧张*) ;; *) st_fail "I below the kept-back floor still holds (got '$r')" ;; esac
m2setup; r=$(A=51 m2 FLEET_ADMIT_ROOM=hold); [ "$r" = "0|" ] || st_fail "I right after the run (51 % free) even the strict rule admits (got '$r')"
# through the one spawn gate: cap_ok admits and reserves
m2setup
r=$(env PATH="$WORK/fakebin:$PATH" TMPDIR="$WORK/t" FLEET_LOAD_PROBE_CMD='echo 0.5' FLEET_MEM_TOTAL_MB=16384 FLEET_MEM_PS_CMD="$M2PS" \
  FLEET_MEM_PROBE_CMD='echo 1 25 0 0' bash -c 'source "$1/fleet-lib.sh"; out=$(fleet_session_cap_ok s); printf "%s|%s|" "$?" "$out"; fleet_admit_reserved' _ "$BIN")
[ "$r" = "0||1" ] && [ "$(ls "$WORK/t/.claude-dash/global/admit-reserve" | wc -l | tr -d " ")" = 2 ] || st_fail "I fleet_session_cap_ok admits the newcomer's second session and reserves it (got '$r')"
grep -q 'room 0 at ~882 MB each, 4096 MB available, 2457 MB kept back, 1 admitted not yet counted (0 still opening) — admitted at normal pressure (advice)' \
  "$WORK/t/.claude-dash/global/admit-advice.log" 2>/dev/null || st_fail "I the advice admission is noted in admit-advice.log" "$(cat "$WORK/t/.claude-dash/global/admit-advice.log" 2>/dev/null)"
# the hub reads room < 1 as full: the capacity beat says what the gate admits
m2setup
r=$(env FLEET_ADMIT=1 HOME="$WORK/t" TMPDIR="$WORK/t" FLEET_CONF_DIR="$WORK/t/.claude-dash" FLEET_LOAD_PROBE_CMD='echo 0.5' FLEET_MEM_TOTAL_MB=16384 \
  FLEET_MEM_PS_CMD="$M2PS" FLEET_MEM_PROBE_CMD='echo 1 25 0 0' bash "$BIN/fleet-control-read.sh" capacity 2>&1)
case "$r" in *'"admit":true'*'"room":2}'*) ;; *) st_fail "I capacity under mac-d's reading says admit:true room 2 (the guide's open window is in avail, #3487) — not «full» to the hub (got '$r')" ;; esac
r=$(env FLEET_ADMIT=1 FLEET_ADMIT_ROOM=hold HOME="$WORK/t" TMPDIR="$WORK/t" FLEET_CONF_DIR="$WORK/t/.claude-dash" FLEET_LOAD_PROBE_CMD='echo 0.5' FLEET_MEM_TOTAL_MB=16384 \
  FLEET_MEM_PS_CMD="$M2PS" FLEET_MEM_PROBE_CMD='echo 1 25 0 0' bash "$BIN/fleet-control-read.sh" capacity 2>&1)
case "$r" in *'"admit":false'*'"room":0}'*) ;; *) st_fail "I capacity under FLEET_ADMIT_ROOM=hold stays admit:false room 0 (got '$r')" ;; esac
r=$(env TMPDIR="$WORK/t" bash -c 'source "$1/fleet-lib.sh"; fleet_admit_room_advised "0 600 8000 2400 0 0 0 0"; fleet_admit_room_advised "9 600 8000 2400 0 0 0 0"; FLEET_ADMIT_ROOM=hold fleet_admit_room_advised "0 600 8000 2400 0 0 0 0"' _ "$BIN" | paste -sd, -)
[ "$r" = "10,10,0" ] || st_fail "I advised room: ceil((avail − floor − reserved × cost) / cost), never below the strict room; hold = strict (got '$r')"
st_pass "I room estimate is advice at normal pressure: mac-d's second session admitted + noted; reserved/pressure/floor/hold still bind"

# ===== J: a window already open is not charged twice (issue #3487) =============
# mac-d, drill 36 (control/ops.log 2026-10-12T04:02:09Z): a newcomer's FIRST
# ordinary session, pressure normal, 29 % free, refused «room for 0 more at ~822 MB
# each: 4751 MB available, 2457 MB kept back, 3 admitted not yet counted» — the
# guide and the warm pool's windows, open and confirmed, their agents already in
# `avail`. 4751 − 2457 − 3 × 822 = −172 under #3480; nothing is still opening, so
# the advice rule weighs 4751 − 2457 − 0 × 822 = 2294 > 0 and admits.
M3PS="printf '101 1 $U 280576 01:00 claude\\n102 1 $U 280576 01:00 claude\\n103 1 $U 280576 01:00 claude\\n'"
m3setup() { rm -rf "$WORK/t"; mkdir -p "$WORK/t/.claude-dash/global/admit-reserve"
  for k in guide.ok.1 pool-a.ok.2 pool-b.ok.3; do : > "$WORK/t/.claude-dash/global/admit-reserve/$k"; done; }
m3() { KEEP=1 admit "echo ${P:-1} 29 0 0" 'echo 0.5' FLEET_MEM_TOTAL_MB=16384 FLEET_MEM_PS_CMD="$M3PS" "$@"; }
m3setup
r=$(env TMPDIR="$WORK/t" FLEET_MEM_TOTAL_MB=16384 FLEET_MEM_PS_CMD="$M3PS" FLEET_MEM_PROBE_CMD='echo 1 29 0 0' bash -c 'source "$1/fleet-lib.sh"; fleet_machine_headroom' _ "$BIN")
[ "$r" = "0 822 4751 2457 3 0 274 3 0" ] || st_fail "J mac-d's real inputs: room 0, cost 822, 4751 avail, 2457 floor, 3 reserved, 0 still opening (got '$r')"
m3setup; r=$(m3 FLEET_ADMIT_ROOM=hold)
case "$r" in 1\|*room\ for\ 0\ more\ at\ ~822\ MB\ each:\ 4751\ MB\ available,\ 2457\ MB\ kept\ back,\ 3\ admitted\ not\ yet\ counted*) ;;
  *) st_fail "J setup: the strict rule reproduces drill 36's refusal (got '$r')" ;; esac
m3setup; r=$(m3); [ "$r" = "0|" ] || st_fail "J the newcomer's first session is admitted at normal pressure, 29 % free (got '$r')"
m3setup; r=$(P=2 m3); case "$r" in 1\|*pressure\ warn*) ;; *) st_fail "J the kernel's pressure still holds (got '$r')" ;; esac
# through the one spawn gate, as dash-raw-session (the hub's worker_start) calls it
m3setup
r=$(env PATH="$WORK/fakebin:$PATH" TMPDIR="$WORK/t" FLEET_LOAD_PROBE_CMD='echo 0.5' FLEET_MEM_TOTAL_MB=16384 FLEET_MEM_PS_CMD="$M3PS" \
  FLEET_MEM_PROBE_CMD='echo 1 29 0 0' bash -c 'source "$1/fleet-lib.sh"; out=$(fleet_session_cap_ok s); printf "%s|%s" "$?" "$out"' _ "$BIN")
[ "$r" = "0|" ] || st_fail "J fleet_session_cap_ok admits drill 36's session (got '$r')"
grep -q '4751 MB available, 2457 MB kept back, 3 admitted not yet counted (0 still opening) — admitted at normal pressure (advice)' \
  "$WORK/t/.claude-dash/global/admit-advice.log" 2>/dev/null || st_fail "J the admission is noted with the numbers it weighed" "$(cat "$WORK/t/.claude-dash/global/admit-advice.log" 2>/dev/null)"
# the orchestrator's later read on mac-d: '0 906 4915 2457 2 1024 302 4' (no pending field: an older line charges all)
r=$(env TMPDIR="$WORK/t" bash -c 'source "$1/fleet-lib.sh"; fleet_admit_room_advised "0 822 4751 2457 3 0 274 3 0"; fleet_admit_room_advised "0 822 4751 2457 3 0 274 3"' _ "$BIN" | paste -sd, -)
[ "$r" = "3,0" ] || st_fail "J advised room counts only the spawns still opening; an 8-field line keeps #3480's sum (got '$r')"
st_pass "J drill 36 on mac-d: open windows are not charged twice — the first session is admitted; pressure still binds"

# ===== L: the lock is taken over only from a holder that is gone ====================
lkt() {  # lkt <lock dir> → "<seconds waited>" once _fleet_admit_lock got it
  env FLEET_ADMIT_LOCK_UNKNOWN_TICKS=25 FLEET_ADMIT_LOCK_MAX_TICKS=150 bash -c '
    source "$1/fleet-lib.sh"; t0=$SECONDS; _fleet_admit_lock "$2"; echo $((SECONDS - t0)); _fleet_admit_unlock "$2"' _ "$BIN" "$1"; }
LK="$WORK/lk.d"; rm -rf "$LK"
sleep 30 & HOLD=$!
mkdir "$LK" && echo "$HOLD" > "$LK/pid"
lkt "$LK" > "$WORK/lk.out" & W=$!
sleep 3
[ ! -s "$WORK/lk.out" ] && [ "$(cat "$LK/pid" 2>/dev/null)" = "$HOLD" ] \
  || st_fail "L a LIVE holder past the silent-holder wait lost its lock (waiter: '$(cat "$WORK/lk.out")')"
rm -f "$LK/pid"; rmdir "$LK"; kill "$HOLD" 2>/dev/null; wait "$HOLD" 2>/dev/null
wait "$W"; [ -s "$WORK/lk.out" ] || st_fail "L the waiter never took the lock its holder released"
sh -c 'exit 0' & DEAD=$!; wait "$DEAD"
mkdir "$LK" && echo "$DEAD" > "$LK/pid"
w=$(lkt "$LK"); [ "${w:-99}" -le 2 ] || st_fail "L a DEAD holder's lock is taken within a second or two (took ${w}s)"
mkdir "$LK"
w=$(lkt "$LK"); [ "${w:-99}" -le 3 ] || st_fail "L a silent holder's lock (no pid) is taken after its wait (took ${w}s)"
st_pass "L the admission lock: a live holder keeps it past 10 s, a dead or silent one's is taken"

# ===== M: a reservation confirmed mid-count is still counted, once ==================
MD="$WORK/m"; rm -rf "$MD"; mkdir -p "$MD/fb" "$MD/res"
sleep 30 & MP=$!
: > "$MD/res/testsess.$MP.77"
REAL_FIND=$(command -v find)
cat > "$MD/fb/find" <<FIND
#!/bin/sh
# the listing, then fleet_admit_confirm's rename lands before the count reads it
"$REAL_FIND" "\$@"
for f in "$MD"/res/*.$MP.*; do [ -e "\$f" ] && mv -f "\$f" "$MD/res/testsess.ok.77"; done
exit 0
FIND
chmod +x "$MD/fb/find"
mcount() { bash -c 'source "$1/fleet-lib.sh"; FLEET_ADMIT_RESERVE_DIR=$2; _FLEET_ADMIT_PRE_INFLIGHT=0; fleet_admit_reserved' _ "$BIN" "$MD/res"; }
r=$(PATH="$MD/fb:$PATH" mcount)
[ "$r" = 1 ] || st_fail "M a reservation renamed to .ok between the listing and the read must still count once (got '$r')"
r=$(mcount)
[ "$r" = 1 ] || st_fail "M the confirmed reservation counts once afterwards (got '$r')"
kill "$MP" 2>/dev/null; wait "$MP" 2>/dev/null
st_pass "M a reservation confirmed while another admission counts is still counted, once"

printf '\nselftest OK: %s assertions passed (machine admission, issues #1090 #1831 #3472 #3479 #3487 #4077)\n' "$pass"
exit 0
