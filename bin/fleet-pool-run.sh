#!/usr/bin/env bash
# fleet-pool-run.sh claude|codex|fleet [args…] — a person's own `claude` / `codex`,
# typed at a managed login's shell, on the fleet's shared subscriptions (task KEA0).
#
# shell/fleet-pool.zsh routes the two commands here; given as an ssh COMMAND
# (`ssh <login>@<node> 'claude -p hi'`, a script, an editor's remote) the words
# arrive through bin/pool-shim — see «The command road» below. A fleet session gets its
# credential from its launcher (fleet-claude.sh / fleet-codex.sh); a person who
# ssh'd in and types `claude` had none, and wrote a script of their own to reach
# the pool. This is that script, once, the launchers' own road:
#
#   1. a sid of its own and `fleet-session-cred.sh mint` for it (the login's
#      credential proxy; this process is the session's wrapper — it stays alive
#      while the agent runs, so the proxy keeps the session). A launcher's
#      session carries a worker assertion of its own and a shell has none, yet
#      the central route borrows its hub pass with one: bin/fleet-run-assert.py
#      (the one `fleet run` signs, in this computer's client fleet) is asked
#      right before the mint and its answer goes to mint's environment alone
#      (FLEET_WORKER_ASSERT). No key to sign with ⇒ the mint without one;
#   2. claude: ANTHROPIC_BASE_URL=127.0.0.1:<port> + CLAUDE_CODE_OAUTH_TOKEN=<the
#      session credential> + CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 (共同约定 2);
#      codex: a credential-free CODEX_HOME mirror and the `fleet` model provider,
#      FLEET_CODEX_SESSION_CRED its env_key — as bin/fleet-codex.sh does;
#   3. the agent as a child; at its exit `fleet-session-cred.sh revoke`.
#
# `codex fork <id>` / `codex resume <id>` (and `exec fork|resume`) of one of this
# login's own fleet sessions continues it: the pass is minted as a new opening of
# that session's worker (bin/fleet-pool-origin.py → mint --continues), so the
# proxy / the hub send the conversation's provider state to the subscription that
# issued it. Its exit revokes this command's pass alone.
#
# The opt-outs, the mint (with its assertion) and Claude's wiring are
# bin/fleet-pool-lib.sh's — shared with bin/fleet-pool-launch.sh, which gives the
# processes Claude Code starts from its own binary (its background service and
# sessions) a pass of their own; this script's pass ends with its agent.
#
# The credential travels in the agent's environment only — never argv, a file or
# a log. Nothing is bound (exit 3 switched off · 4 the ambient login) or the mint
# failed ⇒ one line says so and the program runs as it would without this.
# Passed straight through: ~/.fleet-pool-off, FLEET_SHELL_POOL=0, or an
# environment already wired (FLEET_CRED_SID, or ANTHROPIC_BASE_URL for claude).
# `codex` on a person's own pod that hands Codex a pass outside any session
# (bare_agent_here) goes to that pod's own road, bin/pod-agent/codex
# (fleet-codex-bare.sh: a pass from the hub), at once and without a word: this
# login's proxy binds no shared subscription there, and the «没接上» line it
# used to print before the shim ran was a false alarm (2026-12-13).
#
# The command road (BREAK-IT `cred-pool-ssh-command`). An ssh command is run by a
# non-interactive shell: no ~/.zshrc, so no function, and sshd's own PATH, so no
# ~/.local/bin either — `claude`, `codex` and `fleet` were all `command not found`
# there (or, where ~/.zshenv adds ~/.local/bin, the plain programs: «Not logged
# in»). bin/fleet-entry.sh puts bin/pool-shim first on that road's PATH — before
# and after the shell's startup files, so the directory may stand on PATH twice —
# and its three programs are this script under the word's name. Three things
# follow, here:
#   · a shim is never the program itself, and what runs from here does not find
#     it again: every PATH entry that IS this install's bin/pool-shim (by identity
#     — whatever path named it, however many times) is skipped and leaves PATH, so
#     the agent and all it starts see the PATH the command had without it;
#   · off a bare PATH the program is looked for where the fleet's launchers look
#     after PATH (FLEET_TOOL_DIRS: ~/.local/bin, Homebrew's, /usr/local/bin —
#     bin/fleet-client-core.sh's list, inline as bin/fleet-session-wrap.sh has
#     it). PATH itself is left as it was. So with the pool switched off the word
#     is the plain program there too, not `command not found`;
#   · `fleet` is shell/fleet-pool.zsh's function, as a program: whatever else
#     answers to the word runs (a client installed here, a fleet session's own);
#     nothing does ⇒ this install's bin/fleet, and with the pool switched off the
#     word is what it was without the shim — `command not found`, 127.
# The routine notice («共享订阅 · …») is for a person at a terminal: with stderr
# anything else (an ssh command's pipe, a script's 2>file) it is not written, and
# a problem is — as words alone, no escape sequence. stdout is never written to.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
tool="${1:-}"
case "$tool" in claude|codex|fleet) shift ;; *) echo "usage: fleet-pool-run.sh claude|codex|fleet [args…]" >&2; exit 2 ;; esac

