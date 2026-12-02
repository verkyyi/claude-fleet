#!/bin/sh
# fleet-stable.sh show | move [<sha>] [--dry-run] [--precheck] [--allow-no-checks] [--force]
#                 [--dir <checkout>] [--remote <name>] [--branch <trunk>]
#                 [--repo <owner/name>] [--timeout <s>]
#                 [--ignore-check <name>]... [--train <run id>] [--dist <dir>]
#   — the "stable" mark every install follows (issue #1118, EPIC #1117 C1).
#
# Merging to master used to be the same event as "this reaches all my machines"
# — or nothing did. There was no place that said "this version, I vouch for it".
# `refs/tags/stable` on the public repo is that place: the operator moves it with
# ONE command, and every login/machine follows the tag (C3, #1120), never master.
#
#   show   where `stable` points and how many commits it trails origin/<trunk>.
#          A missing tag is said out loud (`stable: none`), never read as 0.
#   move   move `stable` to <sha> (default: origin/<trunk>). Refuses unless ALL of:
#            1. the target is a commit on origin/<trunk> (no PR branch, no
#               local-only commit — every install fast-forwards along trunk);
#            2. FORWARD ONLY — the old stable is an ancestor of the target
#               (moving back, or sideways, is refused; the same target is a no-op);
#            3. the target's CI is all green: every check run on it (gh api
#               repos/<repo>/commits/<sha>/check-runs) is completed with
#               success / neutral / skipped. Pending = not green. ZERO check runs
#               is refused too — push CI is path-filtered, so a docs-only commit
#               has none; `--allow-no-checks` accepts that deliberately. The
#               `macOS shard *` runs (and the train's / the nightly's
#               `macOS / shard *`) are not counted here: gate 5 owns them, and
#               neither is a run `--ignore-check <name>` names exactly (the
#               flag repeats) — the caller's own job, when the caller is CI: it
#               runs on the commit it moves to and is never finished yet. Nor
#               are the release workflows' OWN runs on the target (issue #3143,
#               EPIC #3139 C4): a failed publish, a failed move, a train or a
#               hub-deploy on that commit is derived from releasing it, not
#               evidence about its code — counting it is how one red publish
#               used to block every move after it, one --ignore-check name at a
#               time. Which workflows: FLEET_STABLE_DERIVED_RE, an ERE on the
#               workflow's file name (default
#               `^(release-train(-next)?|stable-[a-z0-9-]+|hub-deploy)\.yml$`; empty =
#               count every run), matched through the run's check suite
#               (gh api …/actions/runs?head_sha=<sha>); each run passed over is
#               named on stderr;
#            4. an old session of the current stable keeps working on the target
#               (issue #2075, EPIC #2074 C2): bin/fleet-oldcfg-replay.py replays
#               stable's hook table, the mod's tool list and the MCP servers
#               against the target's tree in a sandbox — a script gone, a hook
#               erroring or hanging, a tool with no handler REFUSES (reason
#               `oldcfg:`), and so does a replay that cannot run (no evidence is
#               not green). --force moves anyway and appends one line to
#               logs/stable-move.log (FLEET_STABLE_LOG): the operator's call, on
#               the record (EPIC #2074 决定 2);
#            5. (retired) the BSD half no longer holds a release (issues #4663,
#               #4671): one release line — every Mac follows stable and verifies
#               its own install (fleet-node-update.py's machine doctor after the
#               switch, rolled back to .prev on a new FAIL); the nightly full
#               macOS suite files what it finds (fleet-macos-watch.sh). The
#               `macOS …` jobs on a commit are still no verdict here.
#            6. a tree that ships the machine updater (bin/fleet-node-update.py,
#               issue #2334) carries a release.json its one validator accepts
#               (`fleet-node-update.py check-release`): what every managed machine
#               installs from this release. Missing / invalid REFUSES (reason
#               `release:`); --force moves anyway and logs, like gates 4 and 5. A
#               tree without the updater has nothing to declare and passes.
#            7. every artifact that release.json pins (`fleet-node-update.py
#               pinned-artifacts`, for the platforms the hub names) is one the
#               hub's GET /v1/fleet/release/artifacts lists — the files a release
#               built from the target would carry (issue #2631: release.json
#               pinned claude 2.1.295, nobody put it in the hub's
#               CCQUOTA_FLEET_RELEASE_ARTIFACTS, and every managed machine sat in
#               backoff on the old version). A missing one REFUSES (reason
#               `artifacts:`, naming it) — unless the hub fetches it itself
#               (Claude Code from npm; /artifacts?want= names it `fetchable`);
#               a hub that cannot be read refuses too;
#               --force moves anyway and logs. No hub address here
#               (CCQUOTA_HUB_URL / FLEET_HUB_URL / fleet.conf / hub.json), or a
#               hub with no such list (releases off, an older hub): said, passes.
#            8. the hub's ccquota binaries are the target's (issue #2930): the
#               ccquota_src its /v1/fleet/release/artifacts names — the Go source
#               its image was built from — equals the target's node source
#               digest (bin/fleet-src-digest.py: shared/ + agent/, issue #4813;
#               the whole tokenledger/ — `--image`, what an image from before the
#               split stamped — is accepted for one version). A release takes the hub image's
#               ccquota, so before this a new runtime went out with an old one
#               (003e89bb with prod-343c92b, #2928). Different REFUSES (reason
#               `ccquota:` — redeploy the hub image first); --force moves and
#               logs. A hub that names no ccquota_src (older than #2930, or releases
#               off) falls back to #2927's check: its /version `prod-<sha>` must
#               already carry every tokenledger/ commit the target has (tests and
#               *.md aside), else REFUSED `ccquota:` listing them. No hub
#               address, or a target with no Go source / no updater: said, passes.
#               FIRST, though (BREAK-IT release-ccquota-from-train): the target's
#               OWN release on the hub (/v1/fleet/release/<sha>, there once its
#               publish landed — the train publishes before it moves) decides:
#               its signed ccquota_src must be the target's node source, and with
#               --dist <dir> (the train's own build, bin/fleet-node-dist.sh) its
#               every ccquota-* must be exactly those bytes; else REFUSED
#               `ccquota:`. Not published yet and the hub takes the train's build
#               (/artifacts dist_upload: the publish holds it, 422 `ccquota:`):
#               said, passes — the image's dist is no longer what ships.
#            9. retired (issue #4904): the China real-user path probe left with
#               its watcher; a `cn path` status on a commit gates nothing.
#          There is ONE release line (issue #4671): refs/tags/stable-macos and
#          its `--ref stable-macos` / `--seed` / `--with-stable` moves are gone.
#
#          Then pushes <sha>:refs/tags/stable with --force-with-lease pinned to
#          the value it read, so two concurrent moves cannot both win — the
#          loser's push is rejected and nothing is overwritten.
#          --dry-run runs every check and prints the push, without pushing.
#          --precheck (issue #3141, the release train's gate step) runs only the
#          gates a train cannot get from its own jobs — 1 on trunk, 2 forward only,
#          4 oldcfg, 6 release.json, 7 artifacts — and never pushes, dispatches or
#          waits: the train's own Linux jobs are its CI, and the hub it
#          deploys (C3) is its ccquota. 0 = every one passed (or nothing to move).
#          --train <run id> (issue #3142, the release train's own move): gate 3
#          reads THAT workflow run's jobs (gh api …/actions/runs/<id>/jobs),
#          never the commit's check runs — the train boarded TRAIN_SHA, but its
#          check runs belong to the commit that queued it, and a derived run's red
#          (an old publish, another move) is not this train's. Every job but the
#          ones --ignore-check names must be completed green, at least one (its
#          `macOS …` jobs are no verdict). Every other gate (1, 2, 4, 6, 7, 8)
#          runs as on any move.
#          After the push, outside CI, dispatches stable-publish.yml for the
#          target (issue #2772): the hub takes stable only from that publish.
#
# The tag is lightweight. The source of truth is the REMOTE ref (read with
# `git ls-remote`, https, no credentials); no local `stable` tag is written, so
# the checkout this runs in is never changed beyond a remote-tracking fetch.
#
# `show` prints line-anchored `key: value` lines (fleet-doctor parses them):
#   stable:  <sha>|none      subject: <first line>     trunk: origin/<b> <sha>
#   behind:  <n>|?           verdict: CURRENT|BEHIND|NONE|OFFTRUNK|UNKNOWN
#
# Exit codes:
#   show  0 tag read (CURRENT/BEHIND/OFFTRUNK) · 1 NONE · 2 UNKNOWN / usage
#   move  0 moved (or already there, or dry-run passed) · 2 usage / read error
#         3 refused (not on trunk / backward / CI not green / oldcfg red /
#           release.json missing or invalid / a pinned artifact not on the hub /
#           the hub's ccquota not the target's or behind it) · 4 push failed
#           (lease lost to a concurrent move, no push rights, or — said as
#           such — no workflows permission for a range that changes
#           .github/workflows, issue #3912)
set -u

