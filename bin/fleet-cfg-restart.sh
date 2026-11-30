#!/bin/bash
# fleet-cfg-restart.sh — reopen the sessions running an OLD configuration once they
# are idle (issue #1783, EPIC #1776 C7).
#
# A session's configuration is fixed at launch and fingerprinted on its window as
# @agent_cfg (#1782); $FLEET_CONF_DIR/global/agent-cfg.expected holds the one a
# fresh session would get now (rewritten by every install-apply and team apply).
# They differ after a stable move or a team-config change, and the dozen sessions
# still open quietly keep running the old one — so "did it reopen?" became the
# first thing to rule out whenever something misbehaved. The sidebar marks such a
# row 配置旧 (tmux-dashboard-rows.sh); this tick reopens it. A session on the
# same configuration but an OLDER fleet version (@agent_ver, issue #1895) is
# marked 待换新 instead, and reopened exactly alike.
#
# Each tick (fleet-reconcile-tick.sh, after the reeval), per fleet: the windows whose
# @agent_cfg differs from the expected one are judged by fleet_cfg_restart_why —
# a Claude or Codex session (issue #1896), `done` for FLEET_CFG_RESTART_IDLE
# seconds (600), no /loop
# round held, no Bash-tool job running; a working / looping / needs
# session is never touched — and at most FLEET_CFG_RESTART_MAX (1) of them is
# handed to `fleet-migrate.sh --cfg-stale` (fleet_bg, detached: a reopen is a cold
# boot). That is the same close + `claude --resume <same session>` road a quota
# move takes — `codex resume <same thread>` in the same CODEX_HOME for a Codex
# session — so the conversation goes on in the new window, its first prompt the
# one line 「fleet 已从 <old> 更新到 <new>」 (a worker whose PR is still open is told
# to carry its ship on instead, issue #2189); migrate asks the judge AGAIN right
# before its /exit (a Codex thread is also asked natively, over its app-server),
# and records a `reason=cfg-stale` (配置旧) or `reason=ver-stale` (待换新) row in
# /fleet-history. @cfg_restart_ts holds a window off for the idle span after a try,
# so a reopen that did not happen is retried, never hammered.
#
# ONE reopen per session per FLEET_CFG_RESTART_DAY (86400 s; 0 = no cap) for 配置旧 /
# 待换新, keyed by the session's IDENTITY (@fleet_id, else the window id) in
# $FLEET_CONF_DIR/global/cfg-restart.ledger (`<epoch> <id>`; issue T761). The train
# moves stable every 10-30 minutes, the reopen is a NEW window (a fresh
# @cfg_restart_ts), and its continuation prompt ends in a done turn: a finished
# session came back every release — a reopen notice and an 「is done」 on the
# person's panel each time (2026-10-20, a managed Mac: two sessions, ~70 a day). 会坏 is
# never held: that one fails if it stays.
#
# A QUIET TICK COSTS NO PROCESS PER WINDOW. The train moves stable every 10-30
# minutes, so on a busy login nearly every window is 待换新 nearly all the time,
# and the tick used to spend a `tmux display-message` for each one's name, the
# judge (a second read, then — for a `done` one — python, gh, a process table…)
# and a printf|grep against the ledger: 5 process creations for a working window,
# dozens for a finished one that was already reopened today, every 60 s (a managed
# Mac, 2026-11-29: 56 windows, ~10 creations a second from this script alone).
# The ONE list-windows now carries what decides most windows — the name,
# @claude_state, @claude_state_ts, @hub, @cfg_asked — and the judge is asked only
# about a window it could still say `reopen` for:
#   · `panel` / `remote` / `state:<s>` are the judge's own first answers, read off
#     the same options: said here, word for word (--list too);
#   · so is its next one, `reap` for a finished session whose own @reap_policy hands
#     it to the idle reaper (done / idle / loop-end / an `at:` reached — new tasks
#     all carry `idle:2h`): the judge asks fleet_reap_policy.py idle-owned before
#     it reads or writes anything else, a python a window a tick for every idle
#     session of a login, for as long as it stays open. The tick asks the same
#     function about every distinct policy of the fleet in ONE process
#     (idle-owned-each) and says the judge's word itself (--list too); a policy it
#     cannot pass as one word, or a batch that failed, goes to the judge;
#   · on a tick (never --list, which prints the judge's word) a window whose turn
#     ended less than the idle span ago is not judged: the judge answers `recent`
#     (or a `reap` before it) and has written nothing by then;
#   · on a tick, a window this run cannot reopen whatever the judge says — policy
#     off, tried within the idle span (@cfg_restart_ts), reopened once today (the
#     ledger; never a broken one), `ask` already asked for this fingerprint — is not
#     judged ONLY when the judge could also WRITE nothing for it. The judge writes
#     two things on its way to an answer, and both matter after the answer:
#       - a missing @loop, replayed from the transcript (#2189) — the mark the
#         re-ask tick turns into `looping`, which the idle reaper, the parker and a
#         transfer read. Impossible only when the window already carries an @loop,
#         or is a Codex one;
#       - the 「reopen put off, a person is mid-step」 line in logs/attention.ndjson
#         + @human_hold_reopen (#2869). Impossible only when fleet_window_human
#         cannot answer: FLEET_HUMAN_WAIT=0, @human_wait `off` or lapsed, or no
#         stamp and a turn that ended FLEET_HUMAN_WAIT_SECS ago.
#     Any other such window goes to the judge as before. Both clocks keep 5 s of
#     margin on the judge's own, so the pre-filter only ever judges MORE.
# FLEET_CFG_RESTART_PREFILTER=0 judges every stale window again (the rollback).
#
# FLEET_CFG_RESTART (EPIC #1776 decision 4: default auto):
#   auto  reopen as above
#   ask   reopen nothing; one alert per window per fingerprint names it instead
#   off   nothing (the sidebar still marks the row; --list / --count still answer)
#
# Usage: fleet-cfg-restart.sh [--dry-run] [--quiet] [--] [<session>...]
#        fleet-cfg-restart.sh --list  [<session>...]   one `sess wid name verdict` row
#                                                      per stale session
#        fleet-cfg-restart.sh --count [<session>...]   how many sessions are stale
#                                                      (配置旧 + 待换新 + 会坏)
#        fleet-cfg-restart.sh --counts [<session>...]  `<配置旧> <待换新> <会坏>` (#1895,
#                                                      #2076: a broken one is counted
#                                                      ONCE, here, not as 配置旧 too)
# No session = every live fleet (fleet_sockets). Always exits 0 except on a usage
# error (2).
set -uo pipefail
# its own directory with no process when $0 is already what `cd … && pwd` prints
# — absolute, no `//`, `/./`, `/../`: how the tick and launchd spell it
BIN=${0%/*}; case "$BIN/" in */./*|*/../*|*//*) BIN= ;; /*) [ -d "$BIN" ] || BIN= ;; *) BIN= ;; esac
[ -n "$BIN" ] || { case "$0" in */*) BIN=${0%/*} ;; *) BIN=. ;; esac; BIN=$(cd "$BIN" && pwd); }
. "$BIN/fleet-lib.sh"

DRY='' QUIET='' MODE=tick
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1 ;;
    --quiet) QUIET=1 ;;
    --list) MODE=list ;;
    --count) MODE=count ;;
    --counts) MODE=counts ;;
    --) shift; break ;;
    -h|--help) sed -n '2,50p' "$0"; exit 0 ;;
    -*) printf 'fleet-cfg-restart: unknown option %s\n' "$1" >&2; exit 2 ;;
    *) break ;;
  esac
  shift
done

POLICY="${FLEET_CFG_RESTART:-auto}"
case "$POLICY" in auto|ask|off) ;; *) POLICY=auto ;; esac
IDLE="${FLEET_CFG_RESTART_IDLE:-600}"; case "$IDLE" in ''|*[!0-9]*) IDLE=600 ;; esac
MAX="${FLEET_CFG_RESTART_MAX:-1}";     case "$MAX" in ''|*[!0-9]*) MAX=1 ;; esac
DAY="${FLEET_CFG_RESTART_DAY:-86400}"; case "$DAY" in ''|*[!0-9]*) DAY=86400 ;; esac
MIGRATE="${FLEET_CFG_RESTART_MIGRATE:-$BIN/fleet-migrate.sh}"   # selftest seam
LOG="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/logs/cfg-restart.log"
LEDGER="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/global/cfg-restart.ledger"
PF="${FLEET_CFG_RESTART_PREFILTER:-1}"
NOW=$(date +%s); SECONDS=0   # the clock later in the run is NOW + SECONDS: no fork
# The identities reopened within DAY, one per line (read once per run).
RECENT=''
if [ "$DAY" -gt 0 ] && [ -f "$LEDGER" ]; then
  RECENT=$(awk -v cut=$((NOW - DAY)) '$1 ~ /^[0-9]+$/ && $1 >= cut { print $2 }' "$LEDGER" 2>/dev/null)
fi
held_today() {   # a whole line of RECENT — a case match, no fork
  [ -n "$1" ] && [ -n "$RECENT" ] || return 1
  case $'\n'"$RECENT"$'\n' in *$'\n'"$1"$'\n'*) return 0 ;; esac
  return 1
}
# ledger_add <id> — append, dropping the lines older than DAY (one rename).
ledger_add() {
  [ "$DAY" -gt 0 ] && [ -n "$1" ] || return 0
  mkdir -p "${LEDGER%/*}" 2>/dev/null
  { [ -f "$LEDGER" ] && awk -v cut=$((NOW - DAY)) '$1 ~ /^[0-9]+$/ && $1 >= cut' "$LEDGER" 2>/dev/null
    printf '%s %s\n' "$NOW" "$1"; } > "$LEDGER.tmp.$$" 2>/dev/null && mv -f "$LEDGER.tmp.$$" "$LEDGER" 2>/dev/null
  RECENT="$RECENT"$'\n'"$1"
}

# judge_writes_nothing <@cc_agent> <@loop empty 1|0> <@human_wait> <@claude_state_ts> <now>
# — rc 0 iff fleet_cfg_restart_why can neither backfill an @loop for this `done`
# window nor note a person mid-step, whatever else it finds: its two writes, each
# ruled out by the very condition the judge (and fleet_window_human) tests first.
HW_ON="${FLEET_HUMAN_WAIT:-1}"
HW_SECS="${FLEET_HUMAN_WAIT_SECS:-1800}"; case "$HW_SECS" in ''|*[!0-9]*) HW_SECS=1800 ;; esac
judge_writes_nothing() {
  # the transcript replay runs only for a window with no @loop that is not Codex
  [ "$2" = 0 ] || [ "$1" = codex ] || return 1
  [ "$HW_ON" != 0 ] || return 0
  case "$3" in
    off) return 0 ;;
    ''|*[!0-9]*) ;;
    *) [ $(( $5 - $3 )) -ge $(( HW_SECS + 5 )) ]; return ;;      # a report's hold, lapsed or not
  esac
  # no stamp: a Playwright browser holds only FLEET_HUMAN_WAIT_SECS past the last turn
  case "$4" in ''|*[!0-9]*) return 1 ;; esac
  [ $(( $5 - $4 )) -ge $(( HW_SECS + 5 )) ]
}

# reap_owned <@reap_policy> — rc 0 iff the judge would answer `reap` for it off the
# policy alone: fleet_reap_policy.py idle-owned, asked once per run for every
# distinct policy handed to reap_note first (RP_MAP `|<policy>=y|…`). rc 1 = not
# idle-owned, or not known here (the judge is asked).
RP_ASK='' RP_MAP='' RP_DONE=''
reap_note() {   # a one-word policy joins the batch
  case "$1" in ''|*[!A-Za-z0-9:._+-]*) return 0 ;; esac
  case " $RP_ASK " in *" $1 "*) ;; *) RP_ASK="$RP_ASK $1" ;; esac
}
reap_owned() {
  local out p v
  [ -n "$1" ] || return 1
  if [ -z "$RP_DONE" ]; then
    RP_DONE=1
    if [ -n "$RP_ASK" ] && [ -f "$BIN/fleet_reap_policy.py" ]; then
      # shellcheck disable=SC2086  # one-word policies (reap_note), split on purpose
      out=$(python3 "$BIN/fleet_reap_policy.py" idle-owned-each $RP_ASK 2>/dev/null </dev/null) || out=''
      # one answer a policy, in order, then `ok` — anything else and nothing is known here
      { for p in $RP_ASK; do
          IFS= read -r v <&3 || { RP_MAP=''; break; }
          [ "$v" != y ] || RP_MAP="$RP_MAP|$p=y"
        done
        v=''; IFS= read -r v <&3 || :
        if [ "$v" = ok ]; then RP_MAP="$RP_MAP|"; else RP_MAP=''; fi
      } 3<<EOF
$out
EOF
    fi
  fi
  case "$RP_MAP" in *"|$1=y|"*) return 0 ;; esac
  return 1
}

if [ $# -gt 0 ]; then sockets=$*; else sockets=$(fleet_sockets); fi
fleet_cfg_expected_load; fleet_cfg_broken_load
total=0 nstale=0 nrenew=0 nbroken=0
say() { [ -n "$QUIET" ] || printf '%s\n' "$*"; }

for sess in $sockets; do
  # The stale ones first, off ONE list-windows: a compare per window, no fork;
  # only those are judged further. The name comes last — it may hold a `|` — and
  # ends in a `.` the read takes off again, so a name's own trailing `|` survives.
  # (@reap_policy rides along only when it holds no `|`: any other is the judge's.)
  n=0
  while IFS='|' read -r wid ag fp av ts fid hub st sts asked noloop hw rp nm; do
    [ -n "$wid" ] || continue
    fleet_cfg_state "$ag" "$fp" "$av" "$sess" "$wid"
    # broken (#2076) is a stale session that will fail too: reopened the same way
    case "$FCFG_STATE" in stale|renew|broken) ;; *) continue ;; esac
    s_wid[n]=$wid; s_fp[n]="$fp${av:+/$av}"; s_ts[n]=$ts; s_st[n]=$FCFG_STATE; s_id[n]=${fid:-$wid}
    s_hub[n]=$hub; s_cs[n]=$st; s_cts[n]=$sts; s_asked[n]=$asked; s_nm[n]=${nm%.}
    s_ag[n]=$ag; s_noloop[n]=$noloop; s_hw[n]=$hw; s_rp[n]=$rp
    [ "$PF" = 0 ] || [ "$hub" = 1 ] || [ "$st" != "done" ] || reap_note "$rp"
    n=$((n + 1))
  done < <(tmux -L "$sess" list-windows -t "=$sess" \
             -F '#{window_id}|#{@cc_agent}|#{@agent_cfg}|#{@agent_ver}|#{@cfg_restart_ts}|#{@fleet_id}|#{@hub}|#{@claude_state}|#{@claude_state_ts}|#{@cfg_asked}|#{==:#{@loop},}|#{@human_wait}|#{?#{m:*|*,#{@reap_policy}},,#{@reap_policy}}|#{window_name}.' 2>/dev/null)
  [ "$n" -gt 0 ] || continue
  picked=0 i=-1
  while [ $((i += 1)) -lt "$n" ]; do
    wid=${s_wid[i]}; fp=${s_fp[i]}; ts=${s_ts[i]}; st=${s_st[i]}; ident=${s_id[i]}; nm=${s_nm[i]}
    case "$nm" in dash|plan|backlog|home) continue ;; esac
    total=$((total + 1))
    case "$st" in renew) nrenew=$((nrenew + 1)) ;; broken) nbroken=$((nbroken + 1)) ;; *) nstale=$((nstale + 1)) ;; esac
    case "$MODE" in count|counts) continue ;; esac
    case "$ts" in ''|*[!0-9]*) ts=0 ;; esac
    why=''
    if [ "$PF" != 0 ]; then
      # the judge's own first answers, off the options the one scan already read
      if [ "${s_hub[i]}" = 1 ]; then why=remote
      elif [ "${s_cs[i]}" != "done" ]; then why="state:${s_cs[i]:-none}"
      elif reap_owned "${s_rp[i]}"; then why=reap
      elif [ "$MODE" = tick ]; then
        cts=${s_cts[i]}; case "$cts" in ''|*[!0-9]*) cts=0 ;; esac
        cur=$(( NOW + SECONDS ))
        # the judge's `recent` (or a `reap` before it): nothing written by then
        [ $(( cur - cts )) -ge $(( IDLE - 5 )) ] || continue
        # …and a window this run cannot reopen whatever the judge says — only when
        # the judge could write nothing for it either (see the header)
        if { [ "$POLICY" = off ] || [ $(( NOW - ts )) -lt "$IDLE" ] \
             || { [ "$st" != broken ] && held_today "$ident"; } \
             || { [ "$POLICY" = ask ] && [ "${s_asked[i]}" = "$fp" ]; }; } \
           && judge_writes_nothing "${s_ag[i]}" "${s_noloop[i]}" "${s_hw[i]}" "${s_cts[i]}" "$cur"; then
          continue
        fi
      fi
    fi
    [ -n "$why" ] || { why=$(FLEET_CFG_RESTART_IDLE=$IDLE fleet_cfg_restart_why "$sess" "$wid" "$IDLE") && why=reopen; }
    # once a day per session (T761): the reopen is a new window, so the hold is its identity's
    if [ "$why" = reopen ] && [ "$st" != broken ] && held_today "$ident"; then why=held:day; fi
    if [ "$MODE" = list ]; then printf '%s\t%s\t%s\t%s\n' "$sess" "$wid" "$nm" "$why"; continue; fi
    [ "$why" = reopen ] || continue
    [ "$POLICY" != off ] || continue
    [ $(( NOW - ts )) -ge "$IDLE" ] || continue        # tried lately: hold off
    if [ "$POLICY" = ask ]; then
      [ "$(tmux -L "$sess" display-message -p -t "$wid" '#{@cfg_asked}' 2>/dev/null)" = "$fp" ] && continue
      say "ask: $sess:$nm ($wid) runs an old configuration or fleet version and is idle"
      [ -n "$DRY" ] && continue
      tmux -L "$sess" set-option -w -t "$wid" @cfg_asked "$fp" 2>/dev/null
      bash "$BIN/fleet-alerts.sh" event -L "$sess" cfg-stale \
        "$nm: $([ "$st" = renew ] && printf 待换新 || printf 配置旧)，空闲中，可重开（fleet-migrate.sh --cfg-stale） · runs an old configuration" >/dev/null 2>&1 || :
      continue
    fi
    [ "$picked" -lt "$MAX" ] || { say "later: $sess:$nm ($wid) — $MAX reopen(s) per fleet per tick"; continue; }
    picked=$((picked + 1))
    say "reopen: $sess:$nm ($wid) onto the current configuration"
    [ -n "$DRY" ] && continue
    tmux -L "$sess" set-option -w -t "$wid" @cfg_restart_ts "$(date +%s)" 2>/dev/null
    ledger_add "$ident"
    mkdir -p "${LOG%/*}" 2>/dev/null
    printf '%s reopen %s:%s (%s) reason=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$sess" "$nm" "$wid" \
      "$([ "$st" = renew ] && printf ver-stale || printf cfg-stale)" >> "$LOG" 2>/dev/null
    fleet_bg -L "$sess" "bash '$MIGRATE' --cfg-stale --session '$sess' --alert '$wid'"
  done
done
[ "$MODE" = count ] && printf '%s\n' "$total"
[ "$MODE" = counts ] && printf '%s %s %s\n' "$nstale" "$nrenew" "$nbroken"
exit 0