if [ -t 2 ]; then
  say() { printf '\033[2mfleet · %s\033[0m\n' "$1" >&2; }
  note() { say "$1"; }
else
  say() { printf 'fleet · %s\n' "$1" >&2; }
  note() { :; }
fi

# the program itself: the first on PATH that is neither this script nor one of
# the command road's shims — whose directory leaves PATH as it is passed
real='' _path='' _cut=0 _shim="$BIN/pool-shim"
[ -d "$_shim" ] || _shim=''
IFS=: read -r -a _dirs <<< "${PATH:-}"
for d in ${_dirs[@]+"${_dirs[@]}"}; do
  if [ -n "$d" ] && [ -n "$_shim" ] && [ "$d" -ef "$_shim" ]; then _cut=1; continue; fi
  _path="$_path:$d"
  [ -z "$real" ] && [ -n "$d" ] && [ -x "$d/$tool" ] && [ ! -d "$d/$tool" ] || continue
  [ "$d/$tool" -ef "$0" ] && continue
  real="$d/$tool"
done
[ "$_cut" = 0 ] || PATH="${_path#:}"
# …else where the launchers look after PATH; PATH stays as it was
if [ -z "$real" ]; then
  for d in ${FLEET_TOOL_DIRS:-${HOME:-/nonexistent}/.local/bin /opt/homebrew/bin /usr/local/bin}; do
    [ -x "$d/$tool" ] && [ ! -d "$d/$tool" ] || continue
    [ "$d/$tool" -ef "$0" ] && continue
    [ -z "$_shim" ] || [ ! "$d" -ef "$_shim" ] || continue
    real="$d/$tool"; break
  done
fi
unset _dirs _path _cut _shim

if [ "$tool" = fleet ]; then
  [ -z "$real" ] || exec "$real" "$@"
  # shellcheck source=fleet-pool-lib.sh
  if . "$BIN/fleet-pool-lib.sh" 2>/dev/null && fleet_pool_off; then
    echo 'fleet: command not found' >&2; exit 127
  fi
  [ -x "$BIN/fleet" ] || { echo 'fleet: command not found' >&2; exit 127; }
  exec "$BIN/fleet" "$@"
fi
[ -n "$real" ] || { echo "fleet-pool-run: no $tool on PATH" >&2; exit 127; }

plain() { exec "$real" "$@"; }
# shellcheck source=fleet-pool-lib.sh
. "$BIN/fleet-pool-lib.sh" 2>/dev/null || plain "$@"   # a tree without the lib: the plain program
fleet_pool_off && plain "$@"
[ -n "${FLEET_CRED_SID:-}" ] && plain "$@"
[ "$tool" = claude ] && [ -n "${ANTHROPIC_BASE_URL:-}" ] && plain "$@"

# bare_agent_here <agent> — KEEP IN SYNC with fleet-codex-bare.sh's bare_agent_here and
# fleet_exec_region.py's bare_agent (fleet-pool-run-selftest.sh holds the three to one
# answer): FLEET_POD_BARE_AGENTS names it, or, none named, FLEET_EXEC_REGION is cn-codex
# and the agent is codex; each from the environment, else /etc/fleet-devnet.env.
devnet_val() {
  local k="$1" v f="${FLEET_DEVNET_ENV:-/etc/fleet-devnet.env}"
  eval "v=\${$k:-}"
  if [ -z "$v" ] && [ -r "$f" ]; then
    v=$(sed -n "s/^$k=//p" "$f" 2>/dev/null | head -n 1)
  fi
  printf '%s' "$v"
}
bare_agent_here() {
  local named
  named=$(devnet_val FLEET_POD_BARE_AGENTS)
  if [ -n "$named" ]; then
    case ",$named," in *",$1,"*) return 0 ;; esac
    return 1
  fi
  [ "$(devnet_val FLEET_EXEC_REGION):$1" = cn-codex:codex ]
}
if [ "$tool" = codex ] && [ -x "$BIN/pod-agent/codex" ] && bare_agent_here codex; then
  exec "$BIN/pod-agent/codex" "$@"
fi

SC="${FLEET_POOL_SESSION_CRED:-$BIN/fleet-session-cred.sh}"
sid="pool-$(uuidgen 2>/dev/null | tr '[:upper:]' '[:lower:]')"
[ "$sid" != pool- ] || sid="pool-$$-$(date +%s)"
mintargs=()
[ "$tool" = codex ] && mintargs=(--codex-home "${CODEX_HOME:-$HOME/.codex}")
# A resume / fork of one of this login's own fleet sessions, by its id on the
# command line: an agent that resends state its provider issued (the adapter's
# resume_worker) is routed by what was recorded under that session's WORKER, and
# a pass under a worker of its own knows none of it (409 «continuation source
# unknown», BREAK-IT `cred-codex-shell-continue`). bin/fleet-pool-origin.py says
# which worker — asked only when an id is on the line, two seconds at most, never
# a word — and the mint opens this sid as that worker (--continues). No id, an id
# no session of this login owns, a session's own credential or assertion, a tree
# without the helper ⇒ the mint as it always was.
origin=''
if [ -z "${FLEET_WORKER_CRED:-}${FLEET_WORKER_ASSERT:-}" ] && [ -f "$BIN/fleet-pool-origin.py" ]; then
  for a in "$@"; do
    case "$a" in ????????-????-????-????-????????????) ;; *) continue ;; esac
    # shellcheck source=fleet-agent-adapter.sh
    . "$BIN/fleet-agent-adapter.sh" 2>/dev/null && [ "$(fleet_agent_get "$tool" resume_worker)" = 1 ] \
      && origin=$(python3 -I "$BIN/fleet-pool-origin.py" "$tool" "$@" 2>/dev/null) || origin=''
    break
  done
