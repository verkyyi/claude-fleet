#!/bin/bash
# fleet-hub-image-selftest.sh — bin/fleet-hub-image.sh + fleet-doctor's
# `hub-image` row (issue #1696), fully hermetic.
#
# A local BARE repo stands in for github (its refs/tags/stable is the mark); the
# hub is a file:// directory whose `version` / `healthz` files are what the
# hub's GET /version and /healthz would answer — curl reads file:// the same way.
#
# What it pins:
#   A. no hub URL        verdict NOHUB, exit 1; the doctor prints no row
#   B. hub down          UNREACHABLE — unknown, never current
#   C. no /version       (an image older than #1696) UNSTAMPED
#   D. stamp w/o sha     (`docker`) UNSTAMPED
#   E. same commit       CURRENT, behind 0
#   F. image older       BEHIND 2 — and the doctor WARNs with the count
#   G. image newer       AHEAD 1
#   H. no stable tag     UNKNOWN, never 0
#   I. hub from conf     FLEET_HUB_URL read from $FLEET_CONF_DIR/fleet.conf
#   J. source            (issue #3142) the image's ccquota_src vs its stable
#                        release's: SAME, SPLIT (the doctor WARNs 不同源), `?` when
#                        either side names none — and no doctor warning then
#   K. same source       (BREAK-IT node-only-change-skips-hub) a hub behind stable
#                        only by commits the hub is not built from: SAMESRC (the
#                        doctor INFO, no WARN); with dist_upload the source line is
#                        TRAIN and an agent/-only commit is SAMESRC too, while
#                        without it (the image's dist ships) it is BEHIND
#
# Exit 0 = pass.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
HI="$BIN/fleet-hub-image.sh"
[ -f "$HI" ] || { printf 'selftest: %s not found\n' "$HI" >&2; exit 2; }
st_need git curl

WORK="$(mktemp -d "${TMPDIR:-/tmp}/fleet-hub-image-selftest.XXXXXX")" || exit 2
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT INT TERM HUP

st_tally count
contains() { CHECKS=$((CHECKS + 1)); case "$2" in *"$3"*) ;; *) st_fail "$1 — output does not contain [$3]:
$2";; esac; }
lacks() { CHECKS=$((CHECKS + 1)); case "$2" in *"$3"*) st_fail "$1 — output contains [$3]:
$2";; esac; }

export GIT_CONFIG_GLOBAL="$WORK/gitconfig" GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
: > "$WORK/gitconfig"
export HOME="$WORK/home" FLEET_CONF_DIR="$WORK/conf"
mkdir -p "$HOME" "$FLEET_CONF_DIR"
unset CCQUOTA_HUB_URL FLEET_HUB_URL XDG_CONFIG_HOME

BARE="$WORK/origin.git" SEED="$WORK/seed" CO="$WORK/co" HUB="$WORK/hub"
git init -q --bare -b master "$BARE"
git clone -q "$BARE" "$SEED" 2>/dev/null
# each commit changes the hub's own source (so a hub behind it is BEHIND, not SAMESRC)
commit() { mkdir -p "$SEED/tokenledger/hub"; echo "// $1" >> "$SEED/tokenledger/hub/h.go"; git -C "$SEED" add -A; git -C "$SEED" commit -qm "$1"; git -C "$SEED" rev-parse --short HEAD; }
C1=$(commit one); commit two >/dev/null; C3=$(commit three); C4=$(commit four)
git -C "$SEED" push -q origin HEAD:master
git -C "$SEED" push -q origin "$C3:refs/tags/stable"
git clone -q "$BARE" "$CO" 2>/dev/null
mkdir -p "$HUB"; echo '{"status":"ok"}' > "$HUB/healthz"
stamp() { printf '{"commit":"%s","version":"%s"}\n' "$2" "$1" > "$HUB/version"; }

run() { OUT=$(sh "$HI" --dir "$CO" "$@" 2>&1); RC=$?; }
field() { printf '%s\n' "$OUT" | sed -n "s/^$1:  *//p"; }

