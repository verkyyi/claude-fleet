#!/bin/bash
# shellcheck disable=SC2034  # ST_LEG is read by selftest-lib.sh
# transition-lock-stale-selftest.sh — a transition lock whose owner died is freed
# (bin/fleet_worktree_space.py transition-stale, run by worktree-autoclean.sh;
# BREAK-IT transition-lock-orphaned).
#
# On one machine 17 worktrees (5.6 GB) sat KEEP «transition retained» hour after
# hour: `rotating/<wt>.transfer-lock` dirs holding only the pid of a mover or reaper
# that had died, up to 16 days before. fleet_transition_lock_take is a bare mkdir,
# so nothing ever took them again. Here, in a sandbox FLEET_CONF_DIR:
#   A  freed — a dead owner's lock past 10 minutes, an old lock with no owner
#      written; fleet_transition_lock_take then succeeds on that worktree
#   B  kept — a live owner, a dead owner's lock taken just now, a lock with a kept
#      `request` (recovery's, #4775), one holding anything else
#   C  --dry-run frees nothing; worktree-autoclean.sh runs the pass
set -uo pipefail
BIN=$(cd -- "$(dirname -- "$0")" && pwd)
. "$BIN/selftest-lib.sh"
st_sandbox "${TMPDIR:-/tmp}/tl-stale.XXXXXX" physical
export FLEET_CONF_DIR="$WORK/conf"
mkdir -p "$FLEET_CONF_DIR" "$WORK/wt"
sh -c "exit 0" & DEAD=$!; wait "$DEAD" 2>/dev/null
sleep 60 & LIVE=$!
OLD=$(( $(date +%s) - 3 * 3600 ))
mk() {   # <name> <pid|-> [old] [extra file] → the lock of worktree $WORK/wt/<name>
  mkdir -p "$WORK/wt/$1"
  local l; l="$(. "$BIN/fleet-lib.sh"; fleet_rotate_lease_file "$WORK/wt/$1").transfer-lock"
  mkdir "$l"
  [ "$2" = - ] || printf '%s\n' "$2" > "$l/pid"
  [ -n "${4:-}" ] && printf '{}\n' > "$l/$4"
  [ "${3:-}" = old ] && python3 -c 'import os,sys; os.utime(sys.argv[1], (int(sys.argv[2]),)*2)' "$l" "$OLD"
  printf '%s' "$l"
}
L_DEAD=$(mk dead "$DEAD" old)
L_NOOWN=$(mk noown - old)
L_LIVE=$(mk live "$LIVE" old)
L_FRESH=$(mk fresh "$DEAD")
L_REQ=$(mk req "$DEAD" old request)
L_ODD=$(mk odd "$DEAD" old notes)

ST_LEG=C
out=$(python3 "$BIN/fleet_worktree_space.py" transition-stale --dry-run "$FLEET_CONF_DIR")
st_has C "$out" "would-free ${L_DEAD##*/} (owner pid $DEAD gone"
[ -d "$L_DEAD" ] && [ -d "$L_NOOWN" ] || st_fail C "--dry-run freed a lock"

out=$(python3 "$BIN/fleet_worktree_space.py" transition-stale "$FLEET_CONF_DIR")
ST_LEG=A
[ ! -e "$L_DEAD" ] || st_fail A "a dead owner's lock is still there" "$out"
[ ! -e "$L_NOOWN" ] || st_fail A "an old lock with no owner is still there" "$out"
st_has A "$out" "FREE ${L_DEAD##*/}"
for _t in "$FLEET_CONF_DIR"/rotating/*stale-*; do [ -e "$_t" ] && st_fail A "a tomb was left behind"; done
( . "$BIN/fleet-lib.sh"; fleet_transition_lock_take "$WORK/wt/dead" ) || st_fail A "the freed worktree still cannot be taken"
st_ok "A dead owner / no owner, old: freed, and the worktree can be taken again"

ST_LEG=B
for l in "$L_LIVE" "$L_FRESH" "$L_REQ" "$L_ODD"; do
  [ -d "$l" ] || st_fail B "${l##*/} was freed" "$out"
done
st_has B "$out" "a kept request"
st_has B "$out" "owner pid $LIVE alive"
st_ok "B live owner, just taken, kept request, anything else inside: kept"
kill "$LIVE" 2>/dev/null; wait 2>/dev/null

ST_LEG=C
grep -q 'fleet_worktree_space.py" transition-stale' "$BIN/worktree-autoclean.sh" || st_fail C "worktree-autoclean.sh does not run the pass"
st_ok "C a dry run frees nothing; worktree-autoclean.sh runs the pass"
printf 'PASS %s\n' "${0##*/}"
