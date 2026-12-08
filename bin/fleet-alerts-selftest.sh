#!/bin/bash
# fleet-alerts-selftest.sh — pins issue #1238: ONE producer (bin/fleet-alerts.sh)
# writes $G/alerts.ndjson; the status bar only COUNTS it, each count only when it
# is not zero (issue #1616 — #1238's fixed-width blanks are gone); the
# `prefix !` popup lists it, one action per row; an alarm cannot be muted; a
# cleared alert leaves a ↻ trace; the old sentence wording is gone from bin/.
#
#   1. counts   — `✖ N ▲ N`, each only when ≠ 0: nothing at all with 0 alerts,
#                 no ✖ slot with warnings only, both clickable ranges
#   2. quota    — hub gone: `✖ 1`, first popup row `quota · stale`; back: that
#                 row carries ↻ (healed) until FLEET_ALERTS_TRACE, then drops
#   3. since    — a standing alert keeps its first-seen time across writes
#   4. mute     — a warning mutes out of the count for FLEET_ALERTS_MUTE_SECS;
#                 an alarm refuses (exit 3) and keeps counting; expiry restores
#   5. actions  — every row names one action the popup can run
#   6. accounts — .fleet-account.py's all-capped stamp → `accounts · all capped`;
#                 an account.model-limited row → `model · capped · fable → opus`
#   7. needs    — @claude_state needs/failed windows → ● rows (question /
#                 permission / blocked / waiting / failed; empty @issue safe);
#                 a writer with no tmux keeps the previous needs rows; each
#                 row's `detail` is the question's own words
#                 (@claude_needs_detail, issue #1951) — Claude's and Codex's
#                 alike
#   8. degenerate — nothing configured: no rows, an empty bar
#  13. machine  — 负载 per core ≥ 0.9 / 内存 ≥ 85 % HELD 5 minutes → `▲ machine ·
#                 load high` / `memory high` (issue #1616: they left the bar) and
#                 ONE notice in the person's words; 0.85↔0.95 jitter for 30 min →
#                 nothing; under 0.6 / 80 % for 10 min the row greys (↻) and the
#                 SAME notice is amended (info, 「已回落 HH:MM」) — no 「已恢复」 row,
#                 no second notice (T899); the knobs move the line; MACHINE=0 off
#  10. act      — ↵ on a kick row returns at once (the kick runs detached and
#                 toasts its outcome); kick-daemons passes ONLY the row's
#                 detail units as --unit, never --force; a healed row kicks
#                 nothing; kick-collect is `--unit collect --force` (#1242)
#  11. events   — issue #1617: `fleet-alerts.sh event` records a background
#                 event → one ▲ row (counts +1, ↵ reads the text) and NO toast;
#                 a FLEET_ALERT_FLASH_KINDS kind (disk-red) flashes once on
#                 its socket AND is recorded; same text twice in 60s is one event;
#                 past FLEET_ALERTS_EVENT_LIVE it leaves the count without a ↻
#                 trace and stays in the popup's history; 30 days drops it
#  12. lint     — a daemon (every launchd/*.tmpl script) or background helper
#                 carrying a bare `display-message` (no -p) is red unless the
#                 line says `# toast-ok: <why>`; the whitelist lives in ONE file
#  14. reauth   — issue #1469 / EPIC #1665 C2: a Codex profile in
#                 reauth_required (via .fleet-account.py, the one judge) → one
#                 `▲ accounts · reauth · <profile>` row carrying the login
#                 command + ONE account-reauth flash (never a second live row);
#                 the row keeps its since; valid again → ↻; no ccquota → nothing
#   9. wording  — `pace spread` / `quota blind` / `via banner` /
#                 `no locally reachable` appear nowhere in bin/; `prefix !` is
#                 bound and on the cheatsheet
#
# No live tmux, no network: tmux is a shim, TMPDIR is a sandbox.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
CHECKS=0
eq() { [ "$2" = "$3" ] || st_fail "$1" "want: [$2]
 got: [$3]"; st_count; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/fleet-alerts-selftest.XXXXXX") || exit 2
WORK="$(cd "$WORK" && pwd -P)"
[ -n "${KEEP:-}" ] || trap 'rm -rf "$WORK"' EXIT
G="$WORK/.claude-dash/global"; mkdir -p "$G" "$WORK/acc" "$WORK/shim"
# FLEET_ALERTS_MACHINE=0: this box's own load must not add a ▲ to a count below
# (leg 11 turns it on against shims).
export TMPDIR="$WORK" FLEET_CONF_DIR="$WORK/conf" FLEET_STATUS_DISK=0 FLEET_ALERTS_MACHINE=0
unset TMUX CCQUOTA_HUB_URL FLEET_ACCOUNTS_DIR 2>/dev/null
FA="$BIN/fleet-alerts.sh"
fa() { bash "$FA" "$@"; }
now() { date +%s; }
# Visible width of a tmux-format string: styles/ranges draw nothing.
# Characters, not bytes (✖ ▲ are 3 each): wc -m under a UTF-8 locale.
vis() { printf '%s' "$1" | sed 's/#\[[^]]*\]//g' | LC_ALL=C.UTF-8 wc -m | tr -d ' '; }
row() {  # id severity subject condition value since action → one ndjson row
  printf '{"id":"%s","severity":"%s","subject":"%s","condition":"%s","value":"%s","since":%s,"action":"%s","healed_at":0,"target":"","detail":""}\n' "$@"
}

# ----------------------------------------------------------------- 1. counts ----
: > "$G/alerts.ndjson"
eq "1: no alerts → the bar draws nothing at all (issue #1616)" "" "$(fa bar)"
row a1 alarm quota stale 47m "$(now)" accounts > "$G/alerts.ndjson"
b1=$(fa bar)
case "$b1" in *"✖ 1"*) st_count ;; *) st_fail "1: one alarm does not read ✖ 1" "$b1" ;; esac
case "$b1" in *"▲"*) st_fail "1: no warning → no ▲ slot" "$b1" ;; *) st_count ;; esac
{ for i in 1 2 3; do row "a$i" alarm dash stale 1m "$(now)" kick-collect; done
  for i in 1 2 3 4; do row "w$i" warning quota uneven '37 pts' "$(now)" accounts; done; } > "$G/alerts.ndjson"
