#!/bin/bash
# shellcheck disable=SC2034  # ST_LEG is read by selftest-lib.sh
# worktree-autoclean-scratch-archive-selftest.sh — an abandoned scratch is saved,
# then dropped (worktree-autoclean.sh FLEET_SCRATCH_ARCHIVE_AFTER,
# fleet_worktree_space.py archive; BREAK-IT scratch-abandoned-pins-disk).
#
# On one machine 26 scratches whose window was long gone (4.3 GB) sat KEEP «dirty —
# window gone» every hour while the disk filled: #884's idle reclaim drops only a
# CLEAN scratch. Here, on a sandbox repo with an origin, the real janitor:
#   A  a dirty scratch (changed + untracked + an ignored .env) with an unpushed
#      commit, idle past the age: archived (the patch applies on its HEAD, the
#      bundle fetches the commit, the tar holds the .env, meta.json), the worktree
#      gone, its branch kept, logged ARCHIVED
#   B  kept — the same but recently active; idle but a live pane in it; bound to an
#      open hub task; knob 0
#   C  --dry-run says ARCHIVE and changes nothing; an archive that cannot be made
#      (ignored data over the cap) leaves no directory and keeps the worktree
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
. "$BIN/selftest-repo-fixture.sh"
st_need git
st_sandbox "${TMPDIR:-/tmp}/wac-archive.XXXXXX"
WORK="$(cd "$WORK" && pwd -P)"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

mkdir -p "$WORK/bin" "$WORK/fakebin" "$WORK/conf/logs" "$WORK/tmp/.claude-dash/global"
for f in worktree-autoclean.sh fleet-lib.sh fleet-job-lib.sh fleet_tick_lock.py fleet_ps.py fleet-reap-live.py \
         fleet-alerts.sh usage-lib.sh fleet-daemon-lib.sh fleet_worktree_space.py fleet_park_cold.py; do
  ln -s "$BIN/$f" "$WORK/bin/$f"
done
LIVE_FILE="$WORK/live"; : > "$LIVE_FILE"
git init -q --bare "$WORK/origin.git"
git clone -q "$WORK/origin.git" "$WORK/base" 2>/dev/null
( cd "$WORK/base" && git checkout -q -b main && printf '.env\n*.db\nnode_modules/\n' > .gitignore && echo seed > f \
  && git add . && git commit -qm seed && git push -q origin main ) || st_fail "setup"
PROJ="$WORK/projects"
OLD=202601010000
enc() { printf '%s' "$1" | LC_ALL=C tr -c 'A-Za-z0-9' '-'; }
mkwt() {   # <name> [old] → a dirty scratch with an unpushed commit, an .env and a node_modules
  local w="$WORK/base-$1"
  git -C "$WORK/base" worktree add -q -b "$1" "$w" main >/dev/null 2>&1 || st_fail "setup $1"
  echo work > "$w/g"; git -C "$w" add g; git -C "$w" commit -qm "work $1"
  echo changed >> "$w/f"; echo new > "$w/untracked.txt"; echo SECRET=1 > "$w/.env"
  mkdir -p "$w/node_modules/x"; echo y > "$w/node_modules/x/i.js"
  local d; d="$PROJ/$(enc "$w")"; mkdir -p "$d"
  printf '{"type":"user","message":{"content":"real"}}\n' > "$d/s.jsonl"
  if [ "${2:-}" = old ]; then touch -t "$OLD" "$d/s.jsonl" "$w"; fi
  return 0
}
mkwt scratch-1 old        # A: archived
mkwt scratch-2            # B: recent
mkwt scratch-3 old        # B: live pane
mkwt scratch-4 old        # B: open task
mkwt scratch-5 old        # C: ignored data over the cap
printf 'T44\n' > "$(git -C "$WORK/base-scratch-4" rev-parse --absolute-git-dir)/fleet-task"
head -c 4096 /dev/zero > "$WORK/base-scratch-5/big.db"
for n in 1 3 4 5; do touch -t "$OLD" "$WORK/base-scratch-$n"; done
printf '%s\n' "$WORK/base-scratch-3" > "$LIVE_FILE"
cat > "$WORK/fakebin/tmux" <<TM
#!/bin/bash
[ "\$1" = -L ] && shift 2
case "\$1" in has-session) exit 0 ;; list-panes) cat "$LIVE_FILE" ;; esac
exit 0
TM
printf '#!/bin/bash\nexit 0\n' > "$WORK/fakebin/gh"
printf '#!/bin/sh\nexit 1\n' > "$WORK/fakebin/closed"     # every task: open
chmod +x "$WORK/fakebin/"*
write_conf() {
  rm -rf "$WORK/conf/fleets/sess1/repos"
  fx_repo "$WORK/conf" sess1 fake/repo FLEET_MAIN="$WORK/base" FLEET_BASE_BRANCH=main
  printf '%s\n' "$1" > "$WORK/conf/sess1.conf"
}
run_wac() {
  PATH="$WORK/fakebin:$PATH" FLEET_CONF_DIR="$WORK/conf" CLAUDE_PROJECTS_DIR="$PROJ" TMPDIR="$WORK/tmp" \
    FLEET_TASK_CLOSED_CMD="$WORK/fakebin/closed" FLEET_ALERTS_EVENT_DEDUP=0 \
    bash "$WORK/bin/worktree-autoclean.sh" "$@" 2>"$WORK/err"
}
ARCH="$WORK/conf/scratch-archive"

