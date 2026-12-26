#!/usr/bin/env bash
# fleet-cred-shared-selftest.sh — the machine's ONE shared credential proxy
# (issue #2217), in a sandbox: bin/fleet-credsep.sh machine … +
# fleet-credsep.py + fleet-credsep-launch.py shared + fleet-cred-proxy.py
# serve --shared + fleet-cred-proxy.sh / fleet-cred-rollout.sh --machine, with
# every root path under a temp dir (FLEET_CREDSEP_* seams), no sudo, no
# launchctl / systemctl, and TWO logins played on this one real user
# (FLEET_CREDSEP_PW: alpha = this uid, beta = a uid nobody has; the proxy's
# FLEET_CRED_SHARED_TEST seam lets a control call say it is beta's uid — the
# kernel's peer uid is what decides everywhere else). The OS half — the role
# account, a session that gets "Permission denied" on the store — is the
# issue's on-machine evidence, not this.
#
#   A  no shared proxy: `machine status` says per-login (exit 3), `status
#      --machine` says per-login, nothing is written — the degenerate case
#   B  machine install --logins alpha,beta: both stores, credentials moved,
#      alpha's own proxy key moved (not copied), FLEET_CRED_PROXY=1 in each
#      fleet.conf, credsep.json `shared`, ONE service file, the record
#   C  the launcher starts ONE proxy for both: alpha's and beta's sessions each
#      reach their OWN credential; the audit (each login's log) is each login's
#   D  isolation: alpha cannot mint as beta (--as), a token re-labelled to
#      beta fails the signature, an unknown uid is refused, a hub pass is only
#      the login's that filed it
#   E  alpha's old port is not served (T600: no session uses one since #4674):
#      a credential minted on its own proxy before the switch (no `lg`) is
#      refused on the shared port and nobody answers the old one
#   F  `status --machine` / the doctor's `cred` row: shared · user · k/N · a/b
#   G  no way back (issue #4675): `machine uninstall` / `uninstall` exit 2 and
#      every credential stays in the store — none back in a home (between legs
#      the sandbox is reset by hand: sbreset)
#   H  a half install (issue #2273: the store and its meta.json, no credsep.json)
#      is finished by running install again — forward, never back into the home
#   P  the machine's ONE copy (issue #2311): what each tenant had moved into
#      <db>/.shared/pool at the start, a lease two logins hold is ONE file, a
#      token only beta leased is never served to alpha, a file no tenant names
#      any more is gone
#      — and `accounts` / the account check (`.fleet-account.py claude-login`) of a
#      separated login read each lease's expiry from the proxy, never a token
#   Q  account-quota (issue #2412): the newest rate-limit reading per account, another
#      login's only for an account the asker also holds — never a sid or a token
#   R  a separated login's fleet-session-cred.sh mint names no account (the proxy picks)
#      and its rebind exits 2 (issue #2412)
#   S  the pool follows the hub's (issue #2850): `machine pool-sync` with no hub
#      writes nothing (status unchanged); a token the hub puts appears in the pool
#      in one sync — through the lease of a login the hub leases it to, never one
#      it refuses — with a WARN inside 30 days and `machine status`'s sync time; a
#      token the hub revokes is gone in one sync (every index entry, the file); a
#      hub that does not answer leaves the pool alone and says so; a setup token
#      the hub stored with no end is pulled once its lease states one (the manifest
#      states none: no WARN), and a lease that states none, or hands nothing, is
#      a note that says so — never «no login here leases it»
#   U  a subscription allowlist narrows ONE login (issue #3043): `unstore` drops
#      that login's index entry only — a pool file another login still names
#      stays and still serves it; the narrowed login is not served it; a session
#      the proxy had picked onto the withdrawn account moves to one still held;
#      the file nobody names any more is gone; no token in the log
#   V  a subscription the hub dropped stops being served (issue #3744): a 401 on the
#      picked account runs the same request on the next one; the agent's `prune`
#      (its whole lease) takes an account the lease no longer lists out of that
#      login at once, its sessions move, another login keeps it; a paused one
#      takes no new session
#   W  the hub's cred_route=central (M2 of #5928) on a machine of two logins:
#      `route --refresh` from ONE login reads it for every login the shared proxy
#      serves; the agent's lease hand-off (`prune`) reads it for its own login
#      before any copy goes — only a lease that takes a subscription away
#      (or leases none, or a central machine's) asks; " Central " (spaces, capitals) is central
#   N  a login just opened (install --fresh, fleet-login-new.sh 7b) on a machine running
#      the shared proxy joins it as a tenant; with none it gets its own, as before (#3155)
#   I  machine install whose agent bootstrap fails AND whose way back fails too:
#      exit 5, the credentials back anyway, the store kept as <login>.rolledback-*,
#      the steps to do by hand printed (the clean rollback is BREAK-IT
#      `cred-sep-bootstrap-fails`)
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
SB=$(mktemp -d "/tmp/credshared-st.XXXXXX")
ME=$(id -un); MYUID=$(id -u); MYGID=$(id -g); BUID=1999991
cleanup() {
  for f in "$SB/shared.pid" "$SB/alpha-own.pid" "$SB/fake.pid" "$SB/hub.pid"; do kill "$(cat "$f" 2>/dev/null)" 2>/dev/null; done
  kill "$(cat "$SB/run/.shared/pid" 2>/dev/null)" 2>/dev/null
  rm -rf "$SB"
}
trap cleanup EXIT
export FLEET_CREDSEP_ROOT_BASE="$SB/db" FLEET_CREDSEP_RUN_BASE="$SB/run" FLEET_CREDSEP_LOG_BASE="$SB/log" \
       FLEET_CREDSEP_LIB="$SB/lib" FLEET_CREDSEP_DAEMON_DIR="$SB/daemons" FLEET_CREDSEP_ROLE="$ME" \
       FLEET_CREDSEP_SVC=0 FLEET_CREDSEP_TEST=1 FLEET_CREDSEP_PREFLIGHT=0 FLEET_CREDSEP_SUDO='' \
       FLEET_CREDSEP_PW="$SB/pw" FLEET_CREDSEP_USERS="$SB/users" FLEET_CREDSEP_HOMES="$SB/homes" \
       FLEET_NODE_STATE="$SB/node"   # never this machine's own daemon state (a managed Mac has one)
unset CCQUOTA_TOKEN CCQUOTA_HUB_URL FLEET_HUB_URL FLEET_CRED_SEPARATE FLEET_CRED_PROXY FLEET_CRED_AS
FAIL=0
pass() { printf 'PASS %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*"; FAIL=1; }
freeport() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
export FLEET_CRED_SHARED_PORT; FLEET_CRED_SHARED_PORT=$(freeport)
mkdir -p "$SB/daemons"

# ── the far end: echoes which credential it was handed ──────────────────────────
cat > "$SB/fake.py" <<'PY'
import json, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def any(self):
        n = int(self.headers.get("content-length") or 0)
        if n: self.rfile.read(n)
        auth = self.headers.get("authorization", "")
        try:    # leg V (issue #3744): a token the provider revoked answers 401
            dead = [x for x in open(sys.argv[2]).read().split() if x]
        except OSError:
            dead = []
        if any(x in auth for x in dead):
            b = json.dumps({"type": "error", "error": {"type": "authentication_error",
                            "message": "OAuth token revoked"}}).encode()
            self.send_response(401); self.send_header("content-length", str(len(b)))
            self.end_headers(); self.wfile.write(b); return
        b = json.dumps({"auth": auth}).encode()
        self.send_response(200); self.send_header("content-length", str(len(b)))
        # the account's windows on every answer, as Anthropic sends them (leg Q, issue #2412)
        self.send_header("anthropic-ratelimit-unified-5h-utilization", "0.1")
        self.send_header("anthropic-ratelimit-unified-7d-utilization", "0.99")
        self.end_headers(); self.wfile.write(b)
    do_GET = do_POST = any
s = ThreadingHTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(s.server_address[1]))
s.serve_forever()
PY
python3 "$SB/fake.py" "$SB/fake.port" "$SB/fake.401" & echo $! > "$SB/fake.pid"
for _ in $(seq 1 300); do [ -s "$SB/fake.port" ] && break; sleep 0.1; done
FP=$(cat "$SB/fake.port")
export FLEET_CRED_ANTHROPIC_URL="http://127.0.0.1:$FP"

