#!/bin/bash
# topbar-one-read-selftest.sh — the 看台's top line asks its tmux server once, and
# draws the line it drew when it asked twice (FLEET_TOPBAR_ONE_READ=0).
#
# `fleet-topbar.py render --node` is a tmux status job: once per 5 s per attached
# client. A quiet render made two tmux clients — the window's record, then the
# @launchd_warning pair — and now makes one. What a render DOES: it prints one
# line; it reads tmux; with a message row on it may set the 看台's `status`. So
# for every case, old against new: stdout, stderr, the exit status, and every
# tmux command that is not one of the two reads (a logging wrapper in front of a
# REAL tmux on a private socket — it execs the real binary by its absolute path).
#
#   A. same  — the launchd pair in every state (unset, set, acknowledged, only the
#              acknowledgement, several lines, the cut line's own prefix) × a
#              window idle / asking / parked / named with a `|` / gone / none
#              given / an option holding a newline; no server at all
#   B. count — a quiet render is ONE tmux client (it was two); a window that is
#              gone, and a server that is gone, fall back and still answer
# No gh, no network. Exit 0 = pass.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_need python3
st_real_tmux
REAL_TMUX=$(command -v tmux)
st_sandbox "${TMPDIR:-/tmp}/tb1.XXXXXX" physical
S="tb1r$$"
trap '"$REAL_TMUX" -L "$S" kill-server 2>/dev/null; rm -rf "$WORK"' EXIT INT TERM
unset TMUX TMUX_PANE
mkdir -p "$WORK/bin" "$WORK/home" "$WORK/tmp" "$WORK/conf" "$WORK/g" "$WORK/reg"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "$TB_LOG"\nexec %s "$@"\n' "$REAL_TMUX" > "$WORK/bin/tmux"; chmod +x "$WORK/bin/tmux"
T() { "$REAL_TMUX" -L "$S" "$@"; }
T -f /dev/null new-session -d -s "$S" -n home 'sleep 600' || st_fail "could not start the isolated server"
T new-window -d -t "=$S:" -n 'plain' 'sleep 600'
T new-window -d -t "=$S:" -n 'asks' 'sleep 600'
T new-window -d -t "=$S:" -n 'a|b|c' 'sleep 600'
T new-window -d -t "=$S:" -n 'parked' 'sleep 600'
T new-window -d -t "=$S:" -n 'multi' 'sleep 600'
SOCK=$(T display-message -p '#{socket_path}')
wid() { T list-windows -t "=$S" -F '#{window_name} #{window_id}' | awk -v n="$1" '$1 == n { print $2 }'; }
W_PLAIN=$(wid plain); W_ASK=$(wid asks); W_BAR=$(wid 'a|b|c'); W_PARK=$(wid parked); W_MULTI=$(wid multi)
NOW=$(date +%s)
T set-option -w -t "$W_PLAIN" @fleet_id 11111111-1111-4111-8111-111111111111
T set-option -w -t "$W_PLAIN" @claude_state idle; T set-option -w -t "$W_PLAIN" @ctx_left 62
T set-option -w -t "$W_PLAIN" @ctx_ts "$NOW"; T set-option -w -t "$W_PLAIN" @model opus; T set-option -w -t "$W_PLAIN" @effort high
T set-option -w -t "$W_ASK" @claude_state needs; T set-option -w -t "$W_ASK" @claude_needs perm
T set-option -w -t "$W_ASK" @claude_needs_detail 'run rm -rf | really?'
T set-option -w -t "$W_ASK" @agent_status '{"msg":"may I | push?"}'
T set-option -w -t "$W_BAR" @claude_state working; T set-option -w -t "$W_BAR" @task T123
T set-option -w -t "$W_PARK" @parked "$NOW"; T set-option -w -t "$W_PARK" @park_held "$NOW"
T set-option -w -t "$W_MULTI" @claude_state idle
T set-option -w -t "$W_MULTI" @model 'two
lines'

