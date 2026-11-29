#!/usr/bin/env bash
# context-ladder-selftest.sh — the compaction / handoff ledger (issue #1320, EPIC
# #1315 C5): logs/context-ladder.log gets one row per step, written by the script
# that performs it, and bin/fleet-doctor.sh's `context` row reads it.
#
#   RETIRED     the automatic context layer is gone: a Stop on a nearly full pane
#               whose conf still sets FLEET_AUTO_HANDOFF_PCT / FLEET_COMPACT_PREP_PCT
#               prints NO decision, stamps no @compact_stage / @handoff_armed and
#               writes no row; the retired step names (`prep`, `compacting`,
#               `handoff-nudge`, `hub-warn`, `resumed`) are not accepted
#   RESTORED    SessionStart(compact) (refocus-hook.sh) → `restored` reason `auto`,
#               ctx `-` (the pane's @ctx_pct is still the pre-compaction reading,
#               #1441) — also on a window that still carries a stale
#               `@compact_stage compacting` from an older release: no count bump
#   COMPLETE    the handoff cycle's row takes the pre-/clear ctx % + count it
#               passes (--ctx/--count beat the live pane); the cycle wiring itself
#               is asserted by fleet-handoff-selftest.sh's key-sequence leg
#   FIELDS      every row has all 9 tab-separated columns, none empty; the `#`
#               header naming them is written once
#   ROTATION    over FLEET_LADDER_LOG_MAX_BYTES the ladder log is cut to the newest
#               rows filling half the cap (header kept) — and handoff-cycle.log gets the SAME cap
#   DOCTOR      empty/missing log ⇒ PASS 「近 24h 无」; populated ⇒ PASS with the
#               24h counts (a >24h row and the retired layer's rows excluded); the
#               doctor never writes the log; a conf that still sets a retired
#               knob gets ONE `handoff` WARN naming it, none ⇒ PASS
# No real tmux server, no gh, no live Claude.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
FILES="set-claude-state.sh fleet-hook-conf.sh fleet-lib.sh fleet-client-core.sh fleet-lang.sh refocus-hook.sh handoff-latch-reset-hook.sh fleet-ladder-log.sh"
for f in $FILES fleet-doctor.sh fleet-daemon-lib.sh fleet-handoff-cycle.sh; do
  [ -f "$BIN/$f" ] || { printf 'selftest: %s not found\n' "$BIN/$f" >&2; exit 2; }
done

st_sandbox "${TMPDIR:-/tmp}/context-ladder-selftest.XXXXXX"
mkdir -p "$WORK/fakepath" "$WORK/inst/bin" "$WORK/conf/fleets/s1" "$WORK/tmp" "$WORK/widgets-issue-12"
for f in $FILES; do cp "$BIN/$f" "$WORK/inst/bin/$f"; done
STATE="$WORK/inst/bin/set-claude-state.sh"
REFOCUS="$WORK/inst/bin/refocus-hook.sh"
LADDER="$WORK/inst/bin/fleet-ladder-log.sh"
GCONF="$WORK/inst/fleet.conf"
LOG="$WORK/conf/logs/context-ladder.log"     # the default dir: $FLEET_CONF_DIR/logs (#4668)
OPTS="$WORK/opts"; SENDLOG="$WORK/send.log"
git -C "$WORK/widgets-issue-12" init -q -b issue-12 2>/dev/null || git -C "$WORK/widgets-issue-12" init -q
printf 'FLEET_REPO=acme/widgets\nFLEET_MAIN=%s/main\nFLEET_BASE_BRANCH=trunk\n' "$WORK" > "$WORK/conf/fleets/s1/conf"

# --- stateful fake tmux: options in $OPTS ("key<TAB>value"), send-keys logged ----
st_fake_tmux_opts "$WORK/fakepath"

