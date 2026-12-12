#!/bin/bash
# hub-switch-rejoin-e2e-selftest.sh — a managed, trusted machine switches hubs
# and its logins follow with NO browser, against two REAL hubs (`ccquota hub`,
# SQLite, 127.0.0.1). Nothing here is a simulated join: every token is one a hub
# minted, every refusal one a hub answered.
#
#   bin/hub-switch-rejoin-e2e-selftest.sh [--ccquota <the hub's ccquota, built from tokenledger/hub>]
#
#   A. the old road's wall, for real: the login's own `fleet-login.py node-pass`
#      against the NEW hub — a device key that hub never saw ⇒ exit 3
#      (unknown_device). This is what stopped a live hub switch: the new hub
#      knows neither the login's device nor an endpoint bound to it, and a fresh
#      enrollment under a trusted machine's name is refused (trusted_name).
#   B. the fix: the machine (joined to the new hub with a TRUSTED code) runs
#      `fleet-node-supervisor.py account adopt <login> --rejoin`; the machine
#      vouches for its own login (POST /v1/node/login-token) and the new hub
#      mints the login's token. The token answers on the new hub as that login
#      on that machine; logins/<login>.env holds it with the NEW hub's address;
#      the login's fleet.conf hub lines follow (only those lines, a .bak beside).
#   C. a second rejoin reissues the SAME endpoint (no second node per switch).
#   D. a machine the new hub does NOT trust: the machine's road is refused (403),
#      the login's own device road is tried and refused — rc 1, both named,
#      nothing written.
#   E. another trusted machine cannot speak for the first one's login: its ask
#      for the same login name gets an endpoint on ITSELF.
#
# The selftest gate has no hub binary: without one this SKIPs (exit 0); CI's
# client-e2e job builds it and runs this (docs/dev/CREDGATE-CUTOVER.md «换 hub»
# is the rehearsal's runbook).
#
# Drives: bin/fleet-node-supervisor.py (account_rejoin, machine_login_token,
# login_conf_follow_hub), bin/fleet-login.py (node-pass), the hub's
# /v1/fleet/join-codes, /v1/node/join, /v1/node/login-token, /v1/node/self.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd -P)"
CCQ="${HUB_SWITCH_E2E_CCQUOTA:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --ccquota) CCQ="${2:-}"; shift ;;
    -h|--help) sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) printf 'hub-switch-e2e: unknown argument %s\n' "$1" >&2; exit 2 ;;
  esac
  shift
done
if [ -z "$CCQ" ] || [ ! -x "$CCQ" ]; then
  printf 'hub-switch-e2e: no ccquota to run the hubs (--ccquota / HUB_SWITCH_E2E_CCQUOTA) — SKIP (CI client-e2e builds one and runs this)\n' >&2
  exit 0
fi
for c in curl python3 ssh-keygen; do
  command -v "$c" >/dev/null 2>&1 || { printf 'hub-switch-e2e: %s not installed — SKIP\n' "$c" >&2; exit 0; }
done

