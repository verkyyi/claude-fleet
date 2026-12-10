#!/bin/bash
# worktree-clone-selftest.sh — a worktree made as an APFS clone is the checkout a
# plain `git worktree add` makes. Drives bin/fleet_worktree_clone.py through
# fleet_worktree_populate / fleet_worktree_create / fleet_worktree_fill
# (bin/fleet-lib.sh), and bin/fleet-id.sh / bin/fleet-history.sh's makers by lint.
#
# Asserts (each against a plain `git worktree add` of the same commit):
#   SAME       HEAD, `git ls-files -s`, clean `git status` (nothing untracked or
#              ignored), every file's bytes, mode bits, symlink targets, and the
#              submodule's empty gitlink dir — with the base at one commit and the
#              worktree at another (changed, added, deleted, exec flipped, symlink
#              moved, file→dir); nothing ignored from the main checkout carried over.
#   FAST-INDEX the clone's index holds valid stat data: `git diff-files` is quiet
#              without a refresh (git hashes nothing on the first `git status`).
#   BASE-DIRTY a base file changed (content, or content with its mtime put back)
#              and a stray file in the base change nothing in the worktree.
#   FALLBACK   FLEET_WORKTREE_CLONE=0, no base yet, and a clone that fails half way
#              (its clones taken back) all give the same checkout by the plain road,
#              and logs/worktree-clone.log names the road each took.
#   CREATE     fleet_worktree_create (with checkout) runs the post-checkout hook and
#              clones; fleet_worktree_create --no-checkout + fleet_worktree_fill too.
#   REFRESH    base-refresh follows the ref and removes a stray file from the base.
#   MAKERS     every worktree maker in bin/ adds --no-checkout and populates.
#
# Where clonefile(2) exists (macOS / APFS) the legs run with real clones AND with
# the FLEET_CLONE_FAKE=copy seam; elsewhere with the seam only (a copy that keeps
# mtime — the part of a clone the index rewrite relies on).
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
LIB="$BIN/fleet-lib.sh"
PY="$BIN/fleet_worktree_clone.py"
st_need git
st_need python3
st_sandbox "${TMPDIR:-/tmp}/fleet-wt-clone.XXXXXX" physical
trap 'exit 130' INT TERM HUP
# shellcheck disable=SC2034  # counted by st_pass (selftest-lib.sh)
pass=0

export HOME="$WORK/home"; mkdir -p "$HOME"
export FLEET_CONF_DIR="$WORK/conf"; mkdir -p "$FLEET_CONF_DIR"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$WORK/home/.gitconfig"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
git config --global protocol.file.allow always
export FLEET_WORKTREE_CLONE_BG=0
unset FLEET_WORKTREE_ROOT FLEET_WORKTREE_CLONE FLEET_CLONE_FAKE FLEET_WORKTREE_SETUP FLEET_BASE_BRANCH
umask 022
# shellcheck source=/dev/null
. "$LIB"
LOG="$FLEET_CONF_DIR/logs/worktree-clone.log"

# ---- a repo with every kind of entry --------------------------------------
SUB="$WORK/sub"; git init -q -b master "$SUB"; echo s > "$SUB/s"; git -C "$SUB" add s; git -C "$SUB" commit -qm s
ORIGIN="$WORK/origin"; git init -q -b master "$ORIGIN"
cd "$ORIGIN" || st_fail "cd origin"
mkdir -p a/b c "sp ace"; printf 'one\n' > a/b/one; printf 'two\n' > a/two; printf 'x\n' > "sp ace/ü file"
printf '#!/bin/sh\necho hi\n' > run.sh; chmod +x run.sh; printf 'keep\n' > c/keep
ln -s a/two link; ln -s missing dangling
printf 'node_modules/\ndist/\n.env\n' > .gitignore
git submodule -q add "$SUB" mod >/dev/null 2>&1 || st_fail "submodule add"
git add -A; git commit -qm c1; C1=$(git rev-parse HEAD)
printf 'two changed\n' > a/two; git rm -q c/keep; mkdir -p c/keep; printf 'now a dir\n' > c/keep/f
chmod -x run.sh; chmod +x a/b/one; rm link; ln -s "sp ace/ü file" link; printf 'new\n' > new
git add -A; git commit -qm c2; C2=$(git rev-parse HEAD)
cd "$WORK" || st_fail "cd work"

MAIN="$WORK/src/repo"; mkdir -p "$WORK/src"
git clone -q "$ORIGIN" "$MAIN" || st_fail "clone"
# ignored and untracked files in the main checkout must never reach a worktree
mkdir -p "$MAIN/node_modules/x" "$MAIN/dist"; echo junk > "$MAIN/node_modules/x/i"
echo secret > "$MAIN/.env"; echo d > "$MAIN/dist/o"; echo u > "$MAIN/untracked"
ROOT="$WORK/src"