BIN_DIR=$(cd "$(dirname "$0")" && pwd)
dir="$(cd "$BIN_DIR/.." && pwd)"
remote=origin branch=master repo="" timeout=15 dry=0 precheck=0 allow_nochecks=0 force=0 ignore_check="" train_run="" ndist=""
cmd="" target=""
TAG=stable
US=$(printf '\037')   # joins the --ignore-check names (a name may hold spaces)
DERIVED_RE=${FLEET_STABLE_DERIVED_RE-'^(release-train(-next)?|stable-[a-z0-9-]+|hub-deploy)\.yml$'}

die() { printf 'fleet-stable: %s\n' "$*" >&2; exit 2; }
refuse() { printf 'fleet-stable: REFUSED — %s\n' "$*" >&2; exit 3; }

[ "$#" -gt 0 ] || { sed -n '2,89p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
while [ "$#" -gt 0 ]; do
  case "$1" in
    show|move)         [ -z "$cmd" ] || die "one subcommand only"; cmd="$1" ;;
    --dry-run|-n)      dry=1 ;;
    --precheck)        precheck=1 ;;
    --allow-no-checks) allow_nochecks=1 ;;
    --force)           force=1 ;;
    --dir)             shift; dir="${1:-}" ;;
    --remote)          shift; remote="${1:-}" ;;
    --branch)          shift; branch="${1:-}" ;;
    --repo)            shift; repo="${1:-}" ;;
    --timeout)         shift; timeout="${1:-15}" ;;
    --ignore-check)    shift; ignore_check="$ignore_check${1:-}$US" ;;   # repeats
    --train)           shift; train_run="${1:-}"
                       case "$train_run" in ''|*[!0-9]*) die "--train takes a workflow run id" ;; esac ;;
    --dist)            shift; ndist="${1:-}"; [ -d "$ndist" ] || die "--dist takes the train's ccquota directory" ;;
    -h|--help)         sed -n '2,89p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*)                die "unknown flag $1" ;;
    *)                 [ "$cmd" = move ] && [ -z "$target" ] || die "unexpected argument $1"
                       target="$1" ;;
  esac
  shift
