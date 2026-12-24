#!/bin/bash
# fleet-run-selftest.sh — a session on a client-only computer (issue #2136,
# EPIC #2133 C6): bin/fleet-run.sh (and bin/fleet-run-assert.py, which signs its
# worker assertion) with a stub fleet-session-cred.sh and stub
# agents, and bin/fleet-cred-scan.py in a sandbox HOME. No network, no tmux.
# The hub's half (fleetid.ClientFleetID, the pass for a client fleet) is pinned
# by Go: TestClientFleetIDMatchesPython, TestSessionCredClientComputer.
#
# What it pins:
#   A. usage     no agent / an unknown one → exit 2
#   B. off       FLEET_CRED_PROXY=0 → exit 3, nothing minted, no agent run
#   C. assert    the mint gets a worker assertion that verifies with the node
#                token's sha256 and names uuid5(NAMESPACE_URL, "fleet-client:"+hash)
#                — the token never in the stub's argv
#   D. claude    ANTHROPIC_BASE_URL=127.0.0.1:<port>, CLAUDE_CODE_OAUTH_TOKEN =
#                the pass, ANTHROPIC_API_KEY gone, args passed through, the
#                agent's exit status kept, revoke at exit
#   E. codex     the `fleet` provider on <port>/codex, env_key carries the pass,
#                CODEX_HOME = the mirror, revoke at exit
#   F. refused   mint fails → exit 1, no agent run
#   G. scan      a readable pool credential = 1 route (real=1); denied = 0; a
#                credential-shaped env value counts with no --hashes; `hashes`
#                prints digests, never a token
#   H. separated node.env is the store's, not this login's to read (credsep.json):
#                the proxy's `node-hash` is the signing key — the same assertion,
#                the same client fleet, the hash in no argv; a readable node.env
#                never asks the proxy; no answer / not a sha256 → exit 1, nothing
#                minted, no agent run
#   I. no token  neither node.env nor credsep.json → the refusal it always was
#   J. helper    bin/fleet-run-assert.py asked directly, as bin/fleet-pool-run.sh
#                asks it: no --conf reads $FLEET_CONF_DIR; --as names the caller
#                in the refusal; anything else is usage, exit 2
#                --worker <fleet uuid>/<fleet id> (BREAK-IT `cred-codex-shell-
#                continue`): the assertion names THAT worker, same key — what a
#                shell that reopens one of this login's own fleet sessions hands
#                the hub; any other shape is usage, exit 2, nothing on stdout
set -uo pipefail
BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$BIN/selftest-lib.sh"
CHECKS=0
TMPB=${TMPDIR:-/tmp}
st_sandbox "${TMPB%/}/frun.XXXXXX"

SB="$WORK/bin"; mkdir -p "$SB" "$WORK/path" "$WORK/home" "$WORK/conf"
ln -s "$BIN/fleet-run.sh" "$SB/fleet-run.sh"
ln -s "$BIN/fleet-run-assert.py" "$SB/fleet-run-assert.py"
TOKEN="node-token-$$"
printf 'CCQUOTA_TOKEN=%s\nCCQUOTA_HUB_URL=http://127.0.0.1:9\n' "$TOKEN" > "$WORK/conf/node.env"
# the stub: records what mint was handed; FAKE_MINT_RC fails it
cat > "$SB/fleet-session-cred.sh" <<'SH'
#!/bin/bash
log="$FAKE_LOG"
case "$1" in
  on) [ "${FLEET_CRED_PROXY:-0}" = 1 ] ;;
  mint) printf '%s\n' "$*" >> "$log"; printf '%s\n' "${FLEET_WORKER_ASSERT:-}" > "$FAKE_ASSERT"
        [ "${FAKE_MINT_RC:-0}" = 0 ] || exit "$FAKE_MINT_RC"
        printf 'central\t4242\tfcp-h1.PASS\n' ;;
  codex-home) d="$FAKE_DIR/mirror"; mkdir -p "$d"; printf '%s\n' "$d" ;;
  revoke) printf '%s\n' "$*" >> "$log" ;;
esac
SH
chmod +x "$SB/fleet-session-cred.sh"
# the proxy a separated login asks: node-hash answers FAKE_NODE_HASH (empty = it
# does not answer); every ask is recorded
cat > "$SB/fleet-cred-proxy.sh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_PROXY_LOG"
[ "$1" = node-hash ] && [ -n "${FAKE_NODE_HASH:-}" ] || { echo 'fleet-cred-proxy: node-hash: no answer' >&2; exit 1; }
printf '%s\n' "$FAKE_NODE_HASH"
SH
chmod +x "$SB/fleet-cred-proxy.sh"
for a in claude codex; do
  cat > "$WORK/path/$a" <<'SH'