# render <one-read 0|1> <kv…> → $WORK/{out,err,rc,log}
render() {
  local one=$1; shift
  : > "$WORK/log"
  env -i PATH="$WORK/bin:$PATH" HOME="$WORK/home" TMPDIR="$WORK/tmp" LC_ALL=C.UTF-8 LANG=C.UTF-8 FLEET_CONF_DIR="$WORK/conf" \
    FLEET_SKIP_GLOBAL_CONF=1 TB_LOG="$WORK/log" FLEET_TOPBAR_ONE_READ="$one" FLEET_UI_LANG=en NO_COLOR=1 \
    python3 "$BIN/fleet-topbar.py" render --node s="$S" reg="$WORK/reg" g="$WORK/g" cw=140 "$@" > "$WORK/out" 2> "$WORK/err" < /dev/null
  echo $? > "$WORK/rc"
}
# the tmux commands of a render that are not the two reads
other() { grep -v -e 'display-message -p' -e 'show-options -gqv @launchd_warning' "$WORK/log" || true; }
n_a=0
same() {   # <label> <kv…>
  local label=$1; shift
  render 0 "$@"; o="$(cat "$WORK/rc")|$(cat "$WORK/out")|$(cat "$WORK/err")|$(other)"; o_calls=$(wc -l < "$WORK/log" | tr -d ' ')
  render 1 "$@"; n="$(cat "$WORK/rc")|$(cat "$WORK/out")|$(cat "$WORK/err")|$(other)"; n_calls=$(wc -l < "$WORK/log" | tr -d ' ')
  st_eq "A: $label" "$o" "$n"
  n_a=$((n_a + 1))
}
pair() {   # <warning|-> <ack|->
  T set-option -gu @launchd_warning; T set-option -gu @launchd_warning_ack
  [ "$1" = - ] || T set-option -g @launchd_warning "$1"
  [ "$2" = - ] || T set-option -g @launchd_warning_ack "$2"
}
render 1 sock="$SOCK" w="$W_PLAIN" >/dev/null 2>&1   # the words file, once, before anything is compared
for p in '-|-' 'launchd: Background|-' 'launchd: Background|launchd: Background' 'launchd: System|launchd: Background' \
         '-|launchd: Background' 'launchd: LoginWindow|-' 'something else|-' 'two
lines|-' 'launchd: StandardIO|two
lines' 'fleet-topbar-cut-0000|fleet-topbar-cut-' ' |-' '|x'; do
  pair "${p%%|*}" "${p#*|}"
  for w in "$W_PLAIN" "$W_ASK" "$W_BAR" "$W_PARK" "$W_MULTI" '@99999' ''; do
    same "pair [${p%%|*}] [${p#*|}], window [$w]" sock="$SOCK" w="$w"
  done
  same "pair [${p%%|*}], an inline message row asked for" sock="$SOCK" w="$W_PLAIN" ib=inline st=on vs='$0'
  same "pair [${p%%|*}], a second row to fold" sock="$SOCK" w="$W_PLAIN" ib=1 st=2 vs='$0'
done
pair 'launchd: System' -
same "no server on the socket" sock="$WORK/no-such-socket" w="$W_PLAIN"
same "no socket given" w="$W_PLAIN"
st_ok "A: same — $n_a renders: the line, stderr, the status and every other tmux command are FLEET_TOPBAR_ONE_READ=0's"

# ---- B: how many clients ----------------------------------------------------------------------
pair 'launchd: System' -
same "B: a quiet render" sock="$SOCK" w="$W_PLAIN"
st_eq "B: a quiet render asked tmux twice before" 2 "$o_calls"
st_eq "B: a quiet render is ONE tmux client" 1 "$n_calls"
grep -q 'launchd:SYS' "$WORK/out" || st_fail "B: the one read lost the launchd word: $(cat "$WORK/out")"
same "B: a window asking" sock="$SOCK" w="$W_ASK"
st_eq "B: a window that asks: its two own reads, and one for the rest (it was two)" "$((o_calls - 1))" "$n_calls"
same "B: a window that is gone" sock="$SOCK" w='@99999'
st_eq "B: a window that is gone: the pair still came with the one read" 1 "$n_calls"
grep -q 'launchd:SYS' "$WORK/out" || st_fail "B: a gone window lost the launchd word: $(cat "$WORK/out")"
same "B: no server" sock="$WORK/no-such-socket" w="$W_PLAIN"
st_eq "B: no server: the one read, then each reader for itself as before" 3 "$n_calls"
printf 'PASS %s: one tmux client a render, the same line\n' "${0##*/}"
