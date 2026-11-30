#!/bin/bash
# shellcheck disable=SC1010  # `done` here is a state word handed to mk(), not the keyword
# cfg-restart-forks-selftest.sh — the reopen tick costs no process per stale window.
#
# bin/fleet-cfg-restart.sh runs on every reconcile tick (bin/fleet-reconcile-tick.sh,
# 60 s, each login). The train moves stable every 10-30 minutes, so on a busy login
# nearly every window is 待换新 nearly all the time — and the tick used to read each
# one's name with its own `tmux display-message`, hand each to the judge
# (fleet_cfg_restart_why in bin/fleet-lib.sh: a second read, then for a finished
# window python, gh and a process table) and pipe a printf into grep against the
# day ledger: a managed Mac measured ~10 process creations a second from this script
# (2026-11-29, 56 windows). The one list-windows now carries what decides most
# windows; this test holds the two halves:
#
#   A. golden — a fixture window of every kind the pre-filter answers for (working ·
#               needs · a turn that just ended · another machine's · reopened today ·
#               tried within the idle span · already asked · a name with `|` in it ·
#               broken and held · a reaper's) beside the ones it must still hand to
#               the judge: --list, --count, --counts, a dry tick, `off`, `ask` and a
#               real tick print and leave exactly what is pinned below — the words
#               fleet_cfg_restart_why itself answers.
#   B. same   — the pre-filter on and forced off (FLEET_CFG_RESTART_PREFILTER=0, every
#               stale window judged again): the whole pass of A is byte for byte the
#               same — the lines, the windows handed to fleet-migrate.sh, the ledger,
#               the log, @cfg_restart_ts / @cfg_asked / @loop on every window.
#   C. budget — 20 more stale windows (working, or finished, reopened today and
#               already carrying an @loop) add NOT ONE command to a tick, and a whole
#               quiet tick stays ≤ 8 (the shared counter, st_exec_counter in
#               bin/selftest-lib.sh); forced off, the same tick is counted too, so the
#               saving is a number in the log. One more reopened-today window with NO
#               @loop is judged again — its transcript may still hold one.
#   D. writes — the judge WRITES on its way to an answer, and the tick must not lose
#               that for a window it will not reopen: a session reopened today whose
#               transcript holds a Loop the hook never marked gets its @loop (what the
#               re-ask tick, the idle reaper and the parker read), and one whose
#               person is mid-step gets the 「reopen put off」 line in
#               logs/attention.ndjson + @human_hold_reopen. One tick from the same
#               fresh state, pre-filter forced off and on: EVERY window option of
#               every window and the attention log are byte for byte the same.
#
# Real tmux on an isolated socket, fleet-migrate.sh faked. Exit 0 = pass.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_need python3 tmux
REAL_TMUX=$(command -v tmux)
TICK="$BIN/fleet-cfg-restart.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/cfgforks-selftest.XXXXXX")" || exit 2
WORK="$(cd "$WORK" && pwd -P)"
S="cfgfk$$"
trap '"$REAL_TMUX" -L "$S" kill-server 2>/dev/null; rm -rf "$WORK"' EXIT INT TERM
unset CCQUOTA_FLEET TMUX TMUX_PANE FLEET_SESSION FLEET_CFG_RESTART FLEET_CFG_RESTART_IDLE \
  FLEET_CFG_RESTART_MAX FLEET_CFG_RESTART_DAY FLEET_CFG_RESTART_PREFILTER
export TMPDIR="$WORK" FLEET_SKIP_GLOBAL_CONF=1 FLEET_CONF_DIR="$WORK/conf" HOME="$WORK/home"
export FLEET_PS_CACHE_DIR="$WORK/ps"
mkdir -p "$WORK/conf/fleets/$S" "$WORK/conf/global" "$WORK/conf/logs" "$WORK/home"
printf 'FLEET_REPO=acme/app\n' > "$WORK/conf/fleets/$S/conf"
printf 'claude aaaaaaaaaaaa fleet=1\ncodex cccccccccccc fleet=1\nver v2\n' > "$WORK/conf/global/agent-cfg.expected"
LEDGER="$WORK/conf/global/cfg-restart.ledger"; LOG="$WORK/conf/logs/cfg-restart.log"
FAKE="$WORK/fake-migrate.sh"; MLOG="$WORK/migrate.log"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\n' "$MLOG" > "$FAKE"; chmod +x "$FAKE"
st_tally count

