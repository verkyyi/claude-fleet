# shellcheck shell=bash
# fleet-pool-lib.sh — what the two roads onto the shared subscriptions at a managed
# login's shell have in common (task KEA0), in ONE place:
#
#   bin/fleet-pool-run.sh     a person's own `claude` / `codex` typed at the shell
#                             (shell/fleet-pool.zsh): mint, run the agent as a
#                             child, revoke at its exit;
#   bin/fleet-pool-launch.sh  the processes Claude Code starts from its own binary
#                             (CLAUDE_CODE_PROCESS_WRAPPER: the background service,
#                             every background session): mint, then exec.
#
# Sourced: sets no shell option, exports nothing until fleet_pool_wire_claude is
# asked to, and writes nothing — not a file, not a line. fleet_pool_mint reads the
# caller's BIN (its own bin/, as bin/fleet-launch-lib.sh does); every other name
# here is `_fp_…` — a local that shadows an exported variable is exported in its
# place, and the launcher hands its environment on whole.
#
# The session credential and the worker assertion live in shell variables and in a
# child's environment only: never an argv, a file (no here-string — bash keeps one
# in a temp file), a log or a tmux option (共同约定 3 · 4).

# fleet_pool_off → rc 0 when the person switched the shell pool off: ~/.fleet-pool-off
# (this login, until the file goes), FLEET_SHELL_POOL=0 (this shell and what it starts).
fleet_pool_off() {
  [ "${FLEET_SHELL_POOL:-1}" = 0 ] && return 0
  [ -e "${HOME:-/nonexistent}/.fleet-pool-off" ]
}

# fleet_pool_mint <session-cred script> <wrap pid> session|own <provider> <sid> [mint args…]
#   → stdout: mint's one line, <route> TAB <port> TAB <session credential>
#   → rc: `fleet-session-cred.sh mint`'s own (0 · 3 switched off · 4 nothing to
#     bind · 5 · 6 the proxy is not answering · 1 failed)
# <wrap pid> is the process the proxy keeps the credential good for (FLEET_SESSION_WRAP).
# The worker assertion the central route borrows its hub pass with, right before
# the mint and through the mint's environment alone (bin/fleet-run-assert.py — the
# one `fleet run` signs, in this computer's client fleet):
#   session  a session's own (FLEET_WORKER_CRED, or an assertion already handed
#            over) is mint's to use as before; only a shell that has neither asks;
#   own      always asked — a process that outlives the session it was started from
#            cannot borrow with that session's credential once it is revoked.
# No key to sign with ⇒ the mint without one, as before.
fleet_pool_mint() {
  local _fp_sc=$1 _fp_wrap=$2 _fp_sign=$3 _fp_provider=$4 _fp_sid=$5 _fp_wa=''
  shift 5
  if [ "$_fp_sign" = own ] || { [ -z "${FLEET_WORKER_CRED:-}" ] && [ -z "${FLEET_WORKER_ASSERT:-}" ]; }; then
    _fp_wa=$(python3 -I "$BIN/fleet-run-assert.py" 2>/dev/null) || _fp_wa=''
    case "$_fp_wa" in fwa1.*.*) ;; *) _fp_wa='' ;; esac
  fi
  ( [ -z "$_fp_wa" ] || export FLEET_WORKER_ASSERT="$_fp_wa"
    FLEET_SESSION_WRAP=$_fp_wrap exec bash "$_fp_sc" mint --provider "$_fp_provider" --sid "$_fp_sid" "$@" 2>/dev/null )
}

# fleet_pool_parse <mint's line> → _fp_route · _fp_port · _fp_cred (shell variables,
# never exported; names no environment carries, so setting them changes nothing a
# child inherits); rc 1 = not an answer (three TAB-separated fields, the port a
# number, a credential). Parameter expansion only: the line is never handed to a
# pipe or a here-string.
fleet_pool_parse() {
  local _fp_line=${1%%$'\n'*} _fp_tab=$'\t'
  _fp_route='' _fp_port='' _fp_cred=''
  case "$_fp_line" in *"$_fp_tab"*"$_fp_tab"*) ;; *) return 1 ;; esac
  _fp_route=${_fp_line%%"$_fp_tab"*}; _fp_line=${_fp_line#*"$_fp_tab"}
  _fp_port=${_fp_line%%"$_fp_tab"*}; _fp_cred=${_fp_line#*"$_fp_tab"}
  case "$_fp_port" in ''|*[!0-9]*) _fp_cred=''; return 1 ;; esac
  [ -n "$_fp_cred" ]
}

# fleet_pool_wire_claude <port> <session credential> — Claude Code onto the login's
# credential proxy (共同约定 2): no other credential or provider switch survives,
# the proxy's loopback port is the API, the session credential the token.
fleet_pool_wire_claude() {
  unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_SECURESTORAGE_CONFIG_DIR
  unset CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY
  export ANTHROPIC_BASE_URL="http://127.0.0.1:$1" CLAUDE_CODE_OAUTH_TOKEN="$2"
  export CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
}