fail() { printf 'FAIL %s\n' "$1" >&2; [ -n "${2:-}" ] && printf -- '--- detail ---\n%s\n' "$2" >&2
         printf -- '--- ladder log ---\n' >&2; cat "$LOG" >&2 2>/dev/null
         printf -- '--- opts ---\n' >&2; cat "$OPTS" >&2 2>/dev/null; exit 1; }

conf() {
  { printf 'FLEET_HANDOFF_DEFER_SECS=30\n'
    printf 'FLEET_COMPACT_PREP_PCT=%s\nFLEET_AUTO_HANDOFF_PCT=%s\n' "$1" "$2"
    printf 'FLEET_COMPACT_MAX=2\n'
  } > "$GCONF"; }
reset() {
  printf 'session_name\ts1\n@issue\t12\n@claude_state\tdone\nwindow_id\t@1\nwindow_name\twidgets-12\n' > "$OPTS"
  for kv in "$@"; do printf '%s\t%s\n' "${kv%%=*}" "${kv#*=}" >> "$OPTS"; done
  : > "$SENDLOG"
}
getopt() { awk -F'\t' -v k="$1" '$1 == k { print $2 }' "$OPTS"; }
penv() { env -i PATH="$WORK/fakepath:/usr/bin:/bin" HOME="$WORK" TMPDIR="$WORK/tmp" \
           TMUX="$WORK/sock,1,0" TMUX_PANE='%9' FLEET_CONF_DIR="$WORK/conf" \
           FAKE_OPTS="$OPTS" FAKE_SENDLOG="$SENDLOG" "$@"; }
stop() { OUT=$(cd "$WORK/widgets-issue-12" && printf '{}' | penv sh "$STATE" 'done' 2>&1); }
compact_start() {
  OUT=$(cd "$WORK/widgets-issue-12" && printf '{"hook_event_name":"SessionStart","source":"compact"}' \
        | penv FLEET_SKIP_GLOBAL_CONF=1 bash "$REFOCUS" 2>&1)
}
# row <n> — the n-th data row (1-based), tab-separated.
row() { grep -v '^#' "$LOG" 2>/dev/null | sed -n "${1}p"; }
rows() { [ -f "$LOG" ] || { echo 0; return; }; awk '!/^#/ { n++ } END { print n + 0 }' "$LOG"; }
# expect <n> <step> <ctx> <count> <reason-glob> — check the n-th row's fields.
expect() {
  local r; r=$(row "$1")
  IFS=$'\t' read -r e_ep _ e_step e_sess e_pane e_win e_ctx e_cnt e_rsn <<<"$r"
  [ "$e_step" = "$2" ] || fail "row $1 step: want $2, got '$e_step'" "$r"
  [ "$e_sess" = s1 ] && [ "$e_pane" = '%9' ] && [ "$e_win" = widgets-12 ] \
    || fail "row $1 ($2): session/pane/window must be s1 / %9 / widgets-12" "$r"
  [ "$e_ctx" = "$3" ] || fail "row $1 ($2): ctx want $3, got '$e_ctx'" "$r"
  [ "$e_cnt" = "$4" ] || fail "row $1 ($2): count want $4, got '$e_cnt'" "$r"
  # shellcheck disable=SC2053
  [[ "$e_rsn" == $5 ]] || fail "row $1 ($2): reason want '$5', got '$e_rsn'" "$r"
  case "$e_ep" in ''|*[!0-9]*) fail "row $1 ($2): epoch not numeric" "$r" ;; esac
}

# ---- RETIRED: no automatic step is left ----------------------------------------
conf 70 90
for pct in 75 92; do
  reset "@ctx_pct=$pct"
  stop
  [ -z "$OUT" ] || fail "RETIRED: a Stop at ${pct}% printed a decision — the automatic layer is gone" "$OUT"
  [ -z "$(getopt @compact_stage)$(getopt @handoff_armed)$(getopt @ctx_warn)" ] \
    || fail "RETIRED: a Stop at ${pct}% stamped a ladder option"
