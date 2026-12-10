#!/bin/bash
# fleet-creds-import.sh — put this machine's Claude setup-tokens into the hub's
# credential vault as SHARED-POOL accounts (issue #1463).
#
# The pool files in <accounts>/<label> are the long-lived tokens `claude
# setup-token` mints (sk-ant-oat01-…, ~1 year, no refresh token). The hub's
# vault (#1415) used to take only refresh tokens; now it takes a setup token as
# kind "setup_token", hands it down as is, and reminds the operator 30 days
# before it ends. This command reads each pool file and POSTs it to the hub
# over the viewer token — the request and authorization travel through pipes,
# never temporary files or command arguments, and never appear in output.
#
#   fleet-creds-import.sh [--principal <id>] [--expires-at <RFC3339>] [--account-uuid <uuid>|none] [--dry-run] [label …]
#   fleet-creds-import.sh --codex [--principal <id>] [--dry-run] [profile …]
#
#   label …        which pool files; default = every plain setup-token file in
#                  the accounts dir. A file already holding `hub:<label>` is
#                  skipped (the hub owns it), as is anything that is not an
#                  sk-ant-oat01- token.
#   --principal    "pool" (default) = a shared-pool account every active
#                  principal may lease; or one person's id (wecom-…).
#   --expires-at   when the token ends, RFC3339 UTC. Default: the pool file's
#                  mtime + 365 days (`claude setup-token` mints for a year and
#                  the file is written right after) — printed per label so you
#                  can see what was assumed. The hub refuses one already past.
#   --account-uuid which account the token belongs to (issue #2127): a setup
#                  token cannot say, so the hub pairs it with its usage by this
#                  uuid instead of guessing from the label. ONE label only.
#                  Default: no account association. `none` also sends none.
#                  A pasted setup token need not belong to this machine's login.
#   --codex        import CODEX refresh tokens instead (issue #1490): each
#                  profile's auth.json — `default` = ~/.codex/auth.json, any
#                  other = <codex-homes>/<profile>/auth.json (CCQUOTA_FLEET_CODEX_HOMES,
#                  default ~/.codex-accounts) — gives tokens.refresh_token +
#                  account_id + id_token; the hub account label IS the profile.
#                  A name ccquota has registered (`ccquota codex add`, issue
#                  #1666) resolves through `ccquota codex list --json` first:
#                  a profile living in ~/.codex (mac-b's `personal`) imports under
#                  the hub label `default` — the label the node agent leases
#                  back INTO ~/.codex — and the mapping is printed.
#                  Default profile: `default`. A home whose refresh_token is
#                  the `hub-managed` placeholder is skipped (the hub owns it).
#                  The hub refreshes it from then on — through an admin node
#                  in a country the provider serves, if the hub's own is not.
#                  --expires-at does not apply (a refresh token rotates).
#   --dry-run      print the plan, send nothing.
#
# One new subscription, signed in and imported with no local copy left behind:
# `fleet account add --provider claude|codex --label <name>` (fleet-account-add.sh,
# issue #2084) — it runs this script against a private temp dir.
#
# Env: CCQUOTA_HUB_URL (required), CCQUOTA_VIEWER_TOKEN or ~/.ccquota/viewer-token
# (the OPERATOR's — the route is operator-only), FLEET_ACCOUNTS_DIR (default
# ~/.config/claude-fleet/accounts), CCQUOTA_FLEET_CODEX_HOMES (default ~/.codex-accounts).
#
# Exit 0 = every selected token imported (skips are not failures, and are
# listed); 1 = at least one import failed (the hub's answer is shown); 2 = usage.
#
# Afterwards nothing on THIS machine changes: the files stay as they are until
# this login's ccquota agent runs with CCQUOTA_FLEET_CREDS=1, leases them back
# and replaces each pool file with the hub marker (mac-a first; mac-b in its own
# window, issue #1463 step 5). A Codex home is likewise left alone until the
# lease rewrites its auth.json with the short-lived half — and because a Codex
# refresh token is single-use, THIS machine stops refreshing that account
# BEFORE the import (log its Codex out, or stop its ccquota agent and let the
# lease replace the home afterwards): the hub may rotate the token as it
# stores it — a hub on a remote credential core refreshes it inside the put —
# and two holders rotate each other out.
set -uo pipefail