T() { "$REAL_TMUX" -L "$S" "$@"; }
T new-session -d -s "$S" -n home -x 200 -y 50 2>/dev/null || st_fail "could not start an isolated tmux server"
NOW=$(date +%s); OLD=$((NOW - 3600))
FH=aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa; FB=bbbbbbbb-2222-4222-8222-bbbbbbbbbbbb
# mk <name> <state> <fp> <ver> [<option> <value>]… → window id (its turn ended an hour ago)
mk() {
  local id nm=$1 st=$2 fp=$3 av=$4; shift 4
  id=$(T new-window -d -t "$S:" -n "$nm" -P -F '#{window_id}' 'sleep 600')
  T set-option -w -t "$id" @claude_state "$st"; T set-option -w -t "$id" @claude_state_ts "$OLD"
  [ -z "$fp" ] || T set-option -w -t "$id" @agent_cfg "$fp"
  [ -z "$av" ] || T set-option -w -t "$id" @agent_ver "$av"
  while [ $# -ge 2 ]; do T set-option -w -t "$id" "$1" "$2"; shift 2; done
  printf '%s' "$id"
}
W_OK=$(mk current done aaaaaaaaaaaa v2)
W_BARE=$(mk nofp done '' '')
W_BUSY=$(mk busy working bbbbbbbbbbbb v1)
W_ASK=$(mk asking needs bbbbbbbbbbbb v1)
W_NONE=$(mk nostate '' bbbbbbbbbbbb v1)
W_RENEW=$(mk newer working aaaaaaaaaaaa v1)      # 待换新: the same configuration, an older fleet
W_PIPE=$(mk 'a|b|' working bbbbbbbbbbbb v1)
W_FRESH=$(mk fresh done bbbbbbbbbbbb v1 @claude_state_ts "$NOW")
W_REMOTE=$(mk faraway done bbbbbbbbbbbb v1 @hub 1)
W_HELD=$(mk held done bbbbbbbbbbbb v1 @fleet_id "$FH")
W_TRIED=$(mk tried done bbbbbbbbbbbb v1 @cfg_restart_ts "$NOW")
W_REAP=$(mk reaper done bbbbbbbbbbbb v1 @reap_policy done:10m)
# …more policies: the default every new task carries · a time already reached · one
# still ahead · keep · a value the one scan cannot carry (it holds the separator: the
# tick leaves it to the judge, whose own `|`-split read takes its first word)
W_RIDLE=$(mk idler done bbbbbbbbbbbb v1 @reap_policy idle:2h)
W_RAT=$(mk timed done bbbbbbbbbbbb v1 @reap_policy at:2020-01-01T00:00:00Z @cfg_restart_ts "$NOW")
W_RLATER=$(mk later done bbbbbbbbbbbb v1 @reap_policy at:2099-01-01T00:00:00Z @cfg_restart_ts "$NOW")
W_RKEEP=$(mk keeper done bbbbbbbbbbbb v1 @reap_policy keep @cfg_restart_ts "$NOW")
W_RODD=$(mk 'odd|name' done bbbbbbbbbbbb v1 @reap_policy 'done|x' @cfg_restart_ts "$NOW")
W_BROKE=$(mk broke done bbbbbbbbbbbb v1 @fleet_id "$FB")
W_IDLE=$(mk idle done bbbbbbbbbbbb v1)
W_CDX=$(mk cdx done bbbbbbbbbbbb v2 @cc_agent codex)
# reopened today, and: a Loop only the transcript knows (#2189) · a person mid-step (#2869)
FL=dddddddd-4444-4444-8444-dddddddddddd; FU=eeeeeeee-5555-4555-8555-eeeeeeeeeeee
SIDP=aaaaaaaa-1111-2222-3333-444444444444
export FLEET_CC_PROJECTS_DIR="$WORK/projects"; mkdir -p "$WORK/projects/p"
python3 - "$WORK/projects/p/$SIDP.jsonl" <<'PY'
import datetime, json, sys, time
t = datetime.datetime.fromtimestamp(time.time() - 60, datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%S.000Z')
with open(sys.argv[1], 'w') as f:
    f.write(json.dumps({'timestamp': t, 'message': {'content': [{'type': 'tool_use', 'id': 'u0', 'name': 'ScheduleWakeup',
            'input': {'delaySeconds': 1200, 'prompt': '/loop check CI'}}]}}) + '\n')
    f.write(json.dumps({'timestamp': t, 'toolUseResult': 'ok', 'message': {'content': [{'type': 'tool_result', 'tool_use_id': 'u0'}]}}) + '\n')
PY
W_LOOPY=$(mk loopy done bbbbbbbbbbbb v1 @fleet_id "$FL" @cc_session_id "$SIDP")
W_HUMAN=$(mk scanning done bbbbbbbbbbbb v1 @fleet_id "$FU" @human_wait "$NOW")
printf '%s\t%s\tsha\thook gone\n' "$S" "$W_BROKE" > "$WORK/conf/global/agent-cfg.broken"
ledger() { printf '%s %s\n' "$NOW" "$FH" "$NOW" "$FB" "$NOW" "$FL" "$NOW" "$FU" > "$LEDGER"; }
ledger
ATT="$WORK/conf/logs/attention.ndjson"
: "$W_OK$W_BARE"

run() { FLEET_CFG_RESTART_MIGRATE="$FAKE" bash "$TICK" "$@" -- "$S" 2>&1; }

# --- the two passes: everything a caller can ask, pre-filter forced off and on -----
opts() { T list-windows -t "=$S" -F '#{window_id} #{window_name} ts=#{@cfg_restart_ts} asked=#{@cfg_asked} st=#{@claude_state} loop=#{@loop} hold=#{@human_hold_reopen}' \
           | sed -E 's/(ts|hold)=[0-9]{9,}/\1=STAMPED/g'; }
reset() {
  local w
  for w in $(T list-windows -t "=$S" -F '#{window_id}'); do
    T set-option -wu -t "$w" @cfg_asked 2>/dev/null; T set-option -wu -t "$w" @cfg_restart_ts 2>/dev/null
  done
  for w in $(T list-windows -t "=$S" -F '#{window_id}'); do T set-option -wu -t "$w" @human_hold_reopen 2>/dev/null; done
  T set-option -wu -t "$W_LOOPY" @loop 2>/dev/null
  T set-option -w -t "$W_TRIED" @cfg_restart_ts "$NOW"
  for w in "$W_RAT" "$W_RLATER" "$W_RKEEP" "$W_RODD"; do T set-option -w -t "$w" @cfg_restart_ts "$NOW"; done
  ledger; : > "$MLOG"; : > "$LOG"; : > "$ATT"
}
waitlog() { local _n; for _n in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -s "$MLOG" ] && return 0; sleep 0.2; done; return 1; }
pass() {   # <prefilter 1|0> → $WORK/pass.<n>: its prints and what it left behind
  local pf=$1 o="$WORK/pass.$1"
  reset
  { printf '== list\n';   FLEET_CFG_RESTART_PREFILTER=$pf run --list
    printf '== count\n';  FLEET_CFG_RESTART_PREFILTER=$pf run --count
    printf '== counts\n'; FLEET_CFG_RESTART_PREFILTER=$pf run --counts
    printf '== dry\n';    FLEET_CFG_RESTART_PREFILTER=$pf run --dry-run
    printf '== off\n';    FLEET_CFG_RESTART_PREFILTER=$pf FLEET_CFG_RESTART=off run
    printf '== ask\n';    FLEET_CFG_RESTART_PREFILTER=$pf FLEET_CFG_RESTART=ask FLEET_CFG_RESTART_MAX=9 run
    printf '== ask again\n'; FLEET_CFG_RESTART_PREFILTER=$pf FLEET_CFG_RESTART=ask run
    printf '== after ask\n'; opts
    printf '== tick\n';   FLEET_CFG_RESTART_PREFILTER=$pf FLEET_CFG_RESTART_MAX=2 run
    waitlog || printf 'NO MIGRATE\n'
    sleep 0.5
    printf '== migrate\n'; LC_ALL=C sort "$MLOG"
    printf '== ledger\n';  awk '{ print $2 }' "$LEDGER"
    printf '== log\n';     sed -E 's/^[^ ]+ //' "$LOG"
    printf '== after\n';   opts
    printf '== end\n'
  } > "$o" 2>&1
}
# --- D. writes (first: from the fresh fixture, before any --list has judged) --------
# every option of every window, and the attention log — epochs masked
stamps() {
  local w
  for w in $(T list-windows -t "=$S" -F '#{window_id}'); do
    printf -- '-- %s\n' "$w"; T show-options -w -t "$w" | LC_ALL=C sort
  done | sed -E 's/[0-9]{9,}/N/g'
  printf -- '-- attention\n'; sed -E 's/[0-9]{9,}/N/g' "$ATT"
}
for pf in 0 1; do
  reset
  FLEET_CFG_RESTART_PREFILTER=$pf run --quiet >/dev/null
  waitlog || st_fail "D: the fake migrate never ran (pre-filter $pf)"
  sleep 0.5; stamps > "$WORK/stamps.$pf"
done
if ! cmp -s "$WORK/stamps.0" "$WORK/stamps.1"; then
  diff "$WORK/stamps.0" "$WORK/stamps.1" >&2
  st_fail "D: one tick left different window options or a different attention log with the pre-filter on (above: forced off < > on)"
fi
d=$(cat "$WORK/stamps.1")
st_has "D: the reopened-today session's unmarked Loop is written from its transcript" \
  "$(printf '%s\n' "$d" | awk -v w="-- $W_LOOPY" '$0 == w { on = 1; next } /^-- / { on = 0 } on && /^@loop /')" "kind=wakeup"
st_has "D: …and the one with a person mid-step is noted" "$d" "\"hold\": \"reopen\", \"session\": \"$S\", \"wid\": \"$W_HUMAN\", \"why\": \"human:report\""
st_has "D: …and stamped" "$(printf '%s\n' "$d" | awk -v w="-- $W_HUMAN" '$0 == w { on = 1; next } /^-- / { on = 0 } on')" "@human_hold_reopen N"
st_ok "D: on and forced off — every option of every window and the attention log, byte for byte"

pass 0; pass 1
sect() { awk -v s="== $1" '$0 == s { on = 1; next } /^== / { on = 0 } on' "$WORK/pass.1"; }

# --- A. golden ----------------------------------------------------------------------
want_list=$(printf '%s\t%s\t%s\t%s\n' \
  "$S" "$W_BUSY" busy state:working \
  "$S" "$W_ASK" asking state:needs \
  "$S" "$W_NONE" nostate state:none \
  "$S" "$W_RENEW" newer state:working \
  "$S" "$W_PIPE" 'a|b|' state:working \
  "$S" "$W_FRESH" fresh recent \
  "$S" "$W_REMOTE" faraway remote \
  "$S" "$W_HELD" held held:day \
  "$S" "$W_TRIED" tried reopen \
  "$S" "$W_REAP" reaper reap \
  "$S" "$W_RIDLE" idler reap \
  "$S" "$W_RAT" timed reap \
  "$S" "$W_RLATER" later reopen \
  "$S" "$W_RKEEP" keeper reopen \
  "$S" "$W_RODD" 'odd|name' reap \
  "$S" "$W_BROKE" broke reopen \
  "$S" "$W_IDLE" idle reopen \
  "$S" "$W_CDX" cdx reopen \
  "$S" "$W_LOOPY" loopy looping \
  "$S" "$W_HUMAN" scanning human)
st_eq "A: --list — every stale window and the judge's own word for it" "$want_list" "$(sect list)"
st_eq "A: --count" "20" "$(sect count)"
st_eq "A: --counts — 配置旧 · 待换新 · 会坏" "18 1 1" "$(sect counts)"
want_dry="reopen: $S:broke ($W_BROKE) onto the current configuration
later: $S:idle ($W_IDLE) — 1 reopen(s) per fleet per tick
later: $S:cdx ($W_CDX) — 1 reopen(s) per fleet per tick"
st_eq "A: a dry tick — the broken one first (never held), the rest later; held / tried / fresh / remote / working never" \
  "$want_dry" "$(sect dry)"
st_eq "A: off reopens and says nothing" "" "$(sect off)"
st_eq "A: ask names each reopenable one — once per fingerprint" \
  "ask: $S:broke ($W_BROKE) runs an old configuration or fleet version and is idle
ask: $S:idle ($W_IDLE) runs an old configuration or fleet version and is idle
ask: $S:cdx ($W_CDX) runs an old configuration or fleet version and is idle" "$(sect ask)"
st_eq "A: …and not again" "" "$(sect 'ask again')"
st_eq "A: the real tick hands two (FLEET_CFG_RESTART_MAX=2) to fleet-migrate.sh --cfg-stale — the broken one, then the idle one" \
  "--cfg-stale --session $S --alert $W_BROKE
--cfg-stale --session $S --alert $W_IDLE" "$(sect migrate)"
st_eq "A: …logs them" "reopen $S:broke ($W_BROKE) reason=cfg-stale
reopen $S:idle ($W_IDLE) reason=cfg-stale" "$(sect log)"
st_has "A: …and books the idle one's identity (its window id — it has no @fleet_id) for the day" "$(sect ledger)" "$W_IDLE"
st_has "A: …stamps the reopened window" "$(sect after)" "$W_IDLE idle ts=STAMPED asked=bbbbbbbbbbbb/v1"
st_has "A: …and leaves the one reopened today alone" "$(sect after)" "$W_HELD held ts= asked="
st_ok "A: the pinned lines"

# --- B. same ------------------------------------------------------------------------
if ! cmp -s "$WORK/pass.0" "$WORK/pass.1"; then
  diff "$WORK/pass.0" "$WORK/pass.1" >&2
  st_fail "B: the pre-filter changed what the tick prints or leaves behind (above: forced off < > on)"
fi
st_hasnt "B: the fake migrate ran" "$(cat "$WORK/pass.1")" "NO MIGRATE"
st_ok "B: on and forced off — the same lines, the same reopen, the same ledger, log and stamps"

# --- C. budget ----------------------------------------------------------------------
st_exec_counter "$WORK/cnt" || st_fail "C: could not build the exec counter"
count() {   # <prefilter> → commands one quiet tick ran
  : > "$WORK/cnt.log"
  CNT_LOG="$WORK/cnt.log" CNT_DIR="$WORK/cnt" PATH="$WORK/cnt:$PATH" FLEET_CFG_RESTART_PREFILTER=$1 \
    FLEET_CFG_RESTART_MIGRATE="$FAKE" bash "$TICK" --quiet -- "$S" >/dev/null 2>&1
  wc -l < "$WORK/cnt.log" | tr -d ' '
}
# a QUIET fleet: nothing left to reopen — every finished stale window was reopened
# today or tried a moment ago AND carries an @loop (a lapsed one: nothing for the
# judge to backfill), nobody is mid-step; the rest are working
LAPSED='kind=wakeup next=1 ttl=0'
reset
for w in "$W_IDLE" "$W_CDX" "$W_REAP" "$W_BROKE"; do T set-option -w -t "$w" @cfg_restart_ts "$NOW"; done
for w in "$W_IDLE" "$W_REAP" "$W_BROKE" "$W_HELD" "$W_TRIED" "$W_LOOPY" "$W_HUMAN" "$W_RLATER" "$W_RKEEP" "$W_RODD"; do T set-option -w -t "$w" @loop "$LAPSED"; done
T set-option -w -t "$W_HUMAN" @human_wait off
small=$(count 1); small_off=$(count 0)
i=0
while [ "$i" -lt 10 ]; do
  mk "w$i" working bbbbbbbbbbbb v1 >/dev/null
  mk "h$i" done bbbbbbbbbbbb v1 @fleet_id "cccccccc-3333-4333-8333-0000000000$((i + 10))" @loop "$LAPSED" >/dev/null
  printf '%s cccccccc-3333-4333-8333-0000000000%s\n' "$NOW" "$((i + 10))" >> "$LEDGER"
  i=$((i + 1))
done
big=$(count 1)
printf 'budget: a quiet tick ran %s commands at 20 stale windows, %s at 40 (forced off, at 20: %s)\n' \
  "$small" "$big" "$small_off"
[ "$big" -le 9 ] || st_fail "C: a quiet tick at 40 stale windows ran $big commands (budget 9): $(LC_ALL=C sort "$WORK/cnt.log" | uniq -c | tr '\n' ' ')"
[ "$big" -le "$small" ] || st_fail "C: 20 more stale windows added $((big - small)) commands to a quiet tick — the cost is per window again"
[ "$small_off" -gt $((small + 13)) ] || st_fail "C: forced off, the tick should judge every stale window (got $small_off against $small) — is FLEET_CFG_RESTART_PREFILTER=0 still the old road?"
st_eq "C: …and at 40 the count is still every stale window" "40" "$(run --count)"
# a finished session its own @reap_policy hands to the idle reaper (every new task:
# idle:2h) — never tried, not reopened today, no @loop: the judge's `reap`, said for
# all of them by ONE fleet_reap_policy.py, not one a window
i=0
while [ "$i" -lt 10 ]; do mk "r$i" done bbbbbbbbbbbb v1 @reap_policy "idle:$((i + 1))h" >/dev/null; i=$((i + 1)); done
reaps=$(count 1); reaps_off=$(count 0)
printf 'budget: +10 finished windows the idle reaper owns: %s commands (forced off: %s)\n' "$reaps" "$reaps_off"
[ "$reaps" -le "$big" ] || st_fail "C: 10 finished windows with an idle-owned @reap_policy added $((reaps - big)) commands to a quiet tick — a judge a window is back"
[ "$reaps_off" -ge $((reaps + 20)) ] || st_fail "C: forced off, those ten should each be judged (got $reaps_off against $reaps)"
st_eq "C: …and --list still says the judge's word for each" 10 "$(run --list | grep -c "	r[0-9]	reap$")"
for w in $(T list-windows -t "=$S" -F '#{window_id} #{window_name}' | awk '$2 ~ /^r[0-9]$/ { print $1 }'); do T kill-window -t "$w"; done
# the true count of that quiet tick: every process, subshells included. A reading
# is an upper bound (others' forks only add): within 20 is proof on any host, over
# it is red only on three ticks between quiet windows (st_proc_budget)
st_proc_budget 20 5 env FLEET_CFG_RESTART_MIGRATE="$FAKE" bash "$TICK" --quiet -- "$S"; verdict=$?
printf 'budget: one quiet tick over 40 stale windows is at most %s processes, subshells included (budget 20)\n' "${ST_PROCS:-?}"
case "$verdict" in
  0) ;;
  1) st_fail "C: one quiet tick is $ST_PROCS processes on a quiet host (budget 20)" ;;
  *) printf 'note C: the host is busy (or the pid counter wrapped) — the count is over the budget of 20 with others'"'"' forks in it: reported, not asserted\n' ;;
esac
# …but a reopened-today window with NO @loop is the judge's again: its transcript may hold one
mk hx done bbbbbbbbbbbb v1 @fleet_id cccccccc-3333-4333-8333-000000000099 >/dev/null
printf '%s cccccccc-3333-4333-8333-000000000099\n' "$NOW" >> "$LEDGER"
more=$(count 1)
[ "$more" -gt "$big" ] || st_fail "C: a reopened-today window with no @loop was not handed to the judge ($more commands against $big) — its transcript's Loop would never be marked"
st_ok "C: no command per stale window; a quiet tick ≤ 9"

st_done "cfg-restart forks"