# ── two logins, as a node leaves them today ─────────────────────────────────────
printf 'alpha:%s:%s:%s\nbeta:%s:%s:%s\n' "$MYUID" "$MYGID" "$SB/homes/alpha" "$BUID" "$MYGID" "$SB/homes/beta" > "$SB/pw"
printf 'alpha:%s\nbeta:%s\n' "$SB/homes/alpha" "$SB/homes/beta" > "$SB/users"
for L in alpha beta; do
  H="$SB/homes/$L"; C="$H/.config/claude-fleet"
  mkdir -p "$C/accounts/main.hub" "$H/.claude/fleet/bin"
  : > "$H/.claude/fleet/bin/fleet-credsep.sh"
  printf '{"claudeAiOauth":{"accessToken":"sk-ant-oat01-%s","refreshToken":null,"expiresAt":4102444800000}}' "$L" \
    > "$C/accounts/main.hub/.credentials.json"
  printf 'hub:main\n' > "$C/accounts/main"
  printf '# claude-fleet\n# ---- [common] ----\nexport FLEET_HOST=1\n' > "$C/fleet.conf"
done
CA="$SB/homes/alpha/.config/claude-fleet" CB="$SB/homes/beta/.config/claude-fleet"
printf 'export FLEET_CRED_PROXY=0\n' >> "$CB/fleet.conf"     # beta had the switch spelled off

# alpha already runs a proxy of its own (the per-login one) and a session on it
FLEET_CONF_DIR="$CA" python3 -I "$BIN/fleet-cred-proxy.py" --state "$CA/cred-proxy" serve \
  --log "$SB/alpha-own.log" 2>/dev/null & echo $! > "$SB/alpha-own.pid"
for _ in $(seq 1 300); do [ -S "$CA/cred-proxy/ctl.sock" ] && [ -s "$CA/cred-proxy/port" ] && break; sleep 0.1; done
OLDPORT=$(cat "$CA/cred-proxy/port")
T0=$(FLEET_CONF_DIR="$CA" python3 -I "$BIN/fleet-cred-proxy.py" --state "$CA/cred-proxy" mint --account main --sid old1)
case "$T0" in fcp1.*) pass "setup: alpha's own proxy on :$OLDPORT, a session minted on it" ;; *) fail "setup: $T0" ;; esac

snap() { # every file of both logins: path + bytes
  (cd "$SB/homes" && find . -path '*/cred-proxy/*' -prune -o -type f -print | LC_ALL=C sort | while IFS= read -r f; do
     printf '%s %s\n' "$f" "$(cksum < "$f")"; done)
}
BEFORE=$(snap); KEY0=$(cksum < "$CA/cred-proxy/key")
cp -a "$SB/homes" "$SB/homes.0"   # sbreset's: the logins as a node left them
sbreset() { # the sandbox back to before any install — by hand: nothing in the product goes back (#4675)
  kill "$(cat "$SB/shared.pid" 2>/dev/null)" "$(cat "$SB/run/.shared/pid" 2>/dev/null)" 2>/dev/null; sleep 0.3
  rm -rf "${SB:?}/db" "${SB:?}/run" "${SB:?}/lib" "${SB:?}/homes" && rm -f "${SB:?}/daemons"/* && cp -a "$SB/homes.0" "$SB/homes"
}
call() { # <port> <token> → the far end's view of the credential
  curl -s -m 10 -H "Authorization: Bearer $2" -H 'content-type: application/json' -d '{}' \
    "http://127.0.0.1:$1/v1/messages"
}

# ── A: no shared proxy ⇒ per-login, nothing written ─────────────────────────────
out=$(bash "$BIN/fleet-credsep.sh" machine status 2>&1); rc=$?
[ "$rc" = 3 ] && [ "$out" = "per-login (no shared proxy on this machine)" ] \
  && pass "A machine status: per-login, exit 3" || fail "A machine status rc=$rc: $out"
out=$(FLEET_CONF_DIR="$CA" bash "$BIN/fleet-cred-rollout.sh" status --machine 2>&1)
case "$out" in "per-login · no shared proxy · 2 login(s) with a fleet install") pass "A status --machine: $out" ;;
  *) fail "A status --machine: $out" ;; esac
[ ! -e "$SB/db" ] && [ "$(snap)" = "$BEFORE" ] && pass "A nothing written" || fail "A something written"

# ── B: one install for the machine ──────────────────────────────────────────────
out=$(bash "$BIN/fleet-credsep.sh" machine install --logins alpha,beta 2>&1); rc=$?
[ "$rc" = 0 ] && printf '%s' "$out" | grep -q "^shared: ON — .* 2 login(s): alpha, beta" \
  && pass "B machine install: $(printf '%s' "$out" | tail -n 1)" || fail "B install rc=$rc: $out"
for L in alpha beta; do
  C="$SB/homes/$L/.config/claude-fleet"; R="$SB/db/$L"
  [ ! -e "$C/accounts/main.hub/.credentials.json" ] && grep -q "sk-ant-oat01-$L" "$R/accounts/main.hub/.credentials.json" \
    && pass "B $L: credential moved into its store" || fail "B $L: credential"
  grep -q '^export FLEET_CRED_PROXY=1$' "$C/fleet.conf" && [ "$(grep -c FLEET_CRED_PROXY "$C/fleet.conf")" = 1 ] \
    && pass "B $L: FLEET_CRED_PROXY=1 (one line)" || fail "B $L fleet.conf: $(cat "$C/fleet.conf")"
  python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); sys.exit(0 if r.get("shared") and r["run"].endswith("/.shared") else 1)' \
    "$C/credsep.json" && pass "B $L: credsep.json says shared" || fail "B $L credsep.json"
done
[ ! -e "$CA/cred-proxy/key" ] && [ "$(cksum < "$SB/db/alpha/cred-proxy/key")" = "$KEY0" ] \
  && pass "B alpha's signing key MOVED into the store (no copy left to forge with)" || fail "B alpha key"
python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); sys.exit(0 if "legacy_port" not in m else 1)' \
  "$SB/db/alpha/meta.json" && pass "B alpha's old port is not recorded (T600)" || fail "B legacy port recorded"
n=0; per=0
for f in "$SB/daemons"/*; do case "${f##*/}" in *cred-proxy-shared*) n=$((n + 1)) ;; *credsep.*) per=$((per + 1)) ;; esac; done
[ "$n" = 1 ] && [ "$per" = 0 ] && pass "B ONE service for the machine, none per login" || fail "B services: $(ls "$SB/daemons")"
python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); sys.exit(0 if r["logins"]==["alpha","beta"] and r["port"]==int(sys.argv[2]) else 1)' \
  "$SB/db/.shared.json" "$FLEET_CRED_SHARED_PORT" && pass "B the record: both logins, the fixed port" || fail "B record"

# alpha's own launcher would let go of the port now: its proxy stops
kill "$(cat "$SB/alpha-own.pid")" 2>/dev/null

# ── C: one proxy, each login its own ─────────────────────────────────────────────
python3 -I "$SB/lib/fleet-credsep-launch.py" shared 2>"$SB/launch.err" & echo $! > "$SB/shared.pid"
for _ in $(seq 1 300); do [ -S "$SB/run/.shared/ctl.sock" ] && [ -s "$SB/run/.shared/port" ] && break; sleep 0.1; done
PORT=$(cat "$SB/run/.shared/port" 2>/dev/null)
[ "$PORT" = "$FLEET_CRED_SHARED_PORT" ] && pass "C the shared proxy on the fixed port :$PORT" \
  || fail "C did not start ($PORT): $(cat "$SB/launch.err")"
