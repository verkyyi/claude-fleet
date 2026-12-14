#!/bin/bash
# fleet-codex-bare.sh [codex args…] — what `codex` is on a person's own pod when no
# fleet session is behind it: plain `codex` typed in the pod's shell, `codex exec …`
# from a script or a cron line. bin/pod-agent/codex (first on such a pod's PATH, and
# what the image's /usr/local/bin/codex points at) lands here.
#
# A session gets its credential at launch (bin/fleet-codex.sh: a pass from the
# hub, the proxy's credential-free mirror as CODEX_HOME, the `fleet` provider).
# A bare run had none of that, so Codex opened on OpenAI's «Sign in with ChatGPT»
# screen. Here, on a Codex-only pod (exec_region cn-codex) or one whose
# FLEET_POD_BARE_AGENTS names codex (render.py bare_agents: how another person's pod
# opts in later):
#
#   1. a pass from the hub with the pod's own node identity
#      (`fleet-session-cred.sh mint --bare` → POST /v1/fleet/session-cred/pod): the
#      hub checks the machine is a person's own pod held by exactly the person whose
#      active login this is, and that the pod runs Codex — a pass for one person,
#      four hours at most, metered to them at the central proxy, revocable;
#   2. CODEX_HOME = the proxy's credential-free mirror of the login's home (its
#      threads, history, config — never an auth.json), and the `fleet` provider on
#      127.0.0.1 — the same flags bin/fleet-codex.sh gives a session;
#   3. the release's Codex runs as this script's child: at its exit the pass is
#      revoked. Mid-run the pod's proxy renews it as a session's (HubPasses: 20 %
#      of its life left); the next run mints a fresh one. A run that was killed
#      outright leaves its record behind — the next run revokes it.
#
# The pass lives in this process's environment and the child's only (env_key) —
# never an argv, a file, a log. Refused or unreachable: ONE sentence and exit 1,
# never the OpenAI login screen.
#
# Passed through to the release's Codex untouched: inside a fleet session (its
# own pass wins: FLEET_CRED_SID / FLEET_WORKER_CRED / FLEET_CODEX_SESSION_CRED in
# the environment), on any machine that is not such a pod (every Mac, every shared
# machine — byte for byte as before), --version / --help /
# login / logout / completion / mcp / debug / features / sandbox / help (after any
# global options), and FLEET_RAW_AGENT=1 (the person's deliberate own
# login).
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$BIN/.." && pwd)"
SHIMDIR="$BIN/pod-agent"

real_codex() {   # the release's Codex beside this tree, else the first on PATH that is not this shim
  if [ -x "$ROOT/tools/bin/codex" ] && [ ! -d "$ROOT/tools/bin/codex" ]; then
    printf '%s' "$ROOT/tools/bin/codex"; return 0
  fi
  local d IFS=:
  for d in $PATH; do
    [ -n "$d" ] && [ -x "$d/codex" ] && [ ! -d "$d/codex" ] || continue
    [ "$d" -ef "$SHIMDIR" ] && continue
    [ "$d/codex" -ef "$SHIMDIR/codex" ] && continue
    printf '%s' "$d/codex"; return 0
  done
  return 1
}
pass_through() {
  local r; r=$(real_codex) || { echo 'codex: command not found' >&2; exit 127; }
  exec "$r" "$@"
}
say() { printf 'codex: %s\n' "$1" >&2; }

# bare_agent_here <agent> — a person's own pod that hands this agent a pass outside
# any session: FLEET_POD_BARE_AGENTS names it (render.py bare_agents — a pod opts
# in), or, with none named, the pod is Codex-only (FLEET_EXEC_REGION=cn-codex) and
# the agent is codex. Each from the environment, else its line in
# /etc/fleet-devnet.env (what every pod shell reads). The same rule as the image's
# /etc/profile.d/fleet-devnet.sh, which puts bin/pod-agent first on PATH.
devnet_val() {
  local k="$1" v f="${FLEET_DEVNET_ENV:-/etc/fleet-devnet.env}"
  eval "v=\${$k:-}"
  if [ -z "$v" ] && [ -r "$f" ]; then
    v=$(sed -n "s/^$k=//p" "$f" 2>/dev/null | head -n 1)
  fi
  printf '%s' "$v"
}
bare_agent_here() {
  local named region
  named=$(devnet_val FLEET_POD_BARE_AGENTS)
  if [ -n "$named" ]; then
    case ",$named," in *",$1,"*) return 0 ;; esac
    return 1
  fi
  region=$(devnet_val FLEET_EXEC_REGION)
  [ "$region:$1" = cn-codex:codex ]
}

[ "${FLEET_RAW_AGENT:-}" = 1 ] && pass_through "$@"
# a fleet session (or a launcher on its way to one): its own pass wins
[ -n "${FLEET_CRED_SID:-}${FLEET_WORKER_CRED:-}${FLEET_CODEX_LAUNCHER_PID:-}" ] && pass_through "$@"
# a session's pass in the environment — unless it is a bare run's (a `codex` that
# run's own shell starts mints its own, as any bare run)
[ -n "${FLEET_CODEX_SESSION_CRED:-}" ] && [ -z "${FLEET_CODEX_BARE_SID:-}" ] && pass_through "$@"
bare_agent_here codex || pass_through "$@"
case "${1:-}" in --version|-V|--help|-h) pass_through "$@" ;; esac
# the subcommand after any global options: those that reach no model (a sign-in of
# the person's own, a config listing, a debug read the launcher makes) need no pass
sub=''; skip=0
for a in "$@"; do
  if [ "$skip" = 1 ]; then skip=0; continue; fi
  case "$a" in
    -c|--config|-p|--profile|-C|--cd|-m|--model|-s|--sandbox|-a|--ask-for-approval|-i|--image|--enable|--disable|--add-dir|--remote|--local-provider) skip=1 ;;
    -*) ;;
    *) sub="$a"; break ;;
  esac
