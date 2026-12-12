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
#   B. the fix: the machine (joined to the new hub with a TRUSTED code, its
#      machine key registered there) runs `fleet-node-supervisor.py account
#      adopt <login> --rejoin`; the machine vouches for its own login (POST
#      /v1/node/login-token, signed with machine.key) and the new hub
#      mints the login's token. The token answers on the new hub as that login
#      on that machine; logins/<login>.env holds it with the NEW hub's address;
#      the login's fleet.conf hub lines follow (only those lines, a .bak beside).
#   C. a second rejoin reissues the SAME endpoint (no second node per switch).
#   D. a machine the new hub does NOT trust: the machine's road is refused (403),
#      the login's own device road is tried and refused — rc 1, both named in
#      the LAST line (what `fleet node install` shows, REPORT-3 F2), nothing
#      written.
#   E. another trusted machine cannot speak for the first one's login: its ask
#      for the same login name gets an endpoint on ITSELF.
#   F. the name is anybody's to report: an endpoint enrolled as the SAME
#      machine/root with an untrusted code, signing with its own key, is
#      refused (403); the real machine's bare token, unsigned, is refused (401).
#   G. a SEPARATED login (its token only in the credential store, no
#      logins/<login>.env): `account follow-hub` — what every `fleet node
#      install` runs — moves the store's node.env to the new hub with the new
#      token (credsep setenv --hub-switch); a second run has nothing to follow.
#   H. back to the OLD hub (a hub switch rolled back, REPORT-3 F1): the
#      machine's earlier root endpoint there is still live, so its key is taken
#      (409 key_taken — set aside, a new one registered) and the vouch door is
#      409 root_twin, naming the twin (id · enrolled · last heard) and the hub.
#      A thief holding the set-aside key with an untrusted code of its own, or
#      replaying the machine's captured proof, is refused (403); a proof made
#      for another endpoint or another hub does not verify; an earlier endpoint
#      heard from a moment ago (a real hello on /v1/node/connect) is refused; a
#      hub up less than 2 min answers 503 (it has heard nobody yet). `account
#      follow-hub` alone names the twins and retires nothing (a clone holds the
#      same name and key); naming the wrong twin retires nothing; with
#      --retire-previous=<the earlier endpoint's id> (the operator's word) it
#      proves that one is the machine's own (the set-aside key signs, bound to
#      machine.env's hub and the new endpoint): the hub retires it alone (its
#      token 401) and the other twin stays; once that one is gone too the
#      logins follow back; a login the managed machine vouched for is a managed
#      node (F8). The leg waits out the hub's first 2 minutes.
#
# The selftest gate has no hub binary: without one this SKIPs (exit 0); CI's
# client-e2e job builds it and runs this (docs/dev/CREDGATE-CUTOVER.md «换 hub»
# is the rehearsal's runbook).
#
# Drives: bin/fleet-node-supervisor.py (account_rejoin, machine_login_token,
# login_conf_follow_hub, account_follow_hub), bin/fleet-credsep.py (setenv
# --hub-switch), bin/fleet_node_sig.py, bin/fleet-login.py (node-pass), the hub's
# /v1/fleet/join-codes, /v1/fleet/nodes/join-codes, /v1/node/join, /v1/node/key,
# /v1/node/login-token, /v1/node/retire-previous, /v1/node/self, /v1/node/connect;
# retire_previous, fleet_node_sig.retire_proof.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd -P)"
CCQ="${HUB_SWITCH_E2E_CCQUOTA:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --ccquota) CCQ="${2:-}"; shift ;;
    -h|--help) sed -n '2,62p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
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