b7=$(fa bar)
case "$b7" in *"✖ 3"*"▲ 4"*) st_count ;; *) st_fail "1: the 7-alert bar does not read ✖ 3 ▲ 4" "$b7" ;; esac
case "$b7" in *"range=user|alarm"*"range=user|warning"*) st_count ;; *) st_fail "1: the counts are not clickable ranges" "$b7" ;; esac
eq "1: ✖ 3 ▲ 4 is 7 columns, no blanks around it" 7 "$(vis "$b7")"
{ for i in 1 2 3 4; do row "w$i" warning quota uneven '37 pts' "$(now)" accounts; done; } > "$G/alerts.ndjson"
b4=$(fa bar)
case "$b4" in *"✖"*|*"range=user|alarm"*) st_fail "1: warnings only → no ✖ slot, no alarm range" "$b4" ;; *) st_count ;; esac
eq "1: ▲ 4 alone is 3 columns" 3 "$(vis "$b4")"
{ for i in $(seq 1 120); do row "a$i" alarm dash stale 1m "$(now)" kick-collect; done; } > "$G/alerts.ndjson"
case "$(fa bar)" in *"✖ 99#"*) st_count ;; *) st_fail "1: a count past 99 reads 99" "$(fa bar)" ;; esac
case "$(fa bar)" in *quota*|*stale*|*"·"*) st_fail "1: a sentence leaked onto the bar" "$(fa bar)" ;; *) st_count ;; esac

# ------------------------------------------------------------------ 2. quota ----
# The quota watch retired (T549): a stale or empty quota cache raises nothing.
rm -f "$G"/alerts.*
export FLEET_ACCOUNTS_DIR="$WORK/acc" CCQUOTA_HUB_URL=http://127.0.0.1:9
printf '%s\n' $(( $(now) - 1800 )) > "$G/account.quota.ts"      # no fetch for 30m
printf 'a\t90\t40\tahead\nb\t10\t-5\tbehind\n' > "$G/quota.pace"
fa write
case "$(cat "$G/alerts.ndjson")" in *'"subject":"quota"'*) st_fail "2: a quota row was raised" "$(cat "$G/alerts.ndjson")" ;; *) st_count ;; esac
rm -f "$G/account.quota.ts" "$G/quota.pace"
unset FLEET_ACCOUNTS_DIR CCQUOTA_HUB_URL

# ------------------------------------------------------------- 3. since/heal ----
rm -f "$G"/alerts.*
export FLEET_STATUS_DISK=1 FLEET_DISK_FLOOR_GB=99999999
fa write
s1=$(sed -n 's/.*"id":"disk-low".*"since":\([0-9]*\).*/\1/p' "$G/alerts.ndjson")
[ -n "$s1" ] || st_fail "3: the disk floor raised no disk-low row" "$(cat "$G/alerts.ndjson")"
sed "s/\"since\":$s1/\"since\":$(( s1 - 600 ))/" "$G/alerts.ndjson" > "$G/x" && mv "$G/x" "$G/alerts.ndjson"
fa write
eq "3: a standing alert keeps its first-seen time" "$(( s1 - 600 ))" \
  "$(sed -n 's/.*"id":"disk-low".*"since":\([0-9]*\).*/\1/p' "$G/alerts.ndjson")"
case "$(fa list --plain)" in *"✖  disk · low · "*"10m"*) st_count ;; *) st_fail "3: row wording/duration" "$(fa list --plain)" ;; esac
unset FLEET_DISK_FLOOR_GB
fa write
case "$(cat "$G/alerts.ndjson")" in *'"id":"disk-low"'*'"healed_at":0'*) st_fail "3: recovered disk-low still counted" "$(cat "$G/alerts.ndjson")" ;; *) st_count ;; esac
case "$(fa list --plain)" in *"↻  disk · low"*"healed"*) st_count ;; *) st_fail "3: recovery left no ↻ trace" "$(fa list --plain)" ;; esac
FLEET_ALERTS_TRACE=0 fa write
case "$(fa list --plain)" in *"disk · low"*) st_fail "3: the trace ends at FLEET_ALERTS_TRACE" "$(fa list --plain)" ;; *) st_count ;; esac
export FLEET_STATUS_DISK=0

# ------------------------------------------------------------------- 4. mute ----
{ row q1 alarm quota stale 5m "$(now)" accounts; row w1 warning quota uneven '37 pts' "$(now)" accounts; } > "$G/alerts.ndjson"
eq "4: before muting" "1 1 0" "$(fa counts)"
fa mute q1 2>/dev/null; eq "4: an alarm refuses to mute (exit 3)" 3 "$?"
fa mute w1 || st_fail "4: muting a warning failed"
eq "4: a muted warning leaves the count; the alarm stays" "1 0 0" "$(fa counts)"
case "$(fa list --plain)" in *"(muted)"*) st_count ;; *) st_fail "4: the popup does not mark the muted row" "$(fa list --plain)" ;; esac
case "$(cat "$G/alerts.mute")" in "w1	"*) st_count ;; *) st_fail "4: mute file shape" "$(cat "$G/alerts.mute")" ;; esac
printf 'w1\t%s\n' $(( $(now) - 1 )) > "$G/alerts.mute"
eq "4: an expired mute counts again" "1 1 0" "$(fa counts)"

# ---------------------------------------------------------------- 5. actions ----
rm -f "$G/alerts.mute"
export FLEET_STATUS_DISK=1 FLEET_DISK_FLOOR_GB=99999999
printf '%s\t0\n' "$(now)" > "$G/account.all-capped"
fa write
unset FLEET_DISK_FLOOR_GB; export FLEET_STATUS_DISK=0
n=0
while IFS= read -r l; do
  n=$((n+1))
  case "$l" in *'"action":""'*) st_fail "5: a row with no action" "$l" ;; esac
  case "$l" in *'"action":"accounts"'*|*'"action":"kick-collect"'*|*'"action":"kick-daemons"'*|*'"action":"disk"'*|*'"action":"jump"'*) st_count ;;
    *) st_fail "5: unknown action" "$l" ;; esac
