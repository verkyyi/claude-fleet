#!/bin/bash
# fleet-held-lib-selftest.sh — the shared harness of a hold inside a tick
# (bin/fleet-held-lib.sh): the three-position setting, the counter file, the
# did-work log and the hold directory under the install directory's name.
#
#   A. setting   — 0 / report / 1, and anything else is 0.
#   B. counters  — global/<tick>.held-report holds exactly the eight lines, in
#                  order; totals add up over ticks; a tick that counted nothing
#                  writes nothing; a release rollover moves the `release` line and
#                  keeps every total; a damaged file loses only the damaged lines.
#   C. log       — logs/held-report.log gets one line only for a would-skip that
#                  did work: `<epoch> tick=<name> window=<id> what=<names>`; a
#                  value, a path or a name with a space cannot be written into
#                  it; past its bound the older half goes.
#   D. release   — the hold directory is named after the directory the install
#                  REALLY is (through two links, as a managed login's is); a new
#                  release's first begin removes the other releases' holds; an
#                  install whose name is not one plain word gets no hold at all.
#   E. carry     — counts made in a subshell reach the shell that flushes, once.
#   G. slots     — a tick with two holds keeps each one's counts and tick name in
#                  a slot of its own (fleet_held_save / fleet_held_load).
#   H. why not   — refused.<reason> <n> lines after the eight: why a judgement was
#                  not skipped, by fixed words, kept over ticks.
#   F. forks     — a tick that only counts and flushes starts ONE process (the
#                  rename), none when it counted nothing.
#
# No tmux, no fleet. Exit 0 = pass.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_sandbox "${TMPDIR:-/tmp}/heldlib-selftest.XXXXXX" physical
export FLEET_CONF_DIR="$WORK/conf" HOME="$WORK/home"
mkdir -p "$WORK/home" "$WORK/inst/rel-a/bin" "$WORK/inst/rel-b/bin" "$WORK/inst/bad name/bin"
ln -s rel-a "$WORK/inst/current"; ln -s "$WORK/inst/current" "$WORK/fleet"
# shellcheck source=/dev/null
. "$BIN/fleet-held-lib.sh"
REP="$WORK/conf/global/demo.held-report"; LOGF="$WORK/conf/logs/held-report.log"

# --- A. the setting -------------------------------------------------------------
for v in 0 '' off true 2 yes REPORT ' 1'; do
  fleet_held_mode_v "$v"; st_eq "A: [$v] is off" 0 "$_FHELD_MODE"
done
fleet_held_mode_v report; st_eq "A: report" report "$_FHELD_MODE"
fleet_held_mode_v 1; st_eq "A: 1" 1 "$_FHELD_MODE"
st_ok "A: 0 · report · 1, anything else is 0"

# --- B. counters ----------------------------------------------------------------
fleet_held_begin demo "$WORK/fleet/bin" 1000 || st_fail "B: begin refused a plain install"
st_eq "B: the hold directory carries the tick and the release" "$WORK/conf/global/demo.held.rel-a" "$_FHELD_DIR"
fleet_held_flush
[ ! -e "$REP" ] || st_fail "B: a tick that counted nothing wrote the counter file"
fleet_held_note ran 3; fleet_held_note would_skip; fleet_held_note would_skip; fleet_held_flush 1001
st_eq "B: the eight lines, in order" "would_skip 2
did_work 0
skipped 0
ran 3
first 1001
last 1001
last_did_work 0 -
release rel-a" "$(cat "$REP")"
fleet_held_begin demo "$WORK/fleet/bin" 1060; fleet_held_note skipped 5; fleet_held_note ran; fleet_held_flush 1061
st_eq "B: totals add up; first stays, last moves" "would_skip 2|did_work 0|skipped 5|ran 4|first 1001|last 1061" \
  "$(sed -n 1,6p "$REP" | tr '\n' '|' | sed 's/|$//')"
# a release rollover: the link moves, the totals stay
touch "$_FHELD_DIR/x.key"
rm "$WORK/inst/current"; ln -s rel-b "$WORK/inst/current"
fleet_held_begin demo "$WORK/fleet/bin" 1120 || st_fail "B: begin refused after the rollover"
fleet_held_note skipped 1; fleet_held_flush 1121
st_eq "B: a rollover keeps every total and moves the release line" "would_skip 2|did_work 0|skipped 6|ran 4|first 1001|last 1121|last_did_work 0 -|release rel-b" \
  "$(tr '\n' '|' < "$REP" | sed 's/|$//')"
# a damaged file: the lines that still read are kept, the rest start again
printf 'would_skip 7\ndid_work x\ngarbage\nskipped\nran 9 trailing\n' > "$REP"
fleet_held_begin demo "$WORK/fleet/bin" 1180; fleet_held_note ran; fleet_held_flush 1181
st_eq "B: a damaged file loses only its damaged lines" "would_skip 7|did_work 0|skipped 0|ran 10|first 1181|last 1181|last_did_work 0 -|release rel-b" \
  "$(tr '\n' '|' < "$REP" | sed 's/|$//')"