done
[ -n "$cmd" ] || die "usage: fleet-stable.sh show | move [<sha>] [--dry-run] [--force]"
case "$timeout" in ''|*[!0-9]*|0) timeout=15 ;; esac
git -C "$dir" rev-parse --git-dir >/dev/null 2>&1 || die "$dir is not a git checkout (--dir)"

# git's own stall abort bounds every network call — macOS has no timeout(1).
g() { git -C "$dir" -c http.lowSpeedLimit=1000 -c "http.lowSpeedTime=$timeout" "$@"; }

# The remote tag's commit. Prints the sha, or nothing when the tag is absent;
# returns 2 when the remote could not be read (which is NOT "absent").
remote_stable() {   # [<tag>] — default $TAG
  _t=${1:-$TAG}
  _ls=$(g ls-remote "$remote" "refs/tags/$_t" "refs/tags/$_t^{}" 2>/dev/null) || return 2
  # An annotated tag lists its peeled commit as ^{}; prefer that line.
  _peeled=$(printf '%s\n' "$_ls" | awk '$2 ~ /\^\{\}$/ {print $1; exit}')
  [ -n "$_peeled" ] && { printf '%s\n' "$_peeled"; return 0; }
  printf '%s\n' "$_ls" | awk 'NF {print $1; exit}'
}

fetch_trunk() {
  g fetch --no-tags -q "$remote" "+refs/heads/$branch:refs/remotes/$remote/$branch" 2>/dev/null
}

# Make sure <sha> exists locally (a tag may point at a commit this clone lacks).
have_commit() {
  git -C "$dir" cat-file -e "$1^{commit}" 2>/dev/null && return 0
  g fetch --no-tags -q "$remote" "$1" 2>/dev/null
  git -C "$dir" cat-file -e "$1^{commit}" 2>/dev/null
}

short() { git -C "$dir" rev-parse --short "$1" 2>/dev/null || printf '%.7s' "$1"; }
subject() { git -C "$dir" log -1 --format=%s "$1" 2>/dev/null; }

do_show() {
  old=$(remote_stable); rc=$?
  if [ "$rc" -ne 0 ]; then
    printf 'stable:  ?\nverdict: UNKNOWN\nnote:    could not read refs/tags/%s from %s\n' "$TAG" "$remote"
    exit 2
  fi
  if fetch_trunk; then tip=$(git -C "$dir" rev-parse -q --verify "refs/remotes/$remote/$branch^{commit}"); else tip=""; fi
  if [ -z "$old" ]; then
    printf 'stable:  none\ntrunk:   %s/%s %s\nverdict: NONE\nnote:    no refs/tags/%s on %s yet — nothing to follow; set it with: fleet-stable.sh move <sha>\n' \
      "$remote" "$branch" "$(short "${tip:-?}")" "$TAG" "$remote"
    exit 1
  fi
  printf 'stable:  %s\n' "$(short "$old")"
  if [ -z "$tip" ] || ! have_commit "$old"; then
    printf 'behind:  ?\nverdict: UNKNOWN\nnote:    could not fetch %s/%s or the stable commit — behind count unknown, NOT 0\n' "$remote" "$branch"
    exit 2
  fi
  printf 'subject: %s\ntrunk:   %s/%s %s\n' "$(subject "$old")" "$remote" "$branch" "$(short "$tip")"
  behind=$(git -C "$dir" rev-list --count "$old..$tip")
  printf 'behind:  %s\n' "$behind"
  if ! git -C "$dir" merge-base --is-ancestor "$old" "$tip"; then
    printf 'verdict: OFFTRUNK\nnote:    stable is not on %s/%s — the next move must come from trunk and descend from it\n' "$remote" "$branch"
  elif [ "$behind" -eq 0 ]; then
    printf 'verdict: CURRENT\n'
  else
    printf 'verdict: BEHIND\n'
  fi
  exit 0
}

# owner/name from the remote URL, unless --repo said so.
repo_slug() {
  [ -n "$repo" ] && { printf '%s\n' "$repo"; return; }
  git -C "$dir" remote get-url "$remote" 2>/dev/null |
    sed -n 's#^.*github\.com[:/]\([^/]*/[^/]*\)$#\1#p' | sed 's#\.git$##'
}

# The check suites of <sha>'s release workflows' own runs (FLEET_STABLE_DERIVED_RE
# on the workflow's file name), one id a line; nothing when none, or unread.
derived_suites() {
  [ -n "$DERIVED_RE" ] || return 0
  gh api --paginate "repos/$1/actions/runs?head_sha=$2&per_page=100" \
    --jq '.workflow_runs[] | "\(.check_suite_id) \(.path)"' 2>/dev/null |
    awk -v re="$DERIVED_RE" '$1 ~ /^[0-9]+$/ { p = $2; sub(/.*\//, "", p); sub(/@.*/, "", p); if (p ~ re) print $1 }'
}