usage() { sed -n '2,57p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

PRINCIPAL=pool EXPIRES='' DRY=0 CODEX=0 AUUID='' AUUID_GIVEN=0
LABELS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --principal)  [ -n "${2:-}" ] || usage; PRINCIPAL="$2"; shift 2 ;;
    --expires-at) [ -n "${2:-}" ] || usage; EXPIRES="$2"; shift 2 ;;
    --account-uuid) [ -n "${2:-}" ] || usage; AUUID="$2"; AUUID_GIVEN=1; shift 2 ;;
    --codex)      CODEX=1; shift ;;
    --dry-run)    DRY=1; shift ;;
    -h|--help)    usage ;;
    --*)          printf 'fleet-creds-import: unknown option %s\n' "$1" >&2; usage ;;
    *)            LABELS+=("$1"); shift ;;
  esac
done
if [ "$CODEX" = 1 ] && [ -n "$EXPIRES" ]; then
  printf 'fleet-creds-import: --expires-at does not apply to --codex (a refresh token rotates; nothing to date)\n' >&2; usage
fi
if [ "$CODEX" = 1 ] && [ "$AUUID_GIVEN" = 1 ]; then
  printf 'fleet-creds-import: --account-uuid does not apply to --codex (the hub reads it from the id_token)\n' >&2; usage
fi
if [ "$AUUID_GIVEN" = 1 ] && [ "${#LABELS[@]}" -ne 1 ]; then
  printf 'fleet-creds-import: --account-uuid names ONE label'"'"'s account — name exactly one label\n' >&2; usage
fi
[ "$AUUID" != none ] || AUUID=''
case "$AUUID" in *[!A-Za-z0-9:._-]*) printf 'fleet-creds-import: --account-uuid must be [A-Za-z0-9:._-]\n' >&2; usage ;; esac
# Account association is explicit; never borrow this machine's OAuth identity.
AUUID_NOTE=''

ACCT_DIR="${FLEET_ACCOUNTS_DIR:-${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/accounts}"
CODEX_HOMES="${CCQUOTA_FLEET_CODEX_HOMES:-$HOME/.codex-accounts}"
if [ "$CODEX" = 0 ]; then
  [ -d "$ACCT_DIR" ] || { printf 'fleet-creds-import: no accounts dir %s\n' "$ACCT_DIR" >&2; exit 2; }
fi
command -v python3 >/dev/null 2>&1 || { printf 'fleet-creds-import: python3 is required\n' >&2; exit 2; }
command -v curl    >/dev/null 2>&1 || { printf 'fleet-creds-import: curl is required\n' >&2; exit 2; }

HUB="${CCQUOTA_HUB_URL:-}"
[ -n "$HUB" ] || { printf 'fleet-creds-import: CCQUOTA_HUB_URL is not set\n' >&2; exit 2; }
HUB="${HUB%/}"
# The viewer token where ccquota itself finds it: the env, else ~/.ccquota/viewer-token.
VIEWER="${CCQUOTA_VIEWER_TOKEN:-}"
[ -n "$VIEWER" ] || { [ -r "$HOME/.ccquota/viewer-token" ] && read -r VIEWER < "$HOME/.ccquota/viewer-token"; } || VIEWER=''
if [ -z "$VIEWER" ] && [ "$DRY" = 0 ]; then
  printf 'fleet-creds-import: no viewer token (CCQUOTA_VIEWER_TOKEN or ~/.ccquota/viewer-token) — the route is operator-only\n' >&2
  exit 2
fi

