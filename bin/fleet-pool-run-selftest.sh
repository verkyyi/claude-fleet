#!/bin/bash
# fleet-pool-run-selftest.sh — bin/fleet-pool-run.sh and shell/fleet-pool.zsh (task
# KEA0): `claude` / `codex` typed at a managed login's shell get a session
# credential from the login's proxy and run on it; it is revoked at the exit;
# ~/.fleet-pool-off, FLEET_SHELL_POOL=0, an already wired environment, a proxy
# that binds nothing (4) or fails pass straight to the plain program. A stand-in
# fleet-session-cred.sh (FLEET_POOL_SESSION_CRED) and stand-in agents on PATH.
# The central route (BREAK-IT `cred-pool-run-central`): a mint that wants a worker
# assertion gets one from bin/fleet-run-assert.py — signed with the node token's
# sha256, or on a separated login the proxy's `node-hash` — through its
# environment alone; no key to sign with is the old fallback, word for word.
# The opt-outs, the mint and Claude's wiring are bin/fleet-pool-lib.sh's (shared
# with bin/fleet-pool-launch.sh): a tree without it runs the plain program.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_sandbox "${TMPDIR:-/tmp}/poolrun.XXXXXX"
st_tally
RUN="$BIN/fleet-pool-run.sh"
LIB="$BIN/fleet-pool-lib.sh"
mkdir -p "$WORK/bin" "$WORK/home"
cat > "$WORK/sc.sh" <<'SH'
#!/bin/bash
echo "$*" >> "$POOL_T/sc.calls"
case "$1" in
  mint) case "${POOL_MINT_RC:-0}" in 0) printf 'direct\t18923\tfcp1.SECRET\n' ;; *) exit "$POOL_MINT_RC" ;; esac ;;
  codex-home) mkdir -p "$POOL_T/ch"; echo "$POOL_T/ch" ;;
  revoke) : ;;
esac
SH
for t in claude codex; do
  cat > "$WORK/bin/$t" <<SH
#!/bin/bash
echo "$t argv=\$* base=\${ANTHROPIC_BASE_URL:-} tok=\${CLAUDE_CODE_OAUTH_TOKEN:-} cx=\${FLEET_CODEX_SESSION_CRED:-} home=\${CODEX_HOME:-}"
SH
done
chmod +x "$WORK/sc.sh" "$WORK/bin/claude" "$WORK/bin/codex"
# FLEET_CONF_DIR: an empty one — nothing for fleet-run-assert.py to sign with, so
# these legs mint with no assertion, as they always did
mkdir -p "$WORK/conf"
run() { env -u ANTHROPIC_BASE_URL -u FLEET_CRED_SID -u CLAUDE_CODE_OAUTH_TOKEN -u FLEET_WORKER_CRED -u FLEET_WORKER_ASSERT \
          HOME="$WORK/home" FLEET_CONF_DIR="$WORK/conf" POOL_T="$WORK" \
          FLEET_POOL_SESSION_CRED="$WORK/sc.sh" PATH="$WORK/bin:/usr/bin:/bin" "$@" 2>"$WORK/err"; }

: > "$WORK/sc.calls"
out=$(run bash "$RUN" claude -p hi)
st_eq claude-wired "claude argv=-p hi base=http://127.0.0.1:18923 tok=fcp1.SECRET cx= home=" "$out"
st_has claude-said "$(cat "$WORK/err")" "共享订阅"
st_hasnt claude-no-secret-said "$(cat "$WORK/err")" "SECRET"
st_has claude-revoked "$(cat "$WORK/sc.calls")" "revoke --sid pool-"
st_has claude-mint "$(cat "$WORK/sc.calls")" "mint --provider claude --sid pool-"

out=$(run bash "$RUN" codex exec x)
st_has codex-provider "$out" 'model_provider="fleet"'
st_has codex-cred "$out" "cx=fcp1.SECRET home=$WORK/ch"
st_has codex-args "$out" "exec x"