done
reset '@ctx_pct=92' '@compact_count=2'
stop
[ -z "$OUT" ] || fail "RETIRED: a Stop past the old compaction cap printed a decision" "$OUT"
[ ! -s "$SENDLOG" ] || fail "RETIRED: something was typed into the pane" "$(cat "$SENDLOG")"
[ "$(rows)" = 0 ] || fail "RETIRED: the Stop hook wrote a ledger row" "$(cat "$LOG" 2>/dev/null)"
for step in prep compacting handoff-nudge hub-warn resumed; do
  penv sh "$LADDER" "$step" --pane '%9' --reason x
done
[ "$(rows)" = 0 ] || fail "RETIRED: a retired step name still writes a row" "$(cat "$LOG" 2>/dev/null)"
[ ! -e "$BIN/fleet-compact-send.sh" ] || fail "RETIRED: bin/fleet-compact-send.sh is back"
st_ok "RETIRED: a Stop past the old lines says nothing, stamps nothing, logs nothing; old step names are refused"

# ---- RESTORED (auto — also over a stale stamp of the old layer) -----------------
reset '@ctx_pct=75' '@compact_stage=compacting' '@compact_count=1'
compact_start
[ "$(getopt @compact_count)" = 1 ] || fail "RESTORED: the retired compaction count was bumped" "$OUT"
[ "$(getopt @compact_stage)" = compacting ] || fail "RESTORED: the stale stage stamp was rewritten" "$OUT"
expect 1 restored - 1 auto
[ ! -s "$SENDLOG" ] || fail "RESTORED: a resume was sent after the compaction" "$(cat "$SENDLOG")"
reset '@ctx_pct=31'
compact_start
expect 2 restored - 0 auto
st_ok "RESTORED: SessionStart(compact) logs one `auto` row; a stale compacting stamp changes nothing"

# ---- COMPLETE: the cycle's pre-/clear capture beats the zeroed live pane --------
reset '@ctx_pct=4'
penv sh "$LADDER" handoff-complete --pane '%9' --socket s1 --ctx 88 --count 2 --reason 'resumed from issue #12'
expect 3 handoff-complete 88 2 'resumed from issue #12'
grep -q 'fleet-ladder-log.sh" handoff-complete' "$BIN/fleet-handoff-cycle.sh" \
  || fail "COMPLETE: fleet-handoff-cycle.sh no longer writes the handoff-complete row"
st_ok "COMPLETE: handoff-complete carries the ctx % + count captured before the /clear"

# ---- FIELDS + HEADER -----------------------------------------------------------
bad=$(grep -v '^#' "$LOG" | awk -F '\t' 'NF != 9 { print; next } { for (i = 1; i <= 9; i++) if ($i == "") { print; next } }')
[ -z "$bad" ] || fail "FIELDS: a row lacks one of the 9 columns" "$bad"
[ "$(grep -c '^# epoch	time	step	session	pane	window	ctx_pct	count	reason$' "$LOG")" = 1 ] \
  || fail "FIELDS: the column header must be written exactly once"
# a pane-less, tmux-less write still yields a full row (dashes), never a short one
env -i PATH=/usr/bin:/bin FLEET_HANDOFF_LOG_DIR="$WORK/bare" sh "$LADDER" restored --reason $'a\tb'
r=$(grep -v '^#' "$WORK/bare/context-ladder.log")
[ "$(printf '%s' "$r" | awk -F '\t' '{ print NF }')" = 9 ] || fail "FIELDS: a tab in the reason split the row" "$r"
env -i PATH=/usr/bin:/bin FLEET_HANDOFF_LOG_DIR="$WORK/bare" sh "$LADDER" bogus-step
[ "$(grep -vc '^#' "$WORK/bare/context-ladder.log")" = 1 ] || fail "FIELDS: an unknown step must write nothing"
st_ok "FIELDS: 9 columns on every row, header once, free text flattened, unknown steps ignored"