done < "$G/alerts.ndjson"
[ "$n" -ge 2 ] || st_fail "5: expected at least disk + all-capped rows" "$(cat "$G/alerts.ndjson")"
case "$(fa list --plain)" in *"✖  disk · low · "*" GB"*"see disk"*) st_count ;; *) st_fail "5: disk under the floor is not an alarm" "$(fa list --plain)" ;; esac

# --------------------------------------------------------------- 6. accounts ----
rm -f "$G"/alerts.*
if command -v python3 >/dev/null 2>&1; then
  FLEET_C="$WORK/.claude-dash" python3 - "$BIN" <<'PY' || st_fail "6: stamp_all_capped raised"
import importlib.util, sys, time
spec = importlib.util.spec_from_file_location('fa', sys.argv[1] + '/.fleet-account.py')
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
t = int(time.time())
m.stamp_all_capped({'accounts': [{'reset_at': t + 7200}, {'limited_until': t + 3600}, {'hold_until': t - 5}]})
PY
  nf=$(cut -f2 "$G/account.all-capped")
  [ "$nf" -gt "$(( $(now) + 3000 ))" ] && [ "$nf" -lt "$(( $(now) + 3700 ))" ] \
    || st_fail "6: next-free is not the earliest future reset" "$(cat "$G/account.all-capped")"; st_count
fi
printf 'acctA\tfable\t%s\tbanner\nacctB\tfable\t%s\tb\nacctC\tsonnet\t%s\told\n' \
  $(( $(now) + 3600 )) $(( $(now) + 60 )) $(( $(now) - 60 )) > "$G/account.model-limited"
FLEET_MODEL_FALLBACK=opus fa write
out=$(fa list --plain)
case "$out" in *"▲  accounts · all capped · next free "[0-9][0-9]:[0-9][0-9]*) st_count ;; *) st_fail "6: no accounts · all capped row" "$out" ;; esac
case "$out" in *"▲  model · capped · fable → opus"*) st_count ;; *) st_fail "6: no model · capped row" "$out" ;; esac
eq "6: one row per capped model; an expired cap is none" 1 "$(printf '%s\n' "$out" | grep -c 'model · capped')"
if command -v python3 >/dev/null 2>&1; then
  FLEET_C="$WORK/.claude-dash" python3 - "$BIN" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location('fa', sys.argv[1] + '/.fleet-account.py')
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
m.stamp_all_capped(None)
PY
  [ ! -e "$G/account.all-capped" ] || st_fail "6: a successful pick did not clear the stamp"; st_count
fi
rm -f "$G/account.model-limited"