SIG="$BIN/fleet_node_sig.py"
# mkey <key file> <hub> <token> — a machine key made, registered with the hub
# (POST /v1/node/key, its proof), and <key>.ok written as the node program does
mkey() {
  python3 -I "$SIG" keygen "$1" >/dev/null || return 1
  python3 -I "$SIG" register-body "$1" > "$1.req" || return 1
  printf 'Authorization: Bearer %s\n' "$3" \
    | curl -fsS -m 10 -o /dev/null -H @- -H 'Content-Type: application/json' -X POST --data-binary @"$1.req" "$2/v1/node/key" || return 1
  rm -f "$1.req"
  printf '%s %s\n' "$(python3 -I "$SIG" keyid "$1")" "$2" > "$1.ok"
}
# signed <key file> <url> → the FleetSig header for one POST
signed() { python3 -I "$SIG" auth "$1" POST "$2"; }

OLD=$(hub_start old) || die 'the old hub never answered /healthz' "$(tail -n 5 "$WORK/old.log")"
OLD_T0=$(date +%s)   # leg H: the retire door opens only once the hub has been up RetirePreviousQuiet (2 min)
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
mkey "$S/machine.key" "$NEW" "$MTOK" || die 'the new hub would not take the machine key' "$(tail -n 5 "$WORK/new.log")"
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

# ---- F. the name is anybody's: a twin enrolled as mach-a/root ----------------
TJ=$(join "$NEW" mach-a root false) || die 'the new hub would not enroll the twin'
TT=$(printf '%s' "$TJ" | jget token)
mkey "$WORK/twin.key" "$NEW" "$TT" || die 'the new hub would not take the twin'"'"'s key'
code=$(printf 'Authorization: %s\n' "$(signed "$WORK/twin.key" "$NEW/v1/node/login-token")" | curl -sS -m 10 -o "$WORK/twin.out" -w '%{http_code}' \
         -H @- -H 'Content-Type: application/json' -X POST -d "{\"login\":\"$L\"}" "$NEW/v1/node/login-token")
bare=$(printf 'Authorization: Bearer %s\n' "$MTOK" | curl -sS -m 10 -o /dev/null -w '%{http_code}' \
         -H @- -H 'Content-Type: application/json' -X POST -d "{\"login\":\"$L\"}" "$NEW/v1/node/login-token")
if [ "$code" = 403 ] && [ "$bare" = 401 ]; then
  pass "F a twin under mach-a's name with an untrusted code, signing its own key: 403; mach-a's bare token, unsigned: 401"
else
  red "F the twin = $code (want 403), the bare token = $bare (want 401)" "$(cat "$WORK/twin.out" 2>/dev/null)"
fi
# the operator retires the twin (its own door: the node leaves), or mach-a stays refused (two programs, one name)
printf 'Authorization: %s\n' "$(python3 -I "$SIG" auth "$WORK/twin.key" POST "$NEW/v1/node/leave")" \
  | curl -fsS -m 10 -o /dev/null -H @- -X POST "$NEW/v1/node/leave" 2>/dev/null \
  || printf 'Authorization: Bearer %s\n' "$TT" | curl -fsS -m 10 -o /dev/null -H @- -X POST "$NEW/v1/node/leave" 2>/dev/null

# ---- G. a separated login: only its credential store holds its token ---------
L2=tenant2; H2="$WORK/home-$L2"; C2="$H2/.config/claude-fleet"; R2="$WORK/cred/$L2"
OLD2=$(join "$OLD" mach-a "$L2" true | jget token) || die 'the old hub would not enroll the separated login'
mkdir -p "$C2" "$R2"; chmod 700 "$R2"
printf '{"login": "%s"}\n' "$L2" > "$R2/meta.json"
printf '# store\nCCQUOTA_HUB_URL=%s\nCCQUOTA_TOKEN=%s\nCCQUOTA_FLEET=1\n' "$OLD" "$OLD2" > "$R2/node.env"
chmod 600 "$R2/node.env"
ln -s "$R2/node.env" "$C2/node.env"
printf '{"login": "%s", "run": "%s"}\n' "$L2" "$WORK/run-$L2" > "$C2/credsep.json"
printf 'export FLEET_HUB_URL="%s"\n' "$OLD" > "$C2/fleet.conf"; chmod 600 "$C2/fleet.conf"
python3 -c 'import json,os,sys; p=sys.argv[1]; d=json.load(open(p)); d[sys.argv[2]]={"uid": os.getuid(), "gid": os.getgid(), "home": sys.argv[3]}; json.dump(d, open(p, "w"))' \
  "$WORK/passwd.json" "$L2" "$H2"
