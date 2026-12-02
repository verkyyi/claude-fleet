#!/bin/bash
# fleet-release-publish.sh <sha> [--hub <url>] [--dir <checkout>] [--train <json file>] [--dry-run]
#                          [--stage <dir> | --commit <dir>] [--dist <dir>]
#   — hand the hub a stable it then serves to every machine (issue #2772,
#   EPIC #2770 C2). Run by CI: the release train's `release` job (before its
#   move, issue #3142), and stable-publish.yml (dispatch only — the repair road,
#   and the one `fleet-stable.sh move` by hand dispatches). The hub never looks on GitHub
#   for a new stable once one publish has landed.
#
# What it sends (POST <hub>/v1/fleet/release/publish, multipart):
#   sha      the commit
#   prev     the hub's own stable, read from <hub>/v1/fleet/release/stable
#            ("" when the hub has none yet)
#   commits  `git rev-list --first-parent <prev>..<sha> | git cat-file --batch`
#   tree     `git archive --format=tar <sha> | gzip -n` — the whole commit
#   run      this run's URL, for the hub's log and fleet_audit
#   train    with --train <file> (issue #3142): the release train's ledger — what
#            it carried, its stages, its macOS queue (#3140's JSON). Bookkeeping
#            only: a hub without the ledger ignores the part, and a hub with it
#            never refuses a publish over it.
#   signer   with FLEET_RELEASE_SIGN_KEY in the environment (issue #3559): the
#            train's public key. A hub that holds no signing key builds the
#            release UNSIGNED for it and answers 202 with the manifest's bytes;
#            this script checks them against the checkout
#            (fleet-release-sign.py check — every file, the chain, the place on
#            the chain), signs them (Ed25519 + SSHSIG) and POSTs the two
#            signatures; only then is it stable. The key comes from the
#            release-sign environment's secret and is only ever read from the
#            environment — never an argv, a file or a log line.
#
#   dist     with --dist <dir> (BREAK-IT release-ccquota-from-train): each
#            ccquota-<os>-<arch> there — the train's own build of <sha>
#            (bin/fleet-node-dist.sh) — as one `dist` part. The hub holds every
#            binary to the commit's node source (422 `ccquota:` naming it) and
#            builds the release from that set instead of its image's dist; the
#            check before signing (fleet-release-sign.py check --dist) holds the
#            manifest's ccquota-* to these very bytes. A hub that does not take
#            the part ignores it and uses its image's dist, as before.
#
# One release line (issue #4671): the hub's Mac lane is gone.
#
# --stage <dir> / --commit <dir> (issue #3867, EPIC #3863 C4): the publish in two
# halves, so the train's release is ready by the time its tests are green.
#   --stage   while the tests run: the commit, its chain and tree go up as above
#             with the signer, and the hub's 202 (the unsigned manifest) is kept in
#             <dir> (answer.json · sha · prev) — nothing is signed, nothing is
#             stable. Only to a hub that says on /key that the TRAIN signs (a hub
#             that signs itself would publish at once, before any test): another
#             hub, or no FLEET_RELEASE_SIGN_KEY here, is exit 4, nothing POSTed.
#   --commit  once they are green: the kept manifest is checked against the
#             checkout, signed and its signatures POSTed (with --train's ledger) —
#             the train's release step is then a check, two signatures and one
#             POST. No stage in <dir> (another sha, none made), or the hub no longer
#             waits for it (409: it expired after 30 minutes, or stable moved) ⇒
#             the whole publish, exactly as without the flag, said in one line.
#
# The hub hashes the archive into a git tree and the commit objects into their
# shas, so it needs no trust in this script — only in who runs it:
#
# WHO: the workflow's GitHub Actions OIDC token (permissions: id-token: write),
# audience FLEET_PUBLISH_AUDIENCE (default ccquota-fleet-release) — the hub checks
# repository, ref and workflow. Without one (not in Actions), FLEET_PUBLISH_TOKEN
# — the hub's publish-only fallback bearer — from the environment. Neither is
# ever printed or written to a file.
#
# Re-runnable: the same sha again answers 200 `already`. A hub that moved on
# meanwhile answers 409 and says its stable; run it again.
#
# Exit 0 published / already · 1 the hub refused (its answer printed) ·
#      2 usage / git / no identity · 3 the hub could not be reached
set -uo pipefail