done
case "$sub" in login|logout|completion|mcp|mcp-server|debug|features|sandbox|help) pass_through "$@" ;; esac
REAL=$(real_codex) || { say 'the release has no Codex binary here — not starting'; exit 127; }

CONF="${FLEET_CONF_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/claude-fleet}"
SC="$BIN/fleet-session-cred.sh"

# a run killed outright (no EXIT trap) left its record: revoke it now — the pod's
# proxy would otherwise keep renewing its pass
for f in "$CONF"/cred-proxy/sessions/bare-*; do
  [ -f "$f" ] || continue
  w=$(sed -n 's/^wrap=//p' "$f" 2>/dev/null | tail -n 1)
  case "$w" in ''|*[!0-9]*) ;; *) kill -0 "$w" 2>/dev/null && continue ;; esac
  bash "$SC" revoke --sid "${f##*/}" >/dev/null 2>&1 || :
done

sid="bare-$$-$(date +%s)"
err=$(mktemp "${TMPDIR:-/tmp}/codex-bare.XXXXXX") || { say 'no temporary file — not starting'; exit 1; }
mint() { FLEET_SESSION_WRAP=$$ bash "$SC" mint --bare --provider codex --sid "$sid" 2>"$err"; }
px=$(mint); rc=$?
# the proxy between two lives (a release step restarts it) answers in seconds
deadline=$((SECONDS + ${FLEET_CRED_MINT_WAIT:-20}))
while [ "$rc" = 6 ] && [ "$SECONDS" -lt "$deadline" ]; do sleep 1; px=$(mint); rc=$?; done
why=$(sed -n 's/^fleet-session-cred: //p' "$err" | tail -n 1); rm -f "$err"
if [ "$rc" != 0 ] || [ -z "$px" ]; then
  case "$rc" in
    7) say "this pod may not start Codex outside a session: ${why:-the hub refused} — not starting (it would only ask you to sign in to OpenAI)" ;;
    6) say 'the fleet credential proxy is not answering — not starting (it would only ask you to sign in to OpenAI); try again in a minute' ;;
    *) say "no pass from the fleet hub (${why:-unreachable}) — not starting (it would only ask you to sign in to OpenAI)" ;;
  esac
  bash "$SC" revoke --sid "$sid" >/dev/null 2>&1
  exit 1
fi
IFS=$'\t' read -r _route port FLEET_CODEX_SESSION_CRED <<< "$px"; px=''
cleanup() { bash "$SC" revoke --sid "$sid" >/dev/null 2>&1; }
trap cleanup EXIT
# ⌃C reaches Codex (its process group); this script waits for it, then revokes.
# TERM / HUP end this script at once — its EXIT trap still revokes the pass.
trap ':' INT QUIT
case "$port" in ''|*[!0-9]*) say 'the credential proxy gave no port — not starting'; exit 1 ;; esac
export FLEET_CODEX_SESSION_CRED FLEET_CODEX_BARE_SID="$sid"

real_home="${CODEX_HOME:-$HOME/.codex}"
mkdir -p "$real_home" 2>/dev/null
# a mirror named by an earlier run maps back to the home it mirrors
rh=$(head -n 1 "$real_home/.fleet-real-home" 2>/dev/null) && [ -n "$rh" ] && [ -d "$rh" ] && real_home=$rh
# Codex's own updater off (fill only) in the real home before its mirror links it: the
# daemon an interactive Codex starts would reinstall Codex around release.json's pin
# (bin/fleet-codex.sh, fleet-codex-posture.py no-self-update)
[ -f "$BIN/fleet-codex-posture.py" ] \
  && python3 "$BIN/fleet-codex-posture.py" no-self-update \
       "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/agent-overrides.json" "$real_home" >/dev/null 2>&1 || true
home=$(bash "$SC" codex-home --sid "$sid" --real "$real_home") && [ -d "$home" ] \
  || { say 'could not make a credential-free CODEX_HOME — not starting'; exit 1; }
export CODEX_HOME="$home"

# bin/fleet-codex.sh's provider for a session through the proxy, word for word
flags=(-c 'check_for_update_on_startup=false'
       -c 'model_provider="fleet"'
       -c "model_providers.fleet={name=\"fleet\",base_url=\"http://127.0.0.1:$port/codex\",env_key=\"FLEET_CODEX_SESSION_CRED\",wire_api=\"responses\",supports_standalone_web_search=true}"
       -c 'features.standalone_web_search=true'
       -c 'features.apps=false' -c 'analytics.enabled=false' -c 'features.plugins=false')
grep -qE '^[[:space:]]*web_search[[:space:]]*=' "$real_home/config.toml" 2>/dev/null || flags+=(-c 'web_search="live"')
"$REAL" "${flags[@]}" "$@"
exit $?