#!/bin/bash
{ printf 'argv=%s\n' "$*"
  printf 'base=%s\n' "${ANTHROPIC_BASE_URL:-}"
  printf 'tok=%s\n' "${CLAUDE_CODE_OAUTH_TOKEN:-}"
  printf 'apikey=%s\n' "${ANTHROPIC_API_KEY:-}"
  printf 'cx=%s\n' "${FLEET_CODEX_SESSION_CRED:-}"
  printf 'home=%s\n' "${CODEX_HOME:-}"; } > "$FAKE_OUT"
exit 7
SH
  chmod +x "$WORK/path/$a"
done
export FAKE_LOG="$WORK/log" FAKE_ASSERT="$WORK/assert" FAKE_OUT="$WORK/out" FAKE_DIR="$WORK"
export FAKE_PROXY_LOG="$WORK/proxy-log"; : > "$FAKE_PROXY_LOG"
run() { env HOME="$WORK/home" FLEET_CONF_DIR="$WORK/conf" PATH="$WORK/path:/usr/bin:/bin" \
          ANTHROPIC_API_KEY=leftover "$@" "$SB/fleet-run.sh"; }

# A. usage
run FLEET_CRED_PROXY=1 >/dev/null 2>&1; [ $? = 2 ] || st_fail 'A: no agent should exit 2'; st_count
"$SB/fleet-run.sh" vim >/dev/null 2>&1; [ $? = 2 ] || st_fail 'A: unknown agent should exit 2'; st_count

# B. off
: > "$FAKE_LOG"; rm -f "$FAKE_OUT"
env HOME="$WORK/home" FLEET_CONF_DIR="$WORK/conf" PATH="$WORK/path:/usr/bin:/bin" FLEET_CRED_PROXY=0 \
  "$SB/fleet-run.sh" claude -p hi >/dev/null 2>&1
[ $? = 3 ] || st_fail 'B: switched off should exit 3'; st_count
[ ! -s "$FAKE_LOG" ] && [ ! -e "$FAKE_OUT" ] || st_fail 'B: off still minted or ran the agent'; st_count

# C + D. claude
: > "$FAKE_LOG"
env HOME="$WORK/home" FLEET_CONF_DIR="$WORK/conf" PATH="$WORK/path:/usr/bin:/bin" FLEET_CRED_PROXY=1 \
  ANTHROPIC_API_KEY=leftover "$SB/fleet-run.sh" claude -p 'say PONG' 2>/dev/null
[ $? = 7 ] || st_fail "D: the agent's exit status was not kept"; st_count
grep -q "$TOKEN" "$FAKE_LOG" && st_fail 'C: the node token reached an argv'; st_count
# verify <node token> <assertion> — signed with the token's sha256, in its client fleet
verify() { python3 -I - "$1" "$2" <<'PY'
import base64, hashlib, hmac, json, sys, uuid
tok, a = sys.argv[1], sys.argv[2]
h = hashlib.sha256(tok.encode()).hexdigest()
head, _, sig = a.rpartition(".")
want = base64.urlsafe_b64encode(hmac.new(h.encode(), head.encode(), hashlib.sha256).digest()).rstrip(b"=").decode()
assert sig == want, "signature"
p = head.split(".")[1]
c = json.loads(base64.urlsafe_b64decode(p + "=" * (-len(p) % 4)))
fleet = str(uuid.uuid5(uuid.NAMESPACE_URL, "fleet-client:" + h))
assert c["v"] == 1 and c["fleet_uuid"] == fleet and c["worker_id"] == fleet + "/" + c["fid"], c
assert 0 < c["exp"] - c["iat"] <= 300, c
PY
}
verify "$TOKEN" "$(cat "$FAKE_ASSERT")" || st_fail 'C: the assertion does not verify / names the wrong fleet'
st_count
[ ! -s "$FAKE_PROXY_LOG" ] || st_fail 'C: a readable node.env still asked the proxy for the hash'; st_count
grep -q '^argv=-p say PONG$' "$FAKE_OUT" || st_fail 'D: args not passed through'; st_count
grep -q '^base=http://127.0.0.1:4242$' "$FAKE_OUT" || st_fail 'D: ANTHROPIC_BASE_URL'; st_count
grep -q '^tok=fcp-h1.PASS$' "$FAKE_OUT" || st_fail 'D: CLAUDE_CODE_OAUTH_TOKEN is not the pass'; st_count
grep -q '^apikey=$' "$FAKE_OUT" || st_fail 'D: ANTHROPIC_API_KEY survived'; st_count
grep -q '^mint --provider claude --sid c-' "$FAKE_LOG" || st_fail 'D: mint not asked for claude'; st_count
grep -q '^revoke --sid c-' "$FAKE_LOG" || st_fail 'D: no revoke at exit'; st_count