sha="" hub="${FLEET_HUB_URL:-${CCQUOTA_HUB_URL:-}}" dir="" dry=0 train="" stage="" commit="" dist=""
die() { printf 'fleet-release-publish: %s\n' "$*" >&2; exit 2; }
while [ "$#" -gt 0 ]; do
  case "$1" in
    --hub) shift; hub="${1:-}" ;;
    --dir) shift; dir="${1:-}" ;;
    --train) shift; train="${1:-}" ;;
    --stage) shift; stage="${1:-}"; [ -n "$stage" ] || die "--stage takes a directory" ;;
    --commit) shift; commit="${1:-}"; [ -n "$commit" ] || die "--commit takes a directory" ;;
    --dist) shift; dist="${1:-}"; [ -n "$dist" ] || die "--dist takes a directory" ;;
    --dry-run|-n) dry=1 ;;
    -h|--help) sed -n '2,70p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) die "unknown option $1" ;;
    *) [ -z "$sha" ] || die "one sha only"; sha="$1" ;;
  esac
  shift
done
here="$(cd "$(dirname "$0")" && pwd)"
[ -n "$dir" ] || dir="$(cd "$here/.." && pwd)"
[ -z "$train" ] || [ -s "$train" ] || die "--train $train is not a file"
[ -z "$stage" ] || [ -z "$commit" ] || die "--stage or --commit, not both"
[ -z "$stage" ] || [ -z "$train" ] || die "--train rides with --commit (the ledger is final only then)"
[ -n "$hub" ] || die "no hub — pass --hub <url> or set FLEET_HUB_URL"
hub="${hub%/}"
sha=$(git -C "$dir" rev-parse -q --verify "${sha:-HEAD}^{commit}") || die "unknown commit ${sha:-HEAD} in $dir"
# the train's own ccquota (--dist): every ccquota-<os>-<arch> in the directory
distparts=()
if [ -n "$dist" ]; then
  [ -d "$dist" ] || die "--dist $dist is not a directory"
  for f in "$dist"/ccquota-darwin-amd64 "$dist"/ccquota-darwin-arm64 "$dist"/ccquota-linux-amd64 "$dist"/ccquota-linux-arm64; do
    [ -f "$f" ] || continue
    distparts+=(-F "dist=@$f;filename=${f##*/};type=application/octet-stream")
  done
  [ "${#distparts[@]}" -gt 0 ] || die "--dist $dist holds no ccquota-<os>-<arch>"
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/fleet-publish.XXXXXX") || die "mktemp failed"
trap 'rm -rf "$work"' EXIT

