#!/bin/bash
# disk-private-selftest.sh — APFS clones are counted once, at their source:
# bin/fleet_disk_private.py, and its readers bin/fleet-trial-guard.py (a trial
# login's home) and bin/fleet_park_cold.py release-due --by-size (diskguard's
# release tier, bin/fleet-diskguard.sh).
#
#   DU        with private size off (or off macOS), `tree` is exactly `du -skx`.
#   CLONE     (macOS/APFS) a linked worktree whose files are clones of a base adds
#             only what it changed; the base counts in full; a plain copy counts in
#             full; `size` reports a clone's private bytes 0, a written one > 0.
#   TRIAL     trial-guard's home_bytes is the counted number on macOS, du elsewhere,
#             and FLEET_TRIAL_DU_CMD still wins.
#   RELEASE   release-due --by-size releases the worktree holding the most bytes
#             of its own first, says ≈MB, and keeps oldest-first without the flag.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_need python3
st_need git
st_sandbox "${TMPDIR:-/tmp}/fleet-disk-private.XXXXXX" physical
trap 'exit 130' INT TERM HUP
# shellcheck disable=SC2034  # counted by st_pass (selftest-lib.sh)
pass=0
P="$BIN/fleet_disk_private.py"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$WORK/.gitconfig"

mkb() { python3 -c "import os,sys; open(sys.argv[1],'wb').write(os.urandom(int(sys.argv[2])*1024))" "$1" "$2"; }
H="$WORK/home"; mkdir -p "$H/base" "$H/wt" "$H/copy"
mkb "$H/base/a" 2048; mkb "$H/base/b" 1024
echo "gitdir: /nowhere" > "$H/wt/.git"           # a linked worktree's .git is a file
echo "gitdir: /nowhere" > "$H/copy/.git"
cp -p "$H/base/a" "$H/copy/a"; cp -p "$H/base/b" "$H/copy/b"

# ---- DU ---------------------------------------------------------------------
cp -p "$H/base/a" "$H/wt/a"
du_b=$(( $(du -skx "$H" | awk '{print $1}') * 1024 ))
got=$(FLEET_DISK_PRIVATE_OFF=1 python3 "$P" tree "$H")
[ "$got" = "$du_b $du_b" ] || st_fail "DU: private off: '$got' != '$du_b $du_b'"
st_pass "DU private size off ⇒ tree is exactly du -skx (du and counted)"
rm -f "$H/wt/a"

CLONES=0
if [ "$(uname -s)" = Darwin ] && cp -c "$H/base/a" "$H/wt/a" 2>/dev/null; then CLONES=1; fi
if [ "$CLONES" = 1 ]; then
  cp -c "$H/base/b" "$H/wt/b"
  read -r du_all counted <<<"$(python3 "$P" tree "$H")"
  [ "$du_all" = "$(( $(du -skx "$H" | awk '{print $1}') * 1024 ))" ] || st_fail "CLONE: du half differs from du"
  # base 3 MB + copy 3 MB counted; the clones ~0
  [ "$counted" -lt $(( 6 * 1024 * 1024 + 512 * 1024 )) ] && [ "$counted" -ge $(( 6 * 1024 * 1024 )) ] \
    || st_fail "CLONE: counted $counted not ≈ base + copy (6 MB)"
  [ "$(( du_all - counted ))" -ge $(( 3 * 1024 * 1024 )) ] || st_fail "CLONE: clones not discounted ($du_all vs $counted)"
  read -r _ pr _ <<<"$(python3 "$P" size "$H/wt/a")"; [ "$pr" = 0 ] || st_fail "CLONE: fresh clone private $pr"
  printf 'x' | dd of="$H/wt/a" bs=1 seek=0 conv=notrunc 2>/dev/null
  read -r _ pr _ <<<"$(python3 "$P" size "$H/wt/a")"; [ "$pr" -gt 0 ] || st_fail "CLONE: written clone private 0"
  st_pass "CLONE a cloned worktree adds only what it changed; base and a plain copy count in full"
else
  echo "skip CLONE: no APFS clonefile here"
fi

# ---- TRIAL --------------------------------------------------------------------
tb=$(cd "$BIN" && python3 -c '
import importlib.util, sys
s = importlib.util.spec_from_file_location("tg", "fleet-trial-guard.py"); m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
print(m.home_bytes(sys.argv[1]))' "$H")
want=$(python3 "$P" tree "$H" | awk '{print $2}')
[ "$(uname -s)" = Darwin ] || want=$(( $(du -skx "$H" | awk '{print $1}') * 1024 ))
[ "$tb" = "$want" ] || st_fail "TRIAL: home_bytes $tb != $want"
tb=$(cd "$BIN" && FLEET_TRIAL_DU_CMD='echo 7' python3 -c '
import importlib.util, sys
s = importlib.util.spec_from_file_location("tg", "fleet-trial-guard.py"); m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
print(m.home_bytes(sys.argv[1]))' "$H")
[ "$tb" = 7168 ] || st_fail "TRIAL: FLEET_TRIAL_DU_CMD not honoured ($tb)"
st_pass "TRIAL home_bytes counts clones once on macOS (du elsewhere); FLEET_TRIAL_DU_CMD wins"

# ---- RELEASE ------------------------------------------------------------------
mkdir -p "$WORK/old" "$WORK/big"; mkb "$WORK/old/f" 64; mkb "$WORK/big/f" 2048
out=$(cd "$BIN" && python3 - "$WORK" <<'EOF'
import sys
sys.path.insert(0, ".")
import fleet_park_cold as pc
w = sys.argv[1]
recs = [{"fid": "a" * 8, "worktree": w + "/old", "since": 100}, {"fid": "b" * 8, "worktree": w + "/big", "since": 200}]
pc.records = lambda session=None: recs
pc.parked_since = lambda r: r["since"]
pc.space.cwd_scan = lambda: {}
pc.release = lambda fid, cwds, dry: (True, "released")
for flag in (False, True):
    print(" ".join("%s:%s" % (fid[0], why) for fid, ok, why in pc.release_due(None, 0, 1, False, flag)))
EOF
)
first=$(printf '%s\n' "$out" | sed -n 1p); second=$(printf '%s\n' "$out" | sed -n 2p)
[ "$first" = "a:released" ] || st_fail "RELEASE: without --by-size not oldest first: '$first'"
case "$second" in "b:released (≈2MB of its own)") ;; *) st_fail "RELEASE: --by-size: '$second'" ;; esac
st_pass "RELEASE --by-size gives back the most first and says ≈MB; oldest first without it"

st_done