# Default labels: every regular file that is not a .conf / dotfile / backup —
# or, with --codex, the one `default` profile.
if [ "${#LABELS[@]}" -eq 0 ]; then
  if [ "$CODEX" = 1 ]; then
    LABELS+=(default)
  else
    for f in "$ACCT_DIR"/*; do
      [ -f "$f" ] || continue
      l=${f##*/}
      case "$l" in .*|*~|*.conf) continue ;; esac
      LABELS+=("$l")
    done
  fi
fi
[ "${#LABELS[@]}" -gt 0 ] || { printf 'fleet-creds-import: no pool files in %s\n' "$ACCT_DIR" >&2; exit 2; }

# The planner returns a metadata line followed by JSON, captured in shell
# memory. Only the metadata is printed; the JSON goes to curl's stdin.
plan() {
  python3 - "$1" "$2" "$3" "$4" "$AUUID" <<'PY'
import json, os, sys, datetime
path, label, principal, expires, auuid = sys.argv[1:6]
try:
    with open(path, 'rb') as f:
        tok = f.readline().strip().decode('ascii', 'replace')
except OSError as e:
    print('\t' + 'unreadable: ' + e.strerror); sys.exit(0)
if tok.startswith('hub:'):
    print('\talready hub-managed (pool file holds the hub marker)'); sys.exit(0)
if not tok.startswith('sk-ant-oat01-') or len(tok) < 20 or any(c.isspace() for c in tok):
    print('\tnot a `claude setup-token` (sk-ant-oat01-…) file'); sys.exit(0)
if expires:
    exp = expires
    try:
        datetime.datetime.strptime(exp.replace('Z', '+00:00'), '%Y-%m-%dT%H:%M:%S%z')
    except ValueError:
        print('\t--expires-at must be RFC3339, e.g. 2027-10-03T00:00:00Z'); sys.exit(0)
else:
    mt = datetime.datetime.fromtimestamp(os.stat(path).st_mtime, datetime.timezone.utc)
    exp = (mt + datetime.timedelta(days=365)).strftime('%Y-%m-%dT%H:%M:%SZ')
secret = {"setup_token": tok, "expires_at": exp}
if auuid:
    secret["account_uuid"] = auuid
body = {"action": "put", "principal_id": principal, "provider": "claude", "account": label, "secret": secret}
print(exp + '\t')
print(json.dumps(body))
PY
}

# plan_codex <auth.json> <profile> <principal> → stdout: one line "\t<reason>"
# (reason "" = ok, else why this profile is skipped), followed by request JSON.
plan_codex() {
  python3 - "$1" "$2" "$3" <<'PY'
import json, os, sys
path, label, principal = sys.argv[1:4]
try:
    with open(path, 'rb') as f:
        auth = json.load(f)
except OSError as e:
    print('\tunreadable: ' + e.strerror); sys.exit(0)
except ValueError:
    print('\tnot JSON'); sys.exit(0)
tokens = auth.get('tokens') if isinstance(auth, dict) else None
if not isinstance(tokens, dict):
    print('\tno tokens{} in auth.json (not a ChatGPT login — an API-key home has nothing to import)'); sys.exit(0)
rt, acct, idt = tokens.get('refresh_token') or '', tokens.get('account_id') or '', tokens.get('id_token') or ''
if rt == 'hub-managed':
    print('\talready hub-managed (refresh_token is the hub placeholder)'); sys.exit(0)
if not rt or any(c.isspace() for c in rt):
    print('\tno refresh_token in auth.json'); sys.exit(0)
if not acct:
    print('\tno account_id in auth.json (the hub needs it beside the refresh token)'); sys.exit(0)
secret = {"refresh_token": rt, "account_id": acct}
if idt:
    secret["id_token"] = idt
body = {"action": "put", "principal_id": principal, "provider": "codex", "account": label, "secret": secret}
print('\t')
print(json.dumps(body))
PY
}

# codex_auth <profile> → that profile's auth.json path.
codex_auth() {
  if [ "$1" = default ]; then printf '%s/.codex/auth.json' "$HOME"; else printf '%s/%s/auth.json' "$CODEX_HOMES" "$1"; fi
}