# who: the run's OIDC token, else the fallback bearer — kept in a curl config
# file (0600, removed on exit), never on an argv
identity() {
  [ ! -s "$work/auth.cfg" ] || return 0
  local tok=""
  ( umask 077; : > "$work/auth.cfg" )
  if [ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] && [ -n "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]; then
    # Identity GET only: never retry a publish/signature POST or replace failed
    # Actions identity with a fallback bearer. No response body or URL is logged.
    tok=$(python3 - <<'PY'
import http.client, json, os, re, signal, sys, time, urllib.error, urllib.parse, urllib.request
def expired(signum, frame):
    print('fleet-release-publish: Actions OIDC request exceeded 30s total budget', file=sys.stderr)
    sys.exit(1)
signal.signal(signal.SIGALRM, expired)
signal.setitimer(signal.ITIMER_REAL, 30)
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None
url = os.environ['ACTIONS_ID_TOKEN_REQUEST_URL']
url += ('&' if '?' in url else '?') + urllib.parse.urlencode({'audience': os.environ.get('FLEET_PUBLISH_AUDIENCE', 'ccquota-fleet-release')})
try:
    request = urllib.request.Request(url, headers={'Authorization': 'bearer ' + os.environ['ACTIONS_ID_TOKEN_REQUEST_TOKEN']})
except ValueError:
    print('fleet-release-publish: invalid Actions OIDC request URL', file=sys.stderr)
    sys.exit(1)
opener = urllib.request.build_opener(NoRedirect())
for attempt in range(3):
    retry = False
    try:
        with opener.open(request, timeout=8) as response:
            if response.status != 200:
                print('fleet-release-publish: Actions OIDC unexpected HTTP %d' % response.status, file=sys.stderr)
                sys.exit(1)
            body = response.read(65537)
        value = json.loads(body) if len(body) <= 65536 else None
        token = value.get('value') if isinstance(value, dict) else None
        if not isinstance(token, str) or not re.fullmatch(r'[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+', token):
            raise ValueError('invalid identity')
        print(token)
        sys.exit(0)
    except urllib.error.HTTPError as exc:
        reason = 'HTTP %d' % exc.code
        retry = exc.code == 429 or 500 <= exc.code < 600
        exc.close()
    except (urllib.error.URLError, http.client.HTTPException, OSError):
        reason, retry = 'transport failure', True
    except (ValueError, TypeError):
        reason = 'invalid token JSON (HTTP 200)'
    if not retry or attempt == 2:
        print('fleet-release-publish: Actions OIDC %s after %d attempt(s)' % (reason, attempt + 1), file=sys.stderr)
        sys.exit(1)
    time.sleep(.25 * (attempt + 1))
PY
    ) || die "could not obtain an Actions OIDC identity"
  elif [ -n "${FLEET_PUBLISH_TOKEN:-}" ]; then
    tok="$FLEET_PUBLISH_TOKEN"
  else
    rm -f "$work/auth.cfg"
    die "no identity: not a GitHub Actions run with id-token: write, and no FLEET_PUBLISH_TOKEN"
  fi
  printf 'header = "Authorization: Bearer %s"\n' "$tok" > "$work/auth.cfg"
}
run=""
[ -z "${GITHUB_RUN_ID:-}" ] || run="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-}/actions/runs/$GITHUB_RUN_ID" # dist-ok: the run's link, for the hub's log

# sign_staged <answer.json> <prev> [train]: check the 202's manifest against the checkout,
# sign it and POST the two signatures (+ the ledger with `train`: --commit's, whose
# first half carried none). Leaves the code in $code and
# the hub's words in $answer; 0 = a POST was made, 1 = refused here (said why).
sign_staged() {
  local withtrain="${3:-}"
  python3 -c 'import base64, json, sys; sys.stdout.buffer.write(base64.b64decode(json.load(open(sys.argv[1]))["manifest"]))' \
    "$1" > "$work/manifest.json" || { printf 'fleet-release-publish: the hub answered 202 without a manifest: %s\n' "$(cat "$1")" >&2; return 1; }
  python3 "$here/fleet-release-sign.py" check --key env:FLEET_RELEASE_SIGN_KEY --dir "$dir" --sha "$sha" --prev "$2" \
    ${dist:+--dist "$dist"} "$work/manifest.json" ||
    { printf 'fleet-release-publish: NOT signed — the hub built something else than this commit\n' >&2; return 1; }
  python3 "$here/fleet-release-sign.py" manifest --key env:FLEET_RELEASE_SIGN_KEY "$work/manifest.json" > "$work/sigs" ||
    { printf 'fleet-release-publish: signing failed\n' >&2; return 1; }
  set -- -F "sha=$sha" -F "prev=$2" -F "run=$run" -F "sig=$(sed -n 1p "$work/sigs")" -F "sshsig=$(sed -n 2p "$work/sigs")"
  [ -z "$train" ] || [ "$withtrain" != train ] || set -- "$@" -F "train=@$train;type=application/json"
  code=$(curl -sS -m 120 -K "$work/auth.cfg" -o "$work/answer" -w '%{http_code}' "$@" \
    "$hub/v1/fleet/release/publish") || { printf 'fleet-release-publish: POST of the signature to %s failed\n' "$hub" >&2; exit 3; }
  answer=$(cat "$work/answer" 2>/dev/null)
}

# --commit: the stage this train made, signed — else the whole publish below
if [ -n "$commit" ]; then
  if [ -s "$commit/answer.json" ] && [ "$(cat "$commit/sha" 2>/dev/null)" = "$sha" ]; then
    sprev=$(cat "$commit/prev" 2>/dev/null)
    [ -n "${FLEET_RELEASE_SIGN_KEY:-}" ] || die "--commit: a stage is kept in $commit but FLEET_RELEASE_SIGN_KEY is not set"
    printf 'publish: %s → %s, staged — signing it\n' "${sprev:0:7}" "${sha:0:7}"
    [ "$dry" -eq 0 ] || { printf 'dry-run: would sign the staged manifest and POST its signatures\n'; exit 0; }
    identity
    sign_staged "$commit/answer.json" "$sprev" train || exit 1
    case "$code" in
      200) printf 'published (staged, signed by the train): %s\n' "$answer"; exit 0 ;;
      409) printf 'publish: the stage is gone (%s) — publishing whole\n' "$answer" ;;
      5??) printf 'fleet-release-publish: the hub answered %s: %s\n' "$code" "$answer" >&2; exit 3 ;;
      *)   printf 'fleet-release-publish: the hub answered %s: %s\n' "$code" "$answer" >&2; exit 1 ;;
    esac
  else
    printf 'publish: no stage of %s in %s — publishing whole\n' "${sha:0:7}" "$commit"
  fi