out=$(FLEET_CREDSEP_TEST=1 FLEET_CREDSEP_RUN_BASE="$WORK/run" FLEET_CREDSEP_LOG_BASE="$WORK/clog" sup account follow-hub 2>&1); rc=$?
ST=$(envval "$R2/node.env" CCQUOTA_TOKEN)
gself=$(printf 'Authorization: Bearer %s\n' "$ST" | curl -fsS -m 10 -H @- "$NEW/v1/node/self" 2>&1)
if [ "$rc" = 0 ] && printf '%s' "$out" | grep -qx "follow-hub: $L2 ok" && [ "$(envval "$R2/node.env" CCQUOTA_HUB_URL)" = "$NEW" ] \
   && [ -n "$ST" ] && [ "$ST" != "$OLD2" ] && [ -n "$gself" ] && [ -L "$C2/node.env" ] && [ ! -e "$S/logins/$L2.env" ] \
   && grep -qx "export FLEET_HUB_URL=\"$NEW\"" "$C2/fleet.conf" && ! printf '%s' "$out" | grep -q "follow-hub: $L "; then
  pass "G follow-hub: the separated login's store node.env on the new hub with its new token (answers /v1/node/self), still a link; $L (already there) untouched"
else
  red "G follow-hub for a separated login (rc=$rc)" "$(printf '%s' "$out" | sed 's/ccq_[A-Za-z0-9_-]*/<redacted>/g')
store hub: $(envval "$R2/node.env" CCQUOTA_HUB_URL)"
fi
out=$(FLEET_CREDSEP_TEST=1 FLEET_CREDSEP_RUN_BASE="$WORK/run" FLEET_CREDSEP_LOG_BASE="$WORK/clog" sup account follow-hub 2>&1); rc=$?
if [ "$rc" = 0 ] && ! printf '%s' "$out" | grep -q '^follow-hub:'; then
  pass "G a second follow-hub: every login on the machine's hub, nothing to do"
else
  red "G the second follow-hub (rc=$rc)" "$out"
fi

# ---- H. back to the old hub: the machine's own earlier endpoint ---------------
# mach-a was on the OLD hub before with the key it holds now (K1): that root
# endpoint is still live there. Going back is a new join; K1 is taken by the
# earlier endpoint (409 key_taken), so the machine sets K1 aside and registers
# K2 — and the vouch door answers 409 root_twin until the earlier endpoint goes.
# Told so (--retire-previous), follow-hub proves it is its own (K1 signs, bound
# to this hub and the new endpoint) and the hub retires it; the logins follow.
# (REPORT-3 F1; #5937 review M1: never without the operator's word)
mjoin() {  # <hub> <hostname> → a managed, trusted machine's join JSON (the 托管 route)
  local jc
  jc=$(api -X POST -H 'Content-Type: application/json' -d '{"kind":"fixed"}' "$1/v1/fleet/nodes/join-codes" | jget code) || return 1
  curl -fsS -m 10 -H 'Content-Type: application/json' -X POST \
    -d "{\"code\":\"$jc\",\"hostname\":\"$2\",\"os_user\":\"root\"}" "$1/v1/node/join"
}
EJ=$(mjoin "$OLD" mach-a) || die 'the old hub would not enroll mach-a the first time'
ET=$(printf '%s' "$EJ" | jget token); EEP=$(printf '%s' "$EJ" | jget endpoint_id)
python3 -I "$SIG" register-body "$S/machine.key" > "$WORK/k1.req"
printf 'Authorization: Bearer %s\n' "$ET" | curl -fsS -m 10 -o /dev/null -H @- -H 'Content-Type: application/json' -X POST \
  --data-binary @"$WORK/k1.req" "$OLD/v1/node/key" || die 'the old hub would not take K1 for the earlier endpoint'