# E. codex
: > "$FAKE_LOG"
env HOME="$WORK/home" FLEET_CONF_DIR="$WORK/conf" PATH="$WORK/path:/usr/bin:/bin" FLEET_CRED_PROXY=1 \
  "$SB/fleet-run.sh" codex exec hi 2>/dev/null
grep -q 'model_provider="fleet"' "$FAKE_OUT" || st_fail 'E: no fleet provider'; st_count
grep -q 'base_url="http://127.0.0.1:4242/codex"' "$FAKE_OUT" || st_fail 'E: provider base_url'; st_count
grep -q 'exec hi$' "$FAKE_OUT" || st_fail 'E: args not passed through'; st_count
grep -q '^cx=fcp-h1.PASS$' "$FAKE_OUT" || st_fail 'E: env_key does not carry the pass'; st_count
grep -q "^home=$WORK/mirror\$" "$FAKE_OUT" || st_fail 'E: CODEX_HOME is not the mirror'; st_count
[ -d "$WORK/home/.codex" ] || st_fail 'E: the real home was not made'; st_count
grep -q '^revoke --sid c-' "$FAKE_LOG" || st_fail 'E: no revoke at exit'; st_count

# F. refused
rm -f "$FAKE_OUT"
env HOME="$WORK/home" FLEET_CONF_DIR="$WORK/conf" PATH="$WORK/path:/usr/bin:/bin" FLEET_CRED_PROXY=1 FAKE_MINT_RC=1 \
  "$SB/fleet-run.sh" claude >/dev/null 2>&1
[ $? = 1 ] && [ ! -e "$FAKE_OUT" ] || st_fail 'F: a refused mint must exit 1 and run nothing'; st_count

# G. scan
SH_HOME="$WORK/shome"; mkdir -p "$SH_HOME/.config/claude-fleet/accounts/a.hub" "$WORK/cwd"
CRED="$SH_HOME/.config/claude-fleet/accounts/a.hub/.credentials.json"
REAL="sk-ant-oat01-$(printf 'A%.0s' $(seq 1 40))"
printf '{"claudeAiOauth":{"accessToken":"%s"}}' "$REAL" > "$CRED"
scan() { (cd "$WORK/cwd" && env -u FLEET_CONF_DIR -u XDG_CONFIG_HOME HOME="$SH_HOME" "$@" python3 "$BIN/fleet-cred-scan.py" ${ARGS[@]+"${ARGS[@]}"}); }
ARGS=(hashes); scan > "$WORK/hashes" 2>/dev/null || st_fail 'G: hashes failed'
grep -q "$REAL" "$WORK/hashes" && st_fail 'G: hashes printed a token'; st_count
[ "$(grep -c '^[0-9a-f]\{64\}$' "$WORK/hashes")" = 1 ] || st_fail 'G: hashes should print one digest'; st_count
ARGS=(scan --no-hub --hashes "$WORK/hashes")
out=$(scan); [ $? = 1 ] || st_fail 'G: a readable pool credential must exit 1'; st_count
printf '%s\n' "$out" | grep -q '^scan: routes-with-credential=1 ' || st_fail "G: readable: $out"; st_count
printf '%s\n' "$out" | grep -q "$REAL" && st_fail 'G: scan printed a token'; st_count
chmod 000 "$CRED"
if [ ! -r "$CRED" ]; then   # root reads anyway — the leg needs a real denial
  out=$(scan); [ $? = 0 ] || st_fail "G: denied should be 0 routes: $out"; st_count
fi
chmod 600 "$CRED"; rm -f "$CRED"
ARGS=(scan --no-hub)
out=$(scan LEAK="sk-ant-oat01-$(printf 'B%.0s' $(seq 1 40))")
printf '%s\n' "$out" | grep -q '^scan: routes-with-credential=1 ' || st_fail "G: env leak not counted: $out"; st_count

