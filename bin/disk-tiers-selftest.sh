#!/bin/bash
# shellcheck disable=SC2034  # ST_LEG is read by selftest-lib.sh
# disk-tiers-selftest.sh — diskguard gives space back in tiers, well before the floor
# (fleet-diskguard.sh space_watch; BREAK-IT disk-tiers-too-late).
#
# On one machine the guard acted only at warn 15 GB / floor 12 GB (3% of 460 GB) and
# its reaction freed no worktree; the disk filled six times in six weeks. Here, in
# a sandbox (a repo with linked worktrees, a fleet hosting it, the real diskguard
# from a mirrored bin/, the thresholds forced so the sandbox volume is "low"):
#   A  strip tier: an idle worktree loses its ignored node_modules / dist / .next;
#      kept — a tracked build/ dir, an ignored .env, a worktree written within the
#      idle window, one with a process inside, a node_modules another worktree's
#      link points into (and the link itself), a locked worktree
#   B  the strip pass is throttled (a second tick inside the interval runs none)
#      and logged in diskguard/space.log with what it freed
#   C  release tier: a cold-parked worktree goes whatever its age (branch kept),
#      a dirty one stays; logged
#   D  FLEET_DISK_TIERS=0: nothing; above both lines: nothing
set -uo pipefail
BIN=$(cd -- "$(dirname -- "$0")" && pwd)
. "$BIN/selftest-lib.sh"
. "$BIN/selftest-repo-fixture.sh"
st_sandbox "${TMPDIR:-/tmp}/disk-tiers.XXXXXX" physical; [ -n "${KEEP:-}" ] && trap - EXIT

