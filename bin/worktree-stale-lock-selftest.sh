#!/bin/bash
# shellcheck disable=SC2034  # ST_LEG is read by selftest-lib.sh
# worktree-stale-lock-selftest.sh — a worktree lock whose owner is gone is let go
# (bin/fleet_worktree_space.py unlock-stale, run by worktree-autoclean.sh before its
# pass; BREAK-IT worktree-lock-orphaned).
#
# On one machine 34 worktrees (1.6 GB) sat KEEP `error:locked` hour after hour: locks
# `claude agent agent-… (pid N …)` whose agent was long dead, `T970 …` notes of
# finished tasks, and git's ownerless `added with --lock`. Here, on a sandbox repo:
#   A  unlocked — a dead agent pid, a pid recycled by something that is not a
#      claude, a closed task record, an ownerless lock idle past the age with
#      nothing inside
#   B  kept — a live claude agent, an open task, a task the hub cannot answer, an
#      ownerless lock written recently or with a process inside, a person's reason
#   C  --dry-run changes nothing; worktree-autoclean.sh runs the pass first
set -uo pipefail
BIN=$(cd -- "$(dirname -- "$0")" && pwd)
. "$BIN/selftest-lib.sh"
st_sandbox "${TMPDIR:-/tmp}/wt-stale-lock.XXXXXX" physical
export HOME="$WORK/home" FLEET_CONF_DIR="$WORK/conf" GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
mkdir -p "$HOME" "$WORK/fake"
git init -q "$WORK/app" && ( cd "$WORK/app" && git checkout -q -b master && echo a > a && git add a && git commit -qm base ) || st_fail "setup"
# the hub's answer, through fleet_task_closed's seam: T5 closed, T6 open, else unknown
printf '#!/bin/sh\ncase "$1" in T5) echo SUCCEEDED; exit 0 ;; T6) exit 1 ;; *) exit 3 ;; esac\n' > "$WORK/fake/closed"
chmod +x "$WORK/fake/closed"
export FLEET_TASK_CLOSED_CMD="$WORK/fake/closed"
OLD=$(( $(date +%s) - 5 * 86400 ))
mk() {   # <name> <reason|-> → WT, locked with that reason (- = git's own default)
  WT="$WORK/app-$1"
  git -C "$WORK/app" worktree add -q -b "$1" "$WT" master 2>/dev/null || st_fail "setup $1"
  if [ "$2" = - ]; then git -C "$WORK/app" worktree lock "$WT"
  else git -C "$WORK/app" worktree lock --reason "$2" "$WT"; fi
  # git's own default for a bare --lock is «added with --lock»
  [ "$2" = - ] && printf 'added with --lock' > "$(git -C "$WT" rev-parse --absolute-git-dir)/locked"
}
old() { python3 - "$1" "$OLD" <<'PY'
import os, subprocess, sys
wt, t = sys.argv[1], int(sys.argv[2])
gd = subprocess.check_output(["git", "-C", wt, "rev-parse", "--absolute-git-dir"], text=True).strip()
for p in (wt, os.path.join(gd, "index"), os.path.join(gd, "logs", "HEAD")):
    try: os.utime(p, (t, t))
    except OSError: pass
PY
}
sh -c "exit 0" & DEAD=$!; wait "$DEAD" 2>/dev/null   # a pid that has exited
ln -s "$(command -v sleep)" "$WORK/fake/claude"; "$WORK/fake/claude" 60 & LIVE=$!
sleep 60 & OTHER=$!   # alive, but not a claude: the agent that held this pid is gone
mk dead "claude agent agent-a1 (pid $DEAD at 2026-12-01)"
mk recycled "claude agent agent-a2 (pid $OTHER)"
mk closed "T5 controlled task execution"
mk idle -; old "$WT"
mk live "claude agent agent-a3 (pid $LIVE)"
mk open "T6 controlled task execution"
mk unknown "T7 controlled task execution"
mk recent -
mk inside -; old "$WT"; ( cd "$WT" && exec sleep 60 ) & INSIDE=$!
mk person "reviewing — keep"
sleep 0.3
locked() { git -C "$WORK/app" worktree list --porcelain | awk -v w="$WORK/app-$1" '$0=="worktree " w {f=1; next} /^worktree /{f=0} f && /^locked/ {print "yes"}'; }

# --- C (first): a dry run changes nothing ------------------------------------------
ST_LEG=C
out=$(python3 "$BIN/fleet_worktree_space.py" unlock-stale --dry-run "$WORK/app")
st_has C "$out" "would-unlock $WORK/app-dead"
for k in dead recycled closed idle; do st_eq C yes "$(locked "$k")" "--dry-run unlocked $k"; done

# --- A / B ------------------------------------------------------------------------
out=$(python3 "$BIN/fleet_worktree_space.py" unlock-stale "$WORK/app")
ST_LEG=A
for k in dead recycled closed idle; do
  st_eq A "" "$(locked "$k")" "$k is still locked: $(printf '%s' "$out" | grep "app-$k ")"
  st_has A "$out" "UNLOCK $WORK/app-$k ("
done
st_ok "A dead agent, recycled pid, closed task, idle ownerless lock: unlocked"
ST_LEG=B
for k in live open unknown recent inside person; do
  st_eq B yes "$(locked "$k")" "$k was unlocked: $(printf '%s' "$out" | grep "app-$k ")"
done
st_has B "$out" "a person's lock"
st_ok "B live agent, open / unknown task, recent or busy ownerless, a person's reason: kept"
kill "$LIVE" "$OTHER" "$INSIDE" 2>/dev/null; wait 2>/dev/null

ST_LEG=C
grep -q 'fleet_worktree_space.py" unlock-stale' "$BIN/worktree-autoclean.sh" || st_fail C "worktree-autoclean.sh does not run the pass"
st_ok "C a dry run unlocks nothing; worktree-autoclean.sh runs the pass first"
printf 'PASS %s\n' "${0##*/}"
