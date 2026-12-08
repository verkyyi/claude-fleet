#!/bin/bash
# shellcheck disable=SC2034  # ST_LEG is read by selftest-lib.sh
# park-cold-release-selftest.sh — a cold park stops pinning its worktree forever,
# and its wake brings the worktree back (BREAK-IT park-cold-pins-worktree).
#
# On one machine (2026-12-07) 65 cold-parked sessions held 30.8 GB of worktrees, 53 of
# them clean with nothing unmerged and 44 parked over a week: a cold park never
# expired, and a wake needed the worktree at its recorded path. Here, in a sandbox
# (a bare origin, a main checkout, a fleet hosting it, the identity ledger and a
# Claude transcript per session; no tmux, no model, the spawner a stub):
#   A  release-due releases a clean, pushed cold park past the age: the worktree
#      is gone, its branch kept, cold.json says `released` (branch + head)
#   B  never released: dirty, an untracked file, an ignored file that is not
#      build output (.env), a commit on no remote ref, a process inside, younger
#      than the age, FLEET_PARK_COLD_RELEASE_AFTER=0, a locked worktree
#   C  the wake (fleet-id.sh reopen --exec --rebuild, what fleet_park_cold's warm
#      runs) makes the worktree again AT THE SAME PATH on ITS OWN branch, at the
#      released head, then hands the spawner --worktree <that path>
#   D  a cold park whose worktree went by hand (the 2026-12-07 clear: no
#      `released`) with its branch kept comes back the same way, off the
#      transcript's branch; --check says `ok rebuild own <branch>`
#   E  a released branch deleted since is made again at the recorded head
#   F  fleet_park_cold.py warm passes --rebuild; the idle reaper's pass releases
#      (fleet-cleanup-idle.py cold_release); the doctor does not call a released
#      worktree missing
set -uo pipefail
BIN=$(cd -- "$(dirname -- "$0")" && pwd)
. "$BIN/selftest-lib.sh"
. "$BIN/selftest-repo-fixture.sh"
st_sandbox "${TMPDIR:-/tmp}/park-cold-release.XXXXXX" physical

export HOME="$WORK/home" FLEET_CONF_DIR="$WORK/conf" CLAUDE_PROJECTS_DIR="$WORK/projects" \
  FLEET_SKIP_GLOBAL_CONF=1 FLEET_SESSION=fx FLEET_ID_LIVE_CMD=true FLEET_ID_NO_PUSH=1 FLEET_ID_PUSH=0 \
  GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
unset TMUX TMUX_PANE FLEET_WORKTREE_SETUP FLEET_WORKTREE_ROOT
mkdir -p "$HOME" "$FLEET_CONF_DIR/ids" "$CLAUDE_PROJECTS_DIR"
git init -q --bare "$WORK/origin.git"
git clone -q "$WORK/origin.git" "$WORK/app" 2>/dev/null
( cd "$WORK/app" && git checkout -q -b master && printf 'node_modules/\n.env\n' > .gitignore && echo a > a \
  && git add . && git commit -qm base && git push -q origin master ) || st_fail "setup: no repo"
fx_repo "$FLEET_CONF_DIR" fx acme/app FLEET_MAIN="$WORK/app" FLEET_BASE_BRANCH=master FLEET_FORGE=none
printf 'FLEET_SESSION=fx\n' > "$FLEET_CONF_DIR/fleets/fx/fleet.conf" 2>/dev/null || :
cat > "$WORK/spawn" <<EOF
#!/bin/sh
printf '%s\n' "\$@" > "$WORK/spawn-args"
EOF
chmod +x "$WORK/spawn"
export FLEET_ID_SPAWN="$WORK/spawn"

