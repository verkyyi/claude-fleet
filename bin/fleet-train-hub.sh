#!/bin/bash
# fleet-train-hub.sh <train_sha> [--dir <checkout>] [--hub <url>] [--timeout <s>] [--node-dist]
# fleet-train-hub.sh --same <live> <stable> [--dir <checkout>] [--digest hub|image]
#   — does this release train deploy the hub (入口), or is the hub already
#   TRAIN_SHA's? (issue #3142, EPIC #3139 C3)
#
# One train ships one commit: the hub image, the publish and stable all name
# TRAIN_SHA. Rebuilding and rolling the hub costs a train 10–15 minutes, so it is
# done only when the hub would differ (EPIC #3139 发起人拍板 9):
#   * the Go source the hub image is built from — the IMAGE's digest
#     (bin/fleet-src-digest.py --image: tokenledger/ less tests and docs), never
#     the node's that `fleet-stable.sh move`'s gate 8 and the hub's publish check
#     compare (shared/ + agent/ only, issue #4813: a hub-only change moves the
#     image's and not the node's), or
#   * deploy/k8s/ (the manifests the deploy applies), or
#   * site/ or docs/public/ (the website and its documentation the image carries,
#     built by bin/site-build.sh / docs-build.sh — issue #3584), the theme they
#     and the console are built from (extras/fleet-theme/ — issue #3924), or the
#     console itself (extras/web-console/, packed into the image by
#     bin/web-console-pack.sh — issue #4105; extras/web-chat/ui/ left the image
#     with #3939)
# changed between the commit the hub runs (its GET /version `commit`) and
# TRAIN_SHA. When it is skipped, gate 8 of the train's move still holds the hub's
# ccquota to TRAIN_SHA's source.
#
# --node-dist: the train brings the release's ccquota itself (BREAK-IT
# node-only-change-skips-hub — `node dist` builds it from TRAIN_SHA with
# bin/fleet-node-dist.sh, the publish uploads it). A hub that takes such an
# upload (/v1/fleet/release/artifacts `dist_upload: true`) no longer ships its
# image's dist to anyone, so the Go test above compares the hub's OWN source
# (fleet-src-digest.py --hub: hub/ + shared/ + the pre-module paths, not agent/):
# a change to agent/ alone leaves the hub where it is; hub/ or shared/ still
# deploys it first. A hub that does not say dist_upload (an older image), or no
# --node-dist: the image's digest, exactly as before (compat-1v: 下一批删).
#
# "The hub and stable come from one commit" (CLAUDE.md) is then: the hub runs
# stable's commit, or an ANCESTOR of it from which the hub's source (the digest
# below), deploy/k8s/ and site/ · docs/public/ · the theme · the console are
# unchanged — `--same <live> <stable>` is that judgement, the one rule this script
# deploys by and bin/fleet-hub-image.sh (the doctor's hub-image row: SAMESRC)
# reads. Exit 0 same · 1 not (one line why) · 2 usage. --digest hub|image picks
# the source digest (default hub).
#
# The deploy only moves forward (issue #3319, BREAK-IT train-hub-backwards): run
# 38139898013 rolled a hand-deployed prod-15d87a1 back to its older TRAIN_SHA. So
# the hub's commit decides first —
#   TRAIN_SHA itself                              skip
#   a descendant, or not an ancestor (a fork, a   skip: `hub superseded: live is X`
#     hand deploy of something else)                — green; the publish's own
#                                                   forward gate (409 /
#                                                   fleet-train-superseded.sh) still
#                                                   judges the release
#   an ancestor                                   the source / deploy/k8s test above
# A /version that cannot be read, names no commit, or names one this checkout
# cannot place even after a fetch is RED (exit 1) — never a blind deploy. A
# rollback (hub-deploy.yml dispatched by hand with an old `tag`) never passes here.
#
# RELEASE_TRAIN_HUB=off (a repo variable the workflow passes in): the train never
# deploys — hub-deploy.yml by hand is then the only road (its push trigger retired
# with #3143) — and gate 8 still checks.
#
# Prints, and appends to $GITHUB_OUTPUT when set:
#   deploy   true | false
#   live     the commit the hub runs (full sha), or empty when unknown
#   why      one line
#   dist     upload | image — whose ccquota the release carries: the train's
#            (--node-dist and the hub takes it) or the hub image's
#   node     same | changed — the NODE's source (fleet-src-digest.py, shared/ +
#            agent/: what a release's ccquota is built from) of the hub's commit
#            vs TRAIN_SHA's; empty when not asked (no deploy, or unknown). `same`
#            lets the train stage its release on the running hub while the new
#            one is built (issue #4818): that hub's ccquota already is TRAIN_SHA's
# Exit: 0 decided · 1 the hub's commit unreadable / unknown · 2 usage / TRAIN_SHA not in the checkout
set -u
BIN_DIR=$(cd "$(dirname "$0")" && pwd)
dir=. hub="" timeout=15 train="" nodedist=0 same="" kind=hub
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dir)       shift; dir="${1:-}" ;;
    --hub)       shift; hub="${1:-}" ;;
    --timeout)   shift; timeout="${1:-15}" ;;
    --node-dist) nodedist=1 ;;
    --same)      shift; same="${1:-}" ;;
    --digest)    shift; kind="${1:-}"; case "$kind" in hub|image) ;; *) printf 'fleet-train-hub: --digest hub|image\n' >&2; exit 2 ;; esac ;;
    -h|--help)   sed -n '2,64p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*)          printf 'fleet-train-hub: unknown argument %s\n' "$1" >&2; exit 2 ;;
    *)           [ -z "$train" ] || { printf 'fleet-train-hub: one sha only\n' >&2; exit 2; }; train="$1" ;;
  esac
  shift
