#!/bin/bash
# tmux-hook-burst-selftest.sh — a view session's making / going forks no hook job,
# and a fleet tmux server starts with a real open-file limit.
#
# The "'bash ~/.claude/fleet/bin/fleet-window-reap.sh --hook …' returned 1" /
# "'… fleet-window-carry.sh '@683' …' returned 1" popups: a fleet server started
# with macOS's 256-fd limit, ~300 windows, and conf/tmux-attention.conf's
# window-linked[74] / window-unlinked[72] hooks each starting a `run-shell -b` job
# per window when a view session (`<fleet>@view-<id>`) linked or unlinked them all.
# Past the limit tmux's forked child `_exit(1)`s before the command runs (`|| :`
# never reached) and tmux paints "returned 1" over the pane in view-mode.
#
# Legs (a PRIVATE -S socket only; the hook scripts are stubs that log and sleep):
#   CONF    the conf's reap / carry hooks test the session name for a view first.
#   BURST   a server at `ulimit -n 64`, 41 windows, every pane a live wrapper's
#           (@wrap_win = its own window): making and dropping a view session forks
#           NO hook job and leaves no pane in a mode. (The pre-fix hook lines, run
#           the same way, are printed as a note — on a Mac they put a pane into
#           view-mode with the same "'…' returned 1".)
#   GROUP   with a view session beside it, a window opened and closed in the fleet
#           session: tmux re-links EVERY window of the group (window-linked per
#           window, the hook's context the session's current window) — no carry.
#   CLOSE   a real window closed with a view session beside it: the reap hook runs
#           once, for the fleet session (not once more for the view).
#   BREAK   break-pane of a pane whose @wrap_win is its old window: the carry hook
#           still runs for the new window.
#   NOFILE  fleet_nofile_raise lifts a 256 soft limit (never past the hard one), a
#           server started under it reports the raised limit to its own child, and
#           fleet-launchd-tmux.py's job carries FLEET_TMUX_NOFILE.
#   DOCTOR  the doctor's tmuxnofile row WARNs on a server started at 256, PASSes
#           on one at the raised limit.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
ROOT="$(cd "$BIN/.." && pwd)"
CONF="$ROOT/conf/tmux-attention.conf"
# Never the live shim (a worker pane puts bin/tmux-shim first on PATH).
PATH=$(printf '%s' "$PATH" | tr ':' '\n' | grep -v '/tmux-shim$' | paste -sd: -)
export PATH
st_real_tmux
st_need python3
T="$REAL_TMUX"
unset TMUX TMUX_PANE