OLD=$(( $(date +%s) - 4 * 86400 ))
n=0
# mk <slug> [pushed|local] → FID / SID / WT: a worktree on branch <slug> with one
# commit (pushed unless `local`), a node_modules, its ledger, its transcript and
# a cold record parked 4 days ago
mk() {
  n=$((n + 1))
  FID=$(printf '%08x-aaaa-4bbb-8ccc-dddddddddddd' "$n"); SID=$(printf '%08x-1111-4222-8333-444444444444' "$n")
  WT="$WORK/app-$1"
  git -C "$WORK/app" worktree add -q -b "$1" "$WT" master 2>/dev/null || st_fail "setup: worktree $1"
  ( cd "$WT" && echo "$1" > "f-$1" && git add . && git commit -qm "$1" ) || st_fail "setup: commit $1"
  [ "${2:-pushed}" = local ] || git -C "$WT" push -q origin "$1" 2>/dev/null || st_fail "setup: push $1"
  mkdir -p "$WT/node_modules/x" && echo dep > "$WT/node_modules/x/i.js"
  printf '%s\n%s\n' \
    "{\"ev\":\"opened\",\"seq\":1,\"id\":\"$FID\",\"ts\":1,\"agent\":\"claude\",\"title\":\"$1\",\"repo\":\"acme/app\",\"worktree\":\"$WT\"}" \
    "{\"ev\":\"native\",\"seq\":2,\"id\":\"$FID\",\"ts\":2,\"agent\":\"claude\",\"native\":\"$SID\"}" > "$FLEET_CONF_DIR/ids/$FID.ndjson"
  local enc; enc=$(printf '%s' "$WT" | LC_ALL=C sed 's/[^A-Za-z0-9]/-/g')
  mkdir -p "$CLAUDE_PROJECTS_DIR/$enc"
  printf '{"sessionId":"%s","cwd":"%s","gitBranch":"%s"}\n' "$SID" "$WT" "$1" > "$CLAUDE_PROJECTS_DIR/$enc/$SID.jsonl"
  python3 - "$BIN" "$FID" "$WT" "$OLD" <<'PY'
import sys; sys.path.insert(0, sys.argv[1])
import fleet_park_cold as c
c.write(sys.argv[2], dict(session="fx", agent="claude", worktree=sys.argv[3], since=sys.argv[4], repo="acme/app"))
PY
}
cold() { python3 "$BIN/fleet_park_cold.py" "$@"; }
rel_of() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("released",{}).get(sys.argv[2],""))' \
  "$FLEET_CONF_DIR/session-gate/$1/cold.json" "$2" 2>/dev/null; }

# --- A: released --------------------------------------------------------------------
ST_LEG=A
mk scratch-1; A_FID=$FID A_WT=$WT A_HEAD=$(git -C "$WT" rev-parse HEAD)
out=$(cold release-due --session fx --limit 1)
st_has A "$out" "released-cold:$A_FID"
[ ! -e "$A_WT" ] || st_fail A "the worktree is still on disk" "$out"
git -C "$WORK/app" worktree list --porcelain | grep -q "app-scratch-1$" && st_fail A "git still lists the worktree"
git -C "$WORK/app" show-ref --verify --quiet refs/heads/scratch-1 || st_fail A "the branch went with the worktree"
st_eq A scratch-1 "$(rel_of "$A_FID" branch)"
st_eq A "$A_HEAD" "$(rel_of "$A_FID" head)"
st_eq A "$(printf 'scratch-1\t%s' "$A_HEAD")" "$(cold released --fid "$A_FID")"
grep -q '"cold-release"' "$FLEET_CONF_DIR/logs/park.ndjson" || st_fail A "no cold-release line in logs/park.ndjson"
st_ok "A a clean, pushed cold park past 3 days gives its worktree back, branch kept"

# --- B: never released ------------------------------------------------------------
ST_LEG=B
kept() {   # <why> <expected reason>
  out=$(cold release-due --session fx)
  st_has B "$out" "kept-cold:$FID $2"
  [ -d "$WT" ] || st_fail B "$1: the worktree went" "$out"
  mv "$FLEET_CONF_DIR/session-gate/$FID/cold.json" "$FLEET_CONF_DIR/session-gate/$FID/cold.kept"   # out of the later passes
}
mk scratch-2; echo change >> "$WT/a"; kept "a tracked change" dirty
mk scratch-3; echo new > "$WT/new.txt"; kept "an untracked file" dirty
mk scratch-4; echo SECRET=1 > "$WT/.env"; kept "an ignored .env" "ignored:.env"
mk scratch-5 local; kept "a commit on no remote" unpushed
mk scratch-6; ( cd "$WT/node_modules" && exec sleep 30 ) & SP=$!
sleep 0.3; kept "a process inside" in-use; kill "$SP" 2>/dev/null; wait "$SP" 2>/dev/null
mk scratch-7; git -C "$WORK/app" worktree lock "$WT"; kept "a locked worktree" locked
git -C "$WORK/app" worktree unlock "$WT"
mk scratch-8; Y_FID=$FID Y_WT=$WT
python3 - "$BIN" "$FID" <<'PY'
import sys, time; sys.path.insert(0, sys.argv[1])
import fleet_park_cold as c
r = c.read(sys.argv[2]); r["since"] = str(int(time.time()) - 3600); c.write(sys.argv[2], r)
PY
out=$(cold release-due --session fx); st_hasnt B "$out" "$Y_FID"; [ -d "$Y_WT" ] || st_fail B "a park an hour old lost its worktree"
out=$(FLEET_PARK_COLD_RELEASE_AFTER=0 cold release-due --session fx); st_eq B "" "$out" "RELEASE_AFTER=0 releases nothing"
for k in 2 3 4 5 6 7; do [ -d "$WORK/app-scratch-$k" ] || st_fail B "scratch-$k went"; done
st_ok "B dirty, untracked, .env, unpushed, in use, locked, young, switched off: kept"
# what B made goes, so the passes below see only their own
for k in 2 3 4 5 6 7 8; do
  f=$(printf '%08x-aaaa-4bbb-8ccc-dddddddddddd' "$k"); rm -rf "$FLEET_CONF_DIR/session-gate/$f"
  git -C "$WORK/app" worktree remove --force "$WORK/app-scratch-$k" 2>/dev/null
