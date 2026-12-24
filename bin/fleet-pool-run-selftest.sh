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
# Continuing a fleet session (BREAK-IT `cred-codex-shell-continue`): `codex fork <id>`
# / `resume <id>` / `exec fork|resume <id>` of a conversation one of this login's
# fleet IDs owns is minted `--continues <fleet uuid>/<fleet id>` — which worker is
# bin/fleet-pool-origin.py's answer (the adapter's resume_worker in
# bin/fleet-agent-adapter.sh, the ID ledger, the fleet's identity file); it is
# asked only when an id is on the line, and every other command line mints
# exactly as before.
# The command road (BREAK-IT `cred-pool-ssh-command`): bin/pool-shim/{claude,codex,fleet}
# — first on an ssh command's PATH, bin/fleet-entry.sh — run this runner under the
# word's name. A shim is never the program itself and is not on the PATH of what
# runs from here (by identity: named twice, through a link); the program is found
# off a bare PATH where the launchers look (FLEET_TOOL_DIRS); `fleet` is whatever
# else answers to the word, else this install's bin/fleet, and `command not
# found` with the pool off. The routine notice is a terminal's: off one (a pipe,
# a script's 2>file) nothing is added to the program's stderr — a problem still
# is, without the escapes.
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
# ontty.py <command…> — the command on a terminal of its own (all three of its
# descriptors); what the terminal showed on stdout, the command's status its own.
# By hand: pty.spawn never returns on a BSD before Python 3.10 (its copy loop
# selects on nothing once the child is gone).
cat > "$WORK/ontty.py" <<'ONTTY'
import os, pty, sys
pid, fd = pty.fork()
if pid == 0:
    try:
        os.execvp(sys.argv[1], sys.argv[1:])
    finally:
        os._exit(127)
out = b""
while True:
    try:
        b = os.read(fd, 65536)
    except OSError:
        break
    if not b:
        break
    out += b
st = os.waitpid(pid, 0)[1]
sys.stdout.buffer.write(out.replace(b"\r\n", b"\n"))
sys.stdout.flush()
os._exit(os.WEXITSTATUS(st) if os.WIFEXITED(st) else 1)
ONTTY

: > "$WORK/sc.calls"
out=$(run bash "$RUN" claude -p hi)
st_eq claude-wired "claude argv=-p hi base=http://127.0.0.1:18923 tok=fcp1.SECRET cx= home=" "$out"
# the routine notice is a terminal's: a pipe or a file gets the program's stderr alone
st_eq claude-quiet-off-terminal "" "$(cat "$WORK/err")"
got=$(run python3 "$WORK/ontty.py" bash "$RUN" claude -p hi </dev/null)
st_has claude-said "$got" "共享订阅"
st_has claude-said-dim "$got" $'\033[2mfleet · '
st_has claude-said-and-ran "$got" "claude argv=-p hi base=http://127.0.0.1:18923 tok=fcp1.SECRET"
st_hasnt claude-no-secret-said "${got%%claude argv=*}" "SECRET"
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
# …a problem is said off a terminal too, as words alone
st_hasnt mint-failed-said-plain "$(cat "$WORK/err")" $'\033'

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
got=$(crun python3 "$WORK/ontty.py" bash "$CR" claude -p hi </dev/null)
st_has central-claude-said "$got" "共享订阅 · 本登录的凭证代理（central）"
out=$(crun bash "$CR" claude -p hi)
st_eq central-claude-wired "claude argv=-p hi base=http://127.0.0.1:18924 tok=fcp-h2.PASS.SIG cx= home= wa=" "$out"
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