WORK=$(mktemp -d "${TMPDIR:-/tmp}/hub-switch-e2e.XXXXXX") || exit 2
PIDS=""
cleanup() { for p in $PIDS; do kill "$p" 2>/dev/null; done; wait 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT
fails=0
pass() { printf 'PASS %s\n' "$1"; }
red() { printf 'FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/    /' | head -n 20; fails=$((fails + 1)); }
die() { red "$1" "${2:-}"; exit 1; }
jget() { python3 -c 'import json,sys
d=json.load(sys.stdin)
for k in sys.argv[1].split("."): d=d[k] if isinstance(d,dict) else d[int(k)]
print(d)' "$1"; }
freeport() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'; }
VT="vt-$RANDOM$RANDOM$RANDOM"
# the operator's calls: the token rides a header from stdin, never an argv
api() { printf 'Authorization: Bearer %s\n' "$VT" | curl -fsS -m 10 -H @- "$@"; }

hub_start() {  # <name> → prints the URL
  local port; port=$(freeport)
  [ -f "$WORK/ca-$1" ] || ssh-keygen -q -t ed25519 -N '' -C "hub-switch-e2e-$1" -f "$WORK/ca-$1" || return 1
  env CCQUOTA_FLEET=1 CCQUOTA_VIEWER_TOKEN="$VT" CCQUOTA_FLEET_SSH_CA_KEY="$WORK/ca-$1" CCQUOTA_SESSION_SECRET="hs-$RANDOM$RANDOM$RANDOM" \
      CCQUOTA_FLEET_PUBLIC_URL="http://127.0.0.1:$port" CCQUOTA_FLEET_STABLE_REPO=off \
    "$CCQ" hub --addr "127.0.0.1:$port" --db "$WORK/$1.db" >"$WORK/$1.log" 2>&1 &
  PIDS="$PIDS $!"
  local n=100
  while [ "$n" -gt 0 ]; do
    curl -fs -m 2 -o /dev/null "http://127.0.0.1:$port/healthz" && { echo "http://127.0.0.1:$port"; return 0; }
    sleep 0.2; n=$((n - 1))
  done
  return 1
}
# join <hub> <hostname> <os_user> <trusted true|false> → the join's JSON
join() {
  local jc
  jc=$(api -X POST -H 'Content-Type: application/json' -d "{\"trusted\":$4}" "$1/v1/fleet/join-codes" | jget code) || return 1
  curl -fsS -m 10 -H 'Content-Type: application/json' -X POST \
    -d "{\"code\":\"$jc\",\"hostname\":\"$2\",\"os_user\":\"$3\"}" "$1/v1/node/join"
}

OLD=$(hub_start old) || die 'the old hub never answered /healthz' "$(tail -n 5 "$WORK/old.log")"
NEW=$(hub_start new) || die 'the new hub never answered /healthz' "$(tail -n 5 "$WORK/new.log")"

# ---- the machine before the switch: root and one login, both on the old hub --
L=tenant1
OLDLOGIN=$(join "$OLD" mach-a "$L" true | jget token) || die 'the old hub would not enroll the login'
# ---- the switch: the machine joins the NEW hub with a trusted code ----------
MJ=$(join "$NEW" mach-a root true) || die 'the new hub would not enroll the machine' "$(tail -n 5 "$WORK/new.log")"
MTOK=$(printf '%s' "$MJ" | jget token)

# the sandbox machine: a state dir, the login's home, a fake passwd for it
S="$WORK/state"; H="$WORK/home-$L"
mkdir -p "$S/logins" "$H/.config/claude-fleet" "$H/.ssh"
chmod 700 "$S" "$S/logins"
printf 'CCQUOTA_HUB_URL=%s\nCCQUOTA_TOKEN=%s\n' "$NEW" "$MTOK" > "$S/machine.env"
printf '%s\n' "$NEW" > "$S/hub-url"
printf 'CCQUOTA_HUB_URL=%s\nCCQUOTA_TOKEN=%s\nCCQUOTA_FLEET=1\n' "$OLD" "$OLDLOGIN" > "$S/logins/$L.env"
chmod 600 "$S/machine.env" "$S/logins/$L.env"
python3 -c 'import json,sys,time; json.dump({sys.argv[2]: {"managed": True, "since": time.time()}}, open(sys.argv[1], "w"))' \
  "$S/accounts.json" "$L"
python3 -c 'import json,os,sys; json.dump({sys.argv[2]: {"uid": os.getuid(), "gid": os.getgid(), "home": sys.argv[3]}}, open(sys.argv[1], "w"))' \
  "$WORK/passwd.json" "$L" "$H"
printf '# the login'"'"'s own settings\nexport CCQUOTA_HUB_URL="%s"\nexport FLEET_SHELL=1\nexport FLEET_HUB_URL="%s"\n' "$OLD" "$OLD" \
  > "$H/.config/claude-fleet/fleet.conf"
chmod 600 "$H/.config/claude-fleet/fleet.conf"
ssh-keygen -q -t ed25519 -N '' -C hub-switch-e2e -f "$H/.ssh/fleet-cert" || die 'ssh-keygen made no device key'

sup() {  # the supervisor as the root daemon would run it, sandboxed
  env FLEET_NODE_TEST=1 FLEET_NODE_STATE="$S" FLEET_NODE_PASSWD="$WORK/passwd.json" \
      FLEET_NODE_LOGIN_PY="$BIN/fleet-login.py" FLEET_CREDSEP_ROOT_BASE="$WORK/cred" \
      FLEET_NODE_LOG="$WORK/log" FLEET_NODE_RUNTIME="$BIN/.." \
    python3 -I "$BIN/fleet-node-supervisor.py" "$@"
}
envval() { sed -n "s/^$2=//p" "$1" | head -n 1; }

# ---- A. the login's own road against the new hub: the real wall --------------
out=$(cd "$H" && env -i PATH="$PATH" HOME="$H" USER="$L" python3 -I "$BIN/fleet-login.py" node-pass \
        --hub "$NEW" --out "$WORK/pass.json" 2>&1); rc=$?
if [ "$rc" = 3 ] && printf '%s' "$out" | grep -q 'not registered'; then
  pass "A the login's own node-pass on the new hub: exit 3 (unknown_device) — the wall a hub switch hits"
else
  red "A node-pass on the new hub answered rc=$rc (want 3, unknown_device)" "$out"
fi

# ---- B. the fix: the machine vouches, the login follows -------------------
out=$(sup account adopt "$L" --rejoin 2>&1); rc=$?
NTOK=$(envval "$S/logins/$L.env" CCQUOTA_TOKEN)
NHUB=$(envval "$S/logins/$L.env" CCQUOTA_HUB_URL)
self=$(printf 'Authorization: Bearer %s\n' "$NTOK" | curl -fsS -m 10 -H @- "$NEW/v1/node/self" 2>&1)
if [ "$rc" = 0 ] && printf '%s' "$out" | grep -q 'the machine vouched' && [ "$NHUB" = "$NEW" ] \
   && [ -n "$NTOK" ] && [ "$NTOK" != "$OLDLOGIN" ] && [ -n "$self" ]; then
  pass "B account adopt --rejoin: the machine vouched, the new hub's token answers /v1/node/self, logins/$L.env names the new hub"
else
  red "B the rejoin (rc=$rc)" "$out
hub in logins env: $NHUB
self: $self"
fi
EP1=$(printf '%s' "$self" | jget endpoint_id 2>/dev/null)
conf="$H/.config/claude-fleet/fleet.conf"
if grep -qx "export CCQUOTA_HUB_URL=\"$NEW\"" "$conf" && grep -qx "export FLEET_HUB_URL=\"$NEW\"" "$conf" \
   && grep -qx 'export FLEET_SHELL=1' "$conf" && ls "$conf".bak-rejoin-* >/dev/null 2>&1 \
   && grep -q "$OLD" "$conf".bak-rejoin-*; then
  pass "B the login's fleet.conf: both hub lines on the new hub, the other line kept, the old file beside it"
else
  red "B the login's fleet.conf did not follow" "$(cat "$conf"; ls -la "$H/.config/claude-fleet")"
fi

# ---- C. a second rejoin: the same endpoint, a new token ----------------------
out=$(sup account adopt "$L" --rejoin 2>&1); rc=$?
T2=$(envval "$S/logins/$L.env" CCQUOTA_TOKEN)
EP2=$(printf 'Authorization: Bearer %s\n' "$T2" | curl -fsS -m 10 -H @- "$NEW/v1/node/self" 2>/dev/null | jget endpoint_id 2>/dev/null)
if [ "$rc" = 0 ] && [ -n "$EP1" ] && [ "$EP1" = "$EP2" ] && [ "$T2" != "$NTOK" ]; then
  pass "C a second rejoin reissues the same endpoint ($EP1)"
else
  red "C a second rejoin (rc=$rc): endpoint $EP1 → ${EP2:-none}" "$out"
fi

# ---- D. a machine the new hub does not trust ---------------------------------
UJ=$(join "$NEW" mach-u root false) || die 'the new hub would not enroll the untrusted machine'
printf 'CCQUOTA_HUB_URL=%s\nCCQUOTA_TOKEN=%s\n' "$NEW" "$(printf '%s' "$UJ" | jget token)" > "$S/machine.env"
before=$(cat "$S/logins/$L.env")
out=$(sup account adopt "$L" --rejoin 2>&1); rc=$?
if [ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'not a trusted machine' && printf '%s' "$out" | grep -q 'device key' \
   && [ "$(cat "$S/logins/$L.env")" = "$before" ]; then
  pass "D an untrusted machine: the machine's road refused (403), the device road refused, nothing written"
else
  red "D the untrusted machine (rc=$rc)" "$out"
fi

# ---- E. another trusted machine cannot speak for mach-a's login --------------
BJ=$(join "$NEW" mach-b root true) || die 'the new hub would not enroll mach-b'
BT=$(printf '%s' "$BJ" | jget token)
ans=$(printf 'Authorization: Bearer %s\n' "$BT" | curl -fsS -m 10 -H @- -H 'Content-Type: application/json' \
        -X POST -d "{\"login\":\"$L\",\"machine\":\"mach-a\"}" "$NEW/v1/node/login-token" 2>&1)
if [ "$(printf '%s' "$ans" | jget machine 2>/dev/null)" = mach-b ] && [ "$(printf '%s' "$ans" | jget endpoint_id 2>/dev/null)" != "$EP1" ]; then
  pass "E mach-b asking for $L gets mach-b's own endpoint, never mach-a's"
else
  red "E mach-b's ask for mach-a's login" "$(printf '%s' "$ans" | sed 's/"token":"[^"]*"/"token":"<redacted>"/')"
fi

[ "$fails" = 0 ] || { printf 'hub-switch-e2e: %d red\n' "$fails"; exit 1; }
printf 'hub-switch-e2e: all green\n'
