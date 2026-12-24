#!/bin/bash
# tmux-ghost-window-selftest.sh — a closed window must not stay alive with its
# process tree (a managed Mac, 2026-12-23: 78 closed windows still open, 35 live agents,
# 21.7 GB on a 16 GB Mac).
#
# How it happened, and the two legs that hold each half:
#   • QUEUE   conf/tmux-node-human.conf runs bin/fleet-human-menu.sh's sweep as a
#             FOREGROUND run-shell, and the sweep calls tmux back. When the client
#             that started the server has gone before the conf finished loading,
#             the sweep's own tmux client is the server's «first client»: tmux
#             loads the config again for it and parks its command until the
#             config is done — which waits on the sweep. Unbounded, tmux's GLOBAL
#             queue never moved again (no hook ran for a week). Here: a server
#             started by a client that leaves while an earlier conf line still
#             runs, then the real tmux-node-human.conf. The sweep must give up
#             (FLEET_HUMAN_SWEEP_SECS) so the conf finishes — @fleet_human is set
#             and prefix x is unbound by the config's second load.
#   • GHOST   on a server whose global queue is stuck, tmux 3.7 keeps a killed
#             window alive UNLINKED (each queued notification holds a reference):
#             its pane still resolves with no session, its tree lives on as the
#             server's children. fleet-window-reap.sh's sweep (FLEET_GHOST_SOCKETS
#             = this private server) must hang the tree up — a child that ignores
#             SIGHUP too — and leave the linked pane beside it alone. A tmux that
#             frees the window anyway (3.8) has no ghost to make: the leg says SKIP.
#
# Private -S sockets only, never a fleet's server; FLEET_CONF_DIR is a temp dir.
# Drives bin/fleet-human-menu.sh, conf/tmux-node-human.conf, bin/fleet-window-reap.sh
# and fleet_reap_ghost_panes (bin/fleet-lib.sh). Exit 0 = pass.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_need tmux python3