# H. separated: node.env is a link into the role account's store, which this
# login cannot read — the proxy that holds the token hands over its hash alone
SC="$WORK/sconf"; mkdir -p "$SC"
printf '{"run": "%s/run"}\n' "$WORK" > "$SC/credsep.json"
ln -s "$WORK/store/node.env" "$SC/node.env"
STOKEN="store-token-$$"
SHASH=$(printf '%s' "$STOKEN" | python3 -I -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())')
srun() { env HOME="$WORK/home" FLEET_CONF_DIR="$SC" PATH="$WORK/path:/usr/bin:/bin" FLEET_CRED_PROXY=1 "$@" "$SB/fleet-run.sh" claude -p hi; }
: > "$FAKE_LOG"; : > "$FAKE_ASSERT"; rm -f "$FAKE_OUT"
srun FAKE_NODE_HASH="$SHASH" 2>/dev/null
[ $? = 7 ] || st_fail 'H: separated — with the hash from the proxy the launch did not proceed'; st_count
grep -qx 'node-hash' "$FAKE_PROXY_LOG" || st_fail 'H: separated — the proxy was not asked for node-hash'; st_count
verify "$STOKEN" "$(cat "$FAKE_ASSERT")" || st_fail "H: separated — the assertion is not signed with the proxy's hash / names the wrong fleet"
st_count
grep -q "$SHASH" "$FAKE_LOG" && st_fail 'H: the node token hash reached an argv'; st_count
grep -q '^mint --provider claude --sid c-' "$FAKE_LOG" && grep -q '^revoke --sid c-' "$FAKE_LOG" \
  || st_fail 'H: separated — no mint / no revoke at exit'; st_count
grep -q '^tok=fcp-h1.PASS$' "$FAKE_OUT" || st_fail 'H: separated — the agent did not get the pass'; st_count
# the proxy does not answer, or answers something that is no sha256: refused
for bad in '' 'not-a-hash' "${SHASH%?}" "${SHASH%?}G"; do
  : > "$FAKE_LOG"; rm -f "$FAKE_OUT"
  err=$(srun FAKE_NODE_HASH="$bad" 2>&1 >/dev/null)
  [ $? = 1 ] && [ ! -s "$FAKE_LOG" ] && [ ! -e "$FAKE_OUT" ] \
    || st_fail "H: separated, the proxy said [$bad] — must exit 1, mint nothing, run nothing"; st_count
  case "$err" in *separated*'credential proxy'*) ;; *) st_fail "H: separated, no hash — the refusal does not say so: $err" ;; esac; st_count
done

# I. no token anywhere: not a node, not separated — the refusal it always was
mkdir -p "$WORK/nconf"; : > "$FAKE_LOG"; : > "$FAKE_PROXY_LOG"; rm -f "$FAKE_OUT"
err=$(env HOME="$WORK/home" FLEET_CONF_DIR="$WORK/nconf" PATH="$WORK/path:/usr/bin:/bin" FLEET_CRED_PROXY=1 \
  FAKE_NODE_HASH="$SHASH" "$SB/fleet-run.sh" claude -p hi 2>&1 >/dev/null)
[ $? = 1 ] && [ ! -s "$FAKE_LOG" ] && [ ! -e "$FAKE_OUT" ] || st_fail 'I: no node token must exit 1, mint nothing, run nothing'; st_count
[ "$err" = 'fleet run: this computer has no node token (node.env) — run `fleet login` (or `fleet node join`) first' ] \
  || st_fail "I: the refusal changed: $err"; st_count
[ ! -s "$FAKE_PROXY_LOG" ] || st_fail 'I: not separated, yet the proxy was asked for the hash'; st_count