# --- B (knob 0): nothing archived ---------------------------------------------------
ST_LEG=B
write_conf "FLEET_SCRATCH_ARCHIVE_AFTER=0"
out=$(run_wac --dry-run)
printf '%s\n' "$out" | grep -q '^ARCHIVE' && st_fail B "knob 0 still archives" "$out"
st_ok "B FLEET_SCRATCH_ARCHIVE_AFTER=0: nothing archived"

# --- C: the dry run (the key absent = the 14-day default) ---------------------------
ST_LEG=C
write_conf ""
out=$(run_wac --dry-run)
printf '%s\n' "$out" | grep -Eq '^ARCHIVE scratch-1 +\(dirty, idle [0-9]+d\)' || st_fail C "dry run does not say ARCHIVE scratch-1" "$out"
[ -d "$WORK/base-scratch-1" ] && [ ! -e "$ARCH" ] || st_fail C "the dry run changed something"
st_ok "C --dry-run names the archive and changes nothing"

ST_LEG=C
st_eq C 0 "$(python3 - "$BIN" "$WORK/base-scratch-5" "$WORK/c5" <<'PY'
import sys; sys.path.insert(0, sys.argv[1])
import fleet_worktree_space as s
s.ARCHIVE_IGNORED_MAX = 1024
ok, why, _ = s.archive(sys.argv[2], sys.argv[3])
import os
print(0 if (not ok and "ignored files" in why and not os.path.exists(sys.argv[3])) else why)
PY
)" "an archive over the ignored cap must refuse and leave no directory"
st_ok "C an archive that cannot be made leaves nothing behind"

# --- A: the real run ----------------------------------------------------------------
ST_LEG=A
head1=$(git -C "$WORK/base-scratch-1" rev-parse HEAD)
run_wac >/dev/null
LOG="$WORK/conf/logs/worktree-autoclean.log"
[ ! -e "$WORK/base-scratch-1" ] || st_fail A "the abandoned scratch is still there" "$(cat "$LOG")"
git -C "$WORK/base" show-ref --verify --quiet refs/heads/scratch-1 || st_fail A "its branch went"
grep -Eq 'ARCHIVED scratch-1 \(dirty, idle [0-9]+d\) — .*/scratch-archive/fake-repo/base-scratch-1-[0-9T]+ ' "$LOG" \
  || st_fail A "no ARCHIVED log line" "$(cat "$LOG")"
a=$(ls -d "$ARCH"/fake-repo/base-scratch-1-* 2>/dev/null | head -1)
[ -n "$a" ] && [ -f "$a/meta.json" ] || st_fail A "no archive directory with meta.json"
# put it back: a fresh worktree at the archived HEAD, the bundle, the patch, the tar
git -C "$WORK/base" worktree add -q --detach "$WORK/back" main >/dev/null 2>&1
git -C "$WORK/back" fetch -q "$a/commits.bundle" "HEAD:restored" 2>/dev/null || st_fail A "the bundle does not fetch"
[ "$(git -C "$WORK/back" rev-parse restored)" = "$head1" ] || st_fail A "the bundle's HEAD is not the scratch's"
git -C "$WORK/back" checkout -q restored
git -C "$WORK/back" apply "$a/uncommitted.patch" || st_fail A "the patch does not apply on its HEAD"
grep -q changed "$WORK/back/f" && [ -f "$WORK/back/untracked.txt" ] || st_fail A "the patch lost a change or the untracked file"
tar -xzf "$a/ignored.tar.gz" -C "$WORK/back" && grep -q SECRET "$WORK/back/.env" || st_fail A "the tar does not hold the .env"
tar -tzf "$a/ignored.tar.gz" | grep -q node_modules && st_fail A "build output was archived"
st_ok "A abandoned dirty scratch: patch + bundle + ignored tar saved and restorable, worktree gone, branch kept"

ST_LEG=B
[ -d "$WORK/base-scratch-2" ] || st_fail B "a recently active scratch went"
[ -d "$WORK/base-scratch-3" ] || st_fail B "a scratch with a live pane went"
[ -d "$WORK/base-scratch-4" ] || st_fail B "a scratch bound to an open task went"
ls -d "$ARCH"/fake-repo/base-scratch-[234]-* >/dev/null 2>&1 && st_fail B "a kept scratch was archived"
st_ok "B recent, live and open-task scratches kept, nothing archived for them"

printf 'PASS %s\n' "${0##*/}"