# a second earlier endpoint under the same name (K0), one that is still talking
# to the hub: it says hello on the real control channel just before its proof
HJ=$(mjoin "$OLD" mach-a) || die 'the old hub would not enroll the talking twin'
HT=$(printf '%s' "$HJ" | jget token); HEP=$(printf '%s' "$HJ" | jget endpoint_id)
mkey "$WORK/k0.key" "$OLD" "$HT" || die 'the old hub would not take K0'
hello() {  # <hub> — the node's hello on /v1/node/connect (its token on stdin), then close
  python3 -I -c '
import base64, json, os, socket, struct, sys, urllib.parse
u = urllib.parse.urlparse(sys.argv[1]); tok = sys.stdin.readline().strip()
s = socket.create_connection((u.hostname, u.port or 80), timeout=10)
s.sendall(("GET /v1/node/connect HTTP/1.1\r\nHost: %s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
           "Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\nAuthorization: Bearer %s\r\n\r\n"
           % (u.netloc, base64.b64encode(os.urandom(16)).decode(), tok)).encode())
head = b""
while b"\r\n\r\n" not in head:
    c = s.recv(4096)
    if not c:
        break
    head += c
if b" 101 " not in head.split(b"\r\n", 1)[0]:
    sys.exit("no upgrade: %r" % head.split(b"\r\n", 1)[0])
msg = json.dumps({"type": "hello", "op_id": "e2e-hello", "proto": 1, "payload": {"heartbeat_ms": 30000}}).encode()
mask = os.urandom(4)
hdr = bytes([0x81, 0x80 | len(msg)]) if len(msg) < 126 else bytes([0x81, 0x80 | 126]) + struct.pack(">H", len(msg))
s.sendall(hdr + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(msg)))
s.recv(65536)                                   # the welcome
s.sendall(bytes([0x88, 0x80]) + os.urandom(4))  # close
s.close()' "$1"
}
RJ=$(mjoin "$OLD" mach-a) || die 'the old hub would not enroll mach-a again'
RT=$(printf '%s' "$RJ" | jget token); REP=$(printf '%s' "$RJ" | jget endpoint_id)
taken=$(printf 'Authorization: Bearer %s\n' "$RT" | curl -sS -m 10 -o "$WORK/k1.out" -w '%{http_code}' -H @- \
          -H 'Content-Type: application/json' -X POST --data-binary @"$WORK/k1.req" "$OLD/v1/node/key")
if [ "$taken" = 409 ] && grep -q '"key_taken"' "$WORK/k1.out"; then
  pass "H back on the old hub: K1 is the earlier endpoint's (409 key_taken)"
else
  red "H registering K1 for the return = $taken (want 409 key_taken)" "$(cat "$WORK/k1.out")"
fi
# what install / the node program does on key_taken: K1 aside, K2 made and registered
k1="$S/machine.key.old-$(date +%s)"
mv "$S/machine.key" "$k1"; rm -f "$S/machine.key.ok"
cp "$k1" "$WORK/stolen-k1.key"   # a copy someone else got hold of (a backup tar)
printf 'CCQUOTA_HUB_URL=%s\nCCQUOTA_TOKEN=%s\n' "$OLD" "$RT" > "$S/machine.env"
printf '%s\n' "$OLD" > "$S/hub-url"
mkey "$S/machine.key" "$OLD" "$RT" || die 'the old hub would not take K2'
# the wall the rehearsal hit: the vouch door is 409 root_twin while the earlier one is live
code=$(printf 'Authorization: %s\n' "$(signed "$S/machine.key" "$OLD/v1/node/login-token")" | curl -sS -m 10 -o "$WORK/twin409.out" -w '%{http_code}' \
         -H @- -H 'Content-Type: application/json' -X POST -d "{\"login\":\"$L\"}" "$OLD/v1/node/login-token")