# ---- continuing a fleet session from the shell (BREAK-IT `cred-codex-shell-continue`;
# 2026-12-23 on a managed node): `codex exec fork <id of one of this login's fleet
# Codex sessions>` in the plain shell answered 409 «Codex continuation source
# unknown» five times over — the pass was minted under a new sid with no worker,
# and the proxy (and the hub) know a conversation's provider state per worker.
# The runner asks bin/fleet-pool-origin.py which worker owns the id and mints
# `--continues` it. A ledger and a fleet identity in a sandbox conf; the real
# runner, lib, adapter and helper; the stand-in mint records its argv.
FLEETU=aaaaaaaa-1111-4111-8111-111111111111; FID=bbbbbbbb-2222-4222-8222-222222222222
NAT=cccccccc-3333-4333-8333-333333333333; DONE=dddddddd-4444-4444-8444-444444444444
NATD=eeeeeeee-5555-4555-8555-555555555555; NOBODY=ffffffff-6666-4666-8666-666666666666
OC="$WORK/oconf"; mkdir -p "$OC/ids" "$OC/fleets/main"
: > "$OC/fleets/main/conf"; printf '%s\n["main","o/r","/x"]\n' "$FLEETU" > "$OC/fleets/main/identity"
ledger() { # <fleet id> <native id> [closed] — an ID whose newest segment is that conversation
  { printf '{"ev":"opened","agent":"codex","id":"%s","seq":1,"ts":10}\n' "$1"
    printf '{"ev":"native","agent":"codex","native":"11111111-0000-4000-8000-000000000000","trigger":"startup","seg":1,"id":"%s","seq":2,"ts":11}\n' "$1"
    printf '{"ev":"native","agent":"codex","native":"%s","trigger":"resume","seg":2,"id":"%s","seq":3,"ts":12}\n' "$2" "$1"
    [ -z "${3:-}" ] || printf '{"ev":"closed","id":"%s","seq":4,"ts":13}\n' "$1"
  } > "$OC/ids/$1.ndjson"
}
ledger "$FID" "$NAT"; ledger "$DONE" "$NATD" closed
OCONF="$OC"
orun() { : > "$WORK/sc.calls"
         env -u ANTHROPIC_BASE_URL -u FLEET_CRED_SID -u CLAUDE_CODE_OAUTH_TOKEN -u FLEET_WORKER_CRED -u FLEET_WORKER_ASSERT \
           HOME="$WORK/home" FLEET_CONF_DIR="$OCONF" POOL_T="$WORK" \
           FLEET_POOL_SESSION_CRED="$WORK/sc.sh" PATH="$WORK/bin:/usr/bin:/bin" "$@" 2>"$WORK/err"; }
# minted — the mint's argv with its sid cut to `pool-`
minted() { sed -n 's/^\(mint .* --sid pool-\)[^ ]*/\1/p' "$WORK/sc.calls"; }
ASBEFORE="mint --provider codex --sid pool- --codex-home $WORK/home/.codex"
CONT="$ASBEFORE --continues $FLEETU/$FID"
# every way Codex spells «this conversation»: options before, between and after
while IFS= read -r form; do
  [ -n "$form" ] || continue
  # shellcheck disable=SC2086  # the form is a command line: split on purpose
  out=$(orun bash "$RUN" codex $form)
  st_eq "continues[$form]" "$CONT" "$(minted)"
  st_has "continues-args-as-typed[$form]" "$out" "$form base= tok= cx=fcp1.SECRET"
  st_has "continues-revoked[$form]" "$(cat "$WORK/sc.calls")" "revoke --sid pool-"
done <<EOF
fork $NAT
fork $NAT continue-here
resume $NAT
exec fork $NAT continue-here
exec resume $NAT continue-here
e fork $NAT continue-here
-m gpt-x --search exec --json -c a=b fork -m gpt-y $NAT continue-here --skip-git-repo-check
resume --all -C /tmp $NAT
fork -- $NAT
exec fork $(printf '%s' "$NAT" | tr 'a-f' 'A-F') continue-here
EOF
# a closed ID's conversation continues the same way
out=$(orun bash "$RUN" codex exec fork "$NATD" hi)
st_eq continues-closed-id "$ASBEFORE --continues $FLEETU/$DONE" "$(minted)"
# … and nothing else does: no id, a prompt that only looks like one, the newest
# one, a name, another subcommand, an id no ID of this login owns
while IFS= read -r form; do
  # shellcheck disable=SC2086
  out=$(orun bash "$RUN" codex $form)
  st_eq "as-before[$form]" "$ASBEFORE" "$(minted)"
  st_hasnt "as-before-no-word[$form]" "$(cat "$WORK/err")" "还没关"
done <<EOF