m=$(ls -l "$SB/run/.shared/ctl.sock" | cut -c1-10); t=$(ls -l "$SB/db/.shared/tenants.json" | cut -c1-10)
[ "$m" = srw-rw-rw- ] && [ "$t" = -rw------- ] && pass "C ctl.sock 0666 (the peer uid decides), tenants.json 0600" \
  || fail "C modes $m $t"
for L in alpha beta; do [ "$(FLEET_CONF_DIR="$SB/homes/$L/.config/claude-fleet" bash "$BIN/fleet-cred-proxy.sh" port)" = "$PORT" ] \
  || fail "C $L: port"; done
TA=$(FLEET_CONF_DIR="$CA" bash "$BIN/fleet-cred-proxy.sh" mint --account main --sid a1 --wrap $$ 2>&1)
TB=$(FLEET_CRED_TEST_PEER_UID=$BUID FLEET_CONF_DIR="$CB" bash "$BIN/fleet-cred-proxy.sh" mint --account main --sid b1 --wrap $$ 2>&1)
case "$TA:$TB" in fcp1.*:fcp1.*) pass "C each login mints on the one socket" ;; *) fail "C mint: $TA / $TB" ;; esac
ra=$(call "$PORT" "$TA"); rb=$(call "$PORT" "$TB")
case "$ra" in *sk-ant-oat01-alpha*) pass "C alpha's session → alpha's credential" ;; *) fail "C alpha: $ra" ;; esac
case "$rb" in *sk-ant-oat01-beta*) pass "C beta's session → beta's credential" ;; *) fail "C beta: $rb" ;; esac
grep -q '"sid": "a1"' "$SB/log/alpha.log" && ! grep -q '"sid": "b1"' "$SB/log/alpha.log" \
  && grep -q '"sid": "b1"' "$SB/log/beta.log" && ! grep -q '"sid": "a1"' "$SB/log/beta.log" \
  && pass "C the audit is each login's own (log/alpha.log, log/beta.log)" || fail "C logs"
! grep -q 'sk-ant-' "$SB/log/alpha.log" "$SB/log/beta.log" "$SB/log/shared.log" 2>/dev/null \
  && pass "C no credential in any log" || fail "C a credential leaked into a log"

# ── P: one copy for the machine (issue #2311) ─────────────────────────────────────
pool_n() { find "$SB/db/.shared/pool/$1" -name "${2:-.credentials.json}" 2>/dev/null | wc -l | tr -d ' '; }
creds_outside() { find "$SB/db" -name .credentials.json -not -path "$SB/db/.shared/pool/*" | wc -l | tr -d ' '; }
[ "$(pool_n claude)" = 2 ] && [ "$(creds_outside)" = 0 ] \
  && pass "P at the start each tenant's copy moved into the pool, none left in a store" \
  || fail "P adopt: pool $(pool_n claude), outside $(creds_outside)"
store() { # <login conf> <peer uid|-> <kind> <label> <token>
  local j
  if [ "$3" = claude ]; then j=$(printf '{"claudeAiOauth":{"accessToken":"%s","refreshToken":null,"expiresAt":4102444800000}}' "$5")
  else j=$(printf '{"auth_mode":"chatgpt","tokens":{"access_token":"%s","account_id":"acct-1","refresh_token":"hub-managed"},"last_refresh":"%s"}' "$5" "$RANDOM"); fi
  printf '%s' "$j" | if [ "$2" = - ]; then FLEET_CONF_DIR="$1" bash "$BIN/fleet-cred-proxy.sh" store --kind "$3" --label "$4"
    else FLEET_CRED_TEST_PEER_UID=$2 FLEET_CONF_DIR="$1" bash "$BIN/fleet-cred-proxy.sh" store --kind "$3" --label "$4"; fi
}
store "$CA" - claude pool1 sk-ant-oat01-pool-v1 >/dev/null 2>&1
store "$CB" "$BUID" claude pool1 sk-ant-oat01-pool-v1 >/dev/null 2>&1
store "$CA" - codex default cx-pool-v1 >/dev/null 2>&1
store "$CB" "$BUID" codex default cx-pool-v1 >/dev/null 2>&1
[ "$(pool_n claude)" = 3 ] && [ "$(pool_n codex auth.json)" = 1 ] && [ "$(creds_outside)" = 0 ] \
  && pass "P one lease two logins hold: ONE file (claude and codex alike)" \
  || fail "P shared lease: claude $(pool_n claude) codex $(pool_n codex auth.json) outside $(creds_outside)"
store "$CB" "$BUID" claude solo sk-ant-oat01-beta-only >/dev/null 2>&1
TS=$(FLEET_CONF_DIR="$CA" bash "$BIN/fleet-cred-proxy.sh" mint --account solo --sid a2 2>&1)
TP=$(FLEET_CONF_DIR="$CA" bash "$BIN/fleet-cred-proxy.sh" mint --account pool1 --sid a3 2>&1)
case "$(call "$PORT" "$TS")" in *beta-only*) fail "P beta's token was served to alpha" ;;
  *) pass "P a token only beta leased: never alpha's" ;; esac
case "$(call "$PORT" "$TP")" in *sk-ant-oat01-pool-v1*) pass "P alpha's session reads the shared copy" ;;
  *) fail "P pool read: $(call "$PORT" "$TP")" ;; esac
store "$CA" - claude pool1 sk-ant-oat01-pool-v2 >/dev/null 2>&1
[ "$(pool_n claude)" = 5 ] && pass "P renewed by alpha only: v1 kept for beta, v2 alpha's" || fail "P renew: $(pool_n claude)"
store "$CB" "$BUID" claude pool1 sk-ant-oat01-pool-v2 >/dev/null 2>&1
[ "$(pool_n claude)" = 4 ] && ! grep -rqs oat01-pool-v1 "$SB/db/.shared/pool" \
  && pass "P renewed by both: the copy nobody names is gone" || fail "P gc: $(pool_n claude)"
out=$(FLEET_CONF_DIR="$CA" bash "$BIN/fleet-cred-proxy.sh" accounts 2>&1)
python3 -c 'import json,sys; d=json.loads(sys.argv[1]); sys.exit(0 if sorted(d)==["main","pool1"] and d["main"]==4102444800000 else 1)' "$out" \
  && case "$out" in *sk-ant*) false ;; *) true ;; esac \
  && pass "P accounts: alpha's leases and their expiry, never a token, never beta's ($out)" || fail "P accounts: $out"
st=$(FLEET_CONF_DIR="$CA" python3 "$BIN/.fleet-account.py" claude-login main 2>&1 | cut -f2)
[ "$st" = valid ] && pass "P a separated login's account check asks the proxy: main valid (issue #2308)" \
  || fail "P claude-login main: $st"
! grep -q 'sk-ant-\|cx-pool' "$SB/log/alpha.log" "$SB/log/beta.log" "$SB/log/shared.log" 2>/dev/null \
  && pass "P no credential in any log" || fail "P a credential leaked into a log"

# ── Q: what a separated login picks by (issue #2412) ──────────────────────────────
# beta runs a session on `solo` (only beta holds it); alpha's a3 read pool1, which
# beta holds too. account-quota: the newest reading per ACCOUNT — another login's
# only for an account the asker holds; never a sid, a login or a token.
TBS=$(FLEET_CRED_TEST_PEER_UID=$BUID FLEET_CONF_DIR="$CB" bash "$BIN/fleet-cred-proxy.sh" mint --account solo --sid b2 2>&1)
call "$PORT" "$TBS" >/dev/null
qa=$(FLEET_CONF_DIR="$CA" bash "$BIN/fleet-cred-proxy.sh" account-quota 2>&1)
qb=$(FLEET_CRED_TEST_PEER_UID=$BUID FLEET_CONF_DIR="$CB" bash "$BIN/fleet-cred-proxy.sh" account-quota 2>&1)
python3 -c 'import json,sys
a, b = (json.loads(x).get("claude", {}) for x in sys.argv[1:3])
ok = sorted(a) == ["main", "pool1"] and sorted(b) == ["main", "pool1", "solo"] and b["pool1"]["rl7d"] == "99"
sys.exit(0 if ok else 1)' "$qa" "$qb" \
  && case "$qa$qb" in *sk-ant*|*'"a1"'*|*'"b1"'*|*'"b2"'*|*alpha*|*beta*) false ;; *) true ;; esac \
  && pass "Q account-quota: beta sees pool1 through alpha's session, alpha never sees beta's solo; no sid, login or token" \
  || fail "Q account-quota: alpha=$qa beta=$qb"

