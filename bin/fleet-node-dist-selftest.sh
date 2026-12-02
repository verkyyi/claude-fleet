#!/bin/bash
# fleet-node-dist-selftest.sh — bin/fleet-node-dist.sh, the release train's own
# build of a release's ccquota-<os>-<arch> (BREAK-IT node-only-change-skips-hub).
# A fake `go` on PATH stands in for the toolchain (no Go needed): it writes an
# "-o" file holding its GOOS/GOARCH, CGO/GOWORK, the -ldflags it was handed and
# the bytes of the main.go it was built from. Every shim spawn is counted and
# capped (FAKE_GO_CAP, 12 per run) and every run is time-bounded.
#
#   A. the four targets, built from <sha>'s tree (never the working files):
#      each stamped -X main.Version=prod-<sha7> -X main.SrcDigest=<node source
#      digest> (bin/fleet-src-digest.py's), CGO_ENABLED=0 GOWORK=off; SHA256SUMS
#      names each by its sha256, `src` holds the digest
#   B. one target that does not build: exit 1 naming it, nothing written
#   C. a binary without the stamp: exit 1, nothing written
#   D. a commit with no node source / an unknown commit / a bad target: exit 2
#   E. no go on PATH: exit 1
# Exit 0 = pass.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
ND="$BIN/fleet-node-dist.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/node-dist-selftest.XXXXXX")" || exit 2
trap 'rm -rf "$WORK"' EXIT
N=0 BAD=0
ok() { N=$((N + 1)); }
bad() { N=$((N + 1)); BAD=$((BAD + 1)); printf 'FAIL: %s\n' "$1" >&2; }
eq() { [ "$2" = "$3" ] && ok || bad "$1 — wanted «$2», got «$3»"; }
has() { case "$2" in *"$3"*) ok ;; *) bad "$1 — wanted «$3» in: $2" ;; esac; }
bounded() { if command -v timeout >/dev/null 2>&1; then timeout 60 "$@"; else "$@"; fi; }

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
R="$WORK/repo"; git init -q -b master "$R"
mkdir -p "$R/tokenledger/agent/cmd/ccquota" "$R/tokenledger/shared" "$R/docs"
printf 'module x/agent\n' > "$R/tokenledger/agent/go.mod"; printf 'module x/shared\n' > "$R/tokenledger/shared/go.mod"
printf 'package main // committed\n' > "$R/tokenledger/agent/cmd/ccquota/main.go"
git -C "$R" add -A && git -C "$R" commit -qm node
S=$(git -C "$R" rev-parse HEAD)
printf '# no go\n' > "$R/docs/x.md"; git -C "$R" add -A && git -C "$R" commit -qm docs
printf 'package main // DIRTY WORKTREE\n' > "$R/tokenledger/agent/cmd/ccquota/main.go"   # never what is built
# a commit with no Go at all (a lone README), made without touching the worktree
NOGO=$(git -C "$R" commit-tree "$(printf '100644 blob %s\tREADME\n' "$(echo r | git -C "$R" hash-object -w --stdin)" | git -C "$R" mktree)" -m nogo)
SRC=$(python3 "$BIN/fleet-src-digest.py" "$R" "$S")

# the fake go: capped spawns, one output file per build
mkdir -p "$WORK/shim"
cat > "$WORK/shim/go" <<'SH'
#!/bin/sh
printf 'x\n' >> "$FAKE_GO_LOG"
[ "$(wc -l < "$FAKE_GO_LOG")" -le "${FAKE_GO_CAP:-12}" ] || { echo "fake go: spawn cap reached" >&2; exit 99; }
[ "$1" = build ] || { echo "fake go: only build" >&2; exit 2; }
shift; out="" ld=""
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift; out="$1" ;; -ldflags) shift; ld="$1" ;; esac; shift
done
[ "$GOOS-$GOARCH" != "${FAKE_GO_FAIL:-}" ] || { echo "fake go: cannot build for $GOOS/$GOARCH" >&2; exit 1; }
[ -z "${FAKE_GO_NOSTAMP:-}" ] || ld="-s -w"
mkdir -p "$(dirname "$out")"
{ printf 'FAKE %s/%s cgo=%s gowork=%s\nldflags=%s\n' "$GOOS" "$GOARCH" "$CGO_ENABLED" "$GOWORK" "$ld"; cat cmd/ccquota/main.go; } > "$out"
SH
chmod +x "$WORK/shim/go"
run() { : > "$WORK/go.log"; OUT=$(PATH="$WORK/shim:$PATH" FAKE_GO_LOG="$WORK/go.log" bounded bash "$ND" "$@" 2>&1); RC=$?; }