fi
# <fleet uuid>/<fleet id> TAB resume|fork TAB open|-
case "$origin" in
  */*$'\t'*$'\t'*) mintargs+=(--continues "${origin%%$'\t'*}"); origin=${origin#*$'\t'} ;;
  *) origin='' ;;
esac
# The worker assertion is signed only now — every pass-through above has left
# without it — and a session's own (FLEET_WORKER_CRED, or an assertion already
# handed over) is mint's to use as before (fleet_pool_mint … session). It lives in
# the lib's variable and the mint's environment: never an argv, a file, a log, or
# the agent's environment.
px=$(fleet_pool_mint "$SC" $$ session "$tool" "$sid" ${mintargs[@]+"${mintargs[@]}"}); rc=$?
case "$rc" in
  0) ;;
  3|4) plain "$@" ;;
  *) say "共享订阅这次没接上（凭证代理没给会话凭证，rc=${rc}）— 照常运行 ${tool}"; plain "$@" ;;
esac
fleet_pool_parse "$px" || { px=''; say "共享订阅这次没接上（凭证代理的回答不对）— 照常运行 ${tool}"; plain "$@"; }
px=''
# shellcheck disable=SC2154  # _fp_route · _fp_port · _fp_cred: fleet_pool_parse's
route=$_fp_route port=$_fp_port cred=$_fp_cred; _fp_cred=''

flags=()
if [ "$tool" = claude ]; then
  fleet_pool_wire_claude "$port" "$cred"
else
  home=$(bash "$SC" codex-home --sid "$sid" --real "${CODEX_HOME:-$HOME/.codex}" 2>/dev/null) || home=''
  if [ -z "$home" ]; then
    bash "$SC" revoke --sid "$sid" >/dev/null 2>&1
    say "共享订阅这次没接上（没能做出不带凭证的 CODEX_HOME）— 照常运行 codex"; plain "$@"
  fi
  export CODEX_HOME="$home" FLEET_CODEX_SESSION_CRED="$cred"
  flags=(-c 'model_provider="fleet"'
         -c "model_providers.fleet={name=\"fleet\",base_url=\"http://127.0.0.1:$port/codex\",env_key=\"FLEET_CODEX_SESSION_CRED\",wire_api=\"responses\"}"
         -c 'features.apps=false' -c 'analytics.enabled=false' -c 'features.plugins=false')
fi
cred=''
note "共享订阅 · 本登录的凭证代理（${route:-direct}）· 关掉：touch ~/.fleet-pool-off"
# the session it reopens is not closed: its fleet window may write the same record
[ "$origin" = "resume"$'\t'"open" ] \
  && say "这个会话在 fleet 里还没关：两边一起写会弄乱它的记录 — 想另开一份接着做，用 ${tool} $(fleet_agent_get "$tool" fork_flag) <id>"
export FLEET_POOL_SID="$sid"
# `fleet ls` lists what a login runs at its shell (bin/fleet_direct_sessions.py).
# Claude Code says its own (`claude agents`); Codex has no list to ask, so this
# run leaves one small record — tool, pid, start, directory: no credential, no
# argument — taken away at the agent's exit, and removed by its reader when this
# process died before it could. Only for a login that lists them
# (FLEET_DIRECT_SESSIONS=1, the environment else fleet.conf's last line — the
# reader's own rule): off, nobody reads the record, so none is written.
rec=''
cdir="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}"
listed="${FLEET_DIRECT_SESSIONS-$(sed -n "s/^[[:space:]]*\\(export[[:space:]][[:space:]]*\\)\\{0,1\\}FLEET_DIRECT_SESSIONS=[\"']\\{0,1\\}\\([^\"'#[:space:]]*\\).*/\\2/p" "$cdir/fleet.conf" 2>/dev/null | tail -1)}"
if [ "$tool" = codex ] && [ "$listed" = 1 ]; then
  rec="$cdir/direct/run-$$"
  ( umask 077; mkdir -p "${rec%/*}" && printf '%s\t%s\t%s\t%s\n' "$tool" "$$" "$(date +%s)" "$PWD" > "$rec" ) 2>/dev/null || rec=''
fi
trap ':' INT QUIT   # a handler, never SIG_IGN (which the agent would inherit): the agent takes ⌃C, this waits and revokes
"$real" ${flags[@]+"${flags[@]}"} "$@"
st=$?
[ -z "$rec" ] || rm -f "$rec" 2>/dev/null
bash "$SC" revoke --sid "$sid" >/dev/null 2>&1 || :
exit "$st"
