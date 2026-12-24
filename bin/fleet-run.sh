#!/bin/bash
# fleet-run.sh — `fleet run claude|codex [args…]`: a Claude Code or Codex
# session on THIS computer, through its credential proxy (issue #2136, EPIC #2133 C6).
#
#   fleet run claude [claude args…]
#   fleet run codex  [codex args…]
#
# For a computer that only has the client (curl <hub>/install | sh): it runs no
# fleet, so none of a host's launchers (fleet-session-wrap → fleet-claude /
# fleet-codex) apply. This is the one launch there, and it never puts a
# subscription credential in the session:
#
#   1. `fleet-cred-proxy.sh ensure` — the local proxy, on 127.0.0.1
#   1b. no node token yet on a logged-in computer: `fleet-node.sh ensure` takes
#      it by the device key (登录即登记, issue #2212) — no scan
#   2. a worker assertion for this session (bin/fleet-run-assert.py — the one
#      a person's own `claude` at a managed login's shell asks too,
#      bin/fleet-pool-run.sh), signed with this computer's node
#      token hash (node.env, read inside python, never exported — #1491; on a
#      login whose credentials are separated, credsep.json, node.env is the
#      store's and not its to read: the proxy that holds the token hands over
#      the hash alone, `fleet-cred-proxy.sh node-hash`, to that same python —
#      as fleet-mcp.py's node_token_hash takes it) and
#      naming the computer's client fleet (uuid5(NAMESPACE_URL,
#      "fleet-client:"+hash), the hub's fleetid.ClientFleetID)
#   3. `fleet-session-cred.sh mint` — on an untrusted computer (the default) an
#      fcp-h1. pass borrowed from the hub, routed central; never a credential
#   4. the agent, wired exactly like fleet-claude.sh / fleet-codex.sh do it:
#      Claude: ANTHROPIC_BASE_URL + CLAUDE_CODE_OAUTH_TOKEN=<pass>;
#      Codex: the custom provider `fleet` (env_key FLEET_CODEX_SESSION_CRED) and
#      a credential-free CODEX_HOME mirror
#   5. at its exit: `fleet-session-cred.sh revoke` (the hub pass is DELETEd)
#
# FLEET_CRED_PROXY must be 1 (fleet.conf [common] or the environment) — off,
# this refuses (exit 3) and nothing else changes. The pass goes to the agent's
# environment only: never an argv, a file, a log (共同约定 3).
#
# Exit: the agent's own status · 1 no pass could be had · 2 usage · 3 switched off
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
CONF="${FLEET_CONF_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/claude-fleet}"

die() { printf 'fleet run: %s\n' "$1" >&2; exit "${2:-1}"; }

agent="${1:-}"; [ $# -gt 0 ] && shift
case "$agent" in
  claude|codex) ;;
  -h|--help) sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) die 'say claude or codex: fleet run claude|codex [args…]' 2 ;;
esac
bash "$BIN/fleet-session-cred.sh" on \
  || die 'FLEET_CRED_PROXY is off — put FLEET_CRED_PROXY=1 in fleet.conf [common] (or the environment) first' 3
exe=$(command -v "$agent") || die "$agent is not on PATH"
# 登录即登记 / 登录即认人 (issue #2212): a computer logged in before it has no
# node.env yet — take its node pass now, by the device key, no scan; one that is
# a node already shows the hub its token once (node-login.ok), so its login is
# known as this person's. No hub / not logged in leaves the refusal below as it was.
FLEET_CONF_DIR="$CONF" bash "$BIN/fleet-node.sh" ensure >/dev/null 2>&1

# The assertion: this session, in this computer's client fleet. Five minutes is
# enough — the hub reads it once, at the pass's issue.
a=$(python3 -I "$BIN/fleet-run-assert.py" --conf "$CONF") || exit 1

sid="c-$$-$(date +%s)"
export FLEET_SESSION_WRAP=$$
px=$(FLEET_CRED_PROXY=1 FLEET_WORKER_ASSERT="$a" bash "$BIN/fleet-session-cred.sh" mint --provider "$agent" --sid "$sid" \
      ${CODEX_HOME:+--codex-home "$CODEX_HOME"})
rc=$?
unset a
case "$rc" in
  0) ;;
  4) die 'this computer is trusted but holds no account for the proxy to bind — nothing to route through' ;;
  *) die 'no session credential could be had (fleet cred-proxy doctor; logs/cred-proxy.log)' ;;
esac
IFS=$'\t' read -r route port cred <<< "$px"
unset px
done_run() { bash "$BIN/fleet-session-cred.sh" revoke --sid "$sid" >/dev/null 2>&1; }
printf 'fleet run: %s via %s (127.0.0.1:%s)\n' "$agent" "$route" "$port" >&2

unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_SECURESTORAGE_CONFIG_DIR OPENAI_API_KEY
if [ "$agent" = claude ]; then
  unset CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY
  ANTHROPIC_BASE_URL="http://127.0.0.1:$port" CLAUDE_CODE_OAUTH_TOKEN="$cred" \
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 "$exe" "$@"
  rc=$?
else
  real="${CODEX_HOME:-$HOME/.codex}"
  mkdir -p "$real" || { done_run; die "cannot make $real"; }
  home=$(bash "$BIN/fleet-session-cred.sh" codex-home --sid "$sid" --real "$real") \
    || { done_run; die 'could not make this session a credential-free CODEX_HOME'; }
  CODEX_HOME="$home" FLEET_CODEX_SESSION_CRED="$cred" "$exe" \
    -c 'model_provider="fleet"' \
    -c "model_providers.fleet={name=\"fleet\",base_url=\"http://127.0.0.1:$port/codex\",env_key=\"FLEET_CODEX_SESSION_CRED\",wire_api=\"responses\"}" \
    -c 'features.plugins=false' -c 'features.apps=false' -c 'analytics.enabled=false' "$@"
  rc=$?
fi
unset cred
done_run
exit "$rc"