exec summarize-this
resume
resume --last
resume --last $NAT
fork $NAT --last
resume my-session-name $NAT
exec $NAT
$NAT
review $NAT
fork $NOBODY
exec fork $NOBODY hi
-m fork $NAT
EOF
out=$(orun bash "$RUN" codex exec "fork $NAT"); st_eq "as-before[a prompt naming one]" "$ASBEFORE" "$(minted)"
# Claude resends no provider state (resume_worker 0): its resume mints as before
out=$(orun bash "$RUN" claude --resume "$NAT" --fork-session)
st_eq claude-resume-as-before "mint --provider claude --sid pool-" "$(minted)"
# a resume (not a fork) of an ID that is not closed: one more dim line; a fork, or
# a closed ID's conversation: none
out=$(orun bash "$RUN" codex resume "$NAT")
st_has resume-open-said "$(cat "$WORK/err")" "还没关"
st_has resume-open-names-fork "$(cat "$WORK/err")" "codex fork <id>"
out=$(orun bash "$RUN" codex fork "$NAT"); st_hasnt fork-open-quiet "$(cat "$WORK/err")" "还没关"
out=$(orun bash "$RUN" codex resume "$NATD"); st_hasnt resume-closed-quiet "$(cat "$WORK/err")" "还没关"
st_eq resume-closed-continues "$ASBEFORE --continues $FLEETU/$DONE" "$(minted)"
# no ledger / no fleet here, or two fleets (one login has ONE; never guessed between)
OCONF="$WORK/conf"; out=$(orun bash "$RUN" codex fork "$NAT"); st_eq no-ledger-as-before "$ASBEFORE" "$(minted)"
OCONF="$OC"
mkdir -p "$OC/fleets/second"; : > "$OC/fleets/second/conf"
printf '99999999-1111-4111-8111-111111111111\n' > "$OC/fleets/second/identity"
out=$(orun bash "$RUN" codex fork "$NAT"); st_eq two-fleets-as-before "$ASBEFORE" "$(minted)"
rm "$OC/fleets/second/conf"   # no conf: not a fleet of this login (a leftover directory)
out=$(orun bash "$RUN" codex fork "$NAT"); st_eq leftover-fleet-dir-ignored "$CONT" "$(minted)"
mkdir -p "$OC/fleets/main.bak-1"; : > "$OC/fleets/main.bak-1/conf"   # a backup is never a fleet
printf '88888888-1111-4111-8111-111111111111\n' > "$OC/fleets/main.bak-1/identity"
out=$(orun bash "$RUN" codex fork "$NAT"); st_eq backup-dir-ignored "$CONT" "$(minted)"
printf 'not-a-uuid\n' > "$OC/fleets/main/identity"
out=$(orun bash "$RUN" codex fork "$NAT"); st_eq damaged-identity-as-before "$ASBEFORE" "$(minted)"
printf '%s\n' "$FLEETU" > "$OC/fleets/main/identity"
# the helper says its three fields and nothing else; a miss is exit 1 without a word
got=$(FLEET_CONF_DIR="$OC" python3 -I "$BIN/fleet-pool-origin.py" codex exec resume "$NAT" hi 2>"$WORK/oerr"); rc=$?
st_eq origin-answer "0:$FLEETU/$FID	resume	open:" "$rc:$got:$(cat "$WORK/oerr")"
got=$(FLEET_CONF_DIR="$OC" python3 -I "$BIN/fleet-pool-origin.py" codex fork "$NATD" 2>"$WORK/oerr"); rc=$?
st_eq origin-answer-closed "0:$FLEETU/$DONE	fork	-:" "$rc:$got:$(cat "$WORK/oerr")"
for miss in "codex fork $NOBODY" "codex resume --last" "claude --resume $NAT" "nosuchagent fork $NAT" ""; do
  # shellcheck disable=SC2086
  got=$(FLEET_CONF_DIR="$OC" python3 -I "$BIN/fleet-pool-origin.py" $miss 2>"$WORK/oerr"); rc=$?
  st_eq "origin-miss[$miss]" "1::" "$rc:$got:$(cat "$WORK/oerr")"