mkdir -p "$WORK/bin" "$WORK/home" "$WORK/conf" "$WORK/tmp"
for f in "$BIN"/*; do ln -s "$f" "$WORK/bin/"; done
export HOME="$WORK/home" FLEET_CONF_DIR="$WORK/conf" FLEET_SKIP_GLOBAL_CONF=1 FLEET_DISK_TARGET="$WORK" \
  GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t TMUX_TMPDIR="$WORK/tmp"
unset TMUX TMUX_PANE
git init -q --bare "$WORK/origin.git"
git clone -q "$WORK/origin.git" "$WORK/app" 2>/dev/null
( cd "$WORK/app" && git checkout -q -b master && printf 'node_modules/\ndist/\n.next/\n.env\n' > .gitignore \
  && mkdir build && echo keep > build/tracked.txt && echo a > a && git add . && git commit -qm base && git push -q origin master ) \
  || st_fail "setup: no repo"
fx_repo "$FLEET_CONF_DIR" fx acme/app FLEET_MAIN="$WORK/app"

OLD=$(( $(date +%s) - 2 * 86400 ))
age_out() {   # <wt> — every place the strip tier reads for a write, two days old
  python3 - "$1" "$OLD" <<'PY'
import os, subprocess, sys
wt, t = sys.argv[1], int(sys.argv[2])
gd = subprocess.check_output(["git", "-C", wt, "rev-parse", "--absolute-git-dir"], text=True).strip()
for root, dirs, files in os.walk(wt):
    if ".git" in dirs: dirs.remove(".git")
    for n in dirs + files:
        try: os.utime(os.path.join(root, n), (t, t), follow_symlinks=False)
        except OSError: pass
for p in (wt, os.path.join(gd, "index"), os.path.join(gd, "logs", "HEAD")):
    try: os.utime(p, (t, t))
    except OSError: pass
PY
}
mkwt() {   # <name> → WT: a pushed worktree with node_modules, dist and .next
  WT="$WORK/app-$1"
  git -C "$WORK/app" worktree add -q -b "$1" "$WT" master 2>/dev/null || st_fail "setup: $1"
  git -C "$WT" push -q origin "$1" 2>/dev/null
  mkdir -p "$WT/node_modules/dep" "$WT/dist" "$WT/sub/.next/cache"
  head -c 1048576 /dev/zero > "$WT/node_modules/dep/blob"; echo x > "$WT/dist/o.js"; echo y > "$WT/sub/.next/cache/z"
  echo built > "$WT/build/tracked.txt.out"   # an untracked file under a TRACKED build/: never touched
}
dg() { env "$@" bash "$WORK/bin/fleet-diskguard.sh" --space-watch </dev/null >/dev/null 2>&1; }
LOG="$WORK/conf/diskguard/space.log"
wait_log() {   # <pattern> — the detached pass wrote it
  local i=0; while ! grep -q "$1" "$LOG" 2>/dev/null && [ "$i" -lt 150 ]; do sleep 0.1; i=$((i + 1)); done
  grep -q "$1" "$LOG" 2>/dev/null
}

# --- A: the strip tier --------------------------------------------------------------
ST_LEG=A
mkwt idle; IDLE=$WT; echo SECRET=1 > "$IDLE/.env"
mkwt recent; RECENT=$WT
mkwt busy; BUSY=$WT
mkwt lender; LENDER=$WT
mkwt borrower; BORROWER=$WT; rm -rf "$BORROWER/node_modules"; ln -s "$LENDER/node_modules" "$BORROWER/node_modules"
mkwt locked; LOCKED=$WT; git -C "$WORK/app" worktree lock "$LOCKED"
for w in "$IDLE" "$BUSY" "$LENDER" "$BORROWER" "$LOCKED"; do age_out "$w"; done
( cd "$BUSY/dist" && exec sleep 60 ) & SP=$!
sleep 0.3
dg FLEET_DISK_STRIP_GB=100000000 FLEET_DISK_RELEASE_GB=0
wait_log "worktree(s) stripped" || st_fail A "the strip pass never finished" "$(cat "$LOG" 2>/dev/null)"
kill "$SP" 2>/dev/null; wait "$SP" 2>/dev/null
for d in node_modules dist sub/.next; do [ ! -e "$IDLE/$d" ] || st_fail A "the idle worktree kept $d"; done
[ -f "$IDLE/.env" ] || st_fail A "an ignored .env went"
[ -f "$IDLE/build/tracked.txt" ] && [ -f "$IDLE/build/tracked.txt.out" ] || st_fail A "a tracked build/ dir was touched"
[ -d "$RECENT/node_modules" ] || st_fail A "a worktree written just now was stripped"
[ -d "$BUSY/dist" ] || st_fail A "a worktree with a process inside was stripped"
[ -d "$LENDER/node_modules/dep" ] || st_fail A "a node_modules another worktree links into was stripped"
[ -L "$BORROWER/node_modules" ] || st_fail A "a borrowed node_modules link was removed"
[ -d "$LENDER/dist" ] && st_fail A "the lender's own dist should have gone (only what is lent stays)"
[ -d "$LOCKED/node_modules" ] || st_fail A "a locked worktree was stripped"
st_ok "A idle build output gone; tracked, .env, recent, busy, lent, links, locked kept"

# --- B: logged, throttled --------------------------------------------------------
ST_LEG=B
log=$(cat "$LOG")
st_has B "$log" "strip pass"
st_has B "$log" "strip $IDLE"
st_has B "$log" "freed="
n=$(grep -c "strip pass" "$LOG")
dg FLEET_DISK_STRIP_GB=100000000 FLEET_DISK_RELEASE_GB=0; sleep 0.5
st_eq B "$n" "$(grep -c "strip pass" "$LOG")" "a second tick inside the interval started another pass"
st_ok "B the pass is logged with what it freed, and throttled"

# --- C: the release tier ----------------------------------------------------------
ST_LEG=C
mkcold() {   # <wt> <n> → a cold record of it, parked just now
  python3 - "$BIN" "$(printf '%08x-aaaa-4bbb-8ccc-dddddddddddd' "$2")" "$1" <<'PY'
import sys, time; sys.path.insert(0, sys.argv[1])
import fleet_park_cold as c
c.write(sys.argv[2], dict(session="fx", worktree=sys.argv[3], since=str(int(time.time()) - 60)))
PY
}
mkwt scratch-21; C_CLEAN=$WT; rm -f "$WT/build/tracked.txt.out"; mkcold "$WT" 21
mkwt scratch-22; C_DIRTY=$WT; echo d >> "$WT/a"; mkcold "$WT" 22
dg FLEET_DISK_STRIP_GB=0 FLEET_DISK_RELEASE_GB=100000000
wait_log "released-cold:00000015" || st_fail C "the release pass did not release the clean cold park" "$(cat "$LOG")"
[ ! -e "$C_CLEAN" ] || st_fail C "the clean cold-parked worktree is still there"
git -C "$WORK/app" show-ref --verify --quiet refs/heads/scratch-21 || st_fail C "its branch went"
wait_log "kept-cold:00000016.* dirty" || st_fail C "the dirty one was not reported kept"
[ -d "$C_DIRTY" ] || st_fail C "a dirty cold-parked worktree went"
st_has C "$(cat "$LOG")" "cold-park release pass"
st_ok "C cold parks released oldest first whatever their age; dirty kept; logged"

# --- D: off, and above the lines --------------------------------------------------
ST_LEG=D
rm -f "$WORK/conf/diskguard/last-space-"*
n=$(wc -l < "$LOG")
dg FLEET_DISK_TIERS=0 FLEET_DISK_STRIP_GB=100000000 FLEET_DISK_RELEASE_GB=100000000
dg FLEET_DISK_STRIP_GB=1 FLEET_DISK_RELEASE_GB=1
sleep 0.5
st_eq D "$n" "$(wc -l < "$LOG")" "a pass ran switched off or above both lines"
st_ok "D FLEET_DISK_TIERS=0 and plenty of space: nothing"

printf 'PASS %s\n' "${0##*/}"
