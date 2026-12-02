#!/bin/bash
# fleet-node-dist.sh <sha> --out <dir> [--dir <checkout>] [--targets "<os>/<arch> …"]
#   — the release's ccquota-<os>-<arch>, built by the release train from <sha>'s
#   node source (BREAK-IT node-only-change-skips-hub, release-ccquota-from-train).
#
# A release used to carry the hub IMAGE's dist (tokenledger/Dockerfile), so a
# change to the node's Go alone needed a hub rebuild + redeploy before stable
# could move. The train now builds the same binaries itself, beside the tests,
# and the publish uploads them (fleet-release-publish.sh --dist); the hub takes
# them only when each carries <sha>'s node source digest.
#
# Built exactly as the Dockerfile builds its dist, from <sha>'s own tree (git
# archive — never the checkout's working files): GOWORK=off CGO_ENABLED=0, the
# node's module (tokenledger/agent/cmd/ccquota), -ldflags "-s -w
# -X main.Version=prod-<sha7> -X main.SrcDigest=<node source digest>" — the
# digest is bin/fleet-src-digest.py's (shared/ + agent/, the value
# shared/cmd/ccquota-srcdigest prints; fleet-src-digest-selftest.sh holds the
# two to one vector). The targets build at once (one go build each).
#
# Writes into <dir>: ccquota-<os>-<arch> per target, SHA256SUMS (`<sha256>  <name>`)
# and src (the digest). Each binary is checked to carry the digest before it is
# left there. Prints one line per binary and the time it took.
#
# Exit 0 built · 1 a build failed (what go said) · 2 usage / <sha> unreadable /
# no node source in <sha>
set -uo pipefail

BIN_DIR=$(cd "$(dirname "$0")" && pwd)
sha="" out="" dir="" targets="darwin/arm64 darwin/amd64 linux/amd64 linux/arm64"
die() { printf 'fleet-node-dist: %s\n' "$*" >&2; exit 2; }
while [ "$#" -gt 0 ]; do
  case "$1" in
    --out)     shift; out="${1:-}" ;;
    --dir)     shift; dir="${1:-}" ;;
    --targets) shift; targets="${1:-}" ;;
    -h|--help) sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*)        die "unknown option $1" ;;
    *)         [ -z "$sha" ] || die "one sha only"; sha="$1" ;;
  esac
  shift
done
[ -n "$out" ] || die "--out <dir> is required"
[ -n "$dir" ] || dir="$(cd "$BIN_DIR/.." && pwd)"
[ -n "$targets" ] || die "--targets names no target"
sha=$(git -C "$dir" rev-parse -q --verify "${sha:-HEAD}^{commit}") || die "unknown commit ${sha:-HEAD} in $dir"
src=$(python3 "$BIN_DIR/fleet-src-digest.py" "$dir" "$sha") || die "cannot read ${sha:0:7}'s source"
[ -n "$src" ] || die "${sha:0:7} has no node source (tokenledger/shared + agent) — no ccquota to build"
command -v go >/dev/null 2>&1 || { printf 'fleet-node-dist: no go on PATH\n' >&2; exit 1; }

work=$(mktemp -d "${TMPDIR:-/tmp}/fleet-node-dist.XXXXXX") || die "mktemp failed"
trap 'rm -rf "$work"' EXIT
git -C "$dir" archive --format=tar "$sha" tokenledger | tar -x -C "$work" || die "git archive of ${sha:0:7} failed"
[ -d "$work/tokenledger/agent/cmd/ccquota" ] || die "${sha:0:7} has no tokenledger/agent/cmd/ccquota"
mkdir -p "$out" || die "cannot create $out"
ver="prod-${sha:0:7}"
t0=$(date +%s)

# one go build per target, all at once; each writes its own log
for t in $targets; do
  case "$t" in
    darwin/amd64|darwin/arm64|linux/amd64|linux/arm64) ;;
    *) die "target $t is not darwin|linux / amd64|arm64" ;;
  esac
  ( cd "$work/tokenledger/agent" &&
    GOWORK=off CGO_ENABLED=0 GOOS=${t%/*} GOARCH=${t#*/} \
      go build -ldflags "-s -w -X main.Version=$ver -X main.SrcDigest=$src" \
      -o "$work/out/ccquota-${t%/*}-${t#*/}" ./cmd/ccquota ) > "$work/${t%/*}-${t#*/}.log" 2>&1 &
done
fail=0
wait
for t in $targets; do
  n="ccquota-${t%/*}-${t#*/}"
  if [ ! -s "$work/out/$n" ]; then
    printf 'fleet-node-dist: %s did not build:\n' "$n" >&2; sed 's/^/  /' "$work/${t%/*}-${t#*/}.log" >&2; fail=1; continue
  fi
  LC_ALL=C grep -qaF "$src" "$work/out/$n" ||
    { printf 'fleet-node-dist: %s carries no stamp of %s — not the binary the hub takes\n' "$n" "${src:0:12}" >&2; fail=1; }
done
[ "$fail" = 0 ] || exit 1

: > "$work/out/SHA256SUMS"
for t in $targets; do
  n="ccquota-${t%/*}-${t#*/}"
  s=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$work/out/$n")
  printf '%s  %s\n' "$s" "$n" >> "$work/out/SHA256SUMS"
  cp "$work/out/$n" "$out/$n" && chmod 755 "$out/$n" || die "cannot write $out/$n"
  printf 'built %s  %s bytes  sha256 %.12s\n' "$n" "$(wc -c < "$out/$n" | tr -d ' ')" "$s"
done
cp "$work/out/SHA256SUMS" "$out/SHA256SUMS" && printf '%s\n' "$src" > "$out/src" || die "cannot write $out"
printf 'node dist %s: %s, src %.12s, %ss\n' "${sha:0:7}" "$ver" "$src" "$(( $(date +%s) - t0 ))"