# ── R: a separated login's launcher names no account (issue #2412) ───────────────
out=$(FLEET_CONF_DIR="$CA" FLEET_CRED_PROXY=1 FLEET_SESSION_WRAP=$$ bash "$BIN/fleet-session-cred.sh" mint --provider claude --sid r1 --account main 2>&1)
rc=$?; cred=$(printf '%s' "$out" | cut -f3)
ac=$(python3 -c 'import base64,json,sys; p=sys.argv[1].split(".")[1]; print(json.loads(base64.urlsafe_b64decode(p+"="*(-len(p)%4))).get("acct",""))' "$cred" 2>/dev/null)
[ "$rc" = 0 ] && [ -z "$ac" ] && grep -q '^account=proxy$' "$CA/cred-proxy/sessions/r1" \
  && case "$(call "$PORT" "$cred")" in *sk-ant-oat01-*) true ;; *) false ;; esac \
  && pass "R fleet-session-cred.sh mint (separated): no account in the credential, the proxy picks — a request is answered" \
  || fail "R mint rc=$rc acct=[$ac]: $out"
out=$(FLEET_CONF_DIR="$CA" FLEET_CRED_PROXY=1 bash "$BIN/fleet-session-cred.sh" rebind --sid r1 --account main 2>&1); rc=$?
[ "$rc" = 2 ] && pass "R fleet-session-cred.sh rebind (separated): refused, exit 2" || fail "R rebind rc=$rc: $out"
FLEET_CONF_DIR="$CA" bash "$BIN/fleet-session-cred.sh" revoke --sid r1 >/dev/null 2>&1
case "$(call "$PORT" "$cred")" in *revoked*) pass "R revoke (account=proxy): the session credential is dead" ;; *) fail "R revoke: $(call "$PORT" "$cred")" ;; esac

# ── S: the pool follows the hub's manifest (issue #2850) ────────────────────────────
pool_has() { grep -rqs "$1" "$SB/db/.shared/pool/claude"; }
sync_pool() { FLEET_NODE_STATE="$SB/node" python3 -I "$BIN/fleet-credsep.py" machine pool-sync 2>&1; }
P0=$(pool_n claude)
out=$(sync_pool); rc=$?
st=$(bash "$BIN/fleet-credsep.sh" machine status 2>&1)
[ "$rc" = 3 ] && [ ! -e "$SB/db/.pool-sync.json" ] && case "$st" in *pool*) false ;; *) true ;; esac \
  && pass "S no hub: pool-sync asks nothing, writes nothing, status unchanged" || fail "S no hub rc=$rc: $out / $st"
cat > "$SB/hub.py" <<'PY'
import hashlib, json, os, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
st = sys.argv[2]
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def ans(self, code, o):
        b = json.dumps(o).encode()
        self.send_response(code); self.send_header("content-length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def any(self):
        n = int(self.headers.get("content-length") or 0)
        if n: self.rfile.read(n)
        # [[account, token, expires_at]] — or a 4th item, the LEASE's own word for
        # the row: "" = no expires_at (a hub that states none), "!why" = an error
        # and no token, else the lease's expires_at (the manifest keeps the 3rd)
        pool = [(r + r[2:3])[:4] for r in json.load(open(st))]
        tok = self.headers.get("authorization", "")[7:]
        if tok not in ("mtok", "atok", "btok"):
            return self.ans(401, {"error": "unrecognised"})
        if self.path == "/v1/node/self" and os.path.exists(st + ".self"):
            # leg W: the hub's word on each login (trust + cred_route, M2 of #5928)
            ans = {"endpoint_id": tok, "trust": open(st + ".self").read().strip()}
            if os.path.exists(st + ".route"):
                ans["cred_route"] = open(st + ".route").read()
            return self.ans(200, ans)
        if self.path == "/v1/node/pool":
            return self.ans(200, {"at": "now", "pool": [dict({"provider": "claude", "account": a,
                "fingerprint": hashlib.sha256(("claude\0" + t).encode()).hexdigest()[:32]},
                **({"expires_at": e} if e else {})) for a, t, e, _ in pool]})
        if self.path == "/v1/node/credentials":
            if tok != "atok":
                return self.ans(403, {"error": "untrusted"})
            creds = []
            for a, t, _, le in pool:
                c = {"provider": "claude", "account": a, "pool": True, "kind": "setup_token"}
                if le.startswith("!"):
                    c.update(error=le[1:], state="reauth_required")
                else:
                    c.update({"expires_at": le} if le else {}, access={"access_token": t, "scopes": ["user:inference"]})
                creds.append(c)
            return self.ans(200, {"principal_id": "p", "credentials": creds})
        self.ans(404, {})
    do_GET = do_POST = any
s = ThreadingHTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(s.server_address[1]))
s.serve_forever()
PY
far='2100-01-01T00:00:00Z'; soon=$(python3 -c 'import time; print(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time()+10*86400)))')
base='["pool1","sk-ant-oat01-pool-v2","'$far'"]'     # the hub's pool; main / solo are the logins' own leases
printf '[%s,["hubnew","sk-ant-oat01-HUBNEW","%s"]]' "$base" "$soon" > "$SB/hub.state"
python3 "$SB/hub.py" "$SB/hub.port" "$SB/hub.state" & echo $! > "$SB/hub.pid"
for _ in $(seq 1 300); do [ -s "$SB/hub.port" ] && break; sleep 0.1; done
mkdir -p "$SB/node/logins"
printf 'CCQUOTA_HUB_URL=http://127.0.0.1:%s\nCCQUOTA_TOKEN=mtok\n' "$(cat "$SB/hub.port")" > "$SB/node/machine.env"
printf 'CCQUOTA_TOKEN=atok\n' > "$SB/node/logins/alpha.env"; printf 'CCQUOTA_TOKEN=btok\n' > "$SB/node/logins/beta.env"
out=$(sync_pool); rc=$?
ia=$(cat "$SB/db/alpha/cred-proxy/pool.json" 2>/dev/null); ib=$(cat "$SB/db/beta/cred-proxy/pool.json" 2>/dev/null)
[ "$rc" = 0 ] && pool_has sk-ant-oat01-HUBNEW && [ "$(pool_n claude)" = $((P0 + 1)) ] \
  && case "$ia" in *'"claude:hubnew"'*) true ;; *) false ;; esac && case "$ib" in *hubnew*) false ;; *) true ;; esac \
  && printf '%s' "$out" | grep -q 'pulled hubnew' \
  && pass "S put at the hub: in the pool after one sync, alpha's (leased), never beta's (refused)" \
  || fail "S put rc=$rc pool=$(pool_n claude) alpha=$ia beta=$ib: $out"
printf '%s' "$out" | grep -q '^WARN pool: hubnew expires .* (9 day(s))\|^WARN pool: hubnew expires .* (10 day(s))' \
  && ! printf '%s' "$out" | grep -q 'WARN pool: pool1' \
  && pass "S a token inside 30 days: WARN (a year out: none)" || fail "S warn: $out"
st=$(bash "$BIN/fleet-credsep.sh" machine status 2>&1)
case "$st" in *" · pool synced 20"*" · WARN pool expiring: hubnew ("*) pass "S machine status: the sync time and the expiring token" ;;
  *) fail "S status: $st" ;; esac
! grep -qs 'sk-ant-' "$SB/db/.pool-sync.json" "$SB/log/shared.log" && pass "S no token in the sync record or the log" \
  || fail "S a token leaked into .pool-sync.json / shared.log"