touch "$WORK/home/.fleet-pool-off"
out=$(run bash "$RUN" claude -p hi); st_eq off-file "claude argv=-p hi base= tok= cx= home=" "$out"
rm -f "$WORK/home/.fleet-pool-off"
out=$(run env FLEET_SHELL_POOL=0 bash "$RUN" claude); st_eq off-env "claude argv= base= tok= cx= home=" "$out"
out=$(run env ANTHROPIC_BASE_URL=http://x bash "$RUN" claude); st_has wired-already "$out" "base=http://x tok="
out=$(run env POOL_MINT_RC=4 bash "$RUN" claude); st_eq nothing-bound "claude argv= base= tok= cx= home=" "$out"
out=$(run env POOL_MINT_RC=1 bash "$RUN" claude); st_eq mint-failed "claude argv= base= tok= cx= home=" "$out"
st_has mint-failed-said "$(cat "$WORK/err")" "没接上"

# a person's own pod that hands Codex a pass outside any session (bin/fleet-codex-bare.sh):
# `codex` goes straight to the release's bin/pod-agent/codex — no mint here, no «没接上»
# line before the shim runs (2026-12-13: printed on every bare-eligible pod, though the
# shim then worked). The same rule as fleet_exec_region.py bare_agent and the shim's
# bare_agent_here, held here to one answer.
mkdir -p "$WORK/pr/bin/pod-agent"
cp "$RUN" "$LIB" "$WORK/pr/bin/"
printf '#!/bin/bash\necho "SHIM argv=$*"\n' > "$WORK/pr/bin/pod-agent/codex"
chmod +x "$WORK/pr/bin/pod-agent/codex"
printf 'FLEET_EXEC_REGION=cn-codex\n' > "$WORK/devnet-cnx.env"
printf 'FLEET_POD_BARE_AGENTS=codex\n' > "$WORK/devnet-named.env"
printf 'FLEET_EXEC_REGION=cn\n' > "$WORK/devnet-cn.env"
PR="$WORK/pr/bin/fleet-pool-run.sh"
: > "$WORK/sc.calls"
out=$(run env -u FLEET_EXEC_REGION -u FLEET_POD_BARE_AGENTS FLEET_DEVNET_ENV="$WORK/devnet-cnx.env" bash "$PR" codex exec x)
st_eq bare-pod-shim "SHIM argv=exec x" "$out"
st_hasnt bare-pod-no-warning "$(cat "$WORK/err")" "没接上"
st_eq bare-pod-no-mint "" "$(cat "$WORK/sc.calls")"
out=$(run env FLEET_EXEC_REGION=cn-codex POOL_MINT_RC=1 bash "$PR" codex); st_eq bare-pod-env-shim "SHIM argv=" "$out"
st_eq bare-pod-env-no-word "" "$(cat "$WORK/err")"
out=$(run env FLEET_EXEC_REGION=cn-codex bash "$PR" claude -p hi)
st_has bare-pod-claude-as-before "$out" "claude argv=-p hi base=http://127.0.0.1:18923"
for c in /dev/null devnet-cnx.env devnet-named.env devnet-cn.env; do
  f="$c"; [ "$c" = /dev/null ] || f="$WORK/$c"
  out=$(run env -u FLEET_EXEC_REGION -u FLEET_POD_BARE_AGENTS FLEET_DEVNET_ENV="$f" POOL_MINT_RC=4 bash "$PR" codex)
  case "$out" in SHIM*) mine=bare ;; *) mine=plain ;; esac
  if env -u FLEET_EXEC_REGION -u FLEET_POD_BARE_AGENTS FLEET_DEVNET_ENV="$f" python3 -I "$BIN/fleet_exec_region.py" bare codex; then
    py=bare; else py=plain; fi
  st_eq "bare-rule-in-sync:$(basename "$c")" "$py" "$mine"
done
st_has bare-rule-same-as-shim "$(cat "$BIN/fleet-codex-bare.sh")" '[ "$region:$1" = cn-codex:codex ]'
# not such a pod: the shared subscription, with the line when it fails, as before
out=$(run env -u FLEET_EXEC_REGION -u FLEET_POD_BARE_AGENTS FLEET_DEVNET_ENV=/dev/null POOL_MINT_RC=1 bash "$PR" codex)
st_eq not-bare-pod-plain "codex argv= base= tok= cx= home=" "$out"
st_has not-bare-pod-said "$(cat "$WORK/err")" "没接上"