# Every check run on <sha> but the release workflows' own (issue #3143), one
# "status conclusion name" line each; each one passed over is said on stderr.
check_runs() {
  _ds=$(derived_suites "$1" "$2")
  if [ -z "$_ds" ]; then
    gh api --paginate "repos/$1/commits/$2/check-runs?per_page=100" \
      --jq '.check_runs[] | "\(.status) \(.conclusion) \(.name)"'
    return
  fi
  _ids=",$(printf '%s\n' "$_ds" | paste -sd, -),"
  _cr=$(gh api --paginate "repos/$1/commits/$2/check-runs?per_page=100" \
    --jq '.check_runs[] | "\(.check_suite.id) \(.status) \(.conclusion) \(.name)"') || return 1
  printf '%s\n' "$_cr" | awk -v ids="$_ids" 'NF {
      n = $0; sub(/^[^ ]+ /, "", n)
      if (index(ids, "," $1 ",")) print "  passed over (a release workflow'"'"'s own run): " n > "/dev/stderr"
      else print n
    }'
}

# One line per FORCED move past gate 4 or 5 is kept (FLEET_STABLE_LOG).
force_log() {   # force_log <old> <new> <gate> <why> <what was forced past>
  _log="${FLEET_STABLE_LOG:-${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/logs/stable-move.log}"
  mkdir -p "$(dirname "$_log")" 2>/dev/null
  printf '%s\tforced\told=%s\tnew=%s\tby=%s\t%s=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    "$(short "$1")" "$(short "$2")" "${USER:-?}" "$3" "$4" >> "$_log" 2>/dev/null
  printf '%s: FORCED past %s — one line in %s\n' "$3" "$5" "$_log" >&2
}

# 6. A tree that ships the machine updater declares what a managed machine runs
# (issue #2334): release.json, checked by the updater's own validator.
release_gate() {   # release_gate <old> <new>
  git -C "$dir" cat-file -e "$2:bin/fleet-node-update.py" 2>/dev/null || return 0
  if _rj=$(git -C "$dir" show "$2:release.json" 2>/dev/null) && [ -n "$_rj" ]; then
    if _why=$(printf '%s\n' "$_rj" | python3 "$BIN_DIR/fleet-node-update.py" check-release - 2>&1 >/dev/null); then
      printf 'release: %s carries a valid release.json\n' "$(short "$2")"; return 0
    fi
    _why="$(short "$2"): ${_why:-release.json could not be checked}"
  else
    _why="$(short "$2") ships bin/fleet-node-update.py but no release.json — a managed machine cannot tell what to install"
  fi
  if [ "$force" -eq 1 ]; then force_log "$1" "$2" release "$_why" "release.json"; return 0; fi
  refuse "release: $_why — fix it (docs/dev/MANAGED-NODE.md §7), or --force to move anyway (logged)"
}