st_sandbox "${TMPDIR:-/tmp}/hookburst.XXXXXX" physical
SOCKS=''
cleanup() {
  local s
  for s in $SOCKS; do "$T" -S "$s" kill-server 2>/dev/null; rm -f "$s"; done
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
newsock() { S=$(mktemp -u /tmp/hookburst-sock.XXXXXX); SOCKS="$SOCKS $S"; }

mkdir -p "$WORK/bin"
for f in fleet-window-reap.sh fleet-window-carry.sh; do
  printf '#!/bin/sh\necho "%s $*" >> "%s/log"\nsleep 2\n' "$f" "$WORK" > "$WORK/bin/$f"
  chmod +x "$WORK/bin/$f"
done
PAT='^set-hook -g (window-unlinked\[72\]|window-linked\[74\]|pane-exited\[72\]|after-kill-pane\[72\]) '
grep -E "$PAT" "$CONF" | sed "s#~/.claude/fleet/bin/#$WORK/bin/#" > "$WORK/new.conf"
# The hook lines before the fix — the note's control.
cat > "$WORK/old.conf" <<EOF
set-hook -g window-unlinked[72] { run-shell -b "bash $WORK/bin/fleet-window-reap.sh --hook '#{hook_session_name}' >/dev/null 2>&1 || :" }
set-hook -g window-linked[74] { if -F '#{&&:#{@wrap_win},#{!=:#{@wrap_win},#{hook_window}}}' { run-shell -b "bash $WORK/bin/fleet-window-carry.sh '#{hook_window}' >/dev/null 2>&1 || :" } }
EOF

# ── CONF ─────────────────────────────────────────────────────────────────────────
st_eq "CONF: the conf carries four hook lines" 4 "$(grep -c . "$WORK/new.conf")"
for h in 'window-unlinked\[72\]' 'window-linked\[74\]'; do
  grep -E "^set-hook -g $h " "$CONF" | grep -qF '#{m:*@view-*,#{hook_session_name}}' \
    || st_fail "CONF: $h does not skip a view session in its format (a fork per window again)"
done
st_ok "CONF: window-unlinked[72] / window-linked[74] skip a view session without a fork"

# start <conf> <nofile> — a server on a fresh private socket, 41 windows
start() {
  newsock
  ( ulimit -n "$2" 2>/dev/null || ulimit -Sn "$2"
    exec "$T" -S "$S" -f "$1" new-session -d -s base -x 120 -y 30 'exec sleep 600' ) \
    || st_fail "cannot start an isolated tmux at ulimit -n $2"
  local i
  for i in $(seq 40); do "$T" -S "$S" new-window -d -t base: 'exec sleep 600' || st_fail "new-window $i"; done
}
# stamp — every pane a live wrapper's: @wrap_win = its own window (what
# fleet-session-wrap.sh stamps)
stamp() {
  local p w
  "$T" -S "$S" list-panes -s -t base -F '#{pane_id} #{window_id}' | while read -r p w; do
    "$T" -S "$S" set -p -t "$p" @wrap_win "$w"
  done
}
modes() { "$T" -S "$S" list-panes -a -F '#{pane_in_mode}#{pane_mode}' | grep -v '^0' | sort | uniq -c | tr -s ' \n' ' '; }
burst() {   # one view session made and dropped; prints "<jobs>|<modes>"
  local p
  stamp
  sleep 0.5; : > "$WORK/log"
  "$T" -S "$S" new-session -d -t base -s 'base@view-x'
  sleep 1
  "$T" -S "$S" kill-session -t 'base@view-x'
  sleep 1
  printf '%s|%s' "$(grep -c . "$WORK/log")" "$(modes)"
}

# ── BURST ────────────────────────────────────────────────────────────────────────
start "$WORK/old.conf" 64
ctl=$(burst); "$T" -S "$S" kill-server 2>/dev/null
printf 'note BURST control (pre-fix hooks, ulimit 64): jobs=%s modes=[%s]\n' "${ctl%%|*}" "${ctl#*|}"
start "$WORK/new.conf" 64
got=$(burst)
st_eq "BURST: a view session's making/going forks no hook job" 0 "${got%%|*}"
st_eq "BURST: no pane is left in a mode (no 'returned 1' page)" "" "${got#*|}"
st_ok "BURST: 41 windows at ulimit 64, view made and dropped — 0 jobs, no view-mode"

# ── GROUP ────────────────────────────────────────────────────────────────────────
"$T" -S "$S" new-session -d -t base -s 'base@view-y'
sleep 0.5; : > "$WORK/log"
w=$("$T" -S "$S" new-window -d -P -F '#{window_id}' -t base: 'exec sleep 600')
"$T" -S "$S" set -p -t "$w" @wrap_win "$w"
sleep 0.5
st_eq "GROUP: a window opened beside a view session forks no carry" 0 "$(grep -c carry "$WORK/log")"
st_eq "GROUP: no pane is left in a mode" "" "$(modes)"
st_ok "GROUP: the group's re-link of every window forks no carry"

# ── CLOSE ────────────────────────────────────────────────────────────────────────
sleep 0.5; : > "$WORK/log"
"$T" -S "$S" kill-window -t "$w"
sleep 0.7
st_eq "CLOSE: a real close runs the reap hook once, for the fleet session" \
  "fleet-window-reap.sh --hook base" "$(grep 'fleet-window-reap' "$WORK/log")"
st_eq "CLOSE: …and the group's re-link on the close forks no carry" 0 "$(grep -c carry "$WORK/log")"
st_ok "CLOSE: reap still runs on a real close (once, not per view)"

# ── BREAK ────────────────────────────────────────────────────────────────────────
w=$("$T" -S "$S" new-window -d -P -F '#{window_id}' -t base: 'exec sleep 600')
p=$("$T" -S "$S" split-window -d -P -F '#{pane_id}' -t "$w" 'exec sleep 600')
"$T" -S "$S" set -p -t "$p" @wrap_win "$w"
sleep 0.5; : > "$WORK/log"
"$T" -S "$S" break-pane -d -s "$p"
nw=$("$T" -S "$S" display -p -t "$p" '#{window_id}')
sleep 0.7
st_eq "BREAK: break-pane still runs the carry for the new window" \
  "fleet-window-carry.sh $nw" "$(grep 'fleet-window-carry' "$WORK/log")"
st_ok "BREAK: carry still follows a broken-out wrapper pane"
"$T" -S "$S" kill-server 2>/dev/null

# ── NOFILE ───────────────────────────────────────────────────────────────────────
hard=$(ulimit -Hn)
want=65536
case "$hard" in unlimited) ;; *) [ "$hard" -lt "$want" ] && want=$hard ;; esac
got=$(bash -c '. "$1" >/dev/null 2>&1; ulimit -Sn 256; fleet_nofile_raise; ulimit -Sn' _ "$BIN/fleet-lib.sh")
# macOS may refuse past kern.maxfilesperproc (then that is the limit) or take it
mx=$(sysctl -n kern.maxfilesperproc 2>/dev/null || true)
case "$mx" in ''|*[!0-9]*) [ "$got" = "$want" ] || st_fail "NOFILE: fleet_nofile_raise gave [$got], want [$want]" ;;
  *) { [ "$got" = "$want" ] || [ "$got" = "$mx" ]; } || st_fail "NOFILE: fleet_nofile_raise gave [$got], want [$want] (or kern.maxfilesperproc $mx)" ;; esac
