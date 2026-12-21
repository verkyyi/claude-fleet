#!/bin/sh
# Config remains shell syntax; export its values before replacing this PID with
# the existing spinner loop. No sidecar daemon or per-deadline helper process.
set -u
BIN=${0%/*}; case "$BIN/" in */./*|*/../*|*//*) BIN= ;; /*) [ -d "$BIN" ] || BIN= ;; *) BIN= ;; esac
[ -n "$BIN" ] || BIN=$(CDPATH='' cd -- "${0%/*}" && pwd)
# The settings chain every daemon reads (fleet-lib.sh, fleet-daemon-watch.sh,
# fleet-cred-proxy.sh): the install's fleet.conf, then the login's own
# fleet.settings and fleet.conf, the last one winning. A managed login's install
# is the root-owned runtime — no fleet.conf beside bin/ — and a migrated one's
# went to .bak (fleet-conf.sh migrate), so the login's file is the only place a
# setting can be written there: with the install's file alone, every switch this
# process hosts was out of that login's reach.
#
# A conf is shell: one that does not read to its end (a syntax error, an `exit`,
# an unset name under -u) would end THIS shell, and with it the park timers and
# wakes. Each file is rehearsed in a subshell first (one fork a file, at start
# only, no exec) and left out, with a line, when the rehearsal does not reach
# its end. A shell that reads on past a syntax error in a sourced file (bash)
# would pass a plain rehearsal, so the text is parsed first, whole and unrun, as
# the body of an `if false`.
_sp_conf="${FLEET_CONF_DIR:-${HOME:-}/.config/claude-fleet}"
for _sp_f in "$BIN/../fleet.conf" "$_sp_conf/fleet.settings" "$_sp_conf/fleet.conf"; do
  [ -f "$_sp_f" ] || continue
  _sp_rc=0
  (
    _sp_t=''
    while IFS= read -r _sp_l || [ -n "$_sp_l" ]; do _sp_t="$_sp_t$_sp_l
"; done < "$_sp_f"
    eval "if false; then :
$_sp_t
fi" || exit 90
    # shellcheck source=/dev/null
    . "$_sp_f"
    exit 91
  ) </dev/null >/dev/null 2>&1 || _sp_rc=$?
  if [ "$_sp_rc" != 91 ]; then
    printf 'tmux-spinner: %s does not read to its end as shell (rc %s) — not loaded, defaults stand\n' "$_sp_f" "$_sp_rc" >&2
    continue
  fi
  case "$_sp_f" in
    # the install's file: every assignment exported, as it always was
    "$BIN"/*) set -a
              # shellcheck source=/dev/null
              . "$_sp_f"
              set +a ;;
    # the login's files: read as every daemon reads them, nothing exported by
    # the read itself (the keys below are)
    *) # shellcheck source=/dev/null
       . "$_sp_f" ;;
  esac
done
unset _sp_conf _sp_f _sp_rc
# What this process tree reads from its ENVIRONMENT and nowhere else — the loop
# (tmux-spinner.py), the state service it hosts and the timer sweep it starts
# (fleet_park_wake.py tick → fleet_session_gate.py) are Python: none of them
# sources a conf. Exactly these names leave the login's
# files; no other key of a login's conf reaches a process started from here
# (each loads its own conf, as before). A name the files leave unset exports
# nothing. spinner-conf-selftest.sh reds on a FLEET_* setting those files read
# that is neither here nor in its list of seams.
export FLEET_STUCK_WORKING_SECS FLEET_NEEDS_RECONCILE_SECS FLEET_NEEDS_STRIKE_TTL \
  FLEET_NEEDS_PLAIN_SECS FLEET_NEEDS_TRACE FLEET_DEGENERATE_SECS FLEET_DEGENERATE_LINES \
  FLEET_DEGENERATE_COOLDOWN_SECS FLEET_PARK_ORPHAN_SECS FLEET_PARK_HELD_SECS \
  FLEET_DAEMON_IDLE_AFTER FLEET_STATE_PRIMARY_SECS FLEET_SPINNER_WATCH \
  FLEET_STATE_SNAPSHOT FLEET_STATE_COMPARE FLEET_STATE_COMPARE_SECS FLEET_STATE_FULL_SECS \
  FLEET_GATE_LOCATE_NATIVE FLEET_GATE_QUEUE_SECS FLEET_GATE_WAKE_SECS FLEET_GATE_WAKE_WAIT \
  FLEET_GATE_PARK_SECS FLEET_GATE_START_SECS FLEET_TMUX_BACKGROUND FLEET_BG_STALE_SECS
# fleet-handoff-invariant.sh reads these same defaults. Export them to the loop
# so its worst-case bound and the runtime cannot drift.
STUCK_SECS="${FLEET_STUCK_WORKING_SECS:-120}"
STUCK_CHECK_SECS=10
export STUCK_SECS STUCK_CHECK_SECS
# shellcheck disable=SC3045
printf 'tmux-spinner: nofile=%s\n' "$(ulimit -n 2>/dev/null || echo '?')" >&2
exec python3 "$BIN/tmux-spinner.py" "$@"