# codex_resolve <name> → "<auth.json>\t<hub label>\t<note>" (note "" = the
# plain <codex-homes>/<name> rule). A name ccquota has registered may live
# anywhere — on a one-account machine the only profile is `personal` at
# ~/.codex (issue #1666) — so ask ccquota when it is here. The hub label follows
# the HOME, because the node agent leases a label back into a fixed place:
# `default` → ~/.codex, anything else → <codex-homes>/<label>.
codex_resolve() {
  local name="$1" quota="${FLEET_QUOTA_BIN:-ccquota}" home='' def="$HOME/.codex"
  if [ "$name" != default ] && command -v "$quota" >/dev/null 2>&1; then
    home=$(env -u CODEX_HOME "$quota" codex list --json 2>/dev/null | python3 -c '
import json, sys
name = sys.argv[1]
try:
    rows = json.load(sys.stdin)
except ValueError:
    sys.exit(0)
for r in rows if isinstance(rows, list) else []:
    if isinstance(r, dict) and r.get("name") == name and isinstance(r.get("home"), str):
        print(r["home"]); break
' "$name" 2>/dev/null) || home=''
  fi
  if [ -z "$home" ]; then printf '%s\t%s\t\n' "$(codex_auth "$name")" "$name"; return; fi
  if [ "$home" = "$def" ] || [ "$home" = "$def/" ]; then
    printf '%s\t%s\t%s\n' "$def/auth.json" default "profile $name is ~/.codex → hub label default (the node agent leases it back into ~/.codex)"
  elif [ "$home" = "$CODEX_HOMES/$name" ]; then
    printf '%s\t%s\t\n' "$home/auth.json" "$name"
  else
    printf '%s\t%s\t%s\n' "$home/auth.json" "$name" "profile $name lives at $home; its lease will land in $CODEX_HOMES/$name — register that directory (ccquota codex add $name --codex-home $CODEX_HOMES/$name) once it is hub-managed"
  fi
}

# A Codex (or Claude) refresh token is single-use, and the hub may rotate it
# the moment it is stored — a hub on a remote credential gateway core proves
# a refresh token by refreshing it inside the put (CRED-GATEWAY §5.8, P2b),
# an embedded hub on its next lease (seconds later, issue #1666). So this
# machine stops refreshing the account BEFORE the put, never after: a refresh
# here in between spends the token the hub just stored, or the hub's spends
# this machine's copy. Said once, right before the first put (a run that puts
# nothing says nothing); asked on a terminal, a pipe goes on.
holder_first() {
  [ "$CODEX" = 1 ] && [ "${FLEET_CREDS_IMPORT_NO_HOLDER:-0}" != 1 ] || return 0
  printf 'FIRST stop refreshing the account(s) you import on this machine: the hub may rotate a refresh token as it stores it (a remote credential core does, inside the put), and two holders rotate each other out.\n'
  printf '     Stop this login'"'"'s ccquota agent (or log this machine'"'"'s Codex out of the account) now; afterwards let the lease replace the home — CCQUOTA_FLEET_CREDS=1 in %s/node.env.\n' "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}"
  if [ -t 0 ] && [ -t 1 ]; then
    printf 'Stopped? import now [y/N] '
    read -r yn || yn=''
    case "$yn" in y|Y|yes) ;; *) printf 'nothing imported\n'; exit 1 ;; esac
  fi
}
warned=0

