#!/bin/bash
# worktree-dedupe-selftest.sh — an existing worktree's unchanged files become
# clones of the base, and nothing else changes: bin/fleet_worktree_clone.py
# convert / dedupe, run by bin/fleet-diskguard.sh dedupe_watch.
#
#   DRY        --dry-run reports what it would give back and changes no inode.
#   ONLY-SAME  a real pass swaps the files byte-identical to the base (an APFS
#              clone: private size 0) and never a modified, untracked or ignored
#              file (same inode, same bytes); every file's bytes and mode are as
#              before; `git status` shows exactly what it showed; the index's stat
#              data follows the swap (`git diff-files` lists only the modified file).
#   RECENT     a file changed within --idle is left alone.
#   LIVE       a worktree a process works in is skipped.
#   NO-WORK    a main with no idle linked worktree gets no base tree built.
#   WATCH      diskguard's first pass is a dry run, the next a real one, each logged.
#
# Real clonefile on macOS (and the FLEET_CLONE_FAKE=copy seam); the seam only
# elsewhere.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
PY="$BIN/fleet_worktree_clone.py"
st_need git
st_need python3
st_sandbox "${TMPDIR:-/tmp}/fleet-wt-dedupe.XXXXXX" physical
trap 'exit 130' INT TERM HUP
# shellcheck disable=SC2034  # counted by st_pass (selftest-lib.sh)
pass=0
export HOME="$WORK/home"; mkdir -p "$HOME"
export FLEET_CONF_DIR="$WORK/conf"; mkdir -p "$FLEET_CONF_DIR"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$WORK/home/.gitconfig"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
unset FLEET_WORKTREE_ROOT FLEET_WORKTREE_CLONE FLEET_WORKTREE_DEDUPE FLEET_CLONE_FAKE
umask 022

MAIN="$WORK/src/repo"; mkdir -p "$MAIN"; cd "$MAIN" || st_fail cd
git init -q -b master .
mkdir -p a; for i in 1 2 3 4 5; do head -c 20000 /dev/zero | tr '\0' "$i" > "a/f$i"; done
printf '#!/bin/sh\n' > run.sh; chmod +x run.sh; printf 'node_modules/\n' > .gitignore
git add -A; git commit -qm c1; C1=$(git rev-parse HEAD)
cd "$WORK" || st_fail cd
FLEET_CLONE_FAKE=copy python3 "$PY" base-refresh "$MAIN" "$WORK/src" "$C1" >/dev/null || st_fail "base-refresh"

sig() { python3 - "$1" <<'EOF'
import os, sys, hashlib
r = sys.argv[1]
for d, ds, fs in os.walk(r):
    ds[:] = sorted(x for x in ds if not (d == r and x == ".git"))
    for n in sorted(fs):
        if d == r and n == ".git":
            continue
        p = os.path.join(d, n); st = os.lstat(p)
        print(os.path.relpath(p, r), oct(st.st_mode), hashlib.sha1(open(p, "rb").read()).hexdigest())
EOF
}
ino() { python3 -c 'import os,sys; print(os.lstat(sys.argv[1]).st_ino)' "$1"; }
mkwt() { # <name> → a plain worktree at C1 with one modified, one untracked, one ignored file
  local w="$WORK/src/repo-$1"
  git -C "$MAIN" worktree add -q --detach "$w" "$C1" || st_fail "add $1"
  echo changed >> "$w/a/f2"; echo new > "$w/untracked"; mkdir -p "$w/node_modules"; echo dep > "$w/node_modules/d"
  printf '%s' "$w"
}

