#!/bin/bash
# fleet-pool-run-selftest.sh — bin/fleet-pool-run.sh and shell/fleet-pool.zsh (task
# KEA0): `claude` / `codex` typed at a managed login's shell get a session
# credential from the login's proxy and run on it; it is revoked at the exit;
# ~/.fleet-pool-off, FLEET_SHELL_POOL=0, an already wired environment, a proxy
# that binds nothing (4) or fails pass straight to the plain program. A stand-in
# fleet-session-cred.sh (FLEET_POOL_SESSION_CRED) and stand-in agents on PATH.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_sandbox "${TMPDIR:-/tmp}/poolrun.XXXXXX"
st_tally
RUN="$BIN/fleet-pool-run.sh"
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
run() { env -u ANTHROPIC_BASE_URL -u FLEET_CRED_SID -u CLAUDE_CODE_OAUTH_TOKEN HOME="$WORK/home" POOL_T="$WORK" \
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
cp "$RUN" "$WORK/pr/bin/"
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

# the zsh snippet: two functions that route through the runner
if command -v zsh >/dev/null 2>&1; then
  mkdir -p "$WORK/fl/shell" "$WORK/fl/bin"
  cp "$BIN/../shell/fleet-pool.zsh" "$WORK/fl/shell/"; cp "$RUN" "$WORK/fl/bin/"
  got=$(zsh -fc "source '$WORK/fl/shell/fleet-pool.zsh'; whence -f claude codex" 2>&1)
  st_has zsh-claude "$got" "fleet-pool-run.sh claude"
  st_has zsh-codex "$got" "fleet-pool-run.sh codex"
fi
st_done