fi

# --stage: only to a hub the train signs for — one that signs itself would make
# the release stable at once, before any test of it is green
if [ -n "$stage" ]; then
  [ -n "${FLEET_RELEASE_SIGN_KEY:-}" ] ||
    { printf 'stage: nothing staged — no FLEET_RELEASE_SIGN_KEY here (the release step publishes whole)\n'; exit 4; }
  who=$(curl -sS -m 30 -D - -o /dev/null "$hub/v1/fleet/release/key" 2>/dev/null | tr -d '\r' |
    awk -F': ' 'tolower($1) == "x-ccquota-release-signer" { print $2 }')
  [ "$who" = train ] ||
    { printf 'stage: nothing staged — %s signs its own releases (signer: %s); the release step publishes whole\n' "$hub" "${who:-?}"; exit 4; }
fi

# the hub's stable: the chain is cut from there
code=$(curl -sS -m 30 -o "$work/stable.json" -w '%{http_code}' "$hub/v1/fleet/release/stable") ||
  { printf 'fleet-release-publish: %s cannot be reached\n' "$hub" >&2; exit 3; }
prev=""
case "$code" in
  200) prev=$(sed -n 's/^ *"sha": *"\([0-9a-f]\{40\}\)".*/\1/p' "$work/stable.json" | head -1) ;;
  404) ;; # releases on, nothing stable yet — or releases off, and the POST says so
  *) printf 'fleet-release-publish: GET %s/v1/fleet/release/stable answered %s\n' "$hub" "$code" >&2; exit 3 ;;
esac

if [ -n "$prev" ] && [ "$prev" != "$sha" ]; then
  git -C "$dir" cat-file -e "$prev^{commit}" 2>/dev/null ||
    git -C "$dir" fetch -q origin "$prev" 2>/dev/null ||
    die "the hub's stable ${prev:0:7} is not in $dir (a shallow checkout? fetch-depth: 0)"
  git -C "$dir" merge-base --is-ancestor "$prev" "$sha" ||
    printf 'fleet-release-publish: %s does not descend from the hub'"'"'s stable %s — the hub will refuse it (409)\n' "${sha:0:7}" "${prev:0:7}" >&2
  git -C "$dir" rev-list --first-parent "$prev..$sha" > "$work/list" || die "git rev-list failed"