want=$got
low=$(bash -c '. "$1" >/dev/null 2>&1; ulimit -Sn 300; ulimit -Hn 300; fleet_nofile_raise; ulimit -Sn' _ "$BIN/fleet-lib.sh")
st_eq "NOFILE: never past the hard limit" 300 "$low"
newsock
bash -c '. "$1" >/dev/null 2>&1; ulimit -Sn 256; fleet_nofile_raise; exec "$2" -S "$3" -f /dev/null new-session -d -s n "exec sleep 600"' \
  _ "$BIN/fleet-lib.sh" "$T" "$S" || st_fail "NOFILE: cannot start the raised server"
srvlim() {   # the limit of the server on socket $1 — the doctor's own two reads
  local pid n=''
  pid=$("$T" -S "$1" display-message -p '#{pid}' 2>/dev/null)
  [ -n "$pid" ] && [ -r "/proc/$pid/limits" ] && n=$(sed -n 's/^Max open files  *\([0-9a-z]*\).*/\1/p' "/proc/$pid/limits")
  [ -n "$n" ] || n=$("$T" -S "$1" run-shell 'ulimit -Sn' 2>/dev/null | tail -1)
  printf '%s' "$n"
}
st_eq "NOFILE: the server's own child sees the raised limit" "$want" "$(srvlim "$S")"
RAISED=$S
grep -q 'fleet_nofile_raise' <(sed -n '/^fleet_server_new_session()/,/^}/p' "$BIN/fleet-lib.sh") \
  || st_fail "NOFILE: fleet_server_new_session no longer raises the limit before starting a server"
lim=$(python3 -c 'import importlib.util as u,sys
s=u.spec_from_file_location("g",sys.argv[1]); m=u.module_from_spec(s); s.loader.exec_module(m)
p=m.job("l","/t","s","/c","/l"); print(p["SoftResourceLimits"]["NumberOfFiles"], p["HardResourceLimits"]["NumberOfFiles"])' "$BIN/fleet-launchd-tmux.py")
st_eq "NOFILE: the launchd job carries the limit" "65536 65536" "$lim"
grep -q 'preexec_fn=raise_nofile' "$BIN/fleet-render-watch.py" \
  || st_fail "NOFILE: the render watch's control client (attach-session may start a server) lost raise_nofile"
st_ok "NOFILE: new servers start at $want (shell road, launchd job, render watch)"

# ── DOCTOR ───────────────────────────────────────────────────────────────────────
newsock
( ulimit -Sn 256; exec "$T" -S "$S" -f /dev/null new-session -d -s l 'exec sleep 600' ) || st_fail "DOCTOR: cannot start the 256 server"
LOWS=$S
mkdir -p "$WORK/dbin" "$WORK/conf"
printf 'fleet_sockets() { echo low; echo raised; }\n' > "$WORK/dbin/fleet-lib.sh"
{ printf '#!/bin/sh\ncase "$2" in low) s=%s ;; raised) s=%s ;; *) exit 1 ;; esac\nshift 2\nexec %s -S "$s" "$@"\n' \
    "$(printf %q "$LOWS")" "$(printf %q "$RAISED")" "$(printf %q "$T")"; } > "$WORK/dbin/tmux"
chmod +x "$WORK/dbin/tmux"
block=$(sed -n '/^# --- tmuxnofile:/,/^# --- launchd-domain:/p' "$BIN/fleet-doctor.sh" | sed '$d')
[ -n "$block" ] || st_fail "DOCTOR: fleet-doctor.sh has no tmuxnofile row"
out=$(PATH="$WORK/dbin:$PATH" bash -c 'conf_dir=$1; warn() { printf "WARN %s %s\n" "$1" "$2"; }; pass() { printf "PASS %s %s\n" "$1" "$2"; }
'"$block" "$WORK/dbin/fleet-doctor.sh" "$WORK/conf")
st_has "DOCTOR: a 256 server WARNs" "$out" "WARN tmuxnofile"
st_has "DOCTOR: the warning names the socket and its limit" "$out" "low 256"
st_hasnt "DOCTOR: the raised server is not named low" "$out" "raised $want;"
printf 'fleet_sockets() { echo raised; }\n' > "$WORK/dbin/fleet-lib.sh"
out=$(PATH="$WORK/dbin:$PATH" bash -c 'conf_dir=$1; warn() { printf "WARN %s %s\n" "$1" "$2"; }; pass() { printf "PASS %s %s\n" "$1" "$2"; }
'"$block" "$WORK/dbin/fleet-doctor.sh" "$WORK/conf")
st_has "DOCTOR: a raised server PASSes" "$out" "PASS tmuxnofile"
st_ok "DOCTOR: tmuxnofile WARNs at 256, PASSes at $want"

printf 'PASS %s\n' "${0##*/}"