# ---- ROTATION: the ladder log and handoff-cycle.log share one cap ---------------
R="$WORK/rot"; mkdir -p "$R"
for i in $(seq 1 200); do
  env -i PATH=/usr/bin:/bin FLEET_HANDOFF_LOG_DIR="$R" FLEET_LADDER_LOG_MAX_BYTES=4000 \
    sh "$LADDER" restored --reason "row-$i"
done
sz=$(wc -c < "$R/context-ladder.log" | tr -d ' ')
[ "$sz" -le 4000 ] || fail "ROTATION: ladder log $sz bytes, cap 4000"
[ "$(grep -c '^# epoch' "$R/context-ladder.log")" = 1 ] || fail "ROTATION: trimming dropped the header"
grep -q 'row-200$' "$R/context-ladder.log" || fail "ROTATION: the newest row must survive"
grep -q 'row-1$' "$R/context-ladder.log" && fail "ROTATION: the oldest row must be trimmed"
for i in $(seq 1 300); do printf '2026-10-03T00:00:00 [%%9] cycle line %s\n' "$i"; done > "$R/handoff-cycle.log"
env -i PATH=/usr/bin:/bin HOME="$WORK" FLEET_HANDOFF_LOG_DIR="$R" FLEET_LADDER_LOG_MAX_BYTES=4000 \
  bash "$BIN/fleet-handoff-cycle.sh" >/dev/null 2>&1   # no --pane: refuses, after the trim
sz=$(wc -c < "$R/handoff-cycle.log" | tr -d ' ')
[ "$sz" -le 4000 ] || fail "ROTATION: handoff-cycle.log $sz bytes — not under the same cap"
grep -q 'cycle line 300$' "$R/handoff-cycle.log" || fail "ROTATION: handoff-cycle.log lost its newest line"
st_ok "ROTATION: both logs cut to the newest rows filling half the cap past FLEET_LADDER_LOG_MAX_BYTES"

# ---- DOCTOR --------------------------------------------------------------------
D="$WORK/doc"; mkdir -p "$D/bin" "$D/conf" "$D/logs"
cp "$BIN/fleet-doctor.sh" "$BIN/fleet-daemon-lib.sh" "$D/bin/"
doctor_all() { env -i LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 PATH="$WORK/fakepath:/usr/bin:/bin" HOME="$WORK" FLEET_CONF_DIR="$D/conf" \
             FAKE_OPTS="$WORK/doc-opts" FAKE_SENDLOG=/dev/null "$@" sh "$D/bin/fleet-doctor.sh" 2>&1; }
doctor() { doctor_all "$@" | grep -E '^ *(PASS|WARN|FAIL) +context '; }
line=$(doctor)
case "$line" in *PASS*'近 24h 无'*) : ;; *) fail "DOCTOR: no log ⇒ PASS 「近 24h 无」" "$line" ;; esac
[ -e "$D/logs/context-ladder.log" ] && fail "DOCTOR: the doctor must not create the log"
now=$(date +%s)
{ printf '# epoch\ttime\tstep\tsession\tpane\twindow\tctx_pct\tcount\treason\n'
  printf '%s\tt\trestored\ts1\t%%9\tw\t70\t1\tfleet\n' $(( now - 90000 ))   # > 24h: excluded
  printf '%s\tt\tcompacting\ts1\t%%9\tw\t72\t0\tmap\n' $(( now - 60 ))
  printf '%s\tt\trestored\ts1\t%%9\tw\t40\t1\tfleet\n' $(( now - 50 ))
  printf '%s\tt\trestored\ts1\t%%9\tw\t35\t1\tauto\n' $(( now - 40 ))
  printf '%s\tt\thandoff-nudge\ts1\t%%9\tw\t91\t1\tpct >= 90%%\n' $(( now - 30 ))
  printf '%s\tt\thandoff-complete\ts1\t%%9\tw\t91\t1\tdoc\n' $(( now - 20 ))
} > "$D/logs/context-ladder.log"
before=$(cksum < "$D/logs/context-ladder.log")
line=$(doctor)
case "$line" in *PASS*'近 24h 压缩 2 次、交接 1 次'*) : ;;
  *) fail "DOCTOR: populated log ⇒ 24h counts (the >24h row excluded)" "$line" ;; esac