printf '[%s]' "$base" > "$SB/hub.state"
out=$(sync_pool); rc=$?
[ "$rc" = 0 ] && ! pool_has sk-ant-oat01-HUBNEW && [ "$(pool_n claude)" = "$P0" ] \
  && ! grep -qs hubnew "$SB/db/alpha/cred-proxy/pool.json" && pool_has sk-ant-oat01-pool-v2 \
  && pool_has sk-ant-oat01-alpha && pool_has sk-ant-oat01-beta-only \
  && printf '%s' "$out" | grep -q 'dropped hubnew' \
  && pass "S revoked at the hub: gone after one sync (index + file); the other pool token and the logins' own leases untouched" \
  || fail "S revoke rc=$rc pool=$(pool_n claude): $out"
# A setup token the hub stored with NO end. A hub that leases it with no
# expires_at: nothing can be filed (a Claude credential file states one), and the
# note says so — it said «no login here leases it» while alpha's lease carried the
# token. A lease that names it and hands nothing: said too. A hub that states the
# lease's own end (the manifest still states none — the hub knows none): pulled,
# and nobody is warned about an end nobody knows.
rec() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("hub"), d.get("local"), "|".join(d.get("notes") or []))' "$SB/db/.pool-sync.json"; }
printf '[%s,["noend","sk-ant-oat01-NOEND","",""]]' "$base" > "$SB/hub.state"
out=$(sync_pool); rc=$?; r=$(rec)
[ "$rc" = 0 ] && ! pool_has sk-ant-oat01-NOEND && [ "$(pool_n claude)" = "$P0" ] \
  && printf '%s' "$out" | grep -q '^pool: note — noend not pulled (the hub leased it with no expiry' \
  && case "$out$r" in *"no login here leases it"*) false ;; *) true ;; esac \
  && case "$r" in "2 $P0 "*"noend not pulled (the hub leased it with no expiry"*) true ;; *) false ;; esac \
  && pass "S a lease with no expiry: not filed, and the note says the lease stated none (not «no login here leases it»)" \
  || fail "S no-expiry lease rc=$rc rec=[$r]: $out"
printf '[%s,["noend","sk-ant-oat01-NOEND","","!credential needs a new login"]]' "$base" > "$SB/hub.state"
out=$(sync_pool); rc=$?
[ "$rc" = 0 ] && ! pool_has sk-ant-oat01-NOEND \
  && printf '%s' "$out" | grep -q '^pool: note — noend not pulled (the hub leased nothing: credential needs a new login)' \
  && pass "S a lease that names the account and hands nothing: the note carries the hub's reason" \
  || fail "S errored lease rc=$rc: $out"
printf '[%s,["noend","sk-ant-oat01-NOEND","","%s"]]' "$base" "$far" > "$SB/hub.state"
out=$(sync_pool); rc=$?; r=$(rec)
[ "$rc" = 0 ] && pool_has sk-ant-oat01-NOEND && printf '%s' "$out" | grep -q 'pulled noend' \
  && case "$r" in "2 $((P0 + 1)) "*) true ;; *) false ;; esac && case "$out$r" in *"WARN pool: noend"*|*"not pulled"*) false ;; *) true ;; esac \
  && grep -qs '"claude:noend"' "$SB/db/alpha/cred-proxy/pool.json" \
  && pass "S the lease states an end, the manifest none: pulled in one sync, no note, no WARN about an end nobody knows" \
  || fail "S stated lease end rc=$rc rec=[$r]: $out"
! grep -qs 'sk-ant-' "$SB/db/.pool-sync.json" && pass "S no token in the sync record's notes" || fail "S a token leaked into .pool-sync.json"
printf '[%s]' "$base" > "$SB/hub.state"
out=$(sync_pool); rc=$?
[ "$rc" = 0 ] && ! pool_has sk-ant-oat01-NOEND && [ "$(pool_n claude)" = "$P0" ] || fail "S noend not dropped again rc=$rc: $out"
T1=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["synced"])' "$SB/db/.pool-sync.json")
kill "$(cat "$SB/hub.pid")" 2>/dev/null; sleep 0.3
out=$(sync_pool); rc=$?
st=$(bash "$BIN/fleet-credsep.sh" machine status 2>&1)
[ "$rc" = 1 ] && [ "$(pool_n claude)" = "$P0" ] \
  && [ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["synced"])' "$SB/db/.pool-sync.json")" = "$T1" ] \
  && case "$st" in *"pool sync failing"*) true ;; *) false ;; esac \
  && pass "S hub down: the pool left alone, the last sync time kept, status says failing" \
  || fail "S hub down rc=$rc: $out / $st"
rm -rf "$SB/node" "$SB/db/.pool-sync.json"

# ── U: one login's allowlist narrows, the other's does not (issue #3043) ────────────
P0=$(pool_n claude)
unstore() { # <login conf> <peer uid|-> <kind> <label>
  if [ "$2" = - ]; then FLEET_CONF_DIR="$1" bash "$BIN/fleet-cred-proxy.sh" unstore --kind "$3" --label "$4"
  else FLEET_CRED_TEST_PEER_UID=$2 FLEET_CONF_DIR="$1" bash "$BIN/fleet-cred-proxy.sh" unstore --kind "$3" --label "$4"; fi
}
unstore "$CB" "$BUID" claude pool1 >/dev/null 2>&1; rc=$?
TBP=$(FLEET_CRED_TEST_PEER_UID=$BUID FLEET_CONF_DIR="$CB" bash "$BIN/fleet-cred-proxy.sh" mint --account pool1 --sid b3 2>&1)
[ "$rc" = 0 ] && [ "$(pool_n claude)" = "$P0" ] && ! grep -qs '"claude:pool1"' "$SB/db/beta/cred-proxy/pool.json" \
  && grep -qs '"claude:pool1"' "$SB/db/alpha/cred-proxy/pool.json" \
  && case "$(call "$PORT" "$TP")" in *sk-ant-oat01-pool-v2*) true ;; *) false ;; esac \
  && case "$(call "$PORT" "$TBP")" in *sk-ant-oat01-pool-v2*) false ;; *) true ;; esac \
  && pass "U beta's pool1 withdrawn: beta not served it, alpha still is, the shared file stays" \
  || fail "U beta unstore rc=$rc pool=$(pool_n claude): $(cat "$SB/db/beta/cred-proxy/pool.json" 2>/dev/null)"
out=$(FLEET_CONF_DIR="$CA" FLEET_CRED_PROXY=1 FLEET_SESSION_WRAP=$$ bash "$BIN/fleet-session-cred.sh" mint --provider claude --sid u1 2>&1)
TU=$(printf '%s' "$out" | cut -f3); r1=$(call "$PORT" "$TU")
case "$r1" in *sk-ant-oat01-alpha*) X=main XT=sk-ant-oat01-alpha ;; *sk-ant-oat01-pool-v2*) X=pool1 XT=sk-ant-oat01-pool-v2 ;; *) X='' ;; esac
unstore "$CA" - claude "${X:-none}" >/dev/null 2>&1; rc=$?
r2=$(call "$PORT" "$TU")
[ -n "$X" ] && [ "$rc" = 0 ] && case "$r2" in *"$XT"*) false ;; *sk-ant-oat01-*) true ;; *) false ;; esac \
  && [ "$(pool_n claude)" = $((P0 - 1)) ] && ! pool_has "$XT" \
  && pass "U alpha's picked account ($X) withdrawn: the session moves to one alpha still holds, the file nobody names is gone" \
  || fail "U alpha unstore $X rc=$rc pool=$(pool_n claude): $r1 → $r2"
grep -q '"ev": "unstore"' "$SB/log/alpha.log" && grep -q '"ev": "unstore"' "$SB/log/beta.log" \
  && ! grep -q 'sk-ant-' "$SB/log/alpha.log" "$SB/log/beta.log" "$SB/log/shared.log" 2>/dev/null \
  && pass "U each withdrawal in its own login's log, no token" || fail "U logs"