done
# a lookup that hangs (a ledger that never answers: a FIFO nobody writes) is cut at
# its bound — the mint as before, a few seconds late, never a hung `codex`
mkfifo "$OC/ids/$NOBODY.ndjson"
t0=$(date +%s); out=$(orun bash "$RUN" codex fork "$NAT" hi); t1=$(date +%s)
rm -f "$OC/ids/$NOBODY.ndjson"
st_eq slow-lookup-as-before "$ASBEFORE" "$(minted)"
st_has slow-lookup-still-runs "$out" "fork $NAT hi base= tok= cx=fcp1.SECRET"
[ $((t1 - t0)) -le 8 ] || st_fail slow-lookup-bounded "the runner waited $((t1 - t0)) s on a ledger that never answered"
# When the helper is asked, and what the runner does with its answer: a sandbox bin
# with the real runner, lib and adapter and a stand-in helper that records each ask
OB="$WORK/ob"; mkdir -p "$OB"
cp "$RUN" "$LIB" "$BIN/fleet-agent-adapter.sh" "$OB/"
cat > "$OB/fleet-pool-origin.py" <<'STANDIN'
import os, sys
with open(os.path.join(os.environ["POOL_T"], "origin.asks"), "a") as f:
    f.write(" ".join(sys.argv[1:]) + "\n")
sys.stdout.write(os.environ.get("POOL_ORIGIN", ""))
sys.exit(int(os.environ.get("POOL_ORIGIN_RC", "0")))
STANDIN
OR="$OB/fleet-pool-run.sh"
GOOD="$FLEETU/$FID	fork	-"
ask() { : > "$WORK/origin.asks"; orun env POOL_ORIGIN="${POOL_ORIGIN-$GOOD}" "$@"; }
out=$(ask bash "$OR" codex exec fork "$NAT" hi)
st_eq asked-with-the-line "codex exec fork $NAT hi" "$(cat "$WORK/origin.asks")"
st_eq asked-answer-minted "$CONT" "$(minted)"
# not asked: no id on the line, an agent whose row needs none, a session's own
# credential or assertion (its worker is its own), the opt-outs
for line in "codex exec hi" "codex resume --last" "codex" "claude --resume $NAT" "claude -p $NAT"; do
  # shellcheck disable=SC2086
  out=$(ask bash "$OR" $line)
  st_eq "not-asked[$line]" "" "$(cat "$WORK/origin.asks")"
  st_hasnt "not-asked-as-before[$line]" "$(minted)" "--continues"
done
for kv in FLEET_WORKER_CRED=fwc1.own FLEET_WORKER_ASSERT=fwa1.own.sig FLEET_SHELL_POOL=0 FLEET_CRED_SID=s1; do
  out=$(ask env "$kv" bash "$OR" codex fork "$NAT")
  st_eq "not-asked[$kv]" "" "$(cat "$WORK/origin.asks")"
  st_hasnt "not-asked-as-before[$kv]" "$(minted)" "--continues"
done
# an answer that is not one, or a helper that fails: the mint as before
for bad in "" "garbage" "$FLEETU/$FID" "$FLEETU/$FID	fork" "no-slash	fork	-"; do
  out=$(POOL_ORIGIN="$bad" ask bash "$OR" codex fork "$NAT")
  st_eq "bad-answer-as-before[$bad]" "$ASBEFORE" "$(minted)"
done
out=$(ask env POOL_ORIGIN_RC=1 bash "$OR" codex fork "$NAT"); st_eq helper-failed-as-before "$ASBEFORE" "$(minted)"
# a tree without the helper, or without the adapter table: the mint as before
mkdir -p "$WORK/ob2" "$WORK/ob3"; cp "$RUN" "$LIB" "$BIN/fleet-agent-adapter.sh" "$WORK/ob2/"
cp "$RUN" "$LIB" "$OB/fleet-pool-origin.py" "$WORK/ob3/"
out=$(ask bash "$WORK/ob2/fleet-pool-run.sh" codex fork "$NAT"); st_eq helper-missing-as-before "$ASBEFORE" "$(minted)"
out=$(ask bash "$WORK/ob3/fleet-pool-run.sh" codex fork "$NAT"); st_eq adapter-missing-as-before "$ASBEFORE" "$(minted)"
st_has adapter-missing-still-runs "$out" "fork $NAT base= tok= cx=fcp1.SECRET"
# the flag the runner hands over is the one the real mint reads (session-cred-selftest.sh
# leg K drives bin/fleet-session-cred.sh with it)
st_has mint-knows-continues "$(cat "$BIN/fleet-session-cred.sh")" '--continues)  continues='