# ---- the central route (BREAK-IT `cred-pool-run-central`; 2026-12-23 on a managed
# login routed central): the hub pass is borrowed with the session's worker
# assertion, a launcher's session carries one and a shell has none — the mint
# died «this session has no worker assertion», the runner said 「没接上」 and the
# plain program was not logged in. The runner asks bin/fleet-run-assert.py (the
# one bin/fleet-run.sh signs with) right before the mint. A sandbox bin: the real
# runner and helper, a stand-in proxy for `node-hash`, and a mint that plays the
# central route — it refuses, in the real one's words, without an assertion.
CA="$WORK/ca"; mkdir -p "$CA/bin" "$CA/path" "$CA/conf" "$CA/sconf" "$CA/nconf" "$CA/nohelper"
cp "$RUN" "$LIB" "$CA/bin/"; cp "$BIN/fleet-run-assert.py" "$CA/bin/"; cp "$RUN" "$LIB" "$CA/nohelper/"
cat > "$CA/bin/fleet-cred-proxy.sh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$POOL_T/proxy.calls"
[ "$1" = node-hash ] && [ -n "${POOL_NODE_HASH:-}" ] || { echo 'fleet-cred-proxy: node-hash: no answer' >&2; exit 1; }
printf '%s\n' "$POOL_NODE_HASH"
SH
cat > "$CA/sc.sh" <<'SH'
#!/bin/bash
echo "$*" >> "$POOL_T/sc.calls"
case "$1" in
  mint) printf '%s\n' "${FLEET_WORKER_ASSERT:-}" > "$POOL_T/assert"
        printf '%s\n' "${FLEET_SESSION_WRAP:-}" > "$POOL_T/wrap"
        [ -n "${FLEET_WORKER_ASSERT:-}" ] || {
          echo 'fleet-session-cred: central route: this session has no worker assertion (FLEET_WORKER_CRED, a hub) — no pass' >&2; exit 1; }
        printf 'central\t18924\tfcp-h2.PASS.SIG\n' ;;
  codex-home) mkdir -p "$POOL_T/ch"; echo "$POOL_T/ch" ;;
  revoke) : ;;
esac
SH
for t in claude codex; do
  cat > "$CA/path/$t" <<SH