# ------------------------------------------------------------------ 7. needs ----
rm -f "$G"/alerts.*
T="$(printf '\t')"
cat > "$WORK/shim/tmux" <<EOF
#!/bin/sh
case "\$1" in list-windows) cat <<'ROWS'
s1${T}@1${T}plan${T}-${T}needs${T}ask${T}$(( $(now) - 120 ))${T}0${T}演练放在 mac-b 还是只在 mac-a？ 两个都 要
s1${T}@2${T}issue-7${T}7${T}needs${T}perm${T}$(( $(now) - 60 ))${T}0${T}Bash: git push
s1${T}@3${T}issue-8${T}8${T}needs${T}blocked${T}0
s1${T}@4${T}issue-9${T}9${T}failed${T}-${T}0
s1${T}@5${T}issue-10${T}10${T}needs${T}-${T}0
s1${T}@6${T}dash${T}-${T}needs${T}-${T}0
s1${T}@7${T}issue-11${T}11${T}working${T}-${T}0
s1${T}@8${T}issue-12${T}12${T}working${T}-${T}$(( $(now) - 7200 ))${T}$(( $(now) - 60 ))
s1${T}@9${T}issue-13${T}13${T}needs${T}error${T}$(( $(now) - 30 ))${T}0${T}unexpected status 409 Conflict · 不会自动重试，等你处理
s1${T}@10${T}issue-14${T}14${T}working${T}-${T}$(( $(now) - 7200 ))${T}$(( $(now) - 3600 ))
ROWS
;; esac
EOF
chmod +x "$WORK/shim/tmux"
TMUX=/tmp/fake,1,0 PATH="$WORK/shim:$PATH" fa write
out=$(fa list --plain)
eq "7: seven needs rows (dash panel + a working window + a drawing long turn excluded)" "0 0 7" "$(fa counts)"
case "$out" in *"●  plan · question"*) st_count ;; *) st_fail "7: a window with no @issue is named by its window" "$out" ;; esac
case "$out" in *"●  #7 · permission"*"↵ go to window"*) st_count ;; *) st_fail "7: perm → permission + jump" "$out" ;; esac
case "$out" in *"●  #8 · blocked"*) st_count ;; *) st_fail "7: blocked" "$out" ;; esac
case "$out" in *"●  #9 · failed"*) st_count ;; *) st_fail "7: failed" "$out" ;; esac
case "$out" in *"●  #10 · waiting"*) st_count ;; *) st_fail "7: undifferentiated needs → waiting" "$out" ;; esac
# T1392: a Codex turn that failed upstream (needs/error) → failed, with its words
case "$out" in *"●  #13 · failed"*) st_count ;; *) st_fail "7: needs/error → failed" "$out" ;; esac
# T1392: working with the stamp AND the pane still for an hour → stalled; a long
# turn whose pane still draws (@8, output a minute ago) is not
case "$out" in *"●  #14 · stalled · 1h"*) st_count ;; *) st_fail "7: working, no output past 30 min → stalled" "$out" ;; esac
case "$out" in *"#12"*) st_fail "7: a long turn that still draws is not stalled" "$out" ;; *) st_count ;; esac
case "$(cat "$G/alerts.ndjson")" in *'"target":"s1:@2"'*) st_count ;; *) st_fail "7: jump target" "$(cat "$G/alerts.ndjson")" ;; esac
nd=$(cat "$G/alerts.ndjson")
case "$nd" in *'"target":"s1:@1","detail":"演练放在 mac-b 还是只在 mac-a？ 两个都 要"'*) st_count ;; *) st_fail "7: a question's words ride in detail (#1951)" "$nd" ;; esac
case "$nd" in *'"target":"s1:@2","detail":"Bash: git push"'*) st_count ;; *) st_fail "7: a permission's command rides in detail" "$nd" ;; esac
case "$nd" in *'"target":"s1:@3","detail":""'*) st_count ;; *) st_fail "7: no question → an empty detail (never the window name)" "$nd" ;; esac
fa write                                                      # no $TMUX: the quota watch's view
eq "7: a writer that cannot see tmux keeps the needs rows" "0 0 7" "$(fa counts)"
# ------------------------------------------------------------- 8. degenerate ----
rm -f "$G"/*
fa write
eq "8: nothing configured → no rows" "" "$(cat "$G/alerts.ndjson")"
eq "8: …and the bar draws nothing at all" "" "$(fa bar)"
case "$(fa bar | sed 's/#\[[^]]*\]//g')" in *✖*|*▲*|*[0-9]*) st_fail "8: a count on an empty fleet" "$(fa bar)" ;; *) st_count ;; esac

# ------------------------------------------------------------------- 10. act ----
# A sandbox bin/: the real producer + libs, a fake fleet-daemon-watch.sh that is
# slow (so a blocking act shows) and answers each unit the way the real one does.
SB="$WORK/sbin"; mkdir -p "$SB"
for f in fleet-alerts.sh usage-lib.sh fleet-daemon-lib.sh fleet_notice.py; do ln -s "$BIN/$f" "$SB/$f"; done   # fleet_notice.py: the one notice road (T675)
cat > "$SB/fleet-daemon-watch.sh" <<EOF
#!/bin/bash
printf '%s\\n' "\$*" >> "$WORK/watch.args"
sleep 3
while [ \$# -gt 0 ]; do
  [ "\$1" = --unit ] && case "\$2" in
    reconcile)  echo "fleet-daemon-watch: reconcile stale 400s but a tick is RUNNING — not kicked (wedged at 900s; --force --now aborts it now)" >&2 ;;
    cleanup)    echo "fleet-daemon-watch: cleanup — skip, kicked 20s ago (cooldown 180s); still stale 300s" >&2 ;;
    collect)    echo "fleet-daemon-watch: collect stale 0s — kicked gui/501/com.claude-fleet.collect (launchd), rc=0" >&2 ;;
  esac
  shift
done
exit 0
EOF
chmod +x "$SB/fleet-daemon-watch.sh"
cat > "$WORK/shim/tmux" <<EOF
#!/bin/sh
case "\$1" in
  display-message) shift; printf '%s\\n' "\$*" >> "$WORK/toasts" ;;   # a notice's held line (T675): -d <ms> <text>
  run-shell) [ "\$2" = -b ] && { sh -c "\$3" </dev/null >/dev/null 2>&1 & } ;;
esac
exit 0
EOF
chmod +x "$WORK/shim/tmux"
sact() { TMUX=/tmp/fake,1,0 PATH="$WORK/shim:$PATH" bash "$SB/fleet-alerts.sh" act "$1"; }
await_toast() {  # <pattern> — the background half's closing toast, ≤10s
  local i=0
  while [ "$i" -lt 50 ]; do grep -q "$1" "$WORK/toasts" 2>/dev/null && return 0; i=$((i+1)); sleep 0.2; done
  return 1
}
rm -f "$G"/alerts.* "$WORK/toasts" "$WORK/watch.args"
printf '{"id":"daemon-stale","severity":"alarm","subject":"daemon","condition":"stale","value":"2 units","since":%s,"action":"kick-daemons","healed_at":0,"target":"","detail":"reconcile,cleanup,bogus"}\n' "$(now)" > "$G/alerts.ndjson"
t0=$(now); sact daemon-stale; t1=$(now)
[ $(( t1 - t0 )) -lt 2 ] || st_fail "10: act blocked on the kick ($(( t1 - t0 ))s; the watch sleeps 3s)"; st_count
case "$(cat "$WORK/toasts" 2>/dev/null)" in *"requested: reconcile,cleanup"*) st_count ;; *) st_fail "10: no immediate toast naming the units" "$(cat "$WORK/toasts" 2>/dev/null)" ;; esac
await_toast 'daemon restart ·' || st_fail "10: the background kick never toasted its outcome" "$(cat "$WORK/toasts" 2>/dev/null)"; st_count
eq "10: only the row's units, no --force, unknown names dropped" "--unit reconcile --unit cleanup" "$(cat "$WORK/watch.args")"
last=$(tail -1 "$WORK/toasts")
case "$last" in *"running, not touched reconcile"*"cooldown cleanup"*) st_count ;; *) st_fail "10: outcome toast" "$last" ;; esac
case "$last" in *kicked*) st_fail "10: nothing was kicked, the toast says kicked" "$last" ;; *) st_count ;; esac
rm -f "$WORK/toasts" "$WORK/watch.args"
printf '{"id":"daemon-stale","severity":"healed","subject":"daemon","condition":"stale","value":"kicked","since":%s,"action":"kick-daemons","healed_at":%s,"target":"","detail":"self-healed by a kick"}\n' "$(now)" "$(now)" > "$G/alerts.ndjson"
sact daemon-stale
case "$(cat "$WORK/toasts")" in *"nothing to do"*) st_count ;; *) st_fail "10: a healed row should kick nothing" "$(cat "$WORK/toasts")" ;; esac
sleep 0.5; [ ! -e "$WORK/watch.args" ] || st_fail "10: a healed row ran the watch" "$(cat "$WORK/watch.args")"; st_count
printf '{"id":"dash-stale","severity":"alarm","subject":"dash","condition":"stale","value":"5m","since":%s,"action":"kick-collect","healed_at":0,"target":"","detail":"x"}\n' "$(now)" > "$G/alerts.ndjson"
t0=$(now); sact dash-stale; t1=$(now)
[ $(( t1 - t0 )) -lt 2 ] || st_fail "10: kick-collect blocked ($(( t1 - t0 ))s)"; st_count
await_toast 'kicked collect' || st_fail "10: kick-collect outcome toast" "$(cat "$WORK/toasts" 2>/dev/null)"; st_count
eq "10: kick-collect = --unit collect --force" "--unit collect --force" "$(cat "$WORK/watch.args")"
rm -f "$G"/alerts.* "$WORK/toasts"

# ----------------------------------------------------------------- 11. events ----
rm -f "$G"/alerts.* "$WORK/calls11"
cat > "$WORK/shim/tmux" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$WORK/calls11"
exit 0
EOF
chmod +x "$WORK/shim/tmux"
fev() { PATH="$WORK/shim:$PATH" fa event "$@"; }
EV="$G/alerts.events"
fev -L sA quota-benched 'fleet: a at 90% → benched; moving its sessions to b'
eq "11: a background event is recorded once" 1 "$(grep -c 'quota-benched' "$EV" 2>/dev/null)"
grep -q 'display-message' "$WORK/calls11" 2>/dev/null && st_fail "11: a non-whitelisted event must NOT flash" "$(cat "$WORK/calls11")"; st_count
fa write
eq "11: …and the bar's ▲ goes up by one" "0 1 0" "$(fa counts)"
out=$(fa list --plain)
case "$out" in *"▲  fleet: a at 90% → benched; moving its sessions to b"*"↵ read"*) st_count ;; *) st_fail "11: the popup row is the event's own text" "$out" ;; esac
fev -L sB quota-benched 'fleet: a at 90% → benched; moving its sessions to b'   # the same news off another socket
eq "11: the same kind + text within 60s is ONE event" 1 "$(grep -c 'quota-benched' "$EV")"
fev -L sA disk-red 'fleet: b at 95% — nowhere to move'
eq "11: a whitelisted kind flashes once on its socket, held (a notice — T675)" 1 "$(grep -c '^-L sA display-message -d 6000 .*fleet: b at 95% — nowhere to move' "$WORK/calls11")"
grep -q 'disk-red	fleet: b at 95%' "$EV" || st_fail "11: …and is recorded too" "$(cat "$EV")"; st_count
fa write
eq "11: two events → ▲ 2" "0 2 0" "$(fa counts)"
id=$(awk -F '\t' '$3 == "quota-benched" { print $2 }' "$EV")
case "$(fa act "$id" </dev/null)" in *"quota-benched"*"moving its sessions to b"*) st_count ;; *) st_fail "11: ↵ on an event prints its full text" "$(fa act "$id" </dev/null)" ;; esac
fa event 2>/dev/null; eq "11: no kind / text → usage, exit 2" 2 "$?"
# an hour later: out of the count, no ↻ trace, still in the popup's history
awk -F '\t' -v OFS='\t' -v o=$(( $(now) - 7200 )) '{ $1 = o; print }' "$EV" > "$EV.t" && mv "$EV.t" "$EV"
fa write
eq "11: past FLEET_ALERTS_EVENT_LIVE the count drops back" "0 0 0" "$(fa counts)"
grep -q healed "$G/alerts.ndjson" && st_fail "11: an aged-out event is history, not a ↻ recovery" "$(cat "$G/alerts.ndjson")"; st_count
case "$(fa list --plain)" in *benched*) st_fail "11: list (no --history) is the live rows only" "$(fa list --plain)" ;; *) st_count ;; esac
hist=$(fa list --plain --history --level warning)
case "$hist" in *"·  fleet: a at 90% → benched"*"2h"*) st_count ;; *) st_fail "11: --history lists the older event with its age" "$hist" ;; esac
case "$(fa rows warning)" in *"nowhere to move"*) st_count ;; *) st_fail "11: the popup's ▲ view carries the history" "$(fa rows warning)" ;; esac
case "$(fa list --plain --history --level alarm)" in *benched*) st_fail "11: history is not an alarm" ;; *) st_count ;; esac
# 30 days: the next event prunes it
awk -F '\t' -v OFS='\t' -v o=$(( $(now) - 31 * 86400 )) 'NR == 1 { $1 = o } { print }' "$EV" > "$EV.t" && mv "$EV.t" "$EV"
fev handoff 'fleet-handoff %9: could not confirm a fresh session'
eq "11: a 31-day-old event is pruned, the rest kept" "disk-red handoff" "$(awk -F '\t' '{ printf "%s%s", (NR > 1 ? " " : ""), $3 }' "$EV")"
rm -f "$G"/alerts.* "$WORK/calls11"

# ------------------------------------------------------------------- 12. lint ----
# The daemons are whatever launchd runs (a new one is covered the day it ships);
# the helpers are what a daemon / hook / a worker's own Bash starts in the
# background. Their only exit to the operator is `fleet-alerts.sh event`.
bg=$(cd "$BIN/.." && for f in launchd/*.tmpl; do grep -o 'bin/[A-Za-z0-9_-]*\.sh' "$f"; done | sort -u)
bg="$bg bin/fleet-cleanup.sh bin/fleet-migrate.sh bin/fleet-model-switch.sh bin/fleet-handoff-cycle.sh
bin/fleet-collect-kick.sh bin/fleet-daemon-watch.sh bin/fleet-window-reap.sh bin/fleet-await.sh bin/fleet-report-parent.sh"
lint=""
for f in $bg; do
  [ -f "$BIN/../$f" ] || continue
  lint="$lint$(awk -v F="$f" '/display-message/ && !/^[[:space:]]*#/ && !/display-message -[A-Za-z]*p/ && !/toast-ok:/ { print F ":" NR ": " $0 "\n" }' "$BIN/../$f")"
done
eq "12: no bare display-message on a background path (mark a keypress-only one # toast-ok:)" "" "$lint"
[ "$(grep -l "^FLEET_ALERT_FLASH_KINDS=" "$BIN"/*.sh | sed "s|.*/||" | grep -cv -- "-selftest\.sh$")" = 1 ] || st_fail "12: the flash whitelist must be written in ONE place" "$(grep -n FLEET_ALERT_FLASH_KINDS= "$BIN"/*.sh)"; st_count
eq "12: the whitelist is the three that need you now (quota-nowhere left with the quota watch, T549)" "hub-lost disk-red account-reauth" "$(bash -c '. "$1"; printf %s "$FLEET_ALERT_FLASH_KINDS"' _ "$FA")"