WORK="$(mktemp -d "${TMPDIR:-/tmp}/ghostwin.XXXXXX")" || exit 2
WORK="$(cd "$WORK" && pwd -P)"
S1="$(mktemp -u /tmp/ghq-sock.XXXXXX)"; S2="$(mktemp -u /tmp/ghg-sock.XXXXXX)"
PIDS=''
cleanup() {
  # shellcheck disable=SC2086
  [ -n "$PIDS" ] && kill $PIDS 2>/dev/null
  # ISOLATED sockets only (issue #159's rail): never a fleet's server.
  tmux -S "$S1" kill-server 2>/dev/null; tmux -S "$S2" kill-server 2>/dev/null
  rm -f "$S1" "$S2"; rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
export FLEET_CONF_DIR="$WORK/conf"; mkdir -p "$FLEET_CONF_DIR"
pass=0

# ── QUEUE ────────────────────────────────────────────────────────────────────
CONF="$WORK/server.conf"
{ printf 'set -g exit-empty off\n'
  printf 'run-shell "sleep 2"\n'
  printf 'source-file %s\n' "$BIN/../conf/tmux-node-human.conf"; } > "$CONF"
# The starting client leaves at 1 s, while the conf's first run-shell still runs:
# the sweep that follows opens the server's first client again.
FLEET_HUMAN_SWEEP_SECS=2 python3 - "$S1" "$CONF" <<'PY'
import subprocess, sys, time
p = subprocess.Popen(["tmux", "-S", sys.argv[1], "-f", sys.argv[2], "-C",
                      "attach-session", "-t", "=none"],
                     stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
time.sleep(1); p.kill(); p.wait()
PY
# No tmux client of ours before the sweep has opened its own: one that came first
# would be the «first client» itself, and the race this leg needs would be gone.
sleep 3
i=0; got=''
while [ "$i" -lt 20 ]; do
  got=$(tmux -S "$S1" show-options -gqv @fleet_human 2>/dev/null)
  [ "$got" = v1 ] && break
  sleep 1; i=$((i + 1))
done
[ "$got" = v1 ] || st_fail "QUEUE: the conf never finished loading — the sweep holds tmux's global queue" \
  "$(tmux -S "$S1" show-messages -J 2>&1 | head -3)"
i=0
bound_x() { [ -n "$(tmux -S "$S1" list-keys -T prefix x 2>/dev/null)" ]; }
while [ "$i" -lt 10 ] && bound_x; do sleep 1; i=$((i + 1)); done
bound_x && st_fail "QUEUE: prefix x (kill-pane) is still bound after the conf finished"
st_pass "QUEUE: a server whose starting client left mid-conf finishes the conf; the sweep gives up instead of holding the queue"
tmux -S "$S1" kill-server 2>/dev/null

# ── GHOST ────────────────────────────────────────────────────────────────────
T() { tmux -S "$S2" -f /dev/null "$@"; }
T new-session -d -s base -n keep 'sleep 300' || st_fail "GHOST: could not start a private server"
# A stuck global queue, the way a hook's foreground run-shell holds it.
T set-hook -g session-renamed 'run-shell "sleep 120"'
T rename-session -t base base2
sleep 0.5
T new-window -d -t base2: -n gone "sh -c 'sleep 300 & (trap \"\" HUP; exec sleep 301) & wait'"
sleep 0.5
GP=$(T display-message -p -t '=base2:gone' '#{pane_id}')
ROOT=$(T display-message -p -t '=base2:gone' '#{pane_pid}')
KIDS=$(pgrep -P "$ROOT" 2>/dev/null | tr '\n' ' ')
KEEP=$(T display-message -p -t '=base2:keep' '#{pane_pid}')
PIDS="$ROOT $KIDS"
T kill-window -t "$GP"
sleep 0.5
if [ "$(T display-message -p -t "$GP" '#{pane_id}|#{session_name}')" != "$GP|" ]; then
  printf 'SKIP GHOST: %s frees a killed window even with its global queue stuck\n' "$(tmux -V)"
else
  dry=$(FLEET_GHOST_SOCKETS="$S2" bash "$BIN/fleet-window-reap.sh" --dry)
  st_has "GHOST dry" "$dry" "would reap ghost $GP "
  kill -0 "$ROOT" 2>/dev/null || st_fail "GHOST: --dry killed the ghost's tree"
  out=$(FLEET_GHOST_SOCKETS="$S2" bash "$BIN/fleet-window-reap.sh" --once)
  st_has "GHOST once" "$out" "reaped ghost $GP "
  for p in $ROOT $KIDS; do
    kill -0 "$p" 2>/dev/null && st_fail "GHOST: pid $p of the ghost's tree is still alive" "$out"
  done
  sleep 0.5
  [ -z "$(T display-message -p -t "$GP" '#{pane_id}')" ] || st_fail "GHOST: the ghost pane still resolves after its tree went"
  kill -0 "$KEEP" 2>/dev/null || st_fail "GHOST: the linked pane's process was killed"
  [ "$(FLEET_GHOST_SOCKETS="$S2" bash "$BIN/fleet-window-reap.sh" --dry)" = '' ] || st_fail "GHOST: a second sweep still finds something"
  # No ghost socket named in a narrowed (selftest) sweep: no server is looked at.
  [ "$(FLEET_WINDOW_REAP_ROOT="$WORK" bash -c ". '$BIN/fleet-lib.sh'; _fleet_ghost_servers")" = '' ] \
    || st_fail "GHOST: a FLEET_WINDOW_REAP_ROOT sweep would look at the login's fleet servers"
  st_pass "GHOST: a killed window kept alive unlinked is hung up (HUP-proof child too); the linked pane stays"
fi
T kill-server 2>/dev/null
printf 'tmux-ghost-window-selftest: %s passed\n' "$pass"