out=$(FLEET_CONF_DIR="$CA" bash "$BIN/fleet-cred-proxy.sh" unstore --kind claude --label ../x 2>&1); rc=$?
[ "$rc" != 0 ] && pass "U an unsafe label: refused" || fail "U unsafe label rc=$rc: $out"
# put them back for D–G: the same bytes the store had
store "$CA" - claude "$X" "$XT" >/dev/null 2>&1
store "$CB" "$BUID" claude pool1 sk-ant-oat01-pool-v2 >/dev/null 2>&1
FLEET_CONF_DIR="$CA" bash "$BIN/fleet-session-cred.sh" revoke --sid u1 >/dev/null 2>&1
[ "$(pool_n claude)" = "$P0" ] && pass "U restored for the legs after" || fail "U restore: $(pool_n claude)"

# ── V: a subscription the hub dropped stops being served (issue #3744) ──────────────
# V1 the provider answers 401 for the account a session was picked onto: the same
#    request runs on the next account the login holds — never a 401 the session can
#    only answer with /login; V2 the agent hands the proxy its whole lease (`prune`):
#    an account the lease no longer lists leaves this login's index at once, a
#    session on it moves, the other login keeps it; a paused one takes no new session
out=$(FLEET_CONF_DIR="$CA" FLEET_CRED_PROXY=1 FLEET_SESSION_WRAP=$$ bash "$BIN/fleet-session-cred.sh" mint --provider claude --sid v1 2>&1)
TV=$(printf '%s' "$out" | cut -f3); r1=$(call "$PORT" "$TV")
case "$r1" in *sk-ant-oat01-alpha*) X=main XT=sk-ant-oat01-alpha OT=sk-ant-oat01-pool-v2 ;;
  *sk-ant-oat01-pool-v2*) X=pool1 XT=sk-ant-oat01-pool-v2 OT=sk-ant-oat01-alpha ;; *) X='' ;; esac
printf '%s\n' "$XT" > "$SB/fake.401"
# (the fake reads every account 99% full, so the pick moves each request: three
# requests are sure to land one on the refused account)
r2=$(call "$PORT" "$TV"; call "$PORT" "$TV"; call "$PORT" "$TV")
[ -n "$X" ] && [ "$(printf '%s' "$r2" | grep -o "$OT" | wc -l | tr -d ' ')" = 3 ] \
  && grep -q '"ev": "acct_switch".*"why": "401"' "$SB/log/alpha.log" \
  && pass "V1 $X answered 401: the same request ran on the other account, the session never saw the 401" \
  || fail "V1 401 on $X: $r1 → $r2"
: > "$SB/fake.401"
ctl_prune() { # <peer uid> <json keep> [json paused]
  python3 - "$SB/run/.shared/ctl.sock" "$1" "$2" "${3:-"{}"}" <<'PY'
import json, os, socket, sys
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1])
req = {"op": "prune", "keep": json.loads(sys.argv[3]), "paused": json.loads(sys.argv[4])}
s.sendall((json.dumps(req) + "\n").encode()); print(s.makefile().readline().strip())
PY
}
out=$(FLEET_CONF_DIR="$CA" FLEET_CRED_PROXY=1 FLEET_SESSION_WRAP=$$ bash "$BIN/fleet-session-cred.sh" mint --provider claude --sid v2 2>&1)
TV2=$(printf '%s' "$out" | cut -f3); call "$PORT" "$TV2" >/dev/null
res=$(ctl_prune "$MYUID" '{"claude":["main"],"codex":["default"]}'); r3=$(call "$PORT" "$TV2")
case "$res" in *'"gone": ["claude:pool1"]'*) true ;; *) false ;; esac \
  && ! grep -qs '"claude:pool1"' "$SB/db/alpha/cred-proxy/pool.json" && grep -qs '"claude:pool1"' "$SB/db/beta/cred-proxy/pool.json" \
  && case "$r3" in *sk-ant-oat01-alpha*) true ;; *) false ;; esac \
  && case "$(call "$PORT" "$TP")" in *sk-ant-oat01-pool-v2*) false ;; *) true ;; esac \
  && pass "V2 prune: pool1 (not in alpha's lease) gone from alpha at once — its sessions on main, beta keeps it ($res)" \
  || fail "V2 prune: $res · r3=$r3 · $(cat "$SB/db/alpha/cred-proxy/pool.json" 2>/dev/null)"
res=$(ctl_prune "$MYUID" '{"claude":["main"],"codex":["default"]}')
case "$res" in *'"gone": []'*) pass "V2 the same lease again: nothing more goes" ;; *) fail "V2 again: $res" ;; esac
store "$CA" - claude pool1 sk-ant-oat01-pool-v2 >/dev/null 2>&1
ctl_prune "$MYUID" '{"claude":["main","pool1"],"codex":["default"]}' '{"claude":["main"]}' >/dev/null
out=$(FLEET_CONF_DIR="$CA" FLEET_CRED_PROXY=1 FLEET_SESSION_WRAP=$$ bash "$BIN/fleet-session-cred.sh" mint --provider claude --sid v3 2>&1)
r4=$(call "$PORT" "$(printf '%s' "$out" | cut -f3)")
case "$r4" in *sk-ant-oat01-pool-v2*) pass "V2 main paused: a new session is picked onto pool1" ;; *) fail "V2 paused: $r4" ;; esac
ctl_prune "$MYUID" '{"claude":["main","pool1"],"codex":["default"]}' >/dev/null
for s in v1 v2 v3; do FLEET_CONF_DIR="$CA" bash "$BIN/fleet-session-cred.sh" revoke --sid "$s" >/dev/null 2>&1; done
[ "$(pool_n claude)" = "$P0" ] && ! grep -q 'sk-ant-' "$SB/log/alpha.log" "$SB/log/shared.log" 2>/dev/null \
  && pass "V restored for the legs after, no token in a log" || fail "V restore: $(pool_n claude)"

# ── W: cred_route=central reaches every login of the machine (M2 of #5928) ─────
route_of() { # <login conf> <peer uid|-> [--refresh] → the route word
  if [ "$2" = - ]; then FLEET_CONF_DIR="$1" bash "$BIN/fleet-cred-proxy.sh" route --json ${3:+"$3"} 2>/dev/null
  else FLEET_CRED_TEST_PEER_UID=$2 FLEET_CONF_DIR="$1" bash "$BIN/fleet-cred-proxy.sh" route --json ${3:+"$3"} 2>/dev/null; fi \
    | python3 -c 'import json,sys; print(json.load(sys.stdin).get("route",""))' 2>/dev/null
}
prune_as() { # <peer uid> — the agent's lease hand-off, keeping what is there
  python3 - "$SB/run/.shared/ctl.sock" "$1" <<'PY'
import json, socket, sys
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1])
req = {"op": "prune", "keep": {"claude": ["main", "pool1", "solo"], "codex": ["default"]}, "paused": {}, "peer_uid": int(sys.argv[2])}
s.sendall((json.dumps(req) + "\n").encode()); print(s.makefile().readline().strip())
PY
}
rm -f "$SB/hub.port"; python3 "$SB/hub.py" "$SB/hub.port" "$SB/hub.state" & echo $! > "$SB/hub.pid"   # leg S stopped it
for _ in $(seq 1 300); do [ -s "$SB/hub.port" ] && break; sleep 0.1; done
# each tenant's own node.env in its store (what the agent leases with); none before
for l in alpha:atok beta:btok; do
  [ -e "$SB/db/${l%%:*}/node.env" ] && { fail "W the rig: ${l%%:*} already has a node.env"; }
  (umask 077; printf 'CCQUOTA_HUB_URL=http://127.0.0.1:%s\nCCQUOTA_TOKEN=%s\n' "$(cat "$SB/hub.port")" "${l#*:}" > "$SB/db/${l%%:*}/node.env")