for f in "$WORK/conf/global"/*; do
  case "${f##*/}" in demo.held*) ;; *) st_fail "B: something else was left in global/: ${f##*/}" ;; esac
done
st_ok "B: the counter file — eight lines, totals kept over ticks, a rollover and a damaged file"

# --- C. the log -----------------------------------------------------------------
[ ! -e "$LOGF" ] || st_fail "C: the log exists before any would-skip did work"
fleet_held_begin demo "$WORK/fleet/bin" 2000
fleet_held_note would_skip; fleet_held_did_work @12 @loop,attention; fleet_held_flush 2001
st_eq "C: one line, names only" "2000 tick=demo window=@12 what=@loop,attention" "$(cat "$LOGF")"
st_has "C: the counter names the window and the moment" "$(cat "$REP")" "last_did_work 2000 @12"
st_has "C: …and counts it" "$(cat "$REP")" "did_work 1"
fleet_held_begin demo "$WORK/fleet/bin" 2060
fleet_held_did_work 'my window' '/Users/alice/secret path=1 $(x)'; fleet_held_flush 2061
st_eq "C: a name with a space is not an id; a value or a path is cut down to name characters" \
  "2060 tick=demo window=- what=Usersalicesecretpath1x" "$(tail -n 1 "$LOGF")"
fleet_held_begin demo "$WORK/fleet/bin" 2120; fleet_held_note ran; fleet_held_flush 2121
st_has "C: a later tick with no did-work keeps the last one" "$(cat "$REP")" "last_did_work 2060 -"
st_eq "C: …and writes no log line" 2 "$(wc -l < "$LOGF" | tr -d ' ')"
i=0; while [ "$i" -lt 60 ]; do printf '%s tick=demo window=@1 what=filler-%s\n' "$i" "$i" >> "$LOGF"; i=$((i + 1)); done
export FLEET_HELD_LOG_MAX=1000; fleet_held_begin demo "$WORK/fleet/bin" 2180; fleet_held_did_work @3 @repo
n=$(wc -l < "$LOGF" | tr -d ' ')
[ "$n" -le 33 ] || st_fail "C: past its bound the log kept $n lines (the older half should have gone)"
st_eq "C: the newest line is the last" "2180 tick=demo window=@3 what=@repo" "$(tail -n 1 "$LOGF")"
unset FLEET_HELD_LOG_MAX; fleet_held_flush 2181
st_ok "C: the log — one line a did-work, names only, bounded"

# --- D. release -----------------------------------------------------------------
[ ! -d "$WORK/conf/global/demo.held.rel-a" ] || st_fail "D: the old release's holds outlived the first begin of the new one"
[ -d "$WORK/conf/global/demo.held.rel-b" ] || st_fail "D: no hold directory for the release the links end in"
[ -f "$REP" ] || st_fail "D: the rollover's sweep took the counter file"
mkdir -p "$WORK/conf/global/other.held.rel-a"
fleet_held_begin demo "$WORK/fleet/bin" 3000
[ -d "$WORK/conf/global/other.held.rel-a" ] || st_fail "D: one tick's rollover removed another tick's holds"
if fleet_held_begin demo "$WORK/inst/bad name/bin" 3000; then st_fail "D: an install directory whose name is not one word got a hold"; fi
st_eq "D: …and no directory" "" "$_FHELD_DIR"
if fleet_held_begin demo "$WORK/nowhere/bin" 3000; then st_fail "D: an install that cannot be read got a hold"; fi
if fleet_held_begin 'De mo' "$WORK/fleet/bin" 3000; then st_fail "D: a tick name that is not one word got a hold"; fi
was=$PWD; fleet_held_release_v "$WORK/fleet/bin"; st_eq "D: reading the release leaves the working directory alone" "$was" "$PWD"
st_eq "D: the release is the real directory's name, through both links" rel-b "$_FHELD_REL"
st_ok "D: holds live under the install directory's name; a new release starts with none"

# --- E. carry -------------------------------------------------------------------
rm -f "$REP"
( fleet_held_begin demo "$WORK/fleet/bin" 4000; fleet_held_note skipped 2; fleet_held_note ran; fleet_held_carry_out )
( fleet_held_begin demo "$WORK/fleet/bin" 4003; fleet_held_note would_skip; fleet_held_did_work @7 @repo; fleet_held_carry_out )
( fleet_held_begin demo "$WORK/fleet/bin" 4001; fleet_held_carry_out )   # counted nothing: no line
fleet_held_begin demo "$WORK/fleet/bin" 0; fleet_held_carry_in; fleet_held_flush
st_eq "E: two subshells' counts, one rewrite, the newest clock" "would_skip 1|did_work 1|skipped 2|ran 1|first 4003|last 4003|last_did_work 4003 @7|release rel-b" \
  "$(tr '\n' '|' < "$REP" | sed 's/|$//')"
[ ! -s "$REP.carry" ] || st_fail "E: the carried lines were not taken out"
fleet_held_begin demo "$WORK/fleet/bin" 0; fleet_held_carry_in; fleet_held_flush
st_has "E: …and are not counted twice" "$(cat "$REP")" "skipped 2"
st_ok "E: a subshell's counts reach the flush, once"

# --- G. two holds in one tick ---------------------------------------------------
rm -f "$REP" "$WORK/conf/global/other.held-report"
fleet_held_begin demo "$WORK/fleet/bin" 6000; fleet_held_save A
fleet_held_begin other "$WORK/fleet/bin" 6000; fleet_held_save B
fleet_held_load A; fleet_held_note skipped 3; fleet_held_save A
fleet_held_load B; fleet_held_note would_skip; fleet_held_did_work @9 verdict; fleet_held_save B
fleet_held_load A; fleet_held_note ran; fleet_held_save A
fleet_held_load A; fleet_held_flush 6001; fleet_held_load B; fleet_held_flush 6001
st_eq "G: the first hold's counts are its own" "would_skip 0|did_work 0|skipped 3|ran 1" "$(sed -n 1,4p "$REP" | tr '\n' '|' | sed 's/|$//')"
st_eq "G: …and the second's" "would_skip 1|did_work 1|skipped 0|ran 0" "$(sed -n 1,4p "$WORK/conf/global/other.held-report" | tr '\n' '|' | sed 's/|$//')"
st_eq "G: the did-work line carries the tick it was counted for" "6000 tick=other window=@9 what=verdict" "$(tail -n 1 "$LOGF")"
if fleet_held_save 'a b'; then st_fail "G: a slot name that is not one word was taken"; fi
st_ok "G: two holds in one tick — a slot each, a counter file each"

# --- H. why not ------------------------------------------------------------------
rm -f "$REP"
fleet_held_begin demo "$WORK/fleet/bin" 7000
fleet_held_note ran 4; fleet_held_note would_skip
fleet_held_refuse task; fleet_held_refuse no-prior; fleet_held_refuse task; fleet_held_refuse 'Bad Word'
fleet_held_flush 7001
st_eq "H: after the eight lines, one line a reason, in the order they first appeared" "release rel-b|refused.task 2|refused.no-prior 1|refused.other 1" \
  "$(sed -n '8,$p' "$REP" | tr '\n' '|' | sed 's/|$//')"
fleet_held_begin demo "$WORK/fleet/bin" 7060; fleet_held_refuse changed; fleet_held_refuse task; fleet_held_flush 7061
st_eq "H: the counts add up over ticks; a tick that only refused still writes" "refused.task 3|refused.no-prior 1|refused.other 1|refused.changed 1" \
  "$(sed -n '9,$p' "$REP" | tr '\n' '|' | sed 's/|$//')"
st_eq "H: …and the eight lines are where they were" "would_skip 1|did_work 0|skipped 0|ran 4" "$(sed -n 1,4p "$REP" | tr '\n' '|' | sed 's/|$//')"
st_ok "H: refused.<reason> <n> — fixed words, kept over ticks"

# --- F. forks -------------------------------------------------------------------
cat > "$WORK/tick.sh" <<EOF
#!/bin/bash
. "$BIN/fleet-held-lib.sh"
fleet_held_begin demo "$WORK/fleet/bin" 5000 || exit 9
i=0; while [ \$i -lt \${1:-0} ]; do fleet_held_note skipped; i=\$((i + 1)); done
fleet_held_flush 5001
EOF
st_proc_budget 2 7 /bin/bash "$WORK/tick.sh" 40; v=$?
printf 'forks: a tick that counts 40 skips and flushes is at most %s processes (bash + the rename)\n' "${ST_PROCS:-?}"
[ "$v" != 1 ] || st_fail "F: counting and flushing took $ST_PROCS processes on a quiet host (budget 2)"
[ "$v" = 0 ] || printf 'note F: the host is busy — the count is over 2 with others'"'"' forks in it: reported, not asserted\n'
st_proc_budget 1 7 /bin/bash "$WORK/tick.sh" 0; v=$?
printf 'forks: a tick that counted nothing is at most %s (bash)\n' "${ST_PROCS:-?}"
[ "$v" != 1 ] || st_fail "F: a tick that counted nothing took $ST_PROCS processes on a quiet host (budget 1)"
st_ok "F: one rename a counting tick, nothing else"

printf 'PASS %s\n' "${0##*/}"