hubs=$(python3 -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1])).get("hubs") or []))' "$WORK/twin409.out" 2>/dev/null)
named=$(python3 -c 'import json,sys; print(",".join(sorted(t["endpoint_id"] for t in json.load(open(sys.argv[1]))["twins"] if t.get("enrolled_at"))))' \
          "$WORK/twin409.out" 2>/dev/null)
want=$(printf '%s\n%s\n' "$EEP" "$HEP" | sort | paste -sd, -)
if [ "$code" = 409 ] && grep -q '"root_twin"' "$WORK/twin409.out" && [ "$named" = "$want" ] && [ "$hubs" = "$OLD" ]; then
  pass "H the vouch door beside the earlier endpoints: 409 root_twin, naming both twins (id · enrolled) and the hub's own address"
else
  red "H the vouch door = $code, twins [$named], hubs [$hubs] (want 409 root_twin naming $want, hubs $OLD)" "$(cat "$WORK/twin409.out")"
fi

# a thief with the stolen K1 and a code of their own (untrusted): refused before any proof is read
XJ=$(join "$OLD" mach-a root false) || die 'the old hub would not enroll the thief'
XT=$(printf '%s' "$XJ" | jget token); XEP=$(printf '%s' "$XJ" | jget endpoint_id)
mkey "$WORK/thief.key" "$OLD" "$XT" || die 'the old hub would not take the thief'"'"'s key'
rp_body() {  # <set-aside key>[,<key>…] <asker endpoint id> [<hub>] [<named id>] → the request body
  python3 -I -c 'import json,sys; sys.path.insert(0, sys.argv[1]); import fleet_node_sig as s
print(json.dumps({"endpoint_id": sys.argv[3], "retire": [sys.argv[5]],
                  "proofs": [s.retire_proof(k, sys.argv[4], sys.argv[3]) for k in sys.argv[2].split(",")]}))' \
    "$BIN" "$1" "$2" "${3:-$OLD}" "${4:-$EEP}"
}
rp_post() {  # <signing key> <body file> → the HTTP status; the answer in $WORK/rp.out
  printf 'Authorization: %s\n' "$(signed "$1" "$OLD/v1/node/retire-previous")" | curl -sS -m 10 -o "$WORK/rp.out" -w '%{http_code}' \
    -H @- -H 'Content-Type: application/json' -X POST --data-binary @"$2" "$OLD/v1/node/retire-previous"
}
rp_body "$WORK/stolen-k1.key" "$XEP" > "$WORK/rp-thief.json"
t1=$(rp_post "$WORK/thief.key" "$WORK/rp-thief.json")
# the machine's own proof, captured on the wire, replayed by the thief for itself
rp_body "$k1" "$REP" > "$WORK/rp-captured.json"
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); d["endpoint_id"]=sys.argv[2]; json.dump(d, open(sys.argv[1], "w"))' \
  "$WORK/rp-captured.json" "$XEP"
t2=$(rp_post "$WORK/thief.key" "$WORK/rp-captured.json")
alive=$(printf 'Authorization: Bearer %s\n' "$ET" | curl -sS -m 10 -o /dev/null -w '%{http_code}' -H @- "$OLD/v1/node/self")
if [ "$t1" = 403 ] && [ "$t2" = 403 ] && [ "$alive" = 200 ]; then
  pass "H a thief with the stolen K1 (an untrusted code of its own): 403, and with the machine's captured proof: 403 — the earlier endpoint still live"
else
  red "H the thief: own proof $t1, captured proof $t2 (want 403, 403); earlier endpoint /v1/node/self $alive (want 200)" "$(cat "$WORK/rp.out")"