done
echo trusted > "$SB/hub.state.self"
route_of "$CA" - --refresh >/dev/null; route_of "$CB" "$BUID" --refresh >/dev/null
wa0=$(route_of "$CA" -); wb0=$(route_of "$CB" "$BUID")
printf ' Central \n' > "$SB/hub.state.route"
wa=$(route_of "$CA" - --refresh); wb=$(route_of "$CB" "$BUID")
[ "$wa0" != central ] && [ "$wb0" != central ] && [ "$wa" = central ] && [ "$wb" = central ] \
  && pass "W route --refresh from alpha read cred_route=central for beta too ($wa0/$wb0 → $wa/$wb)" \
  || fail "W refresh all: before $wa0/$wb0, after $wa/$wb"
rm -f "$SB/hub.state.route"
route_of "$CA" - --refresh >/dev/null
wa=$(route_of "$CA" -); wb=$(route_of "$CB" "$BUID")
[ "$wa" != central ] && [ "$wb" != central ] && pass "W the key gone: both logins off central again" \
  || fail "W key gone: $wa/$wb"
printf 'central' > "$SB/hub.state.route"
# a lease that takes nothing away is no switch: it asks the hub nothing (one
# broadcast is a lease on every node — never N reads of the roster for it)
res=$(prune_as "$BUID"); wb=$(route_of "$CB" "$BUID")
[ "$wb" != central ] && pass "W a lease that drops no subscription reads no route ($res)" \
  || fail "W a keep-everything prune asked the hub: beta $wb ($res)"
# one that takes a subscription away may be the switch: the route first
mkdir -p "$SB/db/beta/codex/wgone"; printf '{}' > "$SB/db/beta/codex/wgone/auth.json"
res=$(prune_as "$BUID"); wb=$(route_of "$CB" "$BUID"); wa=$(route_of "$CA" -)
[ "$wb" = central ] && [ "$wa" != central ] && [ ! -e "$SB/db/beta/codex/wgone/auth.json" ] \
  && pass "W beta's lease hand-off (prune) read the route for beta before any copy went ($res)" \
  || fail "W prune refresh: beta $wb alpha $wa ($res)"
rm -rf "$SB/db/beta/codex/wgone"
rm -f "$SB/hub.state.route"; echo untrusted > "$SB/hub.state.self"   # the legs after route as before: central
route_of "$CA" - --refresh >/dev/null; rm -f "$SB/hub.state.self" "$SB/db/alpha/node.env" "$SB/db/beta/node.env"
kill "$(cat "$SB/hub.pid")" 2>/dev/null

# ── D: no login reaches another's ────────────────────────────────────────────────
out=$(FLEET_CRED_AS=beta FLEET_CONF_DIR="$CA" bash "$BIN/fleet-cred-proxy.sh" mint --account main --sid x 2>&1); rc=$?
[ "$rc" != 0 ] && case "$out" in *"not your login"*) true ;; *) false ;; esac \
  && pass "D alpha asking as beta: refused ($out)" || fail "D --as beta rc=$rc: $out"
out=$(FLEET_CRED_TEST_PEER_UID=4242 FLEET_CONF_DIR="$CA" bash "$BIN/fleet-cred-proxy.sh" mint --account main --sid x 2>&1); rc=$?
[ "$rc" != 0 ] && case "$out" in *"has not joined"*) true ;; *) false ;; esac \
  && pass "D an unknown uid: refused" || fail "D unknown uid rc=$rc: $out"
FORGED=$(python3 - "$TA" <<'PY'
import base64, json, sys
t, p, s = sys.argv[1].split(".")
c = json.loads(base64.urlsafe_b64decode(p + "=" * (-len(p) % 4)))
c["lg"] = "beta"
print(".".join([t, base64.urlsafe_b64encode(json.dumps(c, separators=(",", ":")).encode()).rstrip(b"=").decode(), s]))
PY
)
case "$(call "$PORT" "$FORGED")" in *"bad signature"*) pass "D alpha's token re-labelled to beta: bad signature" ;;
  *) fail "D forged: $(call "$PORT" "$FORGED")" ;; esac
HP=$(python3 -c 'import base64,json,time; e=lambda b: base64.urlsafe_b64encode(b).rstrip(b"=").decode(); print("fcp-h1."+e(json.dumps({"id":"pass-b","exp":int(time.time())+3600}).encode())+".sig")')
case "$(call "$PORT" "$HP")" in *"not registered"*) pass "D an unregistered hub pass: 401" ;; *) fail "D hub pass: $(call "$PORT" "$HP")" ;; esac
printf '%s\n' "$HP" | FLEET_CRED_TEST_PEER_UID=$BUID FLEET_CONF_DIR="$CB" bash "$BIN/fleet-cred-proxy.sh" pass >/dev/null 2>&1
call "$PORT" "$HP" >/dev/null
grep -q '"sid": "h-' "$SB/log/beta.log" && ! grep -q '"sid": "h-' "$SB/log/alpha.log" \
  && pass "D a hub pass beta filed is beta's (its log, its renewal)" || fail "D hub pass not beta's"

# ── E: alpha's session from BEFORE the switch: its old port is gone (T600) ─────────
ro=$(call "$PORT" "$T0")
case "$ro" in *"names no login served here"*) pass "E a credential minted on alpha's own proxy: refused on the shared :$PORT" ;;
  *) fail "E old session: $ro" ;; esac
case "$(call "$OLDPORT" "$T0")" in *sk-ant*) fail "E alpha's old port :$OLDPORT is still served" ;;
  *) pass "E alpha's old port :$OLDPORT: nobody answers (T600)" ;; esac

# ── F: the person's line and the doctor row ──────────────────────────────────────
printf 'claude\tx\nclaude\tx\ncodex\tx\nzsh\tx\n' > "$SB/procs"
out=$(FLEET_CRED_ROLLOUT_PROCS="$SB/procs" FLEET_CONF_DIR="$CA" bash "$BIN/fleet-cred-rollout.sh" status --machine 2>&1)
case "$out" in "shared · $ME · on 2/2 logins · sessions 3/3") pass "F status --machine: $out" ;;
  *) fail "F status --machine: $out" ;; esac
out=$(FLEET_CRED_PROXY=1 FLEET_CONF_DIR="$CA" bash "$BIN/fleet-cred-proxy.sh" doctor 2>&1)
case "$out" in *"shared 全机共享（$ME 跑，2 个登录，版本 "*) pass "F doctor cred row: shared, $ME, 2 logins, the version" ;;
  *) fail "F doctor: $out" ;; esac
out=$(FLEET_CONF_DIR="$CA" bash "$BIN/fleet-credsep.sh" apply 2>&1)
case "$out" in "credsep: ok — shared · shared: current"*) pass "F the sync pass leaves a tenant alone, keeps the code current" ;;
  *) fail "F apply: $out" ;; esac

# ── G: no way back (issue #4675) ─────────────────────────────────────────────────
kill "$(cat "$SB/shared.pid")" 2>/dev/null; sleep 0.3
STORE0=$(cd "$SB/db" && find . -type f | LC_ALL=C sort)
out=$(bash "$BIN/fleet-credsep.sh" machine uninstall 2>&1); rc=$?
case "$rc:$out" in "2:"*"machine uninstall is gone (issue #4675)"*) pass "G machine uninstall: gone (exit 2)" ;; *) fail "G rc=$rc: $out" ;; esac
out=$(HOME="$SB/homes/beta" python3 -I "$BIN/fleet-credsep.py" uninstall --login beta --conf-dir "$CB" 2>&1); rc=$?
[ "$rc" = 2 ] && printf '%s' "$out" | grep -q "invalid choice: 'uninstall'" \
  && pass "G fleet-credsep.py has no uninstall (exit 2, T600)" || fail "G uninstall rc=$rc: $out"
[ "$(cd "$SB/db" && find . -type f | LC_ALL=C sort)" = "$STORE0" ] && [ -e "$SB/db/.shared.json" ] \
  && [ ! -e "$CA/accounts/pool1.hub" ] && [ ! -e "$CB/accounts/solo.hub" ] && [ ! -e "$SB/homes/beta/.codex/auth.json" ] \
  && pass "G every lease still in the store, none back in a home" \
  || fail "G something moved: $(cd "$SB/homes" && find . -name '*.json' -path '*accounts*' -o -name auth.json | tr '\n' ' ')"
