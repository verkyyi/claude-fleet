#!/bin/bash
# fleet-node-image-key.sh <git dir> <rev> — what the managed node image of <rev>
# is made of, as one digest (issue #4818): when it equals the image key of the
# commit stable's `node image` was built for, the release train re-tags that
# image for the new release instead of building another one (2+ minutes after
# the release, on the critical path of a pod following stable).
#
# The image's runtime is NOT only a seed for a person's pod (task APVZ): a pod is
# image-owned (FLEET_NODE_UPDATE_OWNER=image, #4791) — no updater moves its
# `current`, image-stage.py seeds it from the image at every start — so a reused
# image left every pod on the release the image was BUILT for (AWS 2026-10-31:
# pods rolled to «TRAIN_SHA's image» still ran 8b70d96, without the release's
# fixes, and the hub's roll asked again forever). The key therefore ends with the
# release's whole tree: an image is reused only for the very same tree (a re-run
# train), any change rebuilds. The parts below stay in the key for the drill's
# sake (what must change it is still named):
#   * extras/managed-node/          the recipe: Dockerfile, image-stage.py (the
#                                   boot), devnet/, the build scripts
#   * conf/release-keys/            the root the seed and every update verify by
#   * release.json                  the pinned ccquota / Claude Code / Codex / tmux
#   * the node source               bin/fleet-src-digest.py <dir> <rev>: what the
#                                   seed's ccquota is built from (shared/ + agent/)
#   * the node's root-run programs  bin/fleet-node-*.{py,sh}, bin/fleet_node_*.py,
#                                   bin/fleet-credsep.py, bin/fleet-release-verify.py,
#                                   bin/fleet_ed25519.py — the boot, the updater
#                                   and what they call (selftests left out)
# Anything else in the release (the rest of bin/, conf/, docs) the updater
# replaces on the pod's first tick.
#
# sha256 over "<path> <git blob id>\n" per file, sorted, then "node-src <digest>".
# Prints the hex key. Exit 0 · 2 usage / git cannot read <rev>.
#
# FLEET_NODE_IMAGE_KEY_MODE=pod (the repo variable NODE_IMAGE_KEY, once every
# person's pod runs its updater sidecar — render.py --runtime-owner sidecar):
# the key is ONLY what such a pod takes from its image, the files <rev>'s own
# conf/pod-image-inputs.list names — its runtime moves in place, so a release
# that changed nothing there re-tags stable's image (seconds) and no pod rolls.
# sha256 over "<path> <git blob id>\n" of those files, sorted, prefixed "pod". A
# `-<path> <ERE>` line keys <path> by the blob id of its text without the lines
# matching <ERE> (the MCP pins: a bump alone re-tags, rolls no pod).
set -uo pipefail
BIN=$(cd "$(dirname "$0")" && pwd)
[ "$#" = 2 ] || { echo 'usage: fleet-node-image-key.sh <git dir> <rev>' >&2; exit 2; }
dir=$1 rev=$2
git -C "$dir" rev-parse -q --verify "$rev^{commit}" >/dev/null 2>&1 \
  || { echo "fleet-node-image-key: $rev is not a commit in $dir" >&2; exit 2; }
if [ "${FLEET_NODE_IMAGE_KEY_MODE:-}" = pod ]; then
  list=$(git -C "$dir" show "$rev:conf/pod-image-inputs.list" 2>/dev/null) \
    || { echo "fleet-node-image-key: $rev has no conf/pod-image-inputs.list" >&2; exit 2; }
  files=$(git -C "$dir" ls-tree -r --full-tree "$rev" 2>/dev/null) || { echo "fleet-node-image-key: cannot list $rev" >&2; exit 2; }
  rows=$(printf '%s\n' "$files" | POD_LIST="$list" awk -F'\t' '
      BEGIN { n = split(ENVIRON["POD_LIST"], L, "\n"); for (i = 1; i <= n; i++) { l = L[i]; gsub(/^[ \t]+|[ \t]+$/, "", l)
              if (l != "" && l !~ /^[#-]/) P[++np] = l } }
      { split($1, m, " "); p = $2 }
      m[2] != "blob" || p ~ /selftest/ { next }
      { for (i = 1; i <= np; i++) if ((P[i] ~ /\/$/ && index(p, P[i]) == 1) || p == P[i]) { print p " " m[3]; next } }' \
      | LC_ALL=C sort) || { echo "fleet-node-image-key: cannot key $rev" >&2; exit 2; }
  # a `-<path> <ERE>` line: <path>'s id is that of its text without the lines <ERE> names
  while IFS= read -r l; do
    l=${l#-} fp=${l%% *} re=${l#* }
    [ -n "$fp" ] && [ "$re" != "$l" ] && [ -n "$re" ] || continue
    case $'\n'"$rows" in (*$'\n'"$fp "*) ;; (*) continue ;; esac
    txt=$(git -C "$dir" cat-file blob "$rev:$fp") || { echo "fleet-node-image-key: cannot read $fp at $rev" >&2; exit 2; }
    id=$(printf '%s\n' "$txt" | { grep -Ev -- "$re" || true; } | git -C "$dir" hash-object --stdin) \
      || { echo "fleet-node-image-key: cannot hash $fp at $rev" >&2; exit 2; }
    rows=$(printf '%s\n' "$rows" | FP="$fp" ID="$id" awk '$1 == ENVIRON["FP"] { $2 = ENVIRON["ID"] } 1')
  done < <(printf '%s\n' "$list" | sed -n 's/^[[:space:]]*\(-.*[^[:space:]]\)[[:space:]]*$/\1/p')
  { echo pod; printf '%s\n' "$rows"; } \
    | { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; } | cut -d' ' -f1
  exit 0
fi
files=$(git -C "$dir" ls-tree -r --full-tree "$rev" -- extras/managed-node conf/release-keys release.json bin 2>/dev/null) \
  || { echo "fleet-node-image-key: cannot list $rev" >&2; exit 2; }
src=$(python3 "$BIN/fleet-src-digest.py" "$dir" "$rev") \
  || { echo "fleet-node-image-key: no node source digest for $rev" >&2; exit 2; }
{
  printf '%s\n' "$files" | awk -F'\t' '
    { split($1, m, " "); p = $2 }
    m[2] != "blob" { next }
    p ~ /selftest/ { next }
    p ~ /^extras\/managed-node\// || p ~ /^conf\/release-keys\// || p == "release.json" ||
    p ~ /^bin\/fleet-node-[^\/]*\.(py|sh)$/ || p ~ /^bin\/fleet_node_[^\/]*\.py$/ ||
    p == "bin/fleet-credsep.py" || p == "bin/fleet-release-verify.py" || p == "bin/fleet_ed25519.py" {
      print p " " m[3]
    }' | LC_ALL=C sort
  printf 'node-src %s\n' "$src"
  printf 'tree %s\n' "$(git -C "$dir" rev-parse "$rev^{tree}")"
} | { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; } | cut -d' ' -f1