# 7. Every artifact release.json pins is on the hub (issue #2631). The hub
# address is read the way fleet-release.sh reads it.
hub_url() {
  _u="${CCQUOTA_HUB_URL:-${FLEET_HUB_URL:-}}"
  _cd="${FLEET_CONF_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/claude-fleet}"
  [ -n "$_u" ] || _u=$(sed -nE 's/^[[:space:]]*(export[[:space:]]+)?FLEET_HUB_URL=//p' "$_cd/fleet.conf" 2>/dev/null | tail -n 1 | tr -d "\"' ")
  [ -n "$_u" ] || _u=$(python3 -c 'import json,sys
try: print(json.load(open(sys.argv[1])).get("url") or "")
except Exception: pass' "${XDG_CONFIG_HOME:-$HOME/.config}/claude-fleet/hub.json" 2>/dev/null)
  printf '%s' "${_u%/}"
}
artifacts_gate() {   # artifacts_gate <old> <new>
  git -C "$dir" cat-file -e "$2:bin/fleet-node-update.py" 2>/dev/null || return 0
  _rj=$(git -C "$dir" show "$2:release.json" 2>/dev/null) || return 0
  _hub=$(hub_url)
  if [ -z "$_hub" ]; then
    printf 'artifacts: no hub address here — release.json pins not checked against the hub\n'; return 0
  fi
  _tmp=$(mktemp "${TMPDIR:-/tmp}/fleet-stable-art.XXXXXX") || die "mktemp failed"
  _code=$(curl -sS -m "$timeout" -o "$_tmp" -w '%{http_code}' "$_hub/v1/fleet/release/artifacts" 2>/dev/null); _rc=$?
  if [ "$_rc" -eq 0 ] && [ "$_code" = 404 ]; then
    rm -f "$_tmp"
    printf 'artifacts: %s lists no release artifacts (releases off, or an older hub) — not checked\n' "$_hub"; return 0
  fi
  _missing=""
  if [ "$_rc" -ne 0 ] || { [ "$_code" != 200 ] && [ "$_code" != 000 ]; } \
     || ! _missing=$(printf '%s\n' "$_rj" | python3 -c '
import json, subprocess, sys
hub = json.load(open(sys.argv[2]))
have = set(hub.get("artifacts") or [])
plats = hub.get("platforms") or ["darwin-arm64"]
out = subprocess.run([sys.executable, sys.argv[1], "pinned-artifacts", "-"] + plats,
                     stdin=sys.stdin, stdout=subprocess.PIPE, check=True, universal_newlines=True).stdout
print(" ".join(n for n in out.split() if n not in have))' "$BIN_DIR/fleet-node-update.py" "$_tmp" 2>/dev/null); then
    rm -f "$_tmp"
    _why="could not read $_hub/v1/fleet/release/artifacts (curl $_rc, HTTP $_code) — no evidence the hub can build $(short "$2")'s release"
  else
    # what the hub fetches itself at build time (Claude Code from npm) is not missing
    if [ -n "$_missing" ] && [ "$(curl -sS -m "$timeout" -o "$_tmp" -w '%{http_code}' \
         "$_hub/v1/fleet/release/artifacts?want=$(printf '%s' "$_missing" | tr ' ' ',')" 2>/dev/null)" = 200 ]; then
      _fetch=$(python3 -c 'import json,sys
print(" ".join(json.load(open(sys.argv[1])).get("fetchable") or []))' "$_tmp" 2>/dev/null)
      if [ -n "$_fetch" ]; then
        printf 'artifacts: %s fetches %s itself when it builds the release\n' "$_hub" "$_fetch"
        _missing=$(for n in $_missing; do case " $_fetch " in (*" $n "*) ;; (*) printf '%s ' "$n" ;; esac; done)
        _missing=${_missing% }
      fi
    fi
    rm -f "$_tmp"
    if [ -z "$_missing" ]; then
      printf 'artifacts: every artifact %s pins is on %s\n' "$(short "$2")" "$_hub"; return 0
    fi
    _why="$(short "$2")'s release.json pins $(printf '%s' "$_missing" | sed 's/ /, /g'), which the hub's CCQUOTA_FLEET_RELEASE_ARTIFACTS does not hold — every managed machine would stay on the old version"
  fi
  if [ "$force" -eq 1 ]; then force_log "$1" "$2" artifacts "$_why" "the hub's artifacts"; return 0; fi
  refuse "artifacts: $_why — put it there first (docs/dev/MANAGED-NODE.md §7), or --force to move anyway (logged)"
}

# 8. The ccquota a release ships is the HUB's own build (its image's dist dir,
# `version` prod-<sha> on /version), not one built from the target (issue
# #2927): stable 003e89bb shipped prod-343c92b, the supervisor's half of #2922
# landed without the node program's half, nothing held, and a create ran twice.
# So the hub's build must already carry every tokenledger/ commit the target
# has (tests and docs aside). Since #2930 it is the fallback for a hub that
# names no ccquota_src (ccquota_gate below).
ccquota_behind_check() {   # ccquota_behind_check <old> <new> <hub>
  _hub=$3
  _hv=$(curl -sS -m "$timeout" "$_hub/version" 2>/dev/null | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("version") or "")
except Exception: pass' 2>/dev/null)
  case "$_hv" in
    (prod-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]*) _hs=${_hv#prod-} ;;
    (*) printf 'ccquota: %s/version names no prod-<sha> build (%s) — the ccquota a release ships not checked\n' "$_hub" "${_hv:-unreadable}"; return 0 ;;
  esac
  if ! _hs=$(git -C "$dir" rev-parse --verify -q "$_hs^{commit}" 2>/dev/null); then
    git -C "$dir" fetch -q "$remote" "$branch" >/dev/null 2>&1 </dev/null
    _hs=$(git -C "$dir" rev-parse --verify -q "${_hv#prod-}^{commit}" 2>/dev/null) || {
      printf 'ccquota: the hub runs %s, a commit this checkout does not have — not checked\n' "$_hv"; return 0; }
  fi
  _behind=$(git -C "$dir" log --format='%h %s' "$_hs..$2" -- tokenledger \
              ':(exclude,glob)tokenledger/**/*_test.go' ':(exclude,glob)tokenledger/**/*.md' 2>/dev/null)
  if [ -z "$_behind" ]; then
    printf 'ccquota: the hub (%s) ships a ccquota with every tokenledger/ change %s has\n' "$_hv" "$(short "$2")"; return 0
  fi
  printf '%s\n' "$_behind" | head -5 | sed 's/^/  not in the hub'"'"'s ccquota: /' >&2
  _why="the hub runs $_hv, so $(short "$2")'s release would ship that ccquota — $(printf '%s\n' "$_behind" | wc -l | tr -d ' ') tokenledger/ commit(s) of the target are not in it, and a machine would run the tree's half of a change without the node program's"
  if [ "$force" -eq 1 ]; then force_log "$1" "$2" ccquota "$_why" "a hub build behind the tree"; return 0; fi
  refuse "ccquota: $_why — deploy the hub at $(short "$2") or later first, or --force to move anyway (logged)"
}

# 8. The release's ccquota is the target's (issue #2930): the hub puts its OWN
# image's ccquota-* in every release it builds, and since #2930 refuses a commit
# whose Go source is not the one they were built from — stable would move and
# no machine follow. So the move asks first: the hub's /artifacts ccquota_src
# against the target's node source (bin/fleet-src-digest.py, the same digest:
# shared/ + agent/, the module the release's ccquota is built from — #4813).
ccquota_gate() {   # ccquota_gate <old> <new>
  git -C "$dir" cat-file -e "$2:bin/fleet-node-update.py" 2>/dev/null || return 0
  _want=$(python3 "$BIN_DIR/fleet-src-digest.py" "$dir" "$2" 2>/dev/null) || _want=""
  [ -n "$_want" ] || return 0   # no Go source in the target: no ccquota to hold to it
  _hub=$(hub_url)
  [ -n "$_hub" ] || { printf 'ccquota: no hub address here — the hub image'"'"'s ccquota not checked against %s\n' "$(short "$2")"; return 0; }
  _tmp=$(mktemp "${TMPDIR:-/tmp}/fleet-stable-cq.XXXXXX") || die "mktemp failed"
  # the target's own release, once published: what it carries is what ships
  # (file:// — a test's hub — answers 000 on a read that worked, as for /artifacts below)
  _code=$(curl -sS -m "$timeout" -o "$_tmp" -w '%{http_code}' "$_hub/v1/fleet/release/$2" 2>/dev/null) || _code=fail
  if { [ "$_code" = 200 ] || [ "$_code" = 000 ]; } && _rel=$(python3 -c 'import hashlib, json, os, re, sys
m = json.load(open(sys.argv[1])); want, dist = sys.argv[2], sys.argv[3]
cq = {a.get("name"): (a.get("sha256"), a.get("size")) for a in m.get("artifacts") or [] if str(a.get("name", "")).startswith("ccquota-")}
if not cq: print("none"); sys.exit(0)
if m.get("ccquota_src") != want: print("src %s" % (m.get("ccquota_src") or "-")); sys.exit(0)
if dist:
    mine = {}
    for n in os.listdir(dist):
        if re.match(r"^ccquota-(darwin|linux)-(amd64|arm64)$", n):
            b = open(os.path.join(dist, n), "rb").read(); mine[n] = (hashlib.sha256(b).hexdigest(), len(b))
    if mine != cq:
        print("bytes %s" % ",".join(sorted(n for n in set(mine) | set(cq) if mine.get(n) != cq.get(n)))); sys.exit(0)
    print("train"); sys.exit(0)
print("ok")' "$_tmp" "$_want" "$ndist" 2>/dev/null); then
    rm -f "$_tmp"
    case "$_rel" in
      none)  printf 'ccquota: %s'"'"'s release on the hub carries no ccquota — nothing to check\n' "$(short "$2")"; return 0 ;;
      ok)    printf 'ccquota: %s'"'"'s release on the hub carries its node source'"'"'s ccquota (%s)\n' "$(short "$2")" "$(printf '%.12s' "$_want")"; return 0 ;;
      train) printf 'ccquota: %s'"'"'s release on the hub carries the train'"'"'s own build of its node source (%s)\n' "$(short "$2")" "$(printf '%.12s' "$_want")"; return 0 ;;
      src\ *)   _why="$(short "$2")'s release on the hub was signed with ccquota_src $(printf '%.12s' "${_rel#src }"), its node source is $(printf '%.12s' "$_want")" ;;
      bytes\ *) _why="$(short "$2")'s release on the hub carries ccquota that is not the train's build (${_rel#bytes })" ;;
      *)     _why="$(short "$2")'s release on the hub could not be read" ;;
    esac
    if [ "$force" -eq 1 ]; then force_log "$1" "$2" ccquota "$_why" "the release's ccquota"; return 0; fi
    refuse "ccquota: $_why — publish it again with the train's own build (fleet-release-publish.sh --dist), or --force to move anyway (logged)"
  fi
  _code=$(curl -sS -m "$timeout" -o "$_tmp" -w '%{http_code}' "$_hub/v1/fleet/release/artifacts" 2>/dev/null); _rc=$?
  _have=""
  if [ "$_rc" -ne 0 ] || { [ "$_code" != 200 ] && [ "$_code" != 000 ]; } \
     || ! _have=$(python3 -c 'import json,sys
d = json.load(open(sys.argv[1]))
cq = [n for n in d.get("artifacts") or [] if n.startswith("ccquota-")]
print(("%s" % (d.get("ccquota_src") or "-")) if cq else "none")' "$_tmp" 2>/dev/null); then
    # no list to read (releases off, an older hub, unreachable — gate 7 says
    # which): #2927's check against its /version
    rm -f "$_tmp"; ccquota_behind_check "$1" "$2" "$_hub"; return
  else
    _ver=$(curl -sS -m "$timeout" "$_hub/version" 2>/dev/null | python3 -c 'import json,sys
print(json.load(sys.stdin).get("version") or "")' 2>/dev/null)
    _up=$(python3 -c 'import json,sys; print("upload" if json.load(open(sys.argv[1])).get("dist_upload") is True else "")' "$_tmp" 2>/dev/null)
    rm -f "$_tmp"
    case "$_have" in
      none) printf 'ccquota: %s carries no ccquota binaries — nothing to check\n' "$_hub"; return 0 ;;
      -)    ccquota_behind_check "$1" "$2" "$_hub"; return ;;   # an older hub: #2927's check
    esac
    if [ "$_have" = "$_want" ]; then
      printf 'ccquota: the hub'"'"'s ccquota %sis %s'"'"'s node source (%s)\n' "${_ver:+$_ver }" "$(short "$2")" "$(printf '%.12s' "$_want")"; return 0
    fi
    if [ "$_up" = upload ]; then
      # the target is not published yet (a hand move publishes after it), and this
      # hub builds its release from the train's own ccquota, held to the target at
      # the publish (422 ccquota:) — the image's dist is only the fallback
      printf 'ccquota: %s is not on the hub yet; the hub takes the train'"'"'s own build (dist_upload) and holds it to %s at the publish — the image'"'"'s (%s) no longer ships\n' \
        "$(short "$2")" "$(printf '%.12s' "$_want")" "$(printf '%.12s' "$_have")"; return 0
    fi
    _why="the hub's ccquota ${_ver:+$_ver }was built from Go source $(printf '%.12s' "$_have"), $(short "$2")'s node source (tokenledger/shared + agent) is $(printf '%.12s' "$_want") — the hub would refuse the release (or a machine would run new scripts on an old ccquota, #2928)"
  fi
  if [ "$force" -eq 1 ]; then force_log "$1" "$2" ccquota "$_why" "the hub's ccquota"; return 0; fi
  refuse "ccquota: $_why — redeploy the hub image from $(short "$2") first (bin/fleet-hub-image.sh), or --force to move anyway (logged)"
}

