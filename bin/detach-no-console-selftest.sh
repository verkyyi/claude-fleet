#!/bin/bash
# detach-no-console-selftest.sh — the fleet's detached helpers start with NO console.
#
# macOS's nohup(1) detaches from the console through launchd and exits when it
# cannot («nohup: can't detach from console: No such process») — every time under
# the node daemon (a LaunchDaemon) and in every pane of a tmux server it started.
# So `nohup x &` there never ran x: on a managed machine diskguard's cache reclaim
# never ran once (diskguard/cache-reclaim.log was nothing but that line) and
# `fleet-cleanup-idle.sh --now` never watched a window (logs/reap-now.log).
#
# The no-console case is made here the way it looks from inside: a `nohup` first
# on PATH that prints that line and exits 127. Then each road must still start its
# work, in a session of its own (setsid — a launchd job's end and a pane's SIGHUP
# cannot reach it), with SIGHUP ignored:
#   A  bin/fleet-detach.py itself — new session, SIGHUP ignored, a group leader
#      caller (job control) too, 127 on a command that is not there, 2 on none
#   B  fleet-diskguard.sh --cache-watch (cache_watch, as the --watch tick runs it)
#      under the warn line runs bin/fleet-cache-reclaim.py --run detached
#   C  fleet-cleanup-idle.sh --now <ID> starts its --fg watcher detached
# The lint half — no `nohup` at a command position in a shipped script — is
# bin/portability-selftest.sh's `nohup` row.
set -uo pipefail
# shellcheck disable=SC2034  # ST_LEG is read by selftest-lib.sh
BIN=$(cd -- "$(dirname -- "$0")" && pwd)
. "$BIN/selftest-lib.sh"
command -v python3 >/dev/null 2>&1 || st_fail "python3 missing"
st_sandbox "${TMPDIR:-/tmp}/detach-no-console.XXXXXX" physical

# a sandbox install: bin/ mirrored by symlinks (each script finds its siblings in
# its own dir), the one file a leg replaces written in place of its link
mkdir -p "$WORK/bin" "$WORK/fake" "$WORK/home" "$WORK/conf" "$WORK/tmp"
for f in "$BIN"/*; do ln -s "$f" "$WORK/bin/"; done
printf '#!/bin/sh\necho "nohup: can'"'"'t detach from console: No such process" >&2\nexit 127\n' > "$WORK/fake/nohup"
chmod +x "$WORK/fake/nohup"
# the probe every leg runs detached: its session, its group, SIGHUP's disposition
cat > "$WORK/probe.py" <<'PY'
import os, signal, sys
ign = signal.getsignal(signal.SIGHUP) == signal.SIG_IGN
open(sys.argv[1] + ".tmp", "w").write("%d %d %s\n" % (os.getsid(0), os.getpgrp(), "ign" if ign else "dfl"))
os.rename(sys.argv[1] + ".tmp", sys.argv[1])
PY
nc() {   # run with no console: the failing nohup first, a sandbox home
  env PATH="$WORK/fake:$PATH" HOME="$WORK/home" FLEET_CONF_DIR="$WORK/conf" TMPDIR="$WORK/tmp" \
    TMUX_TMPDIR="$WORK/tmp" FLEET_SKIP_GLOBAL_CONF=1 TMUX='' TMUX_PANE='' "$@"
}
wait_file() { local i=0; while [ ! -s "$1" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done; [ -s "$1" ]; }
MYSID=$(python3 -c 'import os; print(os.getsid(0))')
detached_ok() {   # <leg> <probe output file>
  local sid pg hup
  wait_file "$2" || st_fail "$1" "the detached work never ran (no $2)"
  read -r sid pg hup < "$2"
  [ "$sid" != "$MYSID" ] || st_fail "$1" "still in the caller's session $MYSID"
  [ "$sid" = "$pg" ] || st_fail "$1" "not the leader of its own session (sid $sid, pgrp $pg)"
  st_eq "$1" ign "$hup" "SIGHUP must be ignored"
}

# --- A: the helper --------------------------------------------------------------
ST_LEG=A
nc sh -c 'nohup true' 2>/dev/null && st_fail A "the fake nohup did not fail — the no-console case is not set up"
( nc python3 "$WORK/bin/fleet-detach.py" python3 "$WORK/probe.py" "$WORK/a1" </dev/null >/dev/null 2>&1 & )
detached_ok A "$WORK/a1"
# a process-group leader (an interactive shell's job) cannot setsid: it forks first
nc bash -c 'set -m; python3 "$1/bin/fleet-detach.py" python3 "$1/probe.py" "$1/a2" </dev/null >/dev/null 2>&1 & wait' _ "$WORK" 2>/dev/null
detached_ok A "$WORK/a2"
nc python3 "$WORK/bin/fleet-detach.py" "$WORK/no-such-cmd" 2>/dev/null; st_eq A 127 "$?" "a command that is not there"
nc python3 "$WORK/bin/fleet-detach.py" 2>/dev/null; st_eq A 2 "$?" "no command"
st_ok "A fleet-detach.py: own session, SIGHUP ignored, leader caller forks, 127 / 2"

# --- B: diskguard's cache reclaim -------------------------------------------------
ST_LEG=B
rm -f "$WORK/bin/fleet-cache-reclaim.py"
# exec, not call: the probe must report the reclaim's own session — so run it as the reclaim
printf 'import os, sys\nos.execv(sys.executable, [sys.executable, %s, %s])\n' "'$WORK/probe.py'" "'$WORK/b1'" > "$WORK/bin/fleet-cache-reclaim.py"
nc env FLEET_DISK_WARN_GB=100000000 FLEET_DISK_TARGET="$WORK" bash "$WORK/bin/fleet-diskguard.sh" --cache-watch </dev/null >/dev/null 2>&1
detached_ok B "$WORK/b1"
log=$(cat "$WORK/conf/diskguard/cache-reclaim.log" 2>/dev/null)
st_hasnt B "$log" "detach from console"
st_has B "$log" "free="
[ -s "$WORK/conf/diskguard/last-cache-reclaim" ] || st_fail B "no last-cache-reclaim stamp"
st_ok "B diskguard --cache-watch ran the reclaim detached with no console"

# --- C: the --now reap watcher ----------------------------------------------------
ST_LEG=C
fid=0123abcd-0123-4567-89ab-0123456789ab
nc bash "$WORK/bin/fleet-cleanup-idle.sh" --now "$fid" --after 5 </dev/null >/dev/null 2>&1
st_eq C 0 "$?" "--now returns at once"
i=0; while ! grep -q "now $fid" "$WORK/conf/logs/reap-now.log" 2>/dev/null && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
log=$(cat "$WORK/conf/logs/reap-now.log" 2>/dev/null)
st_hasnt C "$log" "detach from console"
st_has C "$log" "now $fid no window here"
st_ok "C fleet-cleanup-idle.sh --now started its watcher with no console"

printf 'PASS %s\n' "${0##*/}"