#!/bin/bash
echo "$t argv=\$* base=\${ANTHROPIC_BASE_URL:-} tok=\${CLAUDE_CODE_OAUTH_TOKEN:-} cx=\${FLEET_CODEX_SESSION_CRED:-} home=\${CODEX_HOME:-} wa=\${FLEET_WORKER_ASSERT:-}"
SH
done
chmod +x "$CA/bin/fleet-cred-proxy.sh" "$CA/sc.sh" "$CA/path/claude" "$CA/path/codex"
CR="$CA/bin/fleet-pool-run.sh"
TOKEN="node-token-$$"; STOKEN="store-token-$$"
sha() { printf '%s' "$1" | python3 -I -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'; }
THASH=$(sha "$TOKEN"); SHASH=$(sha "$STOKEN")
printf 'CCQUOTA_TOKEN=%s\nCCQUOTA_HUB_URL=http://127.0.0.1:9\n' "$TOKEN" > "$CA/conf/node.env"
# separated: node.env is a link into the role account's store, which this login cannot read
printf '{"run": "%s/run"}\n' "$CA" > "$CA/sconf/credsep.json"
ln -s "$CA/store/node.env" "$CA/sconf/node.env"
CCONF="$CA/conf"
crun() { : > "$WORK/sc.calls"; : > "$WORK/proxy.calls"; : > "$WORK/assert"; : > "$WORK/wrap"
         env -u ANTHROPIC_BASE_URL -u FLEET_CRED_SID -u CLAUDE_CODE_OAUTH_TOKEN -u FLEET_WORKER_CRED -u FLEET_WORKER_ASSERT \
           HOME="$WORK/home" FLEET_CONF_DIR="$CCONF" POOL_T="$WORK" \
           FLEET_POOL_SESSION_CRED="$CA/sc.sh" PATH="$CA/path:/usr/bin:/bin" "$@" 2>"$WORK/err"; }
# verify <node token> <assertion> — signed with the token's sha256, in its client
# fleet, five minutes at most (fleet-run-selftest.sh C holds bin/fleet-run.sh to the same)
verify() { python3 -I - "$1" "$2" <<'PY'
import base64, hashlib, hmac, json, sys, uuid
tok, a = sys.argv[1], sys.argv[2]
h = hashlib.sha256(tok.encode()).hexdigest()
head, _, sig = a.rpartition(".")
want = base64.urlsafe_b64encode(hmac.new(h.encode(), head.encode(), hashlib.sha256).digest()).rstrip(b"=").decode()
assert head.startswith("fwa1.") and sig == want, "signature"
p = head.split(".")[1]
c = json.loads(base64.urlsafe_b64decode(p + "=" * (-len(p) % 4)))
fleet = str(uuid.uuid5(uuid.NAMESPACE_URL, "fleet-client:" + h))
assert c["v"] == 1 and c["fleet_uuid"] == fleet and c["worker_id"] == fleet + "/" + c["fid"], c
assert 0 < c["exp"] - c["iat"] <= 300, c
PY
}
# nowhere <leg> <secret>… — none of them in any argv (the mint's, the proxy's, the
# agent's), in what the runner said, or in what the agent printed
nowhere() {
  local leg=$1 x; shift
  for x in "$@"; do
    [ -n "$x" ] || continue
    st_hasnt "$leg-argv" "$(cat "$WORK/sc.calls" "$WORK/proxy.calls")" "$x"
    st_hasnt "$leg-said" "$(cat "$WORK/err")" "$x"
    st_hasnt "$leg-agent" "$out" "$x"
  done
}
# fell_back <leg> — today's road: the mint asked with no assertion, the line, the plain program
fell_back() {
  st_eq "$1-plain" "claude argv=-p hi base= tok= cx= home= wa=" "$out"
  st_has "$1-said" "$(cat "$WORK/err")" "没接上（凭证代理没给会话凭证，rc=1）"
  st_has "$1-mint-asked" "$(cat "$WORK/sc.calls")" "mint --provider claude --sid pool-"
  st_eq "$1-no-assertion" "" "$(cat "$WORK/assert")"
}

# a readable node.env: the assertion is signed with the token's sha256, the proxy is not asked
out=$(crun bash "$CR" claude -p hi)
st_eq central-claude-wired "claude argv=-p hi base=http://127.0.0.1:18924 tok=fcp-h2.PASS.SIG cx= home= wa=" "$out"
st_has central-claude-said "$(cat "$WORK/err")" "共享订阅 · 本登录的凭证代理（central）"
st_hasnt central-claude-no-warning "$(cat "$WORK/err")" "没接上"
a=$(cat "$WORK/assert")
verify "$TOKEN" "$a" 2>/dev/null || st_fail central-assert-verifies "the mint's FLEET_WORKER_ASSERT is not an fwa1 signed with the node token's sha256 in its client fleet: [${a%%.*}…]"
case "$(cat "$WORK/wrap")" in ''|*[!0-9]*) st_fail central-wrap-kept "FLEET_SESSION_WRAP did not reach the mint" ;; esac
st_eq central-readable-no-proxy-ask "" "$(cat "$WORK/proxy.calls")"
st_has central-revoked "$(cat "$WORK/sc.calls")" "revoke --sid pool-"
nowhere central-secret "$a" "$TOKEN" "$THASH"
out=$(crun bash "$CR" codex exec x)
st_has central-codex-provider "$out" 'base_url="http://127.0.0.1:18924/codex"'
st_has central-codex-cred "$out" "cx=fcp-h2.PASS.SIG home=$WORK/ch wa="
st_hasnt central-codex-no-warning "$(cat "$WORK/err")" "没接上"
verify "$TOKEN" "$(cat "$WORK/assert")" 2>/dev/null || st_fail central-codex-assert-verifies "codex's mint got no good assertion"

