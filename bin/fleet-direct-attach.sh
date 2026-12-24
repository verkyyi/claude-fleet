#!/usr/bin/env bash
# fleet-direct-attach.sh <id> [--print] — go into a direct session of THIS login:
# one it runs at its own shell, outside any fleet window (bin/fleet_direct_sessions.py
# lists them; `fleet ls` shows them under 「直连会话」). `fleet open <key>` ends here,
# on the machine that holds the session — on this terminal when that is here, over
# the machine's link when it is another (bin/fleet-peerlink.py exec --tty).
#
# What is done depends on what the session is, read NOW (never a kept list):
#
#   a background session that is up     cd <its directory>; `claude attach <id>`
#   a background session that has ended cd <its directory>; `claude --resume <session id>`
#                                       (Claude Code's own rule: attach opens one
#                                       that is up, --resume continues one that
#                                       stopped). Its directory gone ⇒ refused: a
#                                       conversation resumed elsewhere is another one.
#   live in someone's terminal          one line saying where (pid · tty · directory),
#                                       rc 4. It is NOT taken over: two terminals on
#                                       one conversation write over each other, and
#                                       the person sitting in it was not asked.
#   no such session                     rc 3
#   switched off for this login         rc 6 — one line saying so and how to turn it
#                                       on. FLEET_DIRECT_SESSIONS is off unless the
#                                       login set it to 1: off, this machine reads
#                                       and reports none, and a key another machine
#                                       still shows (the hub's last word) opens nothing.
#
# `claude` is run THROUGH bin/fleet-pool-run.sh — the road a `claude` typed at this
# shell takes — so the session keeps the fleet's shared subscription (and the
# person's opt-outs, ~/.fleet-pool-off / FLEET_SHELL_POOL=0, hold as they do there).
#
# --print: the command, one shell-quoted line, and nothing run.
# rc: the agent's own · 2 usage · 3 no such session · 4 open elsewhere · 5 its
# directory is gone · 6 switched off here.
# Seam (tests): FLEET_DIRECT_RUNNER — a program run in fleet-pool-run.sh's place.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
id="${1:-}"
show=0
case "${2:-}" in '') ;; --print) show=1 ;; *) id='' ;; esac
case "$id" in ''|-*|*[!A-Za-z0-9_.-]*) echo "usage: fleet-direct-attach.sh <id> [--print]" >&2; exit 2 ;; esac
[ "$#" -le 2 ] || { echo "usage: fleet-direct-attach.sh <id> [--print]" >&2; exit 2; }

say() { printf 'fleet · %s\n' "$1" >&2; }

# A bare PATH (the link's ssh runs no login shell): every tool dir it lacks,
# appended — fleet-lib.sh's fleet_path_fill, inline, as fleet-session-wrap.sh does.
for d in ${FLEET_TOOL_DIRS:-$HOME/.local/bin /opt/homebrew/bin /usr/local/bin}; do
  [ -d "$d" ] || continue
  case ":$PATH:" in *":$d:"*) ;; *) PATH="${PATH:+$PATH:}$d" ;; esac
done
export PATH

plan=$(python3 "$BIN/fleet_direct_sessions.py" plan "$id" 2>/dev/null); rc=$?
if [ "$rc" = 6 ]; then
  say "这台机器上这个登录没开直连会话（FLEET_DIRECT_SESSIONS 默认关）— 进不去「${id}」。要开：在这台机器上 bash ${BIN}/fleet-conf.sh set-line FLEET_DIRECT_SESSIONS FLEET_DIRECT_SESSIONS=1"
  exit 6
fi
if [ "$rc" != 0 ] || [ -z "$plan" ]; then
  say "这台机器上没有直连会话「${id}」（fleet ls 列出全部；已结束很久的后台会话 Claude Code 自己会清掉）"
  exit 3
fi
IFS=$'\t' read -r how dir word extra <<< "$plan"
[ "$dir" != - ] || dir=''
[ "$word" != - ] || word=''
[ "${extra:-}" != - ] || extra=''

case "$how" in
  elsewhere)
    say "「${id}」开在别人的终端里（pid ${word:-?}${extra:+ · ${extra}}${dir:+ · ${dir}}）— 不接管：到那个终端里用它，或在那里退出后再开"
    exit 4 ;;
  attach|resume)
    [ -n "$word" ] || { say "读不懂「${id}」的状态"; exit 3; }
    cmd=(claude attach "$word")
    [ "$how" = attach ] || cmd=(claude --resume "$word") ;;
  *) say "读不懂「${id}」的状态"; exit 3 ;;
esac

if [ -n "$dir" ] && [ ! -d "$dir" ]; then
  if [ "$how" = resume ]; then
    say "「${id}」的目录不在了（${dir}）— 不在别处续接"
    exit 5
  fi
  dir=''   # a session that is up is attached to wherever it runs
fi

runner="${FLEET_DIRECT_RUNNER:-$BIN/fleet-pool-run.sh}"
if [ "$show" = 1 ]; then
  line=''
  [ -z "$dir" ] || line="cd $(printf '%q' "$dir") && "
  line="${line}bash $(printf '%q' "$runner")"
  for w in "${cmd[@]}"; do line="$line $(printf '%q' "$w")"; done
  printf '%s\n' "$line"
  exit 0
fi
[ -z "$dir" ] || cd "$dir" || { say "进不去「${id}」的目录（${dir}）"; exit 5; }
exec bash "$runner" "${cmd[@]}"