tree_sig() { # every entry under $1 but .git: path, type, mode, bytes / link
  python3 - "$1" <<'EOF'
import os, sys, hashlib, stat
r = sys.argv[1]
for d, ds, fs in os.walk(r):
    ds[:] = sorted(x for x in ds if not (d == r and x == ".git"))
    for n in sorted(fs + [x for x in ds]):
        p = os.path.join(d, n); rel = os.path.relpath(p, r)
        if d == r and n == ".git":
            continue
        st = os.lstat(p)
        if stat.S_ISLNK(st.st_mode):
            print(rel, "L", os.readlink(p))
        elif stat.S_ISDIR(st.st_mode):
            print(rel, "D", oct(st.st_mode & 0o7777), sorted(os.listdir(p)) == [])
        else:
            print(rel, "F", oct(st.st_mode & 0o7777), hashlib.sha1(open(p, "rb").read()).hexdigest())
EOF
}
same_as_plain() { # <label> <wt> <commit>
  local label=$1 wt=$2 c=$3 pw="$WORK/plain-$3"
  [ -d "$pw" ] || git -C "$MAIN" worktree add -q --detach "$pw" "$c" >/dev/null 2>&1 || st_fail "$label: plain add"
  [ "$(git -C "$wt" rev-parse HEAD)" = "$c" ] || st_fail "$label: HEAD"
  [ -z "$(git -C "$wt" status --porcelain --ignored)" ] || st_fail "$label: status not clean" "$(git -C "$wt" status --porcelain --ignored | head)"
  [ "$(git -C "$wt" ls-files -s)" = "$(git -C "$pw" ls-files -s)" ] || st_fail "$label: index differs"
  diff <(tree_sig "$pw") <(tree_sig "$wt") >"$WORK/diff.out" || st_fail "$label: tree differs from plain" "$(head "$WORK/diff.out")"
}
new_wt() { # <name> <commit> → a --no-checkout worktree path
  local w="$ROOT/repo-$1"
  git -C "$MAIN" worktree add -q --no-checkout --detach "$w" "$2" >/dev/null 2>&1 || st_fail "add $1"
  printf '%s' "$w"
}
last_road() { tail -1 "$LOG" | awk '{print $2}'; }
base() { python3 "$PY" base-path "$MAIN" "$ROOT"; }

MODES="copy"
if python3 -c 'import ctypes,ctypes.util,sys; sys.exit(0 if sys.platform=="darwin" and hasattr(ctypes.CDLL(ctypes.util.find_library("c")),"clonefile") else 1)' 2>/dev/null; then
  MODES="real copy"
fi

# ---- FALLBACK: no base yet --------------------------------------------------
export FLEET_CLONE_FAKE=copy
w=$(new_wt nobase "$C2"); fleet_worktree_populate "$MAIN" "$w" || st_fail "populate (no base)"
[ "$(last_road)" = plain ] && grep -q "no base yet" "$LOG" || st_fail "no base: not logged plain" "$(tail -2 "$LOG")"
same_as_plain "no base" "$w" "$C2"
st_pass "FALLBACK no base yet ⇒ the plain checkout, logged"