# ---- the command road's shims (BREAK-IT `cred-pool-ssh-command`) ---------------------
# bin/fleet-entry.sh puts bin/pool-shim first on an ssh command's PATH; each of its
# three programs runs this runner under its own name. A sandbox release: the real
# runner, lib and shims, a stand-in bin/fleet; perl bounds each run (a shim taken
# for the program is an exec loop: its process group is killed, status 142).
SR="$WORK/sr"; mkdir -p "$SR/bin/pool-shim" "$SR/real" "$SR/dirs" "$SR/other" "$SR/home" "$SR/nofleet/bin/pool-shim"
cp "$RUN" "$LIB" "$SR/bin/"; cp "$RUN" "$LIB" "$SR/nofleet/bin/"
for t in claude codex fleet; do
  cp "$BIN/pool-shim/$t" "$SR/bin/pool-shim/$t"; cp "$BIN/pool-shim/$t" "$SR/nofleet/bin/pool-shim/$t"
  chmod +x "$SR/bin/pool-shim/$t" "$SR/nofleet/bin/pool-shim/$t"
done
printf '#!/bin/sh\necho "INSTALL-FLEET argv=$* path=$PATH"\n' > "$SR/bin/fleet"
printf '#!/bin/sh\necho "OTHER-FLEET argv=$*"\n' > "$SR/other/fleet"
for t in claude codex; do
  printf '#!/bin/bash\necho "%s argv=$* base=${ANTHROPIC_BASE_URL:-} cx=${FLEET_CODEX_SESSION_CRED:-} path=$PATH"\n' "$t" > "$SR/real/$t"
  printf '#!/bin/bash\necho "dirs-%s argv=$* base=${ANTHROPIC_BASE_URL:-} path=$PATH"\n' "$t" > "$SR/dirs/$t"
done
chmod +x "$SR/bin/fleet" "$SR/other/fleet" "$SR/real/claude" "$SR/real/codex" "$SR/dirs/claude" "$SR/dirs/codex"
ln -s "$SR" "$WORK/sr-current"
SHIM="$SR/bin/pool-shim"
# bounded.pl <secs> <command…> — the command in a process group of its own, killed
# whole when the time is up (status 142): a shim taken for the program is an exec
# loop in a CHILD of the command's shell, which an alarm on the shell would orphan
cat > "$WORK/bounded.pl" <<'PL'
my $t = shift;
my $p = fork;
exit 126 unless defined $p;
if (!$p) { setpgrp(0, 0); exec @ARGV or exit 127; }
$SIG{ALRM} = sub { kill 'KILL', -$p; exit 142; };
alarm $t;
waitpid($p, 0);
exit($? & 127 ? 128 + ($? & 127) : $? >> 8);
PL
# srun <PATH> <word> [args…] — the word looked up on that PATH, as a shell would
srun() { local pth="$1"; shift; : > "$WORK/sc.calls"
         env -u ANTHROPIC_BASE_URL -u FLEET_CRED_SID -u CLAUDE_CODE_OAUTH_TOKEN -u FLEET_WORKER_CRED -u FLEET_WORKER_ASSERT \
           HOME="$SR/home" FLEET_CONF_DIR="$WORK/conf" POOL_T="$WORK" FLEET_TOOL_DIRS="${SR_DIRS:-$SR/none}" \
           FLEET_POOL_SESSION_CRED="$WORK/sc.sh" FLEET_SHELL_POOL="${SR_POOL:-1}" PATH="$pth" \
           perl "$WORK/bounded.pl" 20 "$@" 2>"$WORK/err"; }