done

# hub_differs <live> <train> <hub|image>: what of the hub's inputs changed from
# live to train — one line, rc 0; nothing ⇒ rc 1 (the same hub)
hub_differs() {
  local a b
  a=$(python3 "$BIN_DIR/fleet-src-digest.py" "--$3" "$dir" "$1" 2>/dev/null) || a="?live"
  b=$(python3 "$BIN_DIR/fleet-src-digest.py" "--$3" "$dir" "$2" 2>/dev/null) || b="?train"
  if [ "$a" != "$b" ]; then
    if [ "$3" = hub ]; then printf "the hub's own Go source (hub/ + shared/) changed\n"; else printf 'the Go source changed\n'; fi
    return 0
  fi
  if ! git -C "$dir" diff --quiet "$1" "$2" -- deploy/k8s 2>/dev/null; then printf 'deploy/k8s/ changed\n'; return 0; fi
  if ! git -C "$dir" diff --quiet "$1" "$2" -- site docs/public extras/fleet-theme extras/web-console 2>/dev/null; then
    printf 'the website, its docs or the console changed\n'; return 0
  fi
  return 1
}

if [ -n "$same" ]; then
  # --same <live> <stable>: is the hub on <live> stable's hub (see the header)?
  [ -n "$train" ] || { printf 'fleet-train-hub: --same <live> <stable>\n' >&2; exit 2; }
  l=$(git -C "$dir" rev-parse -q --verify "$same^{commit}" 2>/dev/null) || { printf 'not: %s is not a commit here\n' "$same"; exit 1; }
  t=$(git -C "$dir" rev-parse -q --verify "$train^{commit}" 2>/dev/null) || { printf 'not: %s is not a commit here\n' "$train"; exit 1; }
  [ "$l" != "$t" ] || { printf 'same: one commit\n'; exit 0; }
  git -C "$dir" merge-base --is-ancestor "$l" "$t" || { printf 'not: %.7s is not behind %.7s\n' "$l" "$t"; exit 1; }
  if why=$(hub_differs "$l" "$t" "$kind"); then printf 'not: %s since %.7s\n' "$why" "$l"; exit 1; fi
  printf "same: %.7s is behind %.7s by nothing the hub is built from (%s source, deploy/k8s, site/docs/console)\n" "$l" "$t" "$kind"
  exit 0
fi
case "$timeout" in ''|*[!0-9]*|0) timeout=15 ;; esac
[ -n "$hub" ] || hub="${FLEET_HUB_URL:-${CCQUOTA_HUB_URL:-}}"
hub="${hub%/}"
[ -n "$train" ] || { printf 'fleet-train-hub: usage: fleet-train-hub.sh <train_sha> [--dir d] [--hub url]\n' >&2; exit 2; }
train=$(git -C "$dir" rev-parse -q --verify "$train^{commit}") \
  || { printf 'fleet-train-hub: %s is not a commit in %s\n' "$train" "$dir" >&2; exit 2; }