# a separated login: the proxy's node-hash is the key
CCONF="$CA/sconf"
out=$(crun env POOL_NODE_HASH="$SHASH" bash "$CR" claude -p hi)
st_eq separated-claude-wired "claude argv=-p hi base=http://127.0.0.1:18924 tok=fcp-h2.PASS.SIG cx= home= wa=" "$out"
st_eq separated-asks-node-hash "node-hash" "$(cat "$WORK/proxy.calls")"
a=$(cat "$WORK/assert")
verify "$STOKEN" "$a" 2>/dev/null || st_fail separated-assert-verifies "the assertion is not signed with the proxy's node-hash / names the wrong fleet"
nowhere separated-secret "$a" "$SHASH"
# every pass-through leaves before the helper is asked: no node-hash call, no mint
touch "$WORK/home/.fleet-pool-off"
out=$(crun env POOL_NODE_HASH="$SHASH" bash "$CR" claude -p hi)
st_eq passthrough-off-file "::" "$(cat "$WORK/proxy.calls"):$(cat "$WORK/sc.calls"):$(cat "$WORK/err")"
rm -f "$WORK/home/.fleet-pool-off"
for kv in FLEET_SHELL_POOL=0 FLEET_CRED_SID=s1 ANTHROPIC_BASE_URL=http://x; do
  out=$(crun env POOL_NODE_HASH="$SHASH" "$kv" bash "$CR" claude -p hi)
  st_eq "passthrough-${kv%%=*}" "::" "$(cat "$WORK/proxy.calls"):$(cat "$WORK/sc.calls"):$(cat "$WORK/err")"
  st_has "passthrough-${kv%%=*}-plain" "$out" "claude argv=-p hi "
done
# a session's own credential or assertion is mint's to use, as before: none is built here
out=$(crun env POOL_NODE_HASH="$SHASH" FLEET_WORKER_CRED=fwc1.own bash "$CR" claude -p hi)
st_eq own-cred-helper-not-asked "" "$(cat "$WORK/proxy.calls")"
st_eq own-cred-mint-as-before "" "$(cat "$WORK/assert")"
out=$(crun env POOL_NODE_HASH="$SHASH" FLEET_WORKER_ASSERT=fwa1.own.sig bash "$CR" claude -p hi)
st_eq own-assert-helper-not-asked "" "$(cat "$WORK/proxy.calls")"
st_eq own-assert-kept "fwa1.own.sig" "$(cat "$WORK/assert")"

# no key to sign with ⇒ exactly today's road: the mint without an assertion,
# the one line, the plain program. The proxy does not answer / answers no sha256:
for bad in '' not-a-hash "${SHASH%?}" "${SHASH%?}G"; do
  out=$(crun env POOL_NODE_HASH="$bad" bash "$CR" claude -p hi)
  fell_back "separated-no-hash[$bad]"
done
# neither a node nor separated — and the proxy is not asked:
CCONF="$CA/nconf"
out=$(crun env POOL_NODE_HASH="$SHASH" bash "$CR" claude -p hi)
fell_back no-node-token
st_eq no-node-token-no-proxy-ask "" "$(cat "$WORK/proxy.calls")"
# the helper is not there (a tree from before it):
CCONF="$CA/conf"
out=$(crun bash "$CA/nohelper/fleet-pool-run.sh" claude -p hi)
fell_back helper-missing
# the lib is not there (a half-copied tree): the plain program, no mint, no word
mkdir -p "$CA/nolib"; cp "$RUN" "$CA/nolib/"
out=$(crun bash "$CA/nolib/fleet-pool-run.sh" claude -p hi)
st_eq lib-missing-plain "claude argv=-p hi base= tok= cx= home= wa=" "$out"
st_eq lib-missing-quiet "::" "$(cat "$WORK/proxy.calls"):$(cat "$WORK/sc.calls"):$(cat "$WORK/err")"

# the zsh snippet: two functions that route through the runner
if command -v zsh >/dev/null 2>&1; then
  mkdir -p "$WORK/fl/shell" "$WORK/fl/bin"
  cp "$BIN/../shell/fleet-pool.zsh" "$WORK/fl/shell/"; cp "$RUN" "$LIB" "$WORK/fl/bin/"
  got=$(zsh -fc "source '$WORK/fl/shell/fleet-pool.zsh'; whence -f claude codex" 2>&1)
  st_has zsh-claude "$got" "fleet-pool-run.sh claude"
  st_has zsh-codex "$got" "fleet-pool-run.sh codex"
fi
st_done