# J. the helper itself, the way another caller asks it (bin/fleet-pool-run.sh: no
# --conf, the answer on stdout, nothing else)
a=$(env HOME="$WORK/home" FLEET_CONF_DIR="$WORK/conf" python3 -I "$SB/fleet-run-assert.py" 2>/dev/null)
[ $? = 0 ] && verify "$TOKEN" "$a" || st_fail 'J: no --conf — $FLEET_CONF_DIR was not read / the assertion does not verify'; st_count
[ "$(printf '%s\n' "$a" | wc -l | tr -d ' ')" = 1 ] || st_fail 'J: stdout is not the assertion alone, on one line'; st_count
a=$(env -u FLEET_CONF_DIR -u XDG_CONFIG_HOME HOME="$WORK/jhome" python3 -I "$SB/fleet-run-assert.py" --conf "$WORK/conf" 2>/dev/null)
[ $? = 0 ] && verify "$TOKEN" "$a" || st_fail 'J: --conf DIR was not read'; st_count
err=$(python3 -I "$SB/fleet-run-assert.py" --conf "$WORK/nconf" --as 'fleet pool' 2>&1 >/dev/null)
[ $? = 1 ] || st_fail 'J: no key to sign with must exit 1'; st_count
case "$err" in 'fleet pool: this computer has no node token'*) ;; *) st_fail "J: --as does not name the caller in the refusal: $err" ;; esac; st_count
out=$(python3 -I "$SB/fleet-run-assert.py" --conf "$WORK/nconf" 2>/dev/null)
[ -z "$out" ] || st_fail 'J: a refusal printed something on stdout'; st_count
python3 -I "$SB/fleet-run-assert.py" --conf >/dev/null 2>&1; [ $? = 2 ] || st_fail 'J: --conf with no DIR should exit 2'; st_count
python3 -I "$SB/fleet-run-assert.py" --token x >/dev/null 2>&1; [ $? = 2 ] || st_fail 'J: an unknown option should exit 2'; st_count
# --worker: a new opening of the worker it names (bin/fleet-session-cred.sh mint
# --continues asks so on the central route) — not the client fleet, not a new id
JW="aaaaaaaa-1111-4111-8111-111111111111/bbbbbbbb-2222-4222-8222-222222222222"
verify_worker() { python3 -I - "$1" "$2" "$3" <<'PY'
import base64, hashlib, hmac, json, sys
tok, a, wid = sys.argv[1:4]
h = hashlib.sha256(tok.encode()).hexdigest()
head, _, sig = a.rpartition(".")
want = base64.urlsafe_b64encode(hmac.new(h.encode(), head.encode(), hashlib.sha256).digest()).rstrip(b"=").decode()
assert head.startswith("fwa1.") and sig == want, "signature"
p = head.split(".")[1]
c = json.loads(base64.urlsafe_b64decode(p + "=" * (-len(p) % 4)))
fleet, fid = wid.split("/")
assert c["v"] == 1 and c["worker_id"] == wid and c["fleet_uuid"] == fleet and c["fid"] == fid, c
assert 0 < c["exp"] - c["iat"] <= 300, c
PY
}
a=$(python3 -I "$SB/fleet-run-assert.py" --conf "$WORK/conf" --as 'fleet pool' --worker "$JW" 2>/dev/null)
[ $? = 0 ] && verify_worker "$TOKEN" "$a" "$JW" 2>/dev/null || st_fail 'J: --worker — the assertion does not name that worker / does not verify with the node token'; st_count
verify "$TOKEN" "$a" 2>/dev/null && st_fail 'J: --worker — the assertion still names the client fleet'; st_count
[ "$(printf '%s\n' "$a" | wc -l | tr -d ' ')" = 1 ] || st_fail 'J: --worker — stdout is not the assertion alone, on one line'; st_count
b=$(python3 -I "$SB/fleet-run-assert.py" --conf "$WORK/conf" --worker "$JW" 2>/dev/null)
verify_worker "$TOKEN" "$b" "$JW" 2>/dev/null || st_fail 'J: --worker — a second ask does not verify'; st_count
for bad in x "${JW%?}" "${JW}0" "$JW/x" "${JW%%/*}" "${JW%%/*}/issue-12" "$(printf '%s' "$JW" | tr 'a-f' 'A-F')" \
           "../$JW" "$JW
$JW" ''; do
  out=$(python3 -I "$SB/fleet-run-assert.py" --conf "$WORK/conf" --worker "$bad" 2>/dev/null)
  [ "$?:$out" = "2:" ] || st_fail "J: --worker [$bad] should be usage (exit 2) with nothing on stdout"; st_count
done
python3 -I "$SB/fleet-run-assert.py" --conf "$WORK/conf" --worker >/dev/null 2>&1; [ $? = 2 ] || st_fail 'J: --worker with no id should exit 2'; st_count
err=$(python3 -I "$SB/fleet-run-assert.py" --conf "$WORK/nconf" --as 'fleet pool' --worker "$JW" 2>&1 >/dev/null)
[ $? = 1 ] || st_fail 'J: --worker with no key to sign with must exit 1'; st_count

echo "fleet-run selftest: PASS ($CHECKS checks)"