ok=0 failed=0 skipped=0
for l in ${LABELS[@]+"${LABELS[@]}"}; do
  case "$l" in
    ''|.*|*/*|*~|*.conf) printf 'skip   %-14s not a pool label\n' "$l"; skipped=$((skipped+1)); continue ;;
  esac
  if [ "$CODEX" = 1 ]; then
    res=$(codex_resolve "$l"); kind=refresh_token
    f=${res%%	*}; rest=${res#*	}; label=${rest%%	*}; note=${rest#*	}
    [ -z "$note" ] || printf 'note   %-14s %s\n' "$l" "$note"
    [ -f "$f" ] || { printf 'skip   %-14s no %s\n' "$l" "$f"; skipped=$((skipped+1)); continue; }
    line=$(plan_codex "$f" "$label" "$PRINCIPAL") || { printf 'FAIL   %-14s could not read it\n' "$l"; failed=$((failed+1)); continue; }
    exp=''
    [ "$label" = "$l" ] || l="$l → $label"
  else
    f="$ACCT_DIR/$l"; kind=setup_token
    [ -f "$f" ] || { printf 'skip   %-14s no such pool file\n' "$l"; skipped=$((skipped+1)); continue; }
    line=$(plan "$f" "$l" "$PRINCIPAL" "$EXPIRES") || { printf 'FAIL   %-14s could not read it\n' "$l"; failed=$((failed+1)); continue; }
    exp=${line%%	*}
    [ -z "$AUUID" ] || printf 'uuid   %-14s account %s%s\n' "$l" "$AUUID" "${AUUID_NOTE:+ ($AUUID_NOTE)}"
  fi
  payload=''
  case "$line" in *$'\n'*) payload=${line#*$'\n'}; line=${line%%$'\n'*} ;; esac
  why=${line#*	}
  if [ -n "$why" ]; then printf 'skip   %-14s %s\n' "$l" "$why"; skipped=$((skipped+1)); continue; fi
  if [ "$DRY" = 1 ]; then
    printf 'would  %-14s → %s · %s · %s%s%s\n' "$l" "$HUB" "$PRINCIPAL" "$kind" "${exp:+ · expires $exp}" "${EXPIRES:+ (given)}"
    ok=$((ok+1)); continue
  fi
  [ "$warned" = 1 ] || { holder_first; warned=1; }
  code=$(printf '%s' "$payload" | curl -sS -m 30 -o /dev/null -w '%{http_code}' \
           -H @<(printf 'Authorization: Bearer %s\n' "$VIEWER") -H 'Content-Type: application/json' \
           --data-binary @- "$HUB/v1/fleet/credentials" 2>/dev/null) || code=000
  unset payload
  if [ "$code" = 200 ]; then
    printf 'put    %-14s → %s · %s%s%s\n' "$l" "$PRINCIPAL" "$kind" "${exp:+ · expires $exp}" "${EXPIRES:+ (given)}"
    ok=$((ok+1))
  else
    # Never echo an upstream body: an error response may contain a secret.
    printf 'FAIL   %-14s HTTP %s (import refused)\n' "$l" "$code" >&2
    failed=$((failed+1))
  fi
done

if [ "$DRY" = 1 ]; then
  printf 'dry-run: %d would be imported, %d skipped — nothing sent\n' "$ok" "$skipped"
else
  printf '%d imported, %d skipped, %d failed → %s/credentials\n' "$ok" "$skipped" "$failed" "$HUB"
  # FLEET_CREDS_IMPORT_NO_HOLDER=1: `fleet account add` (issue #2084) signed the
  # account into a temp home it deletes right after — nothing here refreshes it.
  if [ "$CODEX" = 1 ] && [ "$ok" -gt 0 ] && [ "${FLEET_CREDS_IMPORT_NO_HOLDER:-0}" != 1 ]; then
    # The moment it matters (issue #1666): on 2026-10-04 the hub rotated an
    # imported token 23 s after the import and this machine's own ccquota
    # auto-refresh, 10 h later, was refused with the stale copy — the login
    # read reauth_required until a re-login.
    printf 'This machine'"'"'s copy of the imported refresh token is stale now or within seconds: the hub rotated it as it stored it (a remote credential core), or rotates it on its next lease. Keep this machine from refreshing it.\n'
    printf '     Let the lease replace the home — CCQUOTA_FLEET_CREDS=1 in %s/node.env, restart ccquota agent — or log this machine'"'"'s Codex out of it.\n' "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}"
  fi
fi
[ "$failed" -eq 0 ] || exit 1
exit 0