# --- A. no hub ---------------------------------------------------------------
run
st_eq "A: no hub exits 1" 1 "$RC"; st_eq "A: verdict NOHUB" NOHUB "$(field verdict)"
if [ -f "$BIN/fleet-doctor.sh" ]; then
  DOUT=$(FLEET_LIVE_DIR="$CO" sh "$BIN/fleet-doctor.sh" 2>&1)
  lacks "A: doctor prints no hub-image row without a hub" "$DOUT" "  hub-image "
fi

# --- B. hub down -------------------------------------------------------------
run --hub "file://$WORK/nohub"
st_eq "B: exit 0" 0 "$RC"; st_eq "B: UNREACHABLE" UNREACHABLE "$(field verdict)"

# --- C. hub without /version -------------------------------------------------
run --hub "file://$HUB"
st_eq "C: UNSTAMPED" UNSTAMPED "$(field verdict)"; contains "C: names #1696" "$OUT" "predates #1696"

# --- D. stamp without a sha ----------------------------------------------------
stamp docker ""
run --hub "file://$HUB"
st_eq "D: UNSTAMPED" UNSTAMPED "$(field verdict)"; st_eq "D: image" docker "$(field image)"

# --- E. same commit -------------------------------------------------------------
stamp "prod-$C3" "$C3"
run --hub "file://$HUB/"
st_eq "E: CURRENT" CURRENT "$(field verdict)"; st_eq "E: behind 0" 0 "$(field behind)"; st_eq "E: commit" "$C3" "$(field commit)"

# --- F. image older than stable -----------------------------------------------------
stamp "prod-$C1" "$C1"
run --hub "file://$HUB"
st_eq "F: BEHIND" BEHIND "$(field verdict)"; st_eq "F: behind 2" 2 "$(field behind)"
if [ -f "$BIN/fleet-doctor.sh" ]; then
  DOUT=$(FLEET_LIVE_DIR="$CO" FLEET_HUB_URL="file://$HUB" sh "$BIN/fleet-doctor.sh" 2>&1)
  contains "F: doctor WARNs hub-image" "$DOUT" "WARN  hub-image "
  contains "F: doctor names the commit" "$DOUT" "入口镜像 commit $C1 落后 stable"
  contains "F: doctor names the count" "$DOUT" "2 个 commit"
fi

# --- G. image newer than stable -------------------------------------------------------
stamp "prod-$C4" "$C4"
run --hub "file://$HUB"
st_eq "G: AHEAD" AHEAD "$(field verdict)"; st_eq "G: ahead 1" 1 "$(field ahead)"

# --- H. no stable tag ---------------------------------------------------------------------
git -C "$SEED" push -q origin :refs/tags/stable
run --hub "file://$HUB"
st_eq "H: UNKNOWN" UNKNOWN "$(field verdict)"; st_eq "H: stable none" none "$(field stable)"
git -C "$SEED" push -q origin "$C3:refs/tags/stable"

# --- I. hub URL from the machine's one config file --------------------------------------------
printf '# [common]\nexport FLEET_HUB_URL="file://%s"\nexport CCQUOTA_HUB_URL="$FLEET_HUB_URL"\n' "$HUB" > "$FLEET_CONF_DIR/fleet.conf"
stamp "prod-$C3" "$C3"
run
st_eq "I: hub read from fleet.conf" "file://$HUB" "$(field hub)"; st_eq "I: CURRENT" CURRENT "$(field verdict)"

# --- J. the hub image's Go source vs its stable release's (issue #3142) ---------------------------
mkdir -p "$HUB/v1/fleet/release"
run --hub "file://$HUB"
st_eq "J: neither names a source → ?" '?' "$(field source)"
printf '{"artifacts":["ccquota-darwin-arm64"],"ccquota_src":"aaaa"}\n' > "$HUB/v1/fleet/release/artifacts"
run --hub "file://$HUB"
st_eq "J: no stable release source → ?" '?' "$(field source)"; contains "J: says which side" "$OUT" "for its stable release"
printf '{"sha":"x","ccquota_src":"aaaa"}\n' > "$HUB/v1/fleet/release/stable"
run --hub "file://$HUB"
st_eq "J: same source → SAME" SAME "$(field source)"; st_eq "J: CURRENT still" CURRENT "$(field verdict)"
if [ -f "$BIN/fleet-doctor.sh" ]; then
  DOUT=$(FLEET_LIVE_DIR="$CO" FLEET_HUB_URL="file://$HUB" sh "$BIN/fleet-doctor.sh" 2>&1)
  lacks "J: no 不同源 warning on SAME" "$DOUT" "不同源"