# 4. An old session of the current stable, run on the target (issue #2075): the
# replay's findings are printed as they came.
oldcfg_log() { force_log "$1" "$2" oldcfg "$3" "the replay"; }
oldcfg_gate() {   # oldcfg_gate <old> <new>
  _rep="$BIN_DIR/fleet-oldcfg-replay.py"
  if [ ! -f "$_rep" ] || ! command -v python3 >/dev/null 2>&1; then
    _why="cannot replay an old session (bin/fleet-oldcfg-replay.py or python3 missing) — no evidence it keeps working"
    if [ "$force" -eq 1 ]; then oldcfg_log "$1" "$2" "not run: $_why"; return 0; fi
    refuse "oldcfg: $_why; --force moves anyway (logged)"
  fi
  _out=$(python3 "$_rep" --dir "$dir" --old "$1" --new "$2" -q 2>&1); _rc=$?
  _last=$(printf '%s\n' "$_out" | tail -n 1)
  if [ "$_rc" -eq 0 ]; then printf '%s\n' "$_last"; return 0; fi
  printf '%s\n' "$_out" | sed 's/^/  /' >&2
  if [ "$force" -eq 1 ]; then oldcfg_log "$1" "$2" "$_last"; return 0; fi
  refuse "oldcfg: an old session of stable $(short "$1") would break on $(short "$2") — fix the findings above (CONTRIBUTING «老会话兼容», #2068), or --force to move anyway (logged)"
}

