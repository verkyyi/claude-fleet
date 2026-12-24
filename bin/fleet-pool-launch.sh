#!/bin/bash
# fleet-pool-launch.sh <the Claude Code command…> — Claude Code's own processes at a
# managed login's shell, on the fleet's shared subscriptions (task KEA0, part 2).
#
# bin/fleet-pool-run.sh gives a person's `claude` a session pass and revokes it
# when that command exits. Claude Code's background sessions (`claude --bg`,
# `claude agents`, agent view) are not that command: a detached background service
# hosts them, started from Claude Code's own binary and outliving the shell, so
# they never see the runner's pass — «Not logged in». Claude Code ≥ 2.1.208 runs
# every process it starts from its own binary through CLAUDE_CODE_PROCESS_WRAPPER
# (the `env` block of the USER settings file; fleet-install-apply.sh's conf pass
# writes it for a managed login with FLEET_POOL_LAUNCH=1). This is that launcher:
# it gives the process a pass OF ITS OWN and execs it, unchanged.
#
# The pass is minted with THIS process's pid as its holder (FLEET_SESSION_WRAP=$$)
# and `exec` keeps the pid, so the proxy's pid + start-time renewal follows the
# Claude process itself and the pass ends with it — nothing to revoke.
#
# Which process gets what, in order:
#   1. ~/.fleet-pool-off, FLEET_SHELL_POOL=0 (bin/fleet-pool-lib.sh)   → exec, as is
#   2. this very process already minted (FLEET_POOL_LAUNCH_PID = $$: a
#      re-exec of itself)                                               → exec, its pass kept
#   3. the terminal host of a background session (--bg-pty-host): it
#      makes no model call                                              → exec, no pass
#   4. no FLEET_POOL_LAUNCH_PID in the environment, a Fleet session pass
#      already there (a fleet session's FLEET_CRED_SID, or the runner's
#      FLEET_POOL_SID, with an fcp… CLAUDE_CODE_OAUTH_TOKEN) and the command
#      is not the background service: a foreground session's update
#      relaunch, an agent team's teammate pane                          → exec, the session's own identity
#   5. anything else mints. The background service (`… daemon …`) ALWAYS:
#      started from inside a fleet session or a pooled `claude`, their pass
#      dies with them and the service outlives them. Every child of the
#      service (the marker names another pid) too: each warm standby and
#      each session calls with its own pass.
# Not sure what a command is ⇒ it mints.
#
# The mint is bin/fleet-pool-lib.sh's (the runner's own), with an assertion always
# signed here (`own`): what this starts outlives any session it was started from.
# Claude's wiring is the lib's too — ANTHROPIC_BASE_URL, CLAUDE_CODE_OAUTH_TOKEN,
# CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 and the same unsets — plus
# FLEET_POOL_LAUNCH_PID (this pid) and FLEET_POOL_LAUNCH_SID. The credential is in
# the environment only: never an argv, a file or a log.
#
# Claude Code's launcher contract, held by bin/fleet-pool-launch-selftest.sh:
#   · it ENDS in `exec "$@"`, argv untouched, on every road — a failed mint too
#     (no proxy, a refusal, an answer that is not one, out of time): the process
#     starts as it would have without this, and ONE line says why in
#     $FLEET_CONF_DIR/logs/pool-launch.log (no credential, no assertion, no argv);
#   · the inherited environment goes through whole: every working variable here is
#     `_fpl_…`, because assigning to a name the environment already exports would
#     change what the process sees;
#   · nothing on stdout or the terminal, stdin never read (every child: </dev/null),
#     no change of directory, every program by absolute path — the mint's own
#     children get the inherited PATH with the system directories after it;
#   · it reaches `exec` in bounded time: the mint (assertion included) has
#     FLEET_POOL_LAUNCH_MS (2200; 100–2600) on a wall clock. python3 runs it in a
#     session of its own, reads its one line with a deadline and kills the whole
#     group when the time is up — so a child that hangs, or one that keeps the pipe
#     open, cannot hold this script; and a watchdog here kills that python 300 ms
#     later should it hang itself. macOS has no timeout(1), bash 3.2 no fractional
#     `read -t`.
#   · FLEET_POOL_LAUNCH_TRACE=1 also logs each decision (reuse · skip · passthrough
#     · minted + route) — for checking a node, off otherwise.
set -uo pipefail
[ $# -gt 0 ] || { echo 'usage: fleet-pool-launch.sh <command> [args…]  (CLAUDE_CODE_PROCESS_WRAPPER)' >&2; exit 2; }
case "$0" in */*) _fpl_bin=${0%/*} ;; *) _fpl_bin=. ;; esac

_fpl_kind=session _fpl_pty=0 _fpl_n=0
for _fpl_a in "$@"; do
  _fpl_n=$((_fpl_n + 1))
  [ "$_fpl_n" -gt 1 ] || continue               # the program itself
  case "$_fpl_a" in
    --) break ;;
    --bg-pty-host|--bg-pty-host=*) _fpl_pty=1 ;;
    daemon|--daemon*) _fpl_kind=service ;;
  esac
done
unset _fpl_a _fpl_n

# _fpl_note <words> — one line in the login's fleet log dir. Never a credential,
# an assertion or an argv; a log that cannot be written is no reason to stop.
_fpl_note() {
  local _fpl_d _fpl_f _fpl_ts
  _fpl_d="${FLEET_CONF_DIR:-${XDG_CONFIG_HOME:-${HOME:-}/.config}/claude-fleet}/logs"
  _fpl_f="$_fpl_d/pool-launch.log"
  { [ -d "$_fpl_d" ] || /bin/mkdir -p "$_fpl_d"
    [ -z "$(/usr/bin/find "$_fpl_f" -size +512k)" ] || /bin/mv -f "$_fpl_f" "$_fpl_f.1"
    _fpl_ts=$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ) || _fpl_ts=-
    printf '%s pid=%s %s: %s\n' "$_fpl_ts" "$$" "$_fpl_kind" "$1" >> "$_fpl_f"
  } </dev/null >/dev/null 2>&1
  return 0
}
_fpl_trace() { [ "${FLEET_POOL_LAUNCH_TRACE:-0}" != 1 ] || _fpl_note "$1"; }

# shellcheck source=fleet-pool-lib.sh
. "$_fpl_bin/fleet-pool-lib.sh" 2>/dev/null \
  || { _fpl_note 'no fleet-pool-lib.sh beside the launcher — started without a pass'; exec "$@"; }

# 1 · the person switched the shell pool off
fleet_pool_off && exec "$@"
# 2 · this process minted already: a re-exec of itself keeps its pass
if [ "${FLEET_POOL_LAUNCH_PID:-}" = "$$" ]; then _fpl_trace 'reuse — this process holds its pass'; exec "$@"; fi
# 3 · a background session's terminal host calls no model
if [ "$_fpl_pty" = 1 ]; then _fpl_trace 'skip — the terminal host needs no pass'; exec "$@"; fi
# 4 · a Fleet session's own process (not the background service): its identity stays
if [ -z "${FLEET_POOL_LAUNCH_PID:-}" ] && [ "$_fpl_kind" != service ] \
   && { [ -n "${FLEET_CRED_SID:-}" ] || [ -n "${FLEET_POOL_SID:-}" ]; }; then
  case "${CLAUDE_CODE_OAUTH_TOKEN:-}" in
    fcp1.*|fcp-*) _fpl_trace 'passthrough — the session it was started from holds a pass'; exec "$@" ;;
  esac
fi

# 5 · a pass of its own
_fpl_sc="${FLEET_POOL_SESSION_CRED:-$_fpl_bin/fleet-session-cred.sh}"
_fpl_sid="pool-bg-$$-$(/bin/date +%s 2>/dev/null </dev/null)"
case "$_fpl_sid" in *-) _fpl_sid="$_fpl_sid$RANDOM$RANDOM" ;; esac
_fpl_ms=${FLEET_POOL_LAUNCH_MS:-2200}
case "$_fpl_ms" in ''|0*|*[!0-9]*|?????*) _fpl_ms=2200 ;; esac
{ [ "$_fpl_ms" -ge 100 ] && [ "$_fpl_ms" -le 2600 ]; } || _fpl_ms=2200
printf -v _fpl_secs '%d.%03d' $((_fpl_ms / 1000)) $((_fpl_ms % 1000))
printf -v _fpl_kill '%d.%03d' $(((_fpl_ms + 300) / 1000)) $(((_fpl_ms + 300) % 1000))
# the mint's own children (bash, python3, grep, sed …) are found on the inherited
# PATH, then the system's — PATH itself is not touched: it is the process's
_fpl_path="${PATH:-}"; _fpl_path="${_fpl_path:+$_fpl_path:}/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
_fpl_py=${FLEET_POOL_LAUNCH_PYTHON:-}
[ -n "$_fpl_py" ] || _fpl_py=$(PATH=$_fpl_path type -P python3 2>/dev/null </dev/null) || _fpl_py=''

# The deadline keeper: <secs> <command…> — the command in a session of its own,
# stdin and stderr /dev/null; its FIRST stdout line relayed, its exit status kept
# (124 = out of time, the whole group killed; 127 = it would not start; a status
# of the command's own from 124 up is 1, so those two mean only that). It reads
# with a deadline instead of waiting for the pipe to close, and never waits past
# the deadline for anything; SIGALRM ends this process itself two seconds after.
_fpl_sup='
import os, select, signal, subprocess, sys, time
secs = float(sys.argv[1])
signal.alarm(int(secs) + 2)
end = time.monotonic() + secs
def late():
    try:
        os.killpg(p.pid, signal.SIGKILL)
    except OSError:
        pass
    os._exit(124)
try:
    p = subprocess.Popen(sys.argv[2:], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, start_new_session=True)
except OSError:
    os._exit(127)
fd, buf, more = p.stdout.fileno(), b"", True
while more and b"\n" not in buf:
    left = end - time.monotonic()
    if left <= 0:
        late()
    if select.select([fd], [], [], min(left, 0.05))[0]:
        chunk = os.read(fd, 65536)
        buf += chunk
        more = bool(chunk) and len(buf) < 262144
    elif p.poll() is not None:
        more = False
try:
    rc = p.wait(timeout=max(end - time.monotonic(), 0))
except subprocess.TimeoutExpired:
    late()
line = buf.split(b"\n", 1)[0]
if line:
    os.write(1, line + b"\n")
os._exit(rc if 0 <= rc < 124 else 1)
'

# _fpl_mint → stdout: mint's line · rc: mint's own, 124 out of time, 137 the
# watchdog's kill. Runs inside $( ): `$$` is still this script's pid there, and the
# only holder of the pipe besides this subshell is the keeper, which the watchdog
# can kill — so the read below returns by the second deadline whatever happens.
# Its caller sends stderr to /dev/null: bash names a killed job there.
_fpl_mint() {
  local _fpl_mp _fpl_wp _fpl_sp='' _fpl_rc
  # shellcheck disable=SC2016  # $1 / $@ are the inner bash's
  PATH=$_fpl_path "$_fpl_py" -I -c "$_fpl_sup" "$_fpl_secs" \
    /bin/bash -c '. "$1/fleet-pool-lib.sh" || exit 1; BIN=$1; shift; fleet_pool_mint "$@"' fleet-pool-launch \
    "$_fpl_bin" "$_fpl_sc" "$$" own claude "$_fpl_sid" </dev/null 2>/dev/null &
  _fpl_mp=$!
  ( trap '[ -z "$_fpl_sp" ] || kill "$_fpl_sp"; exit 0' TERM
    /bin/sleep "$_fpl_kill" & _fpl_sp=$!
    wait "$_fpl_sp" && kill -KILL "$_fpl_mp" ) </dev/null >/dev/null 2>&1 &
  _fpl_wp=$!
  wait "$_fpl_mp"; _fpl_rc=$?
  kill "$_fpl_wp"; wait "$_fpl_wp"
  return "$_fpl_rc"
}

if [ -z "$_fpl_py" ]; then
  _fpl_note 'no python3 to run the mint with — started without a pass'
elif _fpl_px=$(_fpl_mint 2>/dev/null); then
  if fleet_pool_parse "$_fpl_px"; then
    _fpl_px=''
    # shellcheck disable=SC2154  # _fp_port · _fp_cred · _fp_route: fleet_pool_parse's
    fleet_pool_wire_claude "$_fp_port" "$_fp_cred"; _fp_cred=''
    export FLEET_POOL_LAUNCH_PID=$$ FLEET_POOL_LAUNCH_SID="$_fpl_sid"
    _fpl_trace "minted — route ${_fp_route:-?}, sid $_fpl_sid"
  else
    _fpl_px=''; _fp_cred=''
    _fpl_note 'the credential proxy answered the mint with no session pass — started without one'
  fi
else
  _fpl_rc=$?; _fpl_px=''
  case "$_fpl_rc" in
    3) _fpl_why='the credential proxy is switched off for this login (rc 3)' ;;
    4) _fpl_why='the credential proxy has no account to bind (rc 4)' ;;
    6) _fpl_why='the credential proxy is not answering (rc 6)' ;;
    124) _fpl_why="the mint did not answer within ${_fpl_ms} ms" ;;
    126|127) _fpl_why="python3 could not run the mint (rc $_fpl_rc)" ;;
    137) _fpl_why="the mint's deadline keeper hung and was killed after $((_fpl_ms + 300)) ms" ;;
    *) _fpl_why="the mint failed (rc $_fpl_rc)" ;;
  esac
  _fpl_note "$_fpl_why — started without a pass"
fi
exec "$@"