# --------------------------------------------------------------- 13. machine ----
# 负载 / 内存 left the bar (issue #1616): red is a warning row now. Shims for both
# OSes — sysctl + vm_stat (macOS), FLEET_PROC_LOADAVG + getconf + free (Linux).
MS="$WORK/mshim"; mkdir -p "$MS"
mshim() {  # mshim <load1> <vm_stat active pages> <free's used MB> — 4 cores, 8 GB, 16 KB pages
  printf '#!/bin/sh\nprintf "4\\n8589934592\\n16384\\n{ %s 1.00 0.90 }\\n"\n' "$1" > "$MS/sysctl"
  printf '#!/bin/sh\nprintf "Pages active:  %s.\\nPages wired down:  50000.\\nPages occupied by compressor:  21872.\\n"\n' "$2" > "$MS/vm_stat"
  printf '#!/bin/sh\nprintf "       total used\\nMem:    8192 %s\\n"\n' "$3" > "$MS/free"
  printf '#!/bin/sh\necho 4\n' > "$MS/getconf"
  printf '%s 1.00 0.90 1/100 1\n' "$1" > "$WORK/loadavg"
  chmod +x "$MS"/*
}
mfa() { FLEET_ALERTS_MACHINE="${MON-1}" FLEET_PROC_LOADAVG="$WORK/loadavg" PATH="$MS:$PATH" bash "$FA" "$@"; }
rm -f "$G"/*; rm -rf "$WORK/conf/logs"
NB="$WORK/conf/logs/notices.ndjson"
T0=$(( $(now) - 7200 ))
at() { FLEET_ALERTS_NOW=$(( T0 + $1 )) FLEET_UI_LANG=zh mfa write; }
macn() { [ -f "$NB" ] && grep -c '"source":"alert:' "$NB" || echo 0; }
mwarn() { grep -c '"severity":"warning","subject":"machine"' "$G/alerts.ndjson"; }
# 0.85 ↔ 0.95 per core, flipping every 2 minutes for 30 minutes: never 5 above 0.9
t=0; while [ "$t" -lt 1800 ]; do
  if [ $(( t / 120 % 2 )) = 0 ]; then mshim 3.40 100000 2685; else mshim 3.80 100000 2685; fi
  at "$t"; t=$(( t + 120 ))
done
eq "13: 0.85↔0.95 jitter for 30 min → no machine row" "0" "$(mwarn)"
eq "13: …and no message at all" "0" "$(macn)"
# held at 3.6/4 = 0.9 per core and 90 % memory for 6 minutes
mshim 3.60 400000 7373
for t in 1800 2100 2160; do at "$t"; done
rows=$(cat "$G/alerts.ndjson")
case "$rows" in *'"id":"machine-load","severity":"warning","subject":"machine","condition":"load high","value":"0.9/core"'*'"action":"machine"'*) st_count ;;
  *) st_fail "13: load held at 0.9 per core 6 min → ▲ machine · load high · 0.9/core" "$rows" ;; esac
case "$rows" in *'"id":"machine-mem","severity":"warning","subject":"machine","condition":"memory high","value":"90%"'*) st_count ;;
  *) st_fail "13: memory held at 90 % → ▲ machine · memory high · 90%" "$rows" ;; esac
eq "13: …two warnings, no alarm" "0 2 0" "$(fa counts)"
case "$(fa list --plain)" in *"▲  machine · load high · 0.9/core"*"see top"*) st_count ;; *) st_fail "13: the popup row names its action" "$(fa list --plain)" ;; esac
eq "13: held 6 min → exactly one message per kind" "2" "$(macn)"
case "$(cat "$NB")" in *'"level":"warn","text":"机器负载高 · '*' · 0.9/核，已持续 5 分钟 — 开会话和测试会变慢"'*'"tag":"machine-load-'*) st_count ;;
  *) st_fail "13: the load message is the prototype's words" "$(cat "$NB")" ;; esac
eq "13: (en) the same message in English" "High load · mac · 1.3/core for 7 min — sessions and tests run slow" \
  "$(FLEET_UI_LANG=en sh "$BIN/fleet-ui-lang.sh" t alert_load_high_fmt mac 1.3 7)"
# 0.7 per core (between the lines) keeps it standing; 0.3 for 10 min greys it
mshim 2.80 100000 6800                      # 0.7 per core; 83 % memory
at 2400; at 2700
eq "13: between the lines → still standing" "2" "$(mwarn)"
mshim 1.20 100000 2685                      # 0.3 per core; 32 %
for t in 2760 3060 3360; do at "$t"; done
eq "13: 10 min under 0.6 / 80 % → no warning left" "0" "$(mwarn)"
case "$(cat "$G/alerts.ndjson")" in *'"id":"machine-load","severity":"healed"'*) st_count ;; *) st_fail "13: the greyed load row leaves its ↻ trace" "$(cat "$G/alerts.ndjson")" ;; esac
eq "13: greying adds no message (no 「已恢复」)" "2" "$(macn)"
eq "13: …no alert:healed row at all" "0" "$(grep -c alert:healed "$NB")"
case "$(grep machine-load- "$NB")" in *'"level":"info","text":"机器负载高 · '*' · 0.9/核，已持续 '*' 分钟（已回落 '*'）"'*'"amended"'*) st_count ;;
  *) st_fail "13: the one load message greyed in place" "$(cat "$NB")" ;; esac
at 3420; at 3480
eq "13: afterwards no new message" "2" "$(macn)"
eq "13: (en) the greyed words" "High load · mac · 1.3/core for 7 min (back to normal 16:42)" \
  "$(FLEET_UI_LANG=en sh "$BIN/fleet-ui-lang.sh" t alert_load_back_fmt mac 1.3 7 16:42)"
rm -f "$G"/*
mshim 3.60 400000 7373
FLEET_ALERTS_HOLD_SECS=0 FLEET_ALERTS_LOAD_PCT=95 FLEET_ALERTS_MEM_PCT=99 mfa write
eq "13: the knobs move the line" "" "$(grep '"severity":"warning","subject":"machine"' "$G/alerts.ndjson")"
rm -f "$G"/*
FLEET_ALERTS_HOLD_SECS=0 mfa write
eq "13: FLEET_ALERTS_HOLD_SECS=0 → at once" "2" "$(mwarn)"
rm -f "$G"/*
MON=0 FLEET_ALERTS_HOLD_SECS=0 mfa write
eq "13: FLEET_ALERTS_MACHINE=0 → none" "" "$(grep '"severity":"warning","subject":"machine"' "$G/alerts.ndjson")"
rm -f "$G"/*

# (9. the old wording, and the node conf's alerts popup / status click — gone with
# #1714 — are conf/gone.list's, read by gone-selftest.sh)

# ---------------------------------------------------------------- 14. reauth ----
rm -f "$G"/alerts.* "$G/account.reauth" "$WORK/calls14"
cat > "$WORK/shim/ccquota" <<EOF
#!/bin/sh
# the fake \`ccquota codex list --json\`: whatever codex-list.json says right now
cat "$WORK/codex-list.json"
EOF
chmod +x "$WORK/shim/ccquota"
cat > "$WORK/shim/tmux" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$WORK/calls14"
EOF
chmod +x "$WORK/shim/tmux"
reauth_json() {  # $1 = work's login state
  printf '[{"name":"work","home":"/tmp/codex-work","managed":true,"account":"acct-1","email":"ops@example.com","login":{"state":"%s","reason":"Access token expired and no refresh credential is available"}},
 {"name":"fine","home":"/tmp/codex-fine","managed":true,"account":"acct-2","email":"fine@example.com","login":{"state":"valid"}}]\n' "$1" > "$WORK/codex-list.json"
}
fa14() { FLEET_QUOTA_BIN="$WORK/shim/ccquota" FLEET_C="$WORK/.claude-dash" FLEET_ALERTS_REAUTH_SECS=0 PATH="$WORK/shim:$PATH" bash "$FA" "$@"; }
reauth_json reauth_required
fa14 write
eq "14: one warning — the standing row, not the event too" "0 1 0" "$(fa14 counts)"
l14=$(fa14 list --plain)
case "$l14" in *"▲  accounts · reauth · work"*"↵ re-login"*) st_count ;; *) st_fail "14: no accounts · reauth row (↵ re-login) for the dead profile" "$l14" ;; esac
case "$l14" in *fine*) st_fail "14: the valid profile drew a row" "$l14" ;; *) st_count ;; esac
r14=$(grep '"id":"account-reauth-codex-work"' "$G/alerts.ndjson")
case "$r14" in *'"detail":"codex ops@example.com needs re-login — run: codex login --device-auth"'*) st_count ;; *) st_fail "14: the row does not carry the login command" "$r14" ;; esac
case "$r14" in *'"action":"relogin","healed_at":0,"target":"codex/work"'*) st_count ;; *) st_fail "14: ↵ must re-login codex/work (issue #1669)" "$r14" ;; esac
case "$(head -n 1 "$G/account.reauth")" in [0-9]*"	checked") st_count ;; *) st_fail "14: the stamp has no checked header" "$(cat "$G/account.reauth")" ;; esac
eq "14: a new dead profile is ONE account-reauth event" 1 "$(grep -c '	account-reauth	' "$G/alerts.events")"
eq "14: …and it flashed once" 1 "$(grep -c 'display-message -d [0-9]* .*accounts: codex ops@example.com needs re-login' "$WORK/calls14")"
s14a=$(sed -n 's/.*"since":\([0-9]*\),.*/\1/p' <<< "$r14")
sleep 1
fa14 write
eq "14: a second tick adds no event" 1 "$(grep -c '	account-reauth	' "$G/alerts.events")"
eq "14: …and no second flash" 1 "$(grep -c 'display-message' "$WORK/calls14")"
eq "14: …and still one row" "0 1 0" "$(fa14 counts)"
s14b=$(sed -n 's/.*"since":\([0-9]*\),.*/\1/p' <<< "$(grep '"id":"account-reauth-codex-work"' "$G/alerts.ndjson")")
eq "14: the row keeps its first-seen time across stamps" "$s14a" "$s14b"
lg14=$(FLEET_QUOTA_BIN="$WORK/shim/ccquota" FLEET_C="$WORK/.claude-dash" python3 "$BIN/.fleet-account.py" logins)
case "$lg14" in *'"profile": "work"'*'"login": "reauth_required"'*) st_count ;; *) st_fail "14: logins does not list the state" "$lg14" ;; esac
reauth_json valid
fa14 write
eq "14: signed in again → the row heals" "0 0 0" "$(fa14 counts)"
case "$(fa14 list --plain)" in *"↻"*"accounts · reauth · work"*) st_count ;; *) st_fail "14: no ↻ trace for the healed reauth row" "$(fa14 list --plain)" ;; esac
eq "14: recovery adds no event" 1 "$(grep -c '	account-reauth	' "$G/alerts.events")"
# no ccquota at all: the header says so, nothing is drawn, nothing flashes
rm -f "$G"/alerts.* "$G/account.reauth" "$WORK/calls14"
FLEET_QUOTA_BIN="$WORK/nonexistent" FLEET_C="$WORK/.claude-dash" FLEET_ALERTS_REAUTH_SECS=0 PATH="$WORK/shim:$PATH" bash "$FA" write
eq "14: no ccquota → no rows" "" "$(FLEET_C="$WORK/.claude-dash" bash "$FA" list --plain)"
case "$(head -n 1 "$G/account.reauth")" in [0-9]*"	unavailable") st_count ;; *) st_fail "14: no ccquota → header should say unavailable" "$(cat "$G/account.reauth" 2>&1)" ;; esac
[ -f "$WORK/calls14" ] && st_fail "14: no ccquota must not flash" "$(cat "$WORK/calls14")"; st_count
# a shell-only client (#1484): fleet-alerts.sh with no .fleet-account.py beside it draws nothing and runs no python
mkdir -p "$WORK/bin14"
for f in fleet-alerts.sh usage-lib.sh fleet-daemon-lib.sh fleet-lib.sh fleet-client-core.sh; do [ -e "$BIN/$f" ] && ln -sf "$BIN/$f" "$WORK/bin14/$f"; done
rm -f "$G"/alerts.* "$G/account.reauth"
FLEET_QUOTA_BIN="$WORK/shim/ccquota" FLEET_C="$WORK/.claude-dash" FLEET_ALERTS_REAUTH_SECS=0 PATH="$WORK/shim:$PATH" bash "$WORK/bin14/fleet-alerts.sh" write
[ -e "$G/account.reauth" ] && st_fail "14: a client with no .fleet-account.py wrote a stamp" "$(cat "$G/account.reauth")"; st_count
eq "14: …and drew nothing" "" "$(FLEET_C="$WORK/.claude-dash" bash "$FA" list --plain)"
# issue #1669: ↵ on the row runs fleet-relogin.sh login <agent>/<profile>; a
# pending retry record makes the refresh hand `resume` off, detached — and with
# no record it forks nothing. A sandbox bin with a recording fake relogin.
mkdir -p "$WORK/bin14r" "$WORK/conf14/handoffs/retry/x-1"
for f in fleet-alerts.sh usage-lib.sh fleet-daemon-lib.sh fleet-lib.sh fleet-client-core.sh .fleet-account.py fleet_iso.py fleet-detach.py; do [ -e "$BIN/$f" ] && ln -sf "$BIN/$f" "$WORK/bin14r/$f"; done
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/relogin14"\n' "$WORK" > "$WORK/bin14r/fleet-relogin.sh"
fa14r() { FLEET_CONF_DIR="$WORK/conf14" FLEET_QUOTA_BIN="$WORK/shim/ccquota" FLEET_C="$WORK/.claude-dash" FLEET_ALERTS_REAUTH_SECS=0 PATH="$WORK/shim:$PATH" TMUX='' bash "$WORK/bin14r/fleet-alerts.sh" "$@"; }
rm -f "$G"/alerts.* "$G/account.reauth" "$WORK/relogin14"
reauth_json reauth_required
fa14r write
fa14r act account-reauth-codex-work </dev/null
eq "14: ↵ runs fleet-relogin.sh login codex/work" "login codex/work" "$(cat "$WORK/relogin14" 2>/dev/null)"
rm -f "$WORK/relogin14"
touch "$WORK/conf14/handoffs/retry/x-1/pending"
fa14r write
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$WORK/relogin14" ] && break; sleep 0.2; done
eq "14: a pending retry → resume, detached" "resume" "$(cat "$WORK/relogin14" 2>/dev/null)"
rm -f "$WORK/relogin14" "$WORK/conf14/handoffs/retry/x-1/pending"
fa14r write; sleep 0.5
[ -e "$WORK/relogin14" ] && st_fail "14: no pending record must not resume" "$(cat "$WORK/relogin14")"; st_count
rm -f "$WORK/shim/ccquota" "$WORK/shim/tmux"
# the flash whitelist names the kind, in the ONE place it is written
eq "14: account-reauth is a flash kind" 1 "$(grep -c "^FLEET_ALERT_FLASH_KINDS='.*account-reauth" "$FA")"