MODES=copy
[ "$(uname -s)" = Darwin ] && cp -c "$WORK/src/repo/a/f1" "$WORK/probe" 2>/dev/null && MODES="real copy"
n=0
for mode in $MODES; do
  n=$((n + 1))
  if [ "$mode" = real ]; then unset FLEET_CLONE_FAKE; else export FLEET_CLONE_FAKE=copy; fi
  w=$(mkwt "d$n"); before=$(sig "$w"); st0=$(git -C "$w" status --porcelain)
  i1=$(ino "$w/a/f1"); i2=$(ino "$w/a/f2"); iu=$(ino "$w/untracked"); ii=$(ino "$w/node_modules/d")

  out=$(python3 "$PY" convert --dry-run --idle 0 "$MAIN")
  printf '%s\n' "$out" | grep -q "would dedupe $w: 6 files" || st_fail "$mode DRY: not reported" "$out"
  [ "$(ino "$w/a/f1")" = "$i1" ] || st_fail "$mode DRY: an inode changed"
  st_pass "DRY [$mode] reports 6 files and changes nothing"

  out=$(python3 "$PY" convert --idle 0 "$MAIN")
  printf '%s\n' "$out" | grep -q "deduped $w: 6 files" || st_fail "$mode: not deduped" "$out"
  [ "$(ino "$w/a/f1")" != "$i1" ] || st_fail "$mode: identical file not swapped"
  [ "$(ino "$w/a/f2")" = "$i2" ] && [ "$(ino "$w/untracked")" = "$iu" ] && [ "$(ino "$w/node_modules/d")" = "$ii" ] \
    || st_fail "$mode: a modified / untracked / ignored file was touched"
  [ "$(sig "$w")" = "$before" ] || st_fail "$mode: bytes or modes changed" "$(diff <(printf '%s\n' "$before") <(sig "$w") | head)"
  [ "$(git -C "$w" status --porcelain)" = "$st0" ] || st_fail "$mode: status changed"
  [ "$(git -C "$w" diff-files --name-only)" = "a/f2" ] || st_fail "$mode: index stat not updated" "$(git -C "$w" diff-files --name-only)"
  if [ "$mode" = real ]; then
    read -r _ pr _ <<<"$(python3 "$BIN/fleet_disk_private.py" size "$w/a/f1")"
    [ "$pr" = 0 ] || st_fail "real: swapped file not a clone (private $pr)"
  fi
  out=$(python3 "$PY" convert --idle 0 "$MAIN")
  printf '%s\n' "$out" | grep -q "deduped $w" && [ "$mode" = real ] && st_fail "real: a second pass swapped again" "$out"
  st_pass "ONLY-SAME [$mode] identical files swapped; modified/untracked/ignored untouched; bytes, modes, status, index stat intact"
done
export FLEET_CLONE_FAKE=copy

# ---- RECENT / LIVE ----------------------------------------------------------
w=$(mkwt recent); i1=$(ino "$w/a/f1")
python3 "$PY" convert --idle 0 "$MAIN" >/dev/null   # ages nothing, but proves the others
w2=$(mkwt recent2); j1=$(ino "$w2/a/f1")
out=$(python3 "$PY" convert --idle 3600 "$MAIN")
[ "$(ino "$w2/a/f1")" = "$j1" ] || st_fail "RECENT: a file changed just now was swapped" "$out"
st_pass "RECENT files changed within --idle are left alone"
w3=$(mkwt live); k1=$(ino "$w3/a/f1")
( cd "$w3" && exec sleep 30 ) & sp=$!
sleep 0.5
out=$(python3 "$PY" convert --idle 0 "$MAIN")
kill "$sp" 2>/dev/null; wait "$sp" 2>/dev/null
[ "$(ino "$w3/a/f1")" = "$k1" ] || st_fail "LIVE: a worktree with a process inside was touched" "$out"
st_pass "LIVE a worktree a process works in is skipped"

# ---- NO-WORK: a main with no idle worktree gets no base ----------------------
EMPTY="$WORK/src/empty"; git init -q -b master "$EMPTY"; echo x > "$EMPTY/x"; git -C "$EMPTY" add x; git -C "$EMPTY" commit -qm x
python3 "$PY" convert --idle 0 "$EMPTY" >/dev/null
[ ! -e "$(python3 "$PY" base-path "$EMPTY" "$WORK/src")" ] || st_fail "NO-WORK: a base was built for a repo with no worktree"
st_pass "NO-WORK a main with no idle worktree gets no base tree"

# ---- WATCH: diskguard's first pass dry, then real ------------------------------
mkdir -p "$FLEET_CONF_DIR/fleets/f/repos"; printf 'FLEET_MAIN="%s"\n' "$MAIN" > "$FLEET_CONF_DIR/fleets/f/repos/r.conf"
mkwt watch >/dev/null
L="$FLEET_CONF_DIR/diskguard/worktree-dedupe.log"
wait_log() { local i; for i in $(seq 1 100); do grep -q "$1" "$L" 2>/dev/null && return 0; sleep 0.2; done; return 1; }
FLEET_WORKTREE_DEDUPE_IDLE=0 bash "$BIN/fleet-diskguard.sh" --dedupe-watch
wait_log "convert (dry run)" || st_fail "WATCH: no dry run logged" "$(cat "$L" 2>/dev/null)"
FLEET_WORKTREE_DEDUPE_IDLE=0 FLEET_WORKTREE_DEDUPE_EVERY=0 bash "$BIN/fleet-diskguard.sh" --dedupe-watch
wait_log "^[0-9T:-]* convert: " || st_fail "WATCH: no real pass logged" "$(cat "$L")"
grep -q "deduped $WORK/src/repo-watch" "$L" || st_fail "WATCH: the idle worktree was not deduped" "$(cat "$L")"
FLEET_WORKTREE_DEDUPE=0 FLEET_WORKTREE_DEDUPE_EVERY=0 bash "$BIN/fleet-diskguard.sh" --dedupe-watch
st_pass "WATCH diskguard's first pass is a dry run, the next a real one, each logged"

st_done