# --train <run id> (issue #3142): the train's own jobs, "status conclusion name"
# one per line — gate 3 for a move the release train makes.
train_jobs() {   # train_jobs <slug> <run id>
  gh api --paginate "repos/$1/actions/runs/$2/jobs?per_page=100" \
    --jq '.jobs[] | "\(.status) \(.conclusion) \(.name)"'
}

# After a move, hand the hub the new stable (issue #2772, EPIC #2770 C2): the hub
# no longer looks on GitHub for it. stable-publish.yml (dispatch only — the
# repair road since #3143) cuts the commit (git
# archive + its first-parent chain from the hub's stable) and POSTs it to
# /v1/fleet/release/publish under the workflow's own OIDC identity. Inside CI
# (the release train) the job has published before the move, so nothing is
# dispatched there; a tree without the workflow has nothing to dispatch. A failed
# dispatch is said, never undoes the move — the workflow can be run again by hand.
PUBLISH_WF=${FLEET_STABLE_PUBLISH_WORKFLOW:-stable-publish.yml}
publish_dispatch() {   # publish_dispatch <new> <slug>
  [ "${GITHUB_ACTIONS:-}" = true ] && return 0
  git -C "$dir" cat-file -e "$1:.github/workflows/$PUBLISH_WF" 2>/dev/null || return 0
  if gh workflow run "$PUBLISH_WF" --repo "$2" --ref "$branch" -f "sha=$1" >/dev/null 2>&1; then
    printf 'publish: dispatched %s for %s — the hub takes it from there\n' "$PUBLISH_WF" "$(short "$1")"
  else
    printf 'fleet-stable: publish NOT dispatched (gh workflow run %s --repo %s -f sha=%s) — stable moved, the hub has not; run it by hand\n' \
      "$PUBLISH_WF" "$2" "$1" >&2
  fi
}