fi
printf 'Authorization: Bearer %s\n' "$XT" | curl -fsS -m 10 -o /dev/null -H @- -X POST "$OLD/v1/node/leave" 2>/dev/null

# a hub that started a moment ago has heard nobody yet: the door says so (503)
rp_body "$k1" "$REP" > "$WORK/rp-early.json"
t0=$(rp_post "$S/machine.key" "$WORK/rp-early.json")
if [ "$t0" = 503 ] && grep -q 'restarted' "$WORK/rp.out" && [ "$(printf 'Authorization: Bearer %s\n' "$ET" | curl -sS -m 10 -o /dev/null -w '%{http_code}' -H @- "$OLD/v1/node/self")" = 200 ]; then
  pass "H the old hub up $(( $(date +%s) - OLD_T0 ))s: 503 (it cannot tell anyone's silence yet), nothing retired"
else
  red "H a hub just started = $t0 (want 503 restarted)" "$(cat "$WORK/rp.out")"
fi
left=$(( OLD_T0 + 125 - $(date +%s) ))
if [ "$left" -gt 0 ]; then
  echo "… H waits ${left}s: the old hub's first 2 minutes"
  sleep "$left"
fi

# proofs bound to another endpoint, or to another hub, sent by the machine: the signature does not hold
rp_body "$k1" "$XEP" > "$WORK/rp-other.json"
rp_body "$k1" "$REP" "https://another-hub.invalid" > "$WORK/rp-otherhub.json"
python3 -c 'import json,sys
a, b = json.load(open(sys.argv[1])), json.load(open(sys.argv[2]))
a["endpoint_id"] = sys.argv[3]; a["proofs"] += b["proofs"]; json.dump(a, open(sys.argv[1], "w"))' \
  "$WORK/rp-other.json" "$WORK/rp-otherhub.json" "$REP"
t3=$(rp_post "$S/machine.key" "$WORK/rp-other.json")
if [ "$t3" = 409 ] && [ "$(grep -o 'bad signature' "$WORK/rp.out" | wc -l | tr -d ' ')" = 2 ]; then
  pass "H a proof made for another endpoint, and one for another hub, sent by the machine: both refused (bad signature)"
else
  red "H proofs for another endpoint / another hub = $t3 (want 409, bad signature twice)" "$(cat "$WORK/rp.out")"
fi
# the earlier endpoint that is still talking: its hello lands, its link closes,
# and a proof with its own key (named) is refused — heard from too lately (or
# still connected, while the hub closes the link)
printf '%s\n' "$HT" | hello "$OLD" || die 'the talking twin could not say hello'
rp_body "$WORK/k0.key" "$REP" "$OLD" "$HEP" > "$WORK/rp-heard.json"
t5=$(rp_post "$S/machine.key" "$WORK/rp-heard.json")
heard=$(printf 'Authorization: Bearer %s\n' "$HT" | curl -sS -m 10 -o /dev/null -w '%{http_code}' -H @- "$OLD/v1/node/self")
if [ "$t5" = 409 ] && grep -Eq 'heard from .* ago|connected to this hub now' "$WORK/rp.out" && [ "$heard" = 200 ]; then
  pass "H an earlier endpoint that said hello a moment ago (the real /v1/node/connect): refused, still live — $(grep -Eo 'heard from [^—]*|connected to this hub now' "$WORK/rp.out" | head -n 1)"
else
  red "H a talking twin's proof = $t5 (want 409 heard from / connected), its /v1/node/self $heard (want 200)" "$(cat "$WORK/rp.out")"
fi

