#!/bin/bash
# fleet-human-menu.sh <action> <target> — the actions of a node's read-only
# right-click menu (conf/tmux-node-human.conf, issue #1840). Run by tmux
# (run-shell -b), so $TMUX names the right server and bare tmux reaches it.
#
#   copy  <pane-id>    this screen of the pane → the tmux buffer + the person's
#                      clipboard (load-buffer -w: OSC 52 through their terminal)
#   send  <window-id>  the text the prompt left in the window's @fleet_human_msg →
#                      that session, over fleet-peer-send.sh (a real delivery, never
#                      typed into the pane)
#   issue <window-id>  the window's bound issue, opened on the person's own computer
#                      (fleet-open.sh)
#   sweep              (run once at conf load) unbind every root / prefix key whose
#                      command deletes, respawns or renames the session — whatever
#                      this tmux version ships, whatever a personal conf bound
#
# Nothing here closes, restarts or renames anything. Every outcome is one
# display-message line; exit 0 unless the arguments are wrong.
set -uo pipefail
BIN=${0%/*}; case "$BIN/" in */./*|*/../*|*//*) BIN= ;; /*) [ -d "$BIN" ] || BIN= ;; *) BIN= ;; esac
[ -n "$BIN" ] || BIN="$(cd "$(dirname "$0")" && pwd)"
act="${1:-}"; t="${2:-}"
say() { python3 "$BIN/fleet_notice.py" notify info "$1" --secs 4 --source human-menu </dev/null >/dev/null 2>&1; return 0; }
if [ "$act" = sweep ]; then
  # Every tmux call here is BOUNDED, and the first one that does not answer ends
  # the sweep (ghost windows, a managed Mac 2026-12-23). The conf runs this as a
  # FOREGROUND run-shell — the unbinds must land before the rest of the conf — so
  # tmux's global queue waits on it. If the client that started the server is gone
  # before the conf finished loading, the first tmux client this script opens is
  # the server's «first client»: tmux loads the config AGAIN for it (start_cfg) and
  # parks its command until the config is done — which waits on this job, which
  # waits on that command. Unbounded, that froze the global queue for good: no hook
  # ran again, and on tmux 3.7 every closed window stayed alive unlinked (each
  # queued notification holds a window reference), its agent tree with it. Given
  # up, the queue moves on; the config's second load runs its own sweep with the
  # config finished, so the keys still go.
  # shellcheck source=/dev/null
  . "$BIN/fleet-lib.sh"
  secs="${FLEET_HUMAN_SWEEP_SECS:-5}"
  for tbl in root prefix; do
    keys=$(fleet_timebox "$secs" tmux list-keys -T "$tbl" 2>/dev/null) || {
      [ $? = 124 ] && exit 0; continue; }
    printf '%s\n' "$keys" \
      | grep -E 'kill-(pane|window|session|server)|respawn-(pane|window)|rename-session' \
      | awk '{ print $4 }' | while IFS= read -r k; do
          # list-keys escapes a special key (\$, \#); a bare `;` on tmux's own
          # command line is a separator, so that one keeps its backslash.
          case "$k" in '\;') ;; *) k=${k#\\} ;; esac
          fleet_timebox "$secs" tmux unbind-key -T "$tbl" -- "$k" 2>/dev/null
          [ $? = 124 ] && exit 3
        done
    [ "${PIPESTATUS[3]:-0}" = 3 ] && exit 0
  done
  exit 0
fi
[ -n "$t" ] || { echo "usage: fleet-human-menu.sh copy <pane> | send <window> | issue <window>" >&2; exit 2; }
case "$act" in
  copy)
    if tmux capture-pane -p -J -t "$t" 2>/dev/null | tmux load-buffer -w - 2>/dev/null; then say "已复制这一屏"
    else say "复制失败：读不到这个窗格"; fi ;;
  send)
    msg=$(tmux show-options -wqv -t "$t" @fleet_human_msg 2>/dev/null)
    tmux set-option -wu -t "$t" @fleet_human_msg 2>/dev/null
    [ -n "$msg" ] || { say "没有发：消息是空的"; exit 0; }
    if out=$(bash "$BIN/fleet-peer-send.sh" "$t" "$msg" 2>&1); then say "已发给 $(tmux display-message -p -t "$t" '#{window_name}' 2>/dev/null)"
    else say "没发出去：$(printf '%s' "$out" | tail -n 1)"; fi ;;
  issue)
    # shellcheck source=/dev/null
    . "$BIN/fleet-lib.sh"
    iss=$(tmux display-message -p -t "$t" '#{@issue}' 2>/dev/null)
    case "$iss" in ''|*[!0-9]*) say "这个会话没有绑定单子"; exit 0 ;; esac
    sess=$(tmux display-message -p -t "$t" "$FLEET_SESSION_FMT" 2>/dev/null)
    repo=$(fleet_window_repo "$sess" "$t" 2>/dev/null)
    if [ -z "$repo" ]; then fleet_load_conf "$sess" 2>/dev/null; repo="${FLEET_REPO:-}"; fi
    [ -n "$repo" ] || { say "#${iss}：认不出它属于哪个仓库"; exit 0; }
    url=$(fleet_ticket_url "$repo" "$iss" "$sess") || { say "#${iss}：入口地址没配好，打不开它的单子页"; exit 0; }
    # the result word (issue #3538): only `opened` is a receipt
    if [ "$(bash "$BIN/fleet-open.sh" "$url" 2>/dev/null | tail -n 1)" = opened ]; then say "已在你的电脑上打开 #$iss"
    else say "#${iss}：$url"; fi ;;
  *) echo "fleet-human-menu.sh: unknown action $act" >&2; exit 2 ;;
esac
exit 0