# --- A ---------------------------------------------------------------------------------------
run "$S" --dir "$R" --out "$WORK/out"
eq "A: exit 0" 0 "$RC"; has "A: says the version" "$OUT" "prod-${S:0:7}"
eq "A: four go builds" 4 "$(wc -l < "$WORK/go.log" | tr -d ' ')"
for t in darwin-arm64 darwin-amd64 linux-amd64 linux-arm64; do
  f="$WORK/out/ccquota-$t"
  [ -x "$f" ] && ok || bad "A: no executable ccquota-$t"
  has "A: $t built for its platform" "$(cat "$f" 2>/dev/null)" "FAKE ${t%-*}/${t#*-} cgo=0 gowork=off"
  has "A: $t stamped with the node source" "$(cat "$f" 2>/dev/null)" "-X main.SrcDigest=$SRC"
  has "A: $t stamped with the version" "$(cat "$f" 2>/dev/null)" "-X main.Version=prod-${S:0:7}"
  has "A: $t built from the commit's tree" "$(cat "$f" 2>/dev/null)" "// committed"
  case "$(cat "$f" 2>/dev/null)" in *DIRTY*) bad "A: $t built from the working files" ;; *) ok ;; esac
  eq "A: SHA256SUMS names $t" "$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$f")  ccquota-$t" \
    "$(grep "  ccquota-$t\$" "$WORK/out/SHA256SUMS")"
done
eq "A: src is the node source digest" "$SRC" "$(cat "$WORK/out/src")"

# --- B ---------------------------------------------------------------------------------------
FAKE_GO_FAIL=linux-arm64 run "$S" --dir "$R" --out "$WORK/outB"
eq "B: exit 1" 1 "$RC"; has "B: names the target" "$OUT" "ccquota-linux-arm64 did not build"
eq "B: nothing written" "" "$(ls "$WORK/outB" 2>/dev/null)"

# --- C ---------------------------------------------------------------------------------------
FAKE_GO_NOSTAMP=1 run "$S" --dir "$R" --out "$WORK/outC"
eq "C: exit 1" 1 "$RC"; has "C: says no stamp" "$OUT" "carries no stamp"
eq "C: nothing written" "" "$(ls "$WORK/outC" 2>/dev/null)"

# --- D ---------------------------------------------------------------------------------------
run "$NOGO" --dir "$R" --out "$WORK/outD"; eq "D: no node source → exit 2" 2 "$RC"; has "D: says so" "$OUT" "no node source"
run deadbeef --dir "$R" --out "$WORK/outD"; eq "D: unknown commit → exit 2" 2 "$RC"
run "$S" --dir "$R" --out "$WORK/outD" --targets "windows/amd64"; eq "D: bad target → exit 2" 2 "$RC"
run "$S" --dir "$R"; eq "D: no --out → exit 2" 2 "$RC"

# --- E ---------------------------------------------------------------------------------------
: > "$WORK/go.log"
OUT=$(PATH="/usr/bin:/bin" bounded bash "$ND" "$S" --dir "$R" --out "$WORK/outE" 2>&1); RC=$?
if command -v go >/dev/null 2>&1 && [ "$(PATH=/usr/bin:/bin command -v go)" != "" ]; then ok
else eq "E: no go → exit 1" 1 "$RC"; has "E: says so" "$OUT" "no go on PATH"; fi

printf 'fleet-node-dist-selftest: %d checks, %d failed\n' "$N" "$BAD"
[ "$BAD" -eq 0 ]