# ------------------------------------------- 15. entry host key changed (T743) ----
# the hub's answer to the entry reach report carries host_key_changed into
# reach.json: each login records ONE error message per new key in its own book
N15="$WORK/node15"; mkdir -p "$N15/entry"
reach15() {  # reach15 <new fp> — as the supervisor's write_json lays it out
  python3 - "$N15/entry/reach.json" "$1" <<'PY'
import json, sys
json.dump({"verdict": {"addrs": [], "host_key_changed": {"new": sys.argv[2], "old": "SHA256:oldOLDold1", "since": "2026-10-20T00:00:00Z"}}},
          open(sys.argv[1], "w"), indent=1, sort_keys=True)
PY
}
n15() { grep -c "\"entry-hostkey-$1\"" "$WORK/conf/logs/notices.ndjson" 2>/dev/null || echo 0; }
reach15 'SHA256:newNEWnew1'
FLEET_NODE_STATE="$N15" fa write
eq "15: a changed entry key → one error message in this login's book" 1 "$(n15 'SHA256:newNEWnew1')"
grep -q '"level": *"error"' <(grep 'entry-hostkey-SHA256:newNEWnew1' "$WORK/conf/logs/notices.ndjson") \
  && st_count || st_fail "15: the message is not error-level" "$(grep entry-hostkey "$WORK/conf/logs/notices.ndjson")"
FLEET_NODE_STATE="$N15" fa write
eq "15: the same change again → still one" 1 "$(n15 'SHA256:newNEWnew1')"
reach15 'SHA256:newNEWnew2'
FLEET_NODE_STATE="$N15" fa write
eq "15: another new key → its own message" 1 "$(n15 'SHA256:newNEWnew2')"
python3 -c 'import json,sys; json.dump({"verdict": {"addrs": []}}, open(sys.argv[1], "w"))' "$N15/entry/reach.json"
FLEET_NODE_STATE="$N15" fa write
eq "15: alert cleared → nothing new" 2 "$(grep -c entry-hostkey "$WORK/conf/logs/notices.ndjson")"

printf 'selftest PASS: %d assertions (counts · quota · since · mute · actions · accounts · needs · degenerate · act · events · lint · machine · wording · reauth · entry host key)
' "$CHECKS"