elif [ -z "$prev" ]; then
  printf '%s\n' "$sha" > "$work/list"
else
  : > "$work/list" # the hub already has it: an empty chain, answered `already`
fi
if [ -s "$work/list" ]; then
  git -C "$dir" cat-file --batch < "$work/list" > "$work/commits" || die "git cat-file failed"
else
  : > "$work/commits"
fi
git -C "$dir" archive --format=tar "$sha" | gzip -n > "$work/tree.tar.gz" || die "git archive failed"
n=$(grep -c . "$work/list")
size=$(wc -c < "$work/tree.tar.gz" | tr -d ' ')
from="${prev:0:7}"; [ -n "$from" ] || from=none
printf 'publish: %s → %s  (%s commit(s), tree %s bytes%s) to %s\n' "$from" "${sha:0:7}" "$n" "$size" \
  "$([ -z "$dist" ] || printf ', the train'"'"'s ccquota: %s binaries' "$((${#distparts[@]} / 2))")" "$hub"
if [ "$dry" -eq 1 ]; then
  printf 'dry-run: would POST %s/v1/fleet/release/publish\n' "$hub"
  exit 0
fi

identity
set -- -F "sha=$sha" -F "prev=$prev" -F "run=$run"
[ -z "$train" ] || set -- "$@" -F "train=@$train;type=application/json"
signer=""
if [ -n "${FLEET_RELEASE_SIGN_KEY:-}" ]; then
  signer=$(python3 "$here/fleet-release-sign.py" pub env:FLEET_RELEASE_SIGN_KEY) ||
    die "FLEET_RELEASE_SIGN_KEY is not a base64 ed25519 seed"
  printf 'signer: %s (the release-sign key)\n' "$signer"
  set -- "$@" -F "signer=$signer"
fi
code=$(curl -sS -m 900 -K "$work/auth.cfg" -o "$work/answer" -w '%{http_code}' "$@" \
  -F "commits=@$work/commits;type=application/octet-stream" \
  -F "tree=@$work/tree.tar.gz;type=application/gzip" ${distparts[@]+"${distparts[@]}"} \
  "$hub/v1/fleet/release/publish") || { printf 'fleet-release-publish: POST to %s failed\n' "$hub" >&2; exit 3; }
answer=$(cat "$work/answer" 2>/dev/null)
if [ "$code" = 200 ]; then
  [ -z "$signer" ] || printf 'note: the hub still signs with its own key — the release-sign key was offered, not used\n'
  printf 'published: %s\n' "$answer"
  exit 0
fi
if [ "$code" = 202 ] && [ -n "$stage" ]; then
  # staged (issue #3867): kept for --commit, signed once the tests are green
  { mkdir -p "$stage" && cp "$work/answer" "$stage/answer.json" && printf '%s\n' "$sha" > "$stage/sha" &&
    printf '%s\n' "$prev" > "$stage/prev"; } || die "cannot write the stage into $stage"
  printf 'staged: %s over %s, unsigned — sign it with --commit %s once the tests are green\n' "${sha:0:7}" "$from" "$stage"
  exit 0
fi
if [ "$code" = 202 ]; then
  # the hub built it unsigned: look, then sign (issue #3559)
  cp "$work/answer" "$work/staged.json"
  sign_staged "$work/staged.json" "$prev" || exit 1
  if [ "$code" = 200 ]; then
    printf 'published (signed by the train): %s\n' "$answer"
    exit 0
  fi
fi
if [ "$code" = 428 ]; then
  printf 'fleet-release-publish: the hub holds no signing key and waits for the train'"'"'s — this run has no FLEET_RELEASE_SIGN_KEY (the release-sign environment): %s\n' "$answer" >&2
  exit 1
fi
printf 'fleet-release-publish: the hub answered %s: %s\n' "$code" "$answer" >&2
case "$code" in 5??) exit 3 ;; esac
exit 1