done

# --- C: the wake makes it again on its own branch -----------------------------------
ST_LEG=C
st_eq C "ok rebuild own scratch-1" "$(bash "$BIN/fleet-id.sh" reopen "$A_FID" --check --rebuild 2>&1)"
out=$(bash "$BIN/fleet-id.sh" reopen "$A_FID" --exec --rebuild 2>&1); rc=$?
st_eq C 0 "$rc" "$out"
[ -d "$A_WT" ] || st_fail C "the worktree was not made again at $A_WT" "$out"
st_eq C scratch-1 "$(git -C "$A_WT" symbolic-ref --short HEAD)"
st_eq C "$A_HEAD" "$(git -C "$A_WT" rev-parse HEAD)"
args=$(cat "$WORK/spawn-args" 2>/dev/null)
st_has C "$args" "--worktree
$A_WT"
st_has C "$args" "--fid
$A_FID"
st_ok "C the wake makes the worktree again at its path, on its own branch and head"

# --- D: gone by hand, branch kept (the 2026-12-07 clear) --------------------------
ST_LEG=D
mk scratch-9; D_FID=$FID D_WT=$WT D_HEAD=$(git -C "$WT" rev-parse HEAD)
git -C "$WORK/app" worktree remove --force "$D_WT"
st_eq D "ok rebuild own scratch-9" "$(bash "$BIN/fleet-id.sh" reopen "$D_FID" --check --rebuild 2>&1)"
out=$(bash "$BIN/fleet-id.sh" reopen "$D_FID" --exec --rebuild 2>&1); st_eq D 0 "$?" "$out"
st_eq D scratch-9 "$(git -C "$D_WT" symbolic-ref --short HEAD 2>/dev/null)"
st_eq D "$D_HEAD" "$(git -C "$D_WT" rev-parse HEAD 2>/dev/null)"
st_ok "D a cold park whose worktree went by hand comes back on its kept branch"

# --- E: the released branch deleted since ------------------------------------------
ST_LEG=E
mk scratch-10; E_FID=$FID E_WT=$WT E_HEAD=$(git -C "$WT" rev-parse HEAD)
out=$(cold release-due --session fx); st_has E "$out" "released-cold:$E_FID"
git -C "$WORK/app" branch -q -D scratch-10
out=$(bash "$BIN/fleet-id.sh" reopen "$E_FID" --exec --rebuild 2>&1); st_eq E 0 "$?" "$out"
st_eq E scratch-10 "$(git -C "$E_WT" symbolic-ref --short HEAD 2>/dev/null)"
st_eq E "$E_HEAD" "$(git -C "$E_WT" rev-parse HEAD 2>/dev/null)"
st_ok "E a released branch deleted since is made again at the recorded head"

# --- F: the wiring ----------------------------------------------------------------
ST_LEG=F
grep -q '"reopen", fid, "--exec", "--rebuild"' "$BIN/fleet_park_cold.py" || st_fail F "warm does not pass --rebuild"
grep -q 'self.cold_release()' "$BIN/fleet-cleanup-idle.py" || st_fail F "the idle reaper does not release"
mk scratch-11; F_FID=$FID F_WT=$WT
out=$(python3 - "$BIN" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from importlib.util import spec_from_file_location, module_from_spec
from types import SimpleNamespace
spec = spec_from_file_location("ci", sys.argv[1] + "/fleet-cleanup-idle.py"); m = module_from_spec(spec); spec.loader.exec_module(m)
c = m.Cleaner.__new__(m.Cleaner); c.args = SimpleNamespace(session="fx", dry_run=False)
c.cold_release()
PY
)
st_has F "$out" "released-cold:$F_FID"
[ ! -e "$F_WT" ] || st_fail F "the idle reaper's pass left the worktree"
doc=$(FLEET_ID_LIVE_CMD=true cold doctor 2>&1)
st_hasnt F "$doc" "$F_FID"
st_ok "F warm rebuilds, the idle reaper releases, the doctor does not call it missing"

printf 'PASS %s\n' "${0##*/}"