do_move() {
  old=$(remote_stable) || die "could not read refs/tags/$TAG from $remote — not moving blind"
  fetch_trunk || die "could not fetch $remote/$branch"
  tip=$(git -C "$dir" rev-parse --verify "refs/remotes/$remote/$branch^{commit}") || die "no $remote/$branch"
  if [ -z "$target" ]; then new="$tip"
  else
    have_commit "$target" || :
    new=$(git -C "$dir" rev-parse -q --verify "$target^{commit}") || die "unknown commit $target"
  fi

  git -C "$dir" merge-base --is-ancestor "$new" "$tip" ||
    refuse "$(short "$new") is not on $remote/$branch — stable only ever names a trunk commit"
  if [ -n "$old" ]; then
    have_commit "$old" || die "could not fetch the current stable commit $(short "$old")"
    if [ "$old" = "$new" ]; then
      printf 'stable already at %s — nothing to move\n' "$(short "$new")"; exit 0
    fi
    git -C "$dir" merge-base --is-ancestor "$old" "$new" ||
      refuse "$(short "$new") does not descend from the current stable $(short "$old") — stable only moves FORWARD"
  fi

  if [ "$precheck" -eq 1 ]; then
    release_gate "$old" "$new"
    artifacts_gate "$old" "$new"
    [ -z "$old" ] || oldcfg_gate "$old" "$new"
    if [ -n "$old" ]; then from=$(short "$old"); else from=none; fi
    printf 'precheck: %s -> %s passes on trunk / forward / oldcfg / release.json / artifacts — no tag pushed\n' "$from" "$(short "$new")"
    exit 0
  fi
  slug=$(repo_slug); [ -n "$slug" ] || die "cannot tell the GitHub repo from $remote — pass --repo owner/name"
  if [ -n "$train_run" ]; then
    runs=$(train_jobs "$slug" "$train_run") || die "could not read the jobs of train run $train_run on $slug (gh auth?)"
  else
    runs=$(check_runs "$slug" "$new") || die "could not read check runs for $(short "$new") on $slug (gh auth?)"
  fi
  # The macOS shards (`macOS shard K`, and the shared matrix's `macOS / shard K` —
  # issue #3141) are no verdict: the BSD half holds no release (issues #4663,
  # #4671). Neither is every run --ignore-check names (the CI job running this move).
  runs=$(printf '%s\n' "$runs" | awk -v ign="$ignore_check" '
    BEGIN { k = split(ign, a, "\037"); for (i = 1; i <= k; i++) if (a[i] != "") skip[a[i]] = 1 }
    NF && !($3 == "macOS" && ($4 == "shard" || ($4 == "/" && $5 == "shard"))) {
      n = $0; sub(/^[^ ]+ [^ ]+ /, "", n)
      if (n in skip) next
      print
    }')
  bad=$(printf '%s\n' "$runs" | awk 'NF && !($1=="completed" && ($2=="success" || $2=="neutral" || $2=="skipped"))')
  total=$(printf '%s\n' "$runs" | awk 'NF' | wc -l | tr -d ' ')
  if [ -n "$bad" ]; then
    printf '%s\n' "$bad" | sed 's/^/  not green: /' >&2
    refuse "$(short "$new") has check runs that are not green — CI must be all green to move stable"
  fi
  if [ -n "$train_run" ] && [ "$total" -eq 0 ]; then
    refuse "train run $train_run has no finished job but this one — no evidence $(short "$new") is green"
  fi
  if [ "$total" -eq 0 ] && [ "$allow_nochecks" -ne 1 ]; then
    refuse "$(short "$new") has NO check runs (path-filtered CI?) — no evidence it is green; pick a commit CI ran on, or pass --allow-no-checks"
  fi
  release_gate "$old" "$new"
  artifacts_gate "$old" "$new"
  ccquota_gate "$old" "$new"
  [ -z "$old" ] || oldcfg_gate "$old" "$new"
  push_tag
}

# push_tag — <new> onto refs/tags/$TAG, the lease pinned to <old>; exits.
push_tag() {
  # Lease: the tag must still hold exactly what we read ("" = must not exist).
  lease="refs/tags/$TAG:$old"
  if [ -n "$old" ]; then from=$(short "$old"); else from=none; fi
  printf '%s: %s -> %s  (%s)\n' "$TAG" "$from" "$(short "$new")" "$(subject "$new")"
  if [ -n "$train_run" ]; then printf 'checks: %s job(s) of train run %s green\n' "$total" "$train_run"
  else printf 'checks: %s green on %s\n' "$total" "$slug"; fi
  if [ "$old" ]; then printf 'forward: +%s commit(s)\n' "$(git -C "$dir" rev-list --count "$old..$new")"; fi
  if [ "$dry" -eq 1 ]; then
    printf 'dry-run: would run: git push --force-with-lease=%s %s %s:refs/tags/%s\n' "$lease" "$remote" "$new" "$TAG"
    exit 0
  fi
  if ! perr=$(g push -q "--force-with-lease=$lease" "$remote" "$new:refs/tags/$TAG" 2>&1); then
    [ -z "$perr" ] || printf '%s\n' "$perr" >&2
    # Name the reason (issue #3912): GitHub refuses a tag move whose range changes
    # .github/workflows/* unless the credential may write workflows — GITHUB_TOKEN
    # never may. That is not a lost lease; retrying cannot fix it.
    case "$perr" in
      *'workflows` permission'*|*'workflows permission'*|*'`workflow` scope'*|*'workflow scope'*)
        if [ -n "$old" ]; then
          wfs=$(git -C "$dir" diff --name-only "$old" "$new" -- .github/workflows 2>/dev/null | head -3 | tr '\n' ' ' | sed 's/ $//')
        else wfs=''; fi
        printf 'fleet-stable: push FAILED — no workflows permission: GitHub refuses to move %s because %s changes .github/workflows/*%s, and this credential cannot write workflows (GITHUB_TOKEN never can). Give the push a token with Contents + Workflows write — in CI the STABLE_PUSH_TOKEN secret (the checkout'"'"'s token:) — and re-run\n' \
          "$TAG" "${from}..$(short "$new")" "${wfs:+ ($wfs)}" >&2 ;;
      *'stale info'*|*'fetch first'*)
        printf 'fleet-stable: push FAILED — %s moved under us (lease lost); re-run show and try again\n' "$TAG" >&2 ;;
      *)
        printf 'fleet-stable: push FAILED — %s moved under us (lease lost) or no push rights; re-run show and try again\n' "$TAG" >&2 ;;
    esac
    exit 4
  fi
  printf 'moved: refs/tags/%s = %s\n' "$TAG" "$(short "$new")"
  publish_dispatch "$new" "$slug"
  exit 0
}

case "$cmd" in
  show) do_show ;;
  move) do_move ;;
esac