fi
printf '{"sha":"x","ccquota_src":"bbbb"}\n' > "$HUB/v1/fleet/release/stable"
run --hub "file://$HUB"
st_eq "J: another source → SPLIT" SPLIT "$(field source)"; contains "J: says the next train closes it" "$OUT" "release train"
if [ -f "$BIN/fleet-doctor.sh" ]; then
  DOUT=$(FLEET_LIVE_DIR="$CO" FLEET_HUB_URL="file://$HUB" sh "$BIN/fleet-doctor.sh" 2>&1)
  contains "J: doctor WARNs 入口镜像与 stable 不同源" "$DOUT" "入口镜像与 stable 不同源"
fi

# --- K. behind, but not in what the hub is built from --------------------------------------------
rm -f "$HUB/v1/fleet/release/artifacts" "$HUB/v1/fleet/release/stable"
git -C "$SEED" checkout -q "$C4" 2>/dev/null
echo notes > "$SEED/notes.txt"; git -C "$SEED" add -A; git -C "$SEED" commit -qm notes; C5=$(git -C "$SEED" rev-parse --short HEAD)
git -C "$SEED" push -q origin HEAD:master; git -C "$SEED" push -q -f origin "$C5:refs/tags/stable"
stamp "prod-$C4" "$C4"
run --hub "file://$HUB"
st_eq "K: behind only by notes.txt → SAMESRC" SAMESRC "$(field verdict)"; contains "K: says on purpose" "$OUT" "on purpose"
if [ -f "$BIN/fleet-doctor.sh" ]; then
  DOUT=$(FLEET_LIVE_DIR="$CO" FLEET_HUB_URL="file://$HUB" sh "$BIN/fleet-doctor.sh" 2>&1)
  lacks "K: no WARN hub-image on SAMESRC" "$DOUT" "WARN  hub-image "
  contains "K: doctor INFO says 同源" "$DOUT" "同源，列车有意不重部署"
fi
mkdir -p "$SEED/tokenledger/agent"; echo 'package agent' > "$SEED/tokenledger/agent/a.go"
git -C "$SEED" add -A; git -C "$SEED" commit -qm agent; C6=$(git -C "$SEED" rev-parse --short HEAD)
git -C "$SEED" push -q origin HEAD:master; git -C "$SEED" push -q -f origin "$C6:refs/tags/stable"
stamp "prod-$C5" "$C5"
run --hub "file://$HUB"
st_eq "K: an agent/ commit, the image's dist ships → BEHIND" BEHIND "$(field verdict)"
printf '{"artifacts":["ccquota-darwin-arm64"],"ccquota_src":"aaaa","dist_upload":true}\n' > "$HUB/v1/fleet/release/artifacts"
printf '{"sha":"x","ccquota_src":"bbbb"}\n' > "$HUB/v1/fleet/release/stable"
run --hub "file://$HUB"
st_eq "K: the hub takes the train's ccquota → source TRAIN" TRAIN "$(field source)"
st_eq "K: … and an agent/-only commit → SAMESRC" SAMESRC "$(field verdict)"
if [ -f "$BIN/fleet-doctor.sh" ]; then
  DOUT=$(FLEET_LIVE_DIR="$CO" FLEET_HUB_URL="file://$HUB" sh "$BIN/fleet-doctor.sh" 2>&1)
  lacks "K: no 不同源 on TRAIN" "$DOUT" "不同源"
  lacks "K: no WARN hub-image" "$DOUT" "WARN  hub-image "
fi

printf 'fleet-hub-image-selftest OK (%d checks)\n' "$CHECKS"