n=0
for mode in $MODES; do
  n=$((n + 1))
  if [ "$mode" = real ]; then unset FLEET_CLONE_FAKE; else export FLEET_CLONE_FAKE=copy; fi
  B="$(base)"; rm -rf "$B"
  python3 "$PY" base-refresh "$MAIN" "$ROOT" "$C1" >/dev/null || st_fail "$mode: base-refresh"
  [ "$(cat "$B/commit")" = "$C1" ] || st_fail "$mode: base commit"
  [ ! -e "$B/tree/node_modules" ] && [ ! -e "$B/tree/.env" ] && [ ! -e "$B/tree/.git" ] || st_fail "$mode: base holds an untracked file"

  # SAME (base C1, worktree C2) + FAST-INDEX
  w=$(new_wt "same$n" "$C2"); fleet_worktree_populate "$MAIN" "$w" || st_fail "$mode: populate"
  [ "$(last_road)" = clone ] || st_fail "$mode: not cloned" "$(tail -1 "$LOG")"
  git -C "$w" diff-files --quiet || st_fail "$mode: index stat data not valid" "$(git -C "$w" diff-files | head -3)"
  same_as_plain "$mode SAME c1→c2" "$w" "$C2"
  w=$(new_wt "same1$n" "$C1"); fleet_worktree_populate "$MAIN" "$w" || st_fail "$mode: populate c1"
  [ "$(last_road)" = clone ] || st_fail "$mode: c1 not cloned" "$(tail -3 "$LOG")"
  same_as_plain "$mode SAME c1→c1" "$w" "$C1"
  st_pass "SAME [$mode] cloned worktree = plain worktree add (HEAD, index, bytes, modes, symlinks, submodule, nothing ignored); index stat valid"

  # BASE-DIRTY: content changed; content changed with mtime put back; a stray file
  printf 'tampered\n' > "$B/tree/a/two"
  cp -p "$B/tree/a/b/one" "$WORK/one.keep"; printf 'TAMPERED\n' > "$B/tree/a/b/one"; touch -r "$WORK/one.keep" "$B/tree/a/b/one"
  echo stray > "$B/tree/stray"
  w=$(new_wt "dirty$n" "$C1"); fleet_worktree_populate "$MAIN" "$w" || st_fail "$mode: populate dirty"
  [ "$(last_road)" = clone ] || st_fail "$mode: dirty base not cloned"
  same_as_plain "$mode BASE-DIRTY" "$w" "$C1"
  st_pass "BASE-DIRTY [$mode] a changed base file (even mtime put back) or a stray one changes nothing"

  # REFRESH heals the base and follows the ref
  python3 "$PY" base-refresh "$MAIN" "$ROOT" "nope,$C2" >/dev/null || st_fail "$mode: refresh to c2"
  [ "$(cat "$B/commit")" = "$C2" ] && [ ! -e "$B/tree/stray" ] || st_fail "$mode: refresh did not follow / clean"
  [ "$(cat "$B/tree/new")" = new ] || st_fail "$mode: refresh content"
  st_pass "REFRESH [$mode] base-refresh follows the first ref that resolves and clears a stray file"
  python3 "$PY" base-refresh "$MAIN" "$ROOT" "$C1" >/dev/null
done
export FLEET_CLONE_FAKE=copy

# ---- FALLBACK: knob off; a clone failing half way ----------------------------
w=$(new_wt off "$C2"); FLEET_WORKTREE_CLONE=0 fleet_worktree_populate "$MAIN" "$w" || st_fail "populate off"
[ "$(last_road)" = plain ] && tail -1 "$LOG" | grep -q FLEET_WORKTREE_CLONE=0 || st_fail "off: not logged" "$(tail -1 "$LOG")"
same_as_plain "knob off" "$w" "$C2"
w=$(new_wt fail "$C2"); FLEET_CLONE_FAKE=fail fleet_worktree_populate "$MAIN" "$w" || st_fail "populate fail"
[ "$(last_road)" = plain ] && tail -1 "$LOG" | grep -q "rc=1" || st_fail "fail: not logged plain rc=1" "$(tail -1 "$LOG")"
same_as_plain "half-way failure" "$w" "$C2"
st_pass "FALLBACK FLEET_WORKTREE_CLONE=0 and a half-way clone failure ⇒ the same checkout by the plain road"

# ---- CREATE: the lib's makers -----------------------------------------------
mkdir -p "$MAIN/.git/hooks"; printf '#!/bin/sh\necho "$@" > "$PWD/../hook-ran-$(basename "$PWD")"\n' > "$MAIN/.git/hooks/post-checkout"
chmod +x "$MAIN/.git/hooks/post-checkout"
git -C "$MAIN" fetch -q origin
wt=$(fleet_worktree_create "$MAIN" scratch-7 master) || st_fail "create"
[ "$(last_road)" = clone ] || st_fail "create: not cloned" "$(tail -1 "$LOG")"
[ -f "$ROOT/hook-ran-repo-scratch-7" ] || st_fail "create: post-checkout hook did not run"
same_as_plain "create" "$wt" "$C2"
wt=$(fleet_worktree_create "$MAIN" scratch-8 master --no-checkout) || st_fail "create nco"
[ -z "$(ls "$wt")" ] || st_fail "--no-checkout made files"
fleet_worktree_fill "$MAIN" "$wt" || st_fail "fill"
[ "$(last_road)" = clone ] || st_fail "fill: not cloned"
same_as_plain "fill" "$wt" "$C2"
st_pass "CREATE fleet_worktree_create (hook run) and --no-checkout + fleet_worktree_fill both clone and match"

# ---- MAKERS: no worktree maker in bin/ checks out on its own -----------------
bad=$(grep -nE 'git -C [^ ]+ worktree add' "$BIN"/fleet-id.sh "$BIN"/fleet-history.sh "$LIB" | grep -v '^\S*:[0-9]*:\s*#' \
  | grep -v -- '--no-checkout' | grep -v 'fleet_worktree_populate' | grep -v 'command -v fleet_worktree_populate' \
  | grep -v 'else git -C "\$main" worktree add "\$wt" "\$sha"' | grep -v '`')
[ -z "$bad" ] || st_fail "a worktree maker checks out without fleet_worktree_populate" "$bad"
st_pass "MAKERS fleet-lib / fleet-id / fleet-history add --no-checkout and populate"

st_done