fh() { FLEET_CREDSEP_TEST=1 FLEET_CREDSEP_RUN_BASE="$WORK/run" FLEET_CREDSEP_LOG_BASE="$WORK/clog" sup account follow-hub "$@" 2>&1; }
alive_ep() { printf 'Authorization: Bearer %s\n' "$1" | curl -sS -m 10 -o /dev/null -w '%{http_code}' -H @- "$OLD/v1/node/self"; }
# without the operator's word follow-hub names the twins and retires nothing
out=$(fh); rc=$?
if [ "$rc" = 1 ] && printf '%s' "$out" | grep -Eq "^root-twin: $EEP [^ ]+ [^ ]+ no$" && printf '%s' "$out" | grep -Eq "^root-twin: $HEP " \
   && ! printf '%s' "$out" | grep -q '^retired-previous:' && printf '%s' "$out" | grep -q 'rerun with --retire-previous=' \
   && [ "$(alive_ep "$ET")" = 200 ] && [ "$(alive_ep "$HT")" = 200 ]; then
  pass "H follow-hub with no --retire-previous: names both twins ($EEP · enrolled · last heard · not connected; $HEP), retires nothing, the logins stay behind"
else
  red "H follow-hub without --retire-previous (rc=$rc)" "$(printf '%s' "$out" | sed 's/ccq_[A-Za-z0-9_-]*/<redacted>/g')"
fi
# naming the twin that is NOT this machine's past: the only key it holds is the
# earlier endpoint's, which was not named — nothing retired
out=$(fh --retire-previous="$HEP"); rc=$?
if [ "$rc" = 1 ] && ! printf '%s' "$out" | grep -q '^retired-previous:' && printf '%s' "$out" | grep -q 'not one the operator named' \
   && [ "$(alive_ep "$ET")" = 200 ] && [ "$(alive_ep "$HT")" = 200 ]; then
  pass "H follow-hub --retire-previous=<the other twin>: the earlier endpoint's proof refused (not named), nothing retired"
else
  red "H follow-hub naming the other twin (rc=$rc)" "$(printf '%s' "$out" | sed 's/ccq_[A-Za-z0-9_-]*/<redacted>/g')"
fi
# two twins, one named: the operator's word retires that one alone; the other
# keeps the vouch door shut, so the logins are still behind
out=$(fh --retire-previous="$EEP"); rc=$?
if [ "$rc" = 1 ] && printf '%s' "$out" | grep -Eq "^retired-previous: $EEP [^ ]+ [^ ]+$" && [ "$(alive_ep "$ET")" = 401 ] \
   && [ "$(alive_ep "$HT")" = 200 ] && printf '%s' "$out" | grep -qx "follow-hub: $L failed"; then
  pass "H two twins, --retire-previous=$EEP: that one retired ($(printf '%s' "$out" | grep '^retired-previous:' | cut -d' ' -f3-) — enrolled, last heard; its token 401), $HEP still live, the logins still behind"
else
  red "H two twins, one named (rc=$rc, $EEP /v1/node/self $(alive_ep "$ET"), $HEP $(alive_ep "$HT"))" "$(printf '%s' "$out" | sed 's/ccq_[A-Za-z0-9_-]*/<redacted>/g')"
fi
# the other twin is not this machine's: the operator retires it (its own door
# here), and the next run takes the logins over
printf 'Authorization: Bearer %s\n' "$HT" | curl -fsS -m 10 -o /dev/null -H @- -X POST "$OLD/v1/node/leave" 2>/dev/null \
  || die 'the talking twin would not leave'
out=$(fh); rc=$?
T1=$(envval "$S/logins/$L.env" CCQUOTA_TOKEN)
selfrole() { printf 'Authorization: Bearer %s\n' "$1" | curl -fsS -m 10 -H @- "$OLD/v1/node/self" 2>/dev/null \
  | python3 -c 'import json,sys; print(json.load(sys.stdin).get("role") or "-")' 2>/dev/null; }