if command -v perl >/dev/null 2>&1; then
  out=$(srun "$SHIM:$SR/real:/usr/bin:/bin" claude -p "a b"); rc=$?
  st_eq shim-runs-pooled "claude argv=-p a b base=http://127.0.0.1:18923 cx= path=$SR/real:/usr/bin:/bin:0" "$out:$rc"
  st_has shim-minted "$(cat "$WORK/sc.calls")" "mint --provider claude --sid pool-"
  out=$(srun "$SHIM:$SR/real:/usr/bin:/bin" codex exec x)
  st_has shim-codex-pooled "$out" "exec x base= cx=fcp1.SECRET path=$SR/real:/usr/bin:/bin"
  # a shim is never the program: nothing else anywhere ⇒ 127 at once, no loop
  for t in claude codex; do
    out=$(srun "$SHIM:/usr/bin:/bin" "$t" -p hi); rc=$?
    st_eq "shim-not-the-program[$t]" ":127" "$out:$rc"
    st_has "shim-not-the-program-said[$t]" "$(cat "$WORK/err")" "no $t on PATH"
  done
  # …named twice, once through a link (the release's `current`): skipped and cut by identity
  out=$(srun "$WORK/sr-current/bin/pool-shim:$SHIM:$SR/real:/usr/bin:/bin" claude -p hi)
  st_eq shim-twice-by-identity "claude argv=-p hi base=http://127.0.0.1:18923 cx= path=$SR/real:/usr/bin:/bin" "$out"
  # off a bare PATH the program is where the launchers look, and PATH is left as it was
  out=$(SR_DIRS="$SR/none $SR/dirs" srun "$SHIM:/usr/bin:/bin" claude -p hi)
  st_eq tool-dirs-find-it "dirs-claude argv=-p hi base=http://127.0.0.1:18923 path=/usr/bin:/bin" "$out"
  out=$(SR_DIRS="$SR/dirs" srun "/usr/bin:/bin" bash "$SR/bin/fleet-pool-run.sh" claude -p hi)
  st_eq tool-dirs-at-the-prompt-too "dirs-claude argv=-p hi base=http://127.0.0.1:18923 path=/usr/bin:/bin" "$out"
  out=$(SR_DIRS="$SR/dirs" srun "$SHIM:$SR/real:/usr/bin:/bin" claude -p hi)
  st_has tool-dirs-after-path "$out" "claude argv=-p hi base=http://127.0.0.1:18923 cx= path="
  touch "$SR/home/.fleet-pool-off"
  out=$(SR_DIRS="$SR/dirs" srun "$SHIM:/usr/bin:/bin" claude -p hi)
  st_eq shim-off-is-the-plain-program "dirs-claude argv=-p hi base= path=/usr/bin:/bin:" "$out:$(cat "$WORK/sc.calls")"
  rm -f "$SR/home/.fleet-pool-off"
  # fleet: this install's, unless something else answers; `command not found` with the pool off
  out=$(srun "$SHIM:/usr/bin:/bin" fleet ls "a b"); rc=$?
  st_eq shim-fleet-install "INSTALL-FLEET argv=ls a b path=/usr/bin:/bin:0:" "$out:$rc:$(cat "$WORK/sc.calls")"
  out=$(srun "$SHIM:$SR/other:/usr/bin:/bin" fleet ls)
  st_eq shim-fleet-other-wins "OTHER-FLEET argv=ls" "$out"
  out=$(SR_DIRS="$SR/other" srun "$SHIM:/usr/bin:/bin" fleet ls)
  st_eq shim-fleet-other-in-tool-dirs "OTHER-FLEET argv=ls" "$out"
  out=$(SR_POOL=0 srun "$SHIM:/usr/bin:/bin" fleet ls); rc=$?
  st_eq shim-fleet-off-env ":127" "$out:$rc"
  st_has shim-fleet-off-said "$(cat "$WORK/err")" "fleet: command not found"
  out=$(SR_POOL=0 srun "$SHIM:$SR/other:/usr/bin:/bin" fleet ls)
  st_eq shim-fleet-off-other-still "OTHER-FLEET argv=ls" "$out"
  touch "$SR/home/.fleet-pool-off"
  out=$(srun "$SHIM:/usr/bin:/bin" fleet ls); rc=$?
  st_eq shim-fleet-off-file ":127" "$out:$rc"
  rm -f "$SR/home/.fleet-pool-off"
  out=$(srun "$SR/nofleet/bin/pool-shim:/usr/bin:/bin" fleet ls); rc=$?
  st_eq shim-fleet-none-in-the-install ":127" "$out:$rc"
  # the three shims are the same lines: the runner beside them, under the word's name
  for t in claude codex fleet; do
    st_has "shim-is-the-runner[$t]" "$(cat "$BIN/pool-shim/$t")" "/../fleet-pool-run.sh\" $t \"\$@\""
  done
fi

# the zsh snippet: two functions that route through the runner
if command -v zsh >/dev/null 2>&1; then
  mkdir -p "$WORK/fl/shell" "$WORK/fl/bin"
  cp "$BIN/../shell/fleet-pool.zsh" "$WORK/fl/shell/"; cp "$RUN" "$LIB" "$WORK/fl/bin/"
  got=$(zsh -fc "source '$WORK/fl/shell/fleet-pool.zsh'; whence -f claude codex" 2>&1)
  st_has zsh-claude "$got" "fleet-pool-run.sh claude"
  st_has zsh-codex "$got" "fleet-pool-run.sh codex"
fi
st_done