sbreset
[ "$(snap)" = "$BEFORE" ] || fail "G the sandbox reset is not the logins as they were"

# ── H: a half install is finished, forward ─────────────────────────────────────────
out=$(bash "$BIN/fleet-credsep.sh" machine install --logins beta 2>&1) || fail "H setup install: $out"
rm -f "$CB/credsep.json"                       # the install stopped before its last step
out=$(bash "$BIN/fleet-credsep.sh" machine install --logins beta 2>&1); rc=$?
[ "$rc" = 0 ] && [ -e "$CB/credsep.json" ] && [ -f "$SB/db/beta/meta.json" ] \
  && [ ! -e "$CB/accounts/main.hub/.credentials.json" ] \
  && pass "H a half install is finished by install again: credsep.json back, nothing in the home" \
  || fail "H rc=$rc: $(printf '%s' "$out" | tail -3) · $(ls -a "$CB" | tr '\n' ' ')"
sbreset

# ── N: a login just opened joins the machine's shared proxy (issue #3155) ─────────
# fleet-login-new.sh's 7b runs `install --login <new> --fresh`: on a machine that
# runs the shared proxy the new login is a TENANT of it — never an own proxy the
# shared one's leases never reach. With no shared proxy: it brings the machine's
# one up, its first tenant — no login gets a proxy of its own (issue #4674).
newlogin() { # <login> <uid> → a home outside the homes dir (snap stays as it is)
  local H="$SB/new/$1"
  mkdir -p "$H/.config/claude-fleet" "$H/.claude/fleet/bin"
  printf '# claude-fleet\n# ---- [common] ----\nexport FLEET_CRED_PROXY=1\nexport FLEET_CRED_SEPARATE=1\n' > "$H/.config/claude-fleet/fleet.conf"
  printf '%s:%s:%s:%s\n' "$1" "$2" "$MYGID" "$H" >> "$SB/pw"
}
newlogin gamma 1999992; newlogin delta 1999993
out=$(bash "$BIN/fleet-credsep.sh" machine install --logins beta 2>&1) || fail "N setup install: $out"
out=$(FLEET_CREDSEP_JOIN_WAIT=1 HOME="$SB/new/gamma" python3 -I "$BIN/fleet-credsep.py" install --login gamma --fresh \
  --conf-dir "$SB/new/gamma/.config/claude-fleet" --install-dir "$SB/new/gamma/.claude/fleet" 2>&1); rc=$?
python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); r=json.load(open(sys.argv[2])); s=json.load(open(sys.argv[3]))
sys.exit(0 if m.get("mode")=="shared" and r.get("shared") and r["run"].endswith("/.shared") and "gamma" in s["logins"] else 1)' \
  "$SB/db/gamma/meta.json" "$SB/new/gamma/.config/claude-fleet/credsep.json" "$SB/db/.shared.json" 2>/dev/null \
  && [ "$rc" = 0 ] && [ ! -e "$SB/daemons/com.claude-fleet.credsep.gamma.plist" ] \
  && [ ! -e "$SB/daemons/claude-fleet-credsep-gamma.service" ] \
  && case "$out" in *"gamma joins it as a tenant"*) true ;; *) false ;; esac \
  && pass "N a fresh login on a shared machine: a tenant of the shared proxy (record names it), no own proxy" \
  || fail "N fresh gamma rc=$rc: $(printf '%s' "$out" | tail -4) · $(ls "$SB/daemons")"
sbreset; rm -rf "$SB/new/gamma/.config/claude-fleet/credsep.json"
out=$(FLEET_CREDSEP_JOIN_WAIT=0 HOME="$SB/new/delta" python3 -I "$BIN/fleet-credsep.py" install --login delta --fresh \
  --conf-dir "$SB/new/delta/.config/claude-fleet" --install-dir "$SB/new/delta/.claude/fleet" 2>&1); rc=$?
python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); s=json.load(open(sys.argv[2]))
sys.exit(0 if m.get("mode") == "shared" and s.get("logins") == ["delta"] else 1)' "$SB/db/delta/meta.json" "$SB/db/.shared.json" 2>/dev/null \
  && [ "$rc" = 0 ] && ! compgen -G "$SB/daemons/*credsep*delta*" >/dev/null \
  && { [ -e "$SB/daemons/com.claude-fleet.cred-proxy-shared.plist" ] || [ -e "$SB/daemons/claude-fleet-cred-proxy-shared.service" ]; } \
  && pass "N no shared proxy: a fresh login brings the machine's one up as its first tenant — no own proxy (#4674)" \
  || fail "N fresh delta rc=$rc: $(printf '%s' "$out" | tail -4) · $(ls "$SB/daemons")"
sbreset

# ── I: the way back fails too: say so, keep the store, print the steps ──────────────
mkdir -p "$SB/shim"
cat > "$SB/shim/launchctl" <<'EOF'
#!/bin/sh
case "$1" in print) exit 113 ;; bootstrap) echo "Bootstrap failed: 5: Input/output error"; exit 5 ;; esac
exit 0
EOF
cat > "$SB/shim/systemctl" <<'EOF'
#!/bin/sh
case "$*" in *ccquota-agent-*) case "$1" in enable|restart) echo "Job failed"; exit 5 ;; esac ;; esac
exit 0
EOF
chmod +x "$SB/shim/launchctl" "$SB/shim/systemctl"
printf '#!/bin/sh\nexec /bin/sleep 1\n' > "$SB/homes/beta/run-agent.sh"; chmod +x "$SB/homes/beta/run-agent.sh"
if [ "$(uname)" = Darwin ]; then AG="$SB/daemons/com.ccquota.agent.beta.plist"
  python3 -c 'import plistlib, sys; open(sys.argv[1], "wb").write(plistlib.dumps({"Label": "com.ccquota.agent.beta",
"ProgramArguments": [sys.argv[2]], "RunAtLoad": True}))' "$AG" "$SB/homes/beta/run-agent.sh"
else AG="$SB/daemons/ccquota-agent-beta.service"; printf '[Service]\nExecStart=%s\n' "$SB/homes/beta/run-agent.sh" > "$AG"; fi
AG0=$(cksum < "$AG")
out=$(PATH="$SB/shim:$PATH" FLEET_CREDSEP_SVC=1 FLEET_CREDSEP_BOOT_TRIES=1 bash "$BIN/fleet-credsep.sh" machine install --logins beta 2>&1); rc=$?
[ "$rc" = 5 ] && printf '%s' "$out" | grep -q 'rollback: beta — FAILED at' \
  && printf '%s' "$out" | grep -q 'rollback INCOMPLETE' \
  && printf '%s' "$out" | grep -Eq '^  [0-9]+\. .*(launchctl bootstrap system|systemctl restart)' \
  && pass "I the way back failed: exit 5, the manual steps printed" || fail "I rc=$rc: $(printf '%s' "$out" | tail -8)"
grep -q 'sk-ant-oat01-beta' "$CB/accounts/main.hub/.credentials.json" 2>/dev/null && [ ! -L "$CB/node.env" ] \
  && [ "$(cksum < "$AG")" = "$AG0" ] \
  && pass "I the credentials and the agent definition are back all the same" || fail "I files: $(ls -la "$CB" | tr '\n' ' ')"
ls -d "$SB/db"/beta.rolledback-* >/dev/null 2>&1 && [ ! -e "$SB/db/beta" ] && [ ! -e "$CB/credsep.json" ] \
  && pass "I the store kept as beta.rolledback-* for the person; nothing reads it as separated" \
  || fail "I store: $(ls -a "$SB/db" 2>&1 | tr '\n' ' ')"

[ "$FAIL" = 0 ] && echo "fleet-cred-shared-selftest: OK" || { echo "fleet-cred-shared-selftest: FAILED"; exit 1; }