role="$L=$(selfrole "$T1"),$L2=$(selfrole "$(envval "$R2/node.env" CCQUOTA_TOKEN)")"
if [ "$rc" = 0 ] && printf '%s' "$out" | grep -qx "follow-hub: $L ok" && printf '%s' "$out" | grep -qx "follow-hub: $L2 ok" \
   && [ "$(envval "$S/logins/$L.env" CCQUOTA_HUB_URL)" = "$OLD" ] && [ "$(envval "$R2/node.env" CCQUOTA_HUB_URL)" = "$OLD" ] \
   && grep -qx "export FLEET_HUB_URL=\"$OLD\"" "$conf"; then
  pass "H the other twin retired by the operator: the next follow-hub takes $L and $L2 back to the old hub"
else
  red "H follow-hub back to the old hub (rc=$rc)" "$(printf '%s' "$out" | sed 's/ccq_[A-Za-z0-9_-]*/<redacted>/g')"
fi
if [ "$role" = "tenant1=managed,tenant2=managed" ]; then
  pass "H the logins the managed machine vouched for are managed nodes on the hub ($role) — REPORT-3 F8"
else
  red "H the vouched logins' role: $role (want tenant1=managed,tenant2=managed)"
fi
printf 'Authorization: Bearer %s\n' "$T1" | curl -fsS -m 10 -o /dev/null -H @- "$OLD/v1/node/self" \
  || red "H $L's new token does not answer on the old hub"

# ---- D. a machine the new hub does not trust ---------------------------------
UJ=$(join "$NEW" mach-u root false) || die 'the new hub would not enroll the untrusted machine'
UT=$(printf '%s' "$UJ" | jget token)
printf 'CCQUOTA_HUB_URL=%s\nCCQUOTA_TOKEN=%s\n' "$NEW" "$UT" > "$S/machine.env"
mv "$S/machine.key" "$WORK/mach-a.key"; mv "$S/machine.key.ok" "$WORK/mach-a.key.ok"
mkey "$S/machine.key" "$NEW" "$UT" || die 'the new hub would not take mach-u'"'"'s key'
before=$(cat "$S/logins/$L.env")
out=$(sup account adopt "$L" --rejoin 2>&1); rc=$?
last=$(printf '%s\n' "$out" | grep -F "rejoin $L:" | tail -n 1)
if [ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'answered 403' && printf '%s' "$out" | grep -q 'device key' \
   && printf '%s' "$last" | grep -q "no token — the machine's road: the hub answered 403: .*trusted.*own road: its device key" \
   && [ "$(cat "$S/logins/$L.env")" = "$before" ]; then
  pass "D an untrusted machine (signing with its own key): the machine's road refused (403), the device road refused, nothing written; the last line (what install shows) names the machine's road"
else
  red "D the untrusted machine (rc=$rc)" "$out"
fi

# ---- E. another trusted machine cannot speak for mach-a's login --------------
BJ=$(join "$NEW" mach-b root true) || die 'the new hub would not enroll mach-b'
BT=$(printf '%s' "$BJ" | jget token)
mkey "$WORK/mach-b.key" "$NEW" "$BT" || die 'the new hub would not take mach-b'"'"'s key'
ans=$(printf 'Authorization: %s\n' "$(signed "$WORK/mach-b.key" "$NEW/v1/node/login-token")" | curl -fsS -m 10 -H @- -H 'Content-Type: application/json' \
        -X POST -d "{\"login\":\"$L\",\"machine\":\"mach-a\"}" "$NEW/v1/node/login-token" 2>&1)
if [ "$(printf '%s' "$ans" | jget machine 2>/dev/null)" = mach-b ] && [ "$(printf '%s' "$ans" | jget endpoint_id 2>/dev/null)" != "$EP1" ]; then
  pass "E mach-b asking for $L gets mach-b's own endpoint, never mach-a's"
else
  red "E mach-b's ask for mach-a's login" "$(printf '%s' "$ans" | sed 's/"token":"[^"]*"/"token":"<redacted>"/')"
fi

[ "$fails" = 0 ] || { printf 'hub-switch-e2e: %d red\n' "$fails"; exit 1; }
printf 'hub-switch-e2e: all green\n'