case "$line" in *'发起'*|*'提示'*) fail "DOCTOR: the retired layer's rows must not be counted" "$line" ;; esac
[ "$(cksum < "$D/logs/context-ladder.log")" = "$before" ] || fail "DOCTOR: the doctor wrote the log"
line=$(doctor FLEET_HANDOFF_LOG_DIR="$WORK/nowhere")
case "$line" in *PASS*'近 24h 无'*) : ;; *) fail "DOCTOR: FLEET_HANDOFF_LOG_DIR must steer the read" "$line" ;; esac
st_ok "DOCTOR: context row PASSes — 「近 24h 无」 when empty, 24h counts when not, read-only"

# ---- DOCTOR: an old `restored fleet` row with no `resumed` row never WARNs --------
{ printf '# epoch\ttime\tstep\tsession\tpane\twindow\tctx_pct\tcount\treason\n'
  printf '%s\tt\trestored\ts1\t%%9\tw9\t-\t1\tfleet\n' $(( now - 3000 ))
  printf '%s\tt\tresumed\ts1\t%%9\tw9\t30\t1\tmod\n' $(( now - 2990 ))
  printf '%s\tt\trestored\ts1\t%%7\tw7\t-\t1\tfleet\n' $(( now - 900 ))
} > "$D/logs/context-ladder.log"
line=$(doctor)
case "$line" in *PASS*) : ;; *) fail "DOCTOR: the resume sender is retired — an unresumed old row must not WARN" "$line" ;; esac
st_ok "DOCTOR: rows of the retired resume sender are read as history, never a WARN"

# ---- DOCTOR: a conf that still sets a retired knob is told so, once -------------
hrow() { doctor_all | grep -E '^ *(PASS|WARN|FAIL) +handoff ' | grep -E 'retired|manual'; }
line=$(hrow)
case "$line" in *PASS*'manual'*) : ;; *) fail "DOCTOR: no retired knob set ⇒ one PASS handoff row" "$line" ;; esac
printf 'FLEET_HOST=1\nFLEET_AUTO_HANDOFF_PCT=80\n' > "$D/conf/fleet.conf"
mkdir -p "$D/conf/fleets/s1"; printf 'FLEET_COMPACT_PREP_PCT=60\n' > "$D/conf/fleets/s1/conf"
line=$(hrow)
[ "$(printf '%s\n' "$line" | wc -l | tr -d ' ')" = 1 ] || fail "DOCTOR: the retired-knob notice must be ONE row" "$line"
case "$line" in *WARN*'ignored'*'FLEET_AUTO_HANDOFF_PCT=80'*'FLEET_COMPACT_PREP_PCT=60'*) : ;;
  *) fail "DOCTOR: a conf that still sets FLEET_AUTO_HANDOFF_PCT=80 must get one WARN naming it as ignored" "$line" ;; esac
printf 'FLEET_HOST=1\n# retired #auto-context: FLEET_AUTO_HANDOFF_PCT=80\n' > "$D/conf/fleet.conf"; rm -f "$D/conf/fleets/s1/conf"
line=$(hrow)
case "$line" in *PASS*) : ;; *) fail "DOCTOR: once migrate commented the line out the row is PASS again" "$line" ;; esac
st_ok "DOCTOR: a still-set retired knob ⇒ one handoff WARN naming it; commented out ⇒ PASS"

printf 'context-ladder-selftest: all legs PASS\n'