node='' dist=image
say() {   # say <deploy> <live> <why>
  printf 'deploy=%s\nlive=%s\nwhy=%s\nnode=%s\ndist=%s\n' "$1" "$2" "$3" "$node" "$dist"
  [ -z "${GITHUB_OUTPUT:-}" ] || printf 'deploy=%s\nlive=%s\nwhy=%s\nnode=%s\ndist=%s\n' "$1" "$2" "$3" "$node" "$dist" >> "$GITHUB_OUTPUT"
  exit 0
}

[ "${RELEASE_TRAIN_HUB:-}" != off ] || say false "" "RELEASE_TRAIN_HUB=off — the train deploys no hub (hub-deploy.yml by hand: Actions → Run workflow); the move's ccquota gate still checks it"
red() { printf 'fleet-train-hub: %s — not deploying blind\n' "$*" >&2; exit 1; }
[ -n "$hub" ] || red "no hub address (--hub / FLEET_HUB_URL)"

ver=$(curl -fsS -m "$timeout" "$hub/version" 2>/dev/null) || red "cannot read $hub/version"
short=$(printf '%s' "$ver" | python3 -c 'import json,re,sys
try: d=json.load(sys.stdin)
except Exception: sys.exit(0)
for v in (d.get("commit") or "", re.sub(r"^prod-", "", d.get("version") or "")):
    if re.fullmatch(r"[0-9a-f]{7,40}", v): print(v); break' 2>/dev/null)
[ -n "$short" ] || red "$hub/version names no commit (${ver:-empty})"
ver="prod-${short:0:7}"
live=$(git -C "$dir" rev-parse -q --verify "$short^{commit}" 2>/dev/null) || {
  git -C "$dir" fetch -q --no-tags origin "+refs/heads/*:refs/remotes/origin/*" >/dev/null 2>&1 </dev/null
  live=$(git -C "$dir" rev-parse -q --verify "$short^{commit}" 2>/dev/null)
} || red "the hub runs $short, a commit this checkout cannot place"

[ "$live" != "$train" ] || say false "$live" "the hub already runs $(printf '%.7s' "$train")"
git -C "$dir" merge-base --is-ancestor "$live" "$train" \
  || say false "$live" "hub superseded: live is $(printf '%.7s' "$live"), not behind $(printf '%.7s' "$train") — the train never deploys the hub backwards; the publish's forward gate judges the release"
# whose ccquota the release carries: the train's own when it brings one and the
# hub takes it (BREAK-IT node-only-change-skips-hub), else the hub image's
if [ "$nodedist" = 1 ]; then
  up=$(curl -fsS -m "$timeout" "$hub/v1/fleet/release/artifacts" 2>/dev/null | python3 -c 'import json,sys
try: print("upload" if json.load(sys.stdin).get("dist_upload") is True else "")
except Exception: pass' 2>/dev/null)
  [ "$up" != upload ] || dist=upload
fi
kind=image; [ "$dist" != upload ] || kind=hub
# the node's source (issue #4818): a hub redeployed for a hub-only change still
# builds TRAIN_SHA's release — its ccquota — the same; unreadable ⇒ changed
node_live=$(python3 "$BIN_DIR/fleet-src-digest.py" "$dir" "$live" 2>/dev/null) || node_live="?live"
node_train=$(python3 "$BIN_DIR/fleet-src-digest.py" "$dir" "$train" 2>/dev/null) || node_train="?train"
node=changed; [ "$node_live" != "$node_train" ] || node=same
if why=$(hub_differs "$live" "$train" "$kind"); then
  say true "$live" "$why since the hub's $ver — deploying $(printf '%.7s' "$train")"
fi
if [ "$kind" = hub ]; then
  say false "$live" "the hub's $ver already is $(printf '%.7s' "$train")'s hub source (hub/ + shared/), deploy/k8s/, site/, docs/public/ and the console — no new image; the release carries the train's own ccquota"
fi
say false "$live" "the hub's $ver already is $(printf '%.7s' "$train")'s Go source, deploy/k8s/, site/, docs/public/ and the console — no new image"
