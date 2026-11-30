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
# THE HOLD ON THE JUDGE (FLEET_CFG_RESTART_JUDGED: 0 off, the default · report · 1;
# bin/fleet-held-lib.sh). What is left after the pre-filter is the finished session
# with no @loop that THIS TICK CANNOT REOPEN whatever the judge says — and is judged
# all the same, ~50 processes and for a task a request to the hub, because the judge
# may write a missing @loop back from its transcript. Three reasons a tick cannot
# reopen, each read fresh every tick, never remembered:
#   day    the day ledger books the session's identity (never a broken one);
#   tried  it was handed to fleet-migrate.sh less than the idle span ago
#          (@cfg_restart_ts) — a reopen that was picked and has not happened;
#   quota  this tick's reopens are used up (FLEET_CFG_RESTART_MAX: after a release
#          every candidate is judged every tick until its turn) — only on a --quiet
#          run under `auto`: otherwise the tick prints a `later:` line for a window
#          the judge says could be reopened, and that line is the judge's word.
# For such a window every word of the judge is one the tick does nothing with, so
# only the judge's WRITES matter, and a tick (never --list) may skip the judgement
# when it can show, with no process, that the judge would again write nothing:
#   · the last judgement of this window by this release got to the judge's last
#     line and wrote nothing — said by the judge itself (FLEET_CFG_RESTART_NOTE:
#     the backfill's `skip none`, the transcript it replayed, then `end`; the tick
#     writes the judge's word under them, `verdict <word>`, for a person reading);
#   · everything the judge's writes depend on reads as it did then, off this
#     tick's one list-windows and its own conf: the tmux server, the window and
#     its identity, @cc_agent, @agent_cfg / @agent_ver and the expected ones,
#     @claude_state, @claude_state_ts, @cc_session_id, @human_wait, @loop (still
#     none), @reap_policy, @issue, @task, @hub, the idle span, the day span, the
#     policy, the human-wait settings and the transcripts' directory;
#   · that transcript is still there and strictly older than the hold (a builtin
#     -nt: a line added since is a newer file);
#   · FLEET_CFG_RESTART_JUDGED_SECS (3600) have not passed since the judgement.
# A TASK session (@task) is held on those terms too. The judge reads the hub's
# record for it; whatever the record says — open, or closed since — only chooses a
# word the tick discards. The read writes ONE thing on this machine, once: the
# record's code, a line in ids/task-codes.tsv — so the hold speaks for a task only
# when that line is already there (and the login's record directories are the ones
# the judge's python would use). ids/.switch, which the read also learns on an
# ID_SWITCH answer, is the cleanup tick's to keep (fleet-id.sh switch, every pass).
# It is refused outright — judged as before — where the judge reads something no
# builtin can key and may then write: a numeric @issue (a gh read, and @repo may be
# stamped), no usable @cc_session_id (the transcript is found through the process
# table), a person who may be mid-step (the browser check reads the process
# table), a Codex session. What the judge reads only to choose its WORD (the reap
# policy, the ID's ledger, the task record, a handoff, a Bash-tool job, a fleet
# tool call) is not keyed. `report` runs the judge anyway and counts a would-skip
# whose judge then wrote @loop / @human_hold_reopen / @repo / an attention line, or
# that the tick went on to reopen or ask about: global/cfg-restart.held-report,
# logs/held-report.log. The counter file also says, for every judgement that was
# NOT a skip, the first thing that stopped the hold — `refused.<reason> <n>`:
#   open (the tick could reopen it) · codex · loop · sid · issue · task (its code
#   is not written down) · person · conf · no-prior (no judgement to rest on yet)
#   · changed (an input moved) · verdict (the judge did not get to its last line
#   having written nothing) · transcript (gone, or written to) · cap
# and for the hold below: conf · issue · no-id · no-prior · changed · verdict (not
# `reap`) · task · files (a record file written to) · cap.
#
# THE HOLD ON A SESSION WHOSE WORK IS OVER (FLEET_CFG_RESTART_REAPED: 0 off, the
# default · report · 1; cap FLEET_CFG_RESTART_REAPED_SECS, 3600). A finished session
# whose ID has a final result here, or whose task record is closed, is the reaper's:
# the judge answers `reap` (fleet_cfg_work_over) — after a python or three and, for
# a record, a request to the hub — and the tick does nothing with that word. Nothing
# stamps the window, so it is judged again every minute for as long as it stays
# open, day ledger or not. A tick may skip that judgement when it can show, with no
# process, that the judge would say `reap` again by the same road:
#   · the last judgement of this window by this release said so itself
#     (FLEET_CFG_RESTART_NOTE: one line, `reap id` or `reap record`) — a judge that
#     returns there has written nothing: the transcript replay and the person's
#     note come later in it;
#   · every window option the judge reads before that line is what it was (the
#     server, the window and its identity, @cc_agent, the fingerprints and the
#     expected ones, @claude_state, @claude_state_ts, @hub, @reap_policy, @issue,
#     @task, the idle span);
#   · the session's own record files — its ID's ledger ids/<id>.ndjson, and
#     session-gate/<id>/report.json and work.json, which decide whether a result
#     still counts (new words handed to the session rewrite work.json) — are each
#     there or not as they were, and strictly older than the hold;
#   · for `reap record`: the record's code is already in ids/task-codes.tsv — the
#     one thing the record read writes down, once, is written.
# Refused: a numeric @issue (gh is read first, and @repo may be stamped); a session
# with neither an ID nor a record; a login whose python would look for those files
# somewhere else than this shell (FLEET_CONF_DIR / FLEET_GATE_DIR / FLEET_ID_DIR set
# but not exported). NOT keyed, because nothing local says it: a record the hub
# re-opens for work that goes to ANOTHER window (a continuation handed to this
# window rewrites work.json and starts a turn — both keyed), and another ID coming
# to share this session's conversation. Either is seen at the cap; `report` counts
# a would-skip whose judge no longer said `reap`, or wrote anything:
# global/cfg-restart-reaped.held-report, logs/held-report.log.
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
# The hold on the judge (see the header): off unless asked for, and only on a tick.
HELD=0 HELD_X='' LMAP='' SPID=''
HELD_SECS="${FLEET_CFG_RESTART_JUDGED_SECS:-3600}"; case "$HELD_SECS" in ''|*[!0-9]*) HELD_SECS=3600 ;; esac
case "${FLEET_CFG_RESTART_JUDGED:-0}" in
  1|report)
    if [ "$MODE" = tick ] && [ "$PF" != 0 ] && [ -f "$BIN/fleet-held-lib.sh" ]; then
      # shellcheck source=/dev/null
      . "$BIN/fleet-held-lib.sh"
      if fleet_held_begin cfg-restart "$BIN" "$NOW"; then
        fleet_held_mode_v "$FLEET_CFG_RESTART_JUDGED"; HELD=$_FHELD_MODE; JDIR=$_FHELD_DIR
        # three more columns of the one scan, and the server's pid; a value that
        # holds the scan's `|` is turned into one the hold refuses
        HELD_X='#{?#{m:*|*,#{@cc_session_id}},,#{@cc_session_id}}|#{?#{m:*|*,#{@issue}},1,#{@issue}}|#{?#{m:*|*,#{@task}},T1,#{@task}}|#{pid}|'
        # the reconcile tick boxes this run (fleet_timebox: TERM, then KILL a
        # second later): what was counted up to there is still written
        fleet_held_save J
      fi
    fi ;;
esac
# The hold on a session whose work is over (see the header): its own switch, its
# own counter file — the harness is loaded once, each hold in a slot of its own.
RHELD=0 RDIRS='' RGATE='' RIDS='' RCODES=''
RSECS="${FLEET_CFG_RESTART_REAPED_SECS:-3600}"; case "$RSECS" in ''|*[!0-9]*) RSECS=3600 ;; esac
case "${FLEET_CFG_RESTART_REAPED:-0}" in
  1|report)
    if [ "$MODE" = tick ] && [ "$PF" != 0 ] && [ -f "$BIN/fleet-held-lib.sh" ]; then
      # shellcheck source=/dev/null
      [ "$HELD" != 0 ] || . "$BIN/fleet-held-lib.sh"
      if fleet_held_begin cfg-restart-reaped "$BIN" "$NOW"; then
        fleet_held_mode_v "$FLEET_CFG_RESTART_REAPED"; RHELD=$_FHELD_MODE; RDIR=$_FHELD_DIR
        HELD_X='#{?#{m:*|*,#{@cc_session_id}},,#{@cc_session_id}}|#{?#{m:*|*,#{@issue}},1,#{@issue}}|#{?#{m:*|*,#{@task}},T1,#{@task}}|#{pid}|'
        fleet_held_save R
      fi
    fi ;;
esac
hj() { fleet_held_load J; "$@"; fleet_held_save J; }
hr() { fleet_held_load R; "$@"; fleet_held_save R; }
held_flush_all() {
  [ "$HELD" = 0 ] || hj fleet_held_flush "$(( NOW + SECONDS ))"
  [ "$RHELD" = 0 ] || hr fleet_held_flush "$(( NOW + SECONDS ))"
}
# the reconcile tick boxes this run (fleet_timebox: TERM, then KILL a second
# later): what was counted up to there is still written
[ "$HELD$RHELD" = 00 ] || trap 'held_flush_all; exit 143' TERM
if [ "$HELD$RHELD" != 00 ]; then
  [ "$RHELD" != 0 ] || RDIR=$JDIR
  # Where the judge's python reads a session's record files is its ENVIRONMENT's
  # word; this shell's may be a conf file's. The hold is used only when they are
  # one place: each directory variable exported, or left at its default.
  _xc=0 _xg=0 _xi=0 _xx=0
  declare -p FLEET_CONF_DIR FLEET_GATE_DIR FLEET_ID_DIR XDG_CONFIG_HOME > "$RDIR/.exported" 2>/dev/null
  while IFS= read -r _l; do
    case "$_l" in
      'declare -'*x*' FLEET_CONF_DIR='*) _xc=1 ;;
      'declare -'*x*' FLEET_GATE_DIR='*) _xg=1 ;;
      'declare -'*x*' FLEET_ID_DIR='*) _xi=1 ;;
      'declare -'*x*' XDG_CONFIG_HOME='*) _xx=1 ;;
    esac
  done < "$RDIR/.exported" 2>/dev/null
  _c="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}"
  if { [ "$_xc" = 1 ] && [ -n "${FLEET_CONF_DIR:-}" ]; } || { [ "$_c" = "$HOME/.config/claude-fleet" ] && { [ "$_xx" = 0 ] || [ -z "${XDG_CONFIG_HOME:-}" ]; }; }; then
    if { [ -z "${FLEET_GATE_DIR:-}" ] || [ "$_xg" = 1 ]; } && { [ -z "${FLEET_ID_DIR:-}" ] || [ "$_xi" = 1 ]; }; then
      RDIRS=1; RGATE="${FLEET_GATE_DIR:-$_c/session-gate}"; RIDS="${FLEET_ID_DIR:-$_c/ids}"
      # the codes this login has written down, once a tick (`T<n><TAB>code…` a line)
      [ ! -f "$RIDS/task-codes.tsv" ] || IFS= read -r -d '' RCODES < "$RIDS/task-codes.tsv" 2>/dev/null || :
      RCODES=$'\n'"$RCODES"
    fi
  fi
fi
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

# --- the hold on the judge: builtins only until a judgement is really run -----------
# The day ledger again, by the shell: `<identity> <epoch>` a row, in the file's
# order (the newest row of an identity is its last).
if [ "$HELD" != 0 ] && [ -f "$LEDGER" ]; then
  while read -r _e _i _r; do
    case "$_e" in ''|*[!0-9]*) continue ;; esac
    [ -z "$_i" ] || LMAP="$LMAP"$'\n'"$_i $_e"
  done < "$LEDGER" 2>/dev/null
  LMAP="$LMAP"$'\n'
fi
ATT="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/logs/attention.ndjson"
PROJ="${FLEET_CC_PROJECTS_DIR:-${CLAUDE_PROJECTS_DIR:-$HOME/.claude/projects}}"
# held_until_v <identity> → HUNTIL: when its day hold ends, as the ledger reads now
held_until_v() {
  local r
  HUNTIL=''
  case "$LMAP" in *$'\n'"$1 "*) ;; *) return 1 ;; esac
  r=${LMAP##*$'\n'"$1 "}; r=${r%%$'\n'*}
  case "$r" in ''|*[!0-9]*) return 1 ;; esac
  HUNTIL=$(( r + DAY ))
}
# held_cannot_v — why THIS tick cannot reopen window i whatever the judge says →
# HCANT, and HUNTIL where a clock ends it; rc 1 when it can. Read fresh every tick,
# never remembered:
#   day    the day ledger books its identity (never a broken one)
#   tried  it was handed over less than the idle span ago (@cfg_restart_ts)
#   quota  this tick's reopens are used up (FLEET_CFG_RESTART_MAX) — only on a
#          --quiet run under `auto`: otherwise the tick PRINTS a `later:` line for
#          a window the judge says could be reopened, and that line is the judge's
held_cannot_v() {
  HCANT=''
  if [ "$st" != broken ] && held_today "$ident" && held_until_v "$ident" && [ "$cur" -lt "$HUNTIL" ]; then HCANT=day; return 0; fi
  if [ $(( NOW - ts )) -lt "$IDLE" ]; then HCANT=tried; HUNTIL=$(( ts + IDLE )); return 0; fi
  HUNTIL=0
  if [ "$POLICY" = auto ] && [ -n "$QUIET" ] && [ "$picked" -ge "$MAX" ]; then HCANT=quota; return 0; fi
  return 1
}
# held_can — window i (the loop's $sess $wid $st $ident $ts $cur $picked) is one the
# hold may speak for at all; sets HKEY (every keyed input, one line) and its two
# files. rc 1: HWHY is the fixed word for what stopped it.
held_can() {
  local sid=${s_sid[i]} iss=${s_iss[i]} tsk=${s_tsk[i]}
  held_cannot_v || { HWHY=open; return 1; }
  [ "${s_ag[i]}" != codex ] || { HWHY=codex; return 1; }
  [ "${s_noloop[i]}" = 1 ] || { HWHY=loop; return 1; }
  # the transcript is this session id's file — or the judge goes to the process table
  [ "${#sid}" -eq 36 ] || { HWHY=sid; return 1; }
  case "$sid" in *[!0-9a-fA-F-]*) HWHY=sid; return 1 ;; esac
  case "$iss" in ''|*[!0-9]*) ;; *) HWHY=issue; return 1 ;; esac      # a ticket: gh, and @repo may be stamped
  # a record: the hub is read, and whatever it answers is a word this tick does
  # nothing with. The read writes ONE thing down, once — the record's code — so
  # the hold speaks only for a record whose code is already written
  case "$tsk" in T[1-9]*)
    [ -n "$RDIRS" ] || { HWHY=conf; return 1; }
    case "$RCODES" in *$'\n'"$tsk"$'\t'*) ;; *) HWHY=task; return 1 ;; esac ;;
  esac
  # a person who may be mid-step: the judge's note, and its browser check
  judge_writes_nothing x 0 "${s_hw[i]}" "${s_cts[i]}" "$cur" || { HWHY=person; return 1; }
  case "$sess$ident" in ''|*[!A-Za-z0-9@%._-]*) HWHY=conf; return 1 ;; esac
  HKEY="v1|$sess|$SPID|$wid|$ident|${s_ag[i]}|${s_fp[i]}|$st|${FCFG_EXP_CLAUDE:-}|${FCFG_EXP_CODEX:-}|${FCFG_EXP_VER:-}|${s_cs[i]}|${s_cts[i]}|$sid|${s_hw[i]}|${s_noloop[i]}|${s_rp[i]}|$iss|$tsk|${s_hub[i]}|$IDLE|$DAY|$POLICY|$HW_ON|$HW_SECS|$PROJ"
  HKF="$JDIR/$sess.$ident.key"; HNF="$JDIR/$sess.$ident.note"
}
# held_fresh — rc 0 iff the judge need not be asked (see the header). Anything
# missing, unreadable or not exactly as written ⇒ rc 1 (HWHY says which): judged.
held_fresh() {
  local k='' a='' at='' u='' ut='' ok='' l1='' l2='' l3='' l4='' l5='' p
  HWHY=no-prior
  [ -f "$HKF" ] && [ -f "$HNF" ] || return 1
  { IFS= read -r k && read -r a at && read -r u ut _ && IFS= read -r ok; } < "$HKF" 2>/dev/null || return 1
  [ "$a" = at ] && [ "$u" = until ] && [ "$ok" = ok ] || return 1
  case "$at$ut" in ''|*[!0-9]*) return 1 ;; esac
  [ "$k" = "$HKEY" ] || { HWHY=changed; return 1; }
  [ "$at" -le "$cur" ] && [ $(( cur - at )) -lt "$HELD_SECS" ] || { HWHY=cap; return 1; }
  { IFS= read -r l1 && IFS= read -r l2 && IFS= read -r l3 && IFS= read -r l4 && IFS= read -r l5; } < "$HNF" 2>/dev/null
  # the judge's own three lines, then the word the tick wrote under them
  HWHY=verdict
  [ "$l1" = 'skip none' ] && [ "$l3" = end ] && [ -z "$l5" ] || return 1
  case "$l4" in ''|'verdict '*) ;; *) return 1 ;; esac
  case "$l2" in 'transcript /'*) p=${l2#transcript } ;; *) return 1 ;; esac
  # written BEFORE the judge read it: strictly newer than the transcript, or judged
  [ -f "$p" ] && [ "$HKF" -nt "$p" ] || { HWHY=transcript; return 1; }
  HWHY=''
}
# held_open — the key, stamped before the judge reads anything, and an empty note
# for the judge to fill. rc 1: nothing to hand the judge, so nothing is held later.
held_open() {
  printf '%s\nat %s\nuntil %s %s\nok\n' "$HKEY" "$cur" "${HUNTIL:-0}" "$HCANT" > "$HKF" 2>/dev/null && : > "$HNF" 2>/dev/null
}
# held_seen_v (report only) → HSEEN: everything the judge can write for the window
held_seen_v() {
  local n=0
  [ ! -f "$ATT" ] || n=$(grep -cF "\"hold\": \"reopen\", \"session\": \"$sess\", \"wid\": \"$wid\"" "$ATT" 2>/dev/null)
  HSEEN="$(tmux -L "$sess" display-message -p -t "$wid" '#{@loop}|#{@human_hold_reopen}|#{@repo}' 2>/dev/null)|${n:-0}"
}
# held_settle (report only) — the window a would-skip was observed on has had its
# turn: count it when its judge wrote something, or the tick acted on it.
hpend='' hact=''
held_settle() {
  hpend=''
  [ -z "$hact" ] || { hp_whatj="${hp_whatj:+$hp_whatj,}$hact"; hp_whatr="${hp_whatr:+$hp_whatr,}$hact"; }
  [ -z "$hp_j" ] || [ -z "$hp_whatj" ] || hj fleet_held_did_work "$hp_wid" "$hp_whatj"
  [ -z "$hp_r" ] || [ -z "$hp_whatr" ] || hr fleet_held_did_work "$hp_wid" "$hp_whatr"
  return 0
}
# held_changed_v <before> <after> → HWHAT: the names of what differs
held_changed_v() {
  local b=$1 a=$2 nm
  HWHAT=''
  for nm in @loop @human_hold_reopen @repo attention; do
    [ "${b%%|*}" = "${a%%|*}" ] || HWHAT="${HWHAT:+$HWHAT,}$nm"
    b=${b#*|}; a=${a#*|}
  done
}

# --- the hold on a session whose work is over ----------------------------------------
# reaped_can — window i may be spoken for at all; sets RKEY, its two files, and the
# session's record files (RL its ID's ledger, RR / RW the gate's report and work).
reaped_can() {
  local iss=${s_iss[i]} tsk=${s_tsk[i]} fl=---
  [ -n "$RDIRS" ] || { RWHY=conf; return 1; }
  case "$iss" in ''|*[!0-9]*) ;; *) RWHY=issue; return 1 ;; esac      # a ticket: gh is read before the work
  case "$sess$ident" in ''|*[!A-Za-z0-9@%._-]*) RWHY=conf; return 1 ;; esac
  RL='' RR='' RW=''
  if fleet_is_fid "$ident"; then
    RL="$RIDS/$ident.ndjson"; RR="$RGATE/$ident/report.json"; RW="$RGATE/$ident/work.json"
    if [ -f "$RL" ]; then fl=1; else fl=0; fi
    if [ -f "$RR" ]; then fl="${fl}1"; else fl="${fl}0"; fi
    if [ -f "$RW" ]; then fl="${fl}1"; else fl="${fl}0"; fi
  else
    case "$tsk" in T[1-9]*) ;; *) RWHY=no-id; return 1 ;; esac        # neither an ID nor a record
  fi
  RKEY="v1|$sess|$SPID|$wid|$ident|${s_ag[i]}|${s_fp[i]}|$st|${FCFG_EXP_CLAUDE:-}|${FCFG_EXP_CODEX:-}|${FCFG_EXP_VER:-}|${s_cs[i]}|${s_cts[i]}|${s_rp[i]}|$iss|$tsk|${s_hub[i]}|$IDLE|$fl|$RGATE|$RIDS"
  RKF="$RDIR/$sess.$ident.key"; RNF="$RDIR/$sess.$ident.note"
}
# reaped_fresh — rc 0 iff the judge would say `reap` again by the road it took
reaped_fresh() {
  local k='' a='' at='' ok='' l1='' l2='' l3='' f
  RWHY=no-prior
  [ -f "$RKF" ] && [ -f "$RNF" ] || return 1
  { IFS= read -r k && read -r a at && IFS= read -r ok; } < "$RKF" 2>/dev/null || return 1
  [ "$a" = at ] && [ "$ok" = ok ] || return 1
  case "$at" in ''|*[!0-9]*) return 1 ;; esac
  [ "$k" = "$RKEY" ] || { RWHY=changed; return 1; }
  [ "$at" -le "$cur" ] && [ $(( cur - at )) -lt "$RSECS" ] || { RWHY=cap; return 1; }
  { IFS= read -r l1 && IFS= read -r l2 && IFS= read -r l3; } < "$RNF" 2>/dev/null
  # the judge's own line, then the word the tick wrote under it
  RWHY=verdict
  [ -z "$l3" ] || return 1
  case "$l2" in ''|'verdict '*) ;; *) return 1 ;; esac
  case "$l1" in
    'reap id') [ -n "$RL" ] && [ -f "$RL" ] || return 1 ;;
    'reap record')
      case "${s_tsk[i]}" in T[1-9]*) ;; *) return 1 ;; esac
      case "$RCODES" in *$'\n'"${s_tsk[i]}"$'\t'*) ;; *) RWHY=task; return 1 ;; esac ;;   # its code is written down
    *) return 1 ;;
  esac
  # stamped BEFORE the judge read them: strictly newer than each, or judged
  for f in "$RL" "$RR" "$RW"; do
    [ -z "$f" ] || [ ! -f "$f" ] || [ "$RKF" -nt "$f" ] || { RWHY=files; return 1; }
  done
  RWHY=''
}
reaped_open() {
  printf '%s\nat %s\nok\n' "$RKEY" "$cur" > "$RKF" 2>/dev/null && : > "$RNF" 2>/dev/null
}
# reaped_code_v (report only) → RCODED: is this window's record's code written down now
reaped_code_v() {
  local t=''
  RCODED=0
  [ ! -f "$RIDS/task-codes.tsv" ] || IFS= read -r -d '' t < "$RIDS/task-codes.tsv" 2>/dev/null || :
  case $'\n'"$t" in *$'\n'"${s_tsk[i]:-}"$'\t'*) RCODED=1 ;; esac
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
    if [ -n "$HELD_X" ]; then   # the holds' columns come off the front of the name's
      x_sid=${nm%%|*}; nm=${nm#*|}; x_iss=${nm%%|*}; nm=${nm#*|}
      x_tsk=${nm%%|*}; nm=${nm#*|}; SPID=${nm%%|*}; nm=${nm#*|}
    fi
    fleet_cfg_state "$ag" "$fp" "$av" "$sess" "$wid"
    # broken (#2076) is a stale session that will fail too: reopened the same way
    case "$FCFG_STATE" in stale|renew|broken) ;; *) continue ;; esac
    [ -z "$HELD_X" ] || { s_sid[n]=$x_sid; s_iss[n]=$x_iss; s_tsk[n]=$x_tsk; }
    s_wid[n]=$wid; s_fp[n]="$fp${av:+/$av}"; s_ts[n]=$ts; s_st[n]=$FCFG_STATE; s_id[n]=${fid:-$wid}
    s_hub[n]=$hub; s_cs[n]=$st; s_cts[n]=$sts; s_asked[n]=$asked; s_nm[n]=${nm%.}
    s_ag[n]=$ag; s_noloop[n]=$noloop; s_hw[n]=$hw; s_rp[n]=$rp
    [ "$PF" = 0 ] || [ "$hub" = 1 ] || [ "$st" != "done" ] || reap_note "$rp"
    n=$((n + 1))
  done < <(tmux -L "$sess" list-windows -t "=$sess" \
             -F '#{window_id}|#{@cc_agent}|#{@agent_cfg}|#{@agent_ver}|#{@cfg_restart_ts}|#{@fleet_id}|#{@hub}|#{@claude_state}|#{@claude_state_ts}|#{@cfg_asked}|#{==:#{@loop},}|#{@human_wait}|#{?#{m:*|*,#{@reap_policy}},,#{@reap_policy}}|'"$HELD_X"'#{window_name}.' 2>/dev/null)
  [ "$n" -gt 0 ] || continue
  picked=0 i=-1
  while [ $((i += 1)) -lt "$n" ]; do
    [ -z "$hpend" ] || held_settle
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
    hrep='' hnote='' rrep='' rnote='' HWHY='' RWHY=''
    if [ -z "$why" ] && [ "$HELD" != 0 ]; then
      if held_can; then
        if held_fresh; then
          # nothing the judge's writes rest on has moved since it last wrote nothing
          if [ "$HELD" = 1 ]; then hj fleet_held_note skipped; continue; fi
          hj fleet_held_note would_skip; hrep=1; held_seen_v; hbefore=$HSEEN
        elif held_open; then hnote=$HNF      # this judgement is the next ticks' hold
        else HWHY=conf
        fi
      fi
    fi
    if [ -z "$why" ] && [ "$RHELD" != 0 ]; then
      if reaped_can; then
        if reaped_fresh; then
          # its work was over, and nothing that says so has moved: `reap` again
          if [ "$RHELD" = 1 ]; then
            # (a would-skip of the other hold, in report, is not observed: taken back)
            [ -z "$hrep" ] || hj fleet_held_note would_skip -1
            hr fleet_held_note skipped; continue
          fi
          hr fleet_held_note would_skip; rrep=1; reaped_code_v; rcoded=$RCODED
          [ -n "$hrep" ] || { held_seen_v; hbefore=$HSEEN; }
        elif reaped_open; then rnote=$RNF
        else RWHY=conf
        fi
      fi
      hr fleet_held_note ran
      [ -n "$rrep" ] || hr fleet_held_refuse "$RWHY"
    fi
    if [ -z "$why" ] && [ "$HELD" != 0 ]; then
      hj fleet_held_note ran
      [ -n "$hrep" ] || hj fleet_held_refuse "$HWHY"
    fi
    [ -n "$hnote" ] || hnote=$rnote     # one note a judgement; copied below when both rest on it
    if [ -n "$hnote" ]; then
      [ -n "$why" ] || { why=$(FLEET_CFG_RESTART_IDLE=$IDLE FLEET_CFG_RESTART_NOTE=$hnote fleet_cfg_restart_why "$sess" "$wid" "$IDLE") && why=reopen; }
      # the judge's word, under its own lines: which class the window is in, for a
      # person reading the hold directory (letters only — a name, never a value)
      printf 'verdict %s\n' "${why//[^a-z:-]/}" >> "$hnote" 2>/dev/null
      if [ -n "$rnote" ] && [ "$hnote" != "$rnote" ]; then
        while IFS= read -r _n1; do printf '%s\n' "$_n1"; done < "$hnote" > "$rnote" 2>/dev/null
      fi
    else
    [ -n "$why" ] || { why=$(FLEET_CFG_RESTART_IDLE=$IDLE fleet_cfg_restart_why "$sess" "$wid" "$IDLE") && why=reopen; }
    fi
    # once a day per session (T761): the reopen is a new window, so the hold is its identity's
    if [ "$why" = reopen ] && [ "$st" != broken ] && held_today "$ident"; then why=held:day; fi
    if [ -n "$hrep$rrep" ]; then   # report: did the judgement a hold would have skipped do anything?
      # what it wrote is known now; whether the tick goes on to ACT on the window
      # (hact, set where it reopens or asks) only when its turn is over: held_settle
      held_seen_v; held_changed_v "$hbefore" "$HSEEN"
      hpend=1 hact='' hp_wid=$wid hp_j=$hrep hp_r=$rrep hp_whatj=$HWHAT
      if [ -n "$rrep" ]; then
        [ "$why" = reap ] || HWHAT="${HWHAT:+$HWHAT,}verdict"
        reaped_code_v; [ "$RCODED" = "$rcoded" ] || HWHAT="${HWHAT:+$HWHAT,}task-codes"
      fi
      hp_whatr=$HWHAT
    fi
    if [ "$MODE" = list ]; then printf '%s\t%s\t%s\t%s\n' "$sess" "$wid" "$nm" "$why"; continue; fi
    [ "$why" = reopen ] || continue
    [ "$POLICY" != off ] || continue
    [ $(( NOW - ts )) -ge "$IDLE" ] || continue        # tried lately: hold off
    if [ "$POLICY" = ask ]; then
      [ "$(tmux -L "$sess" display-message -p -t "$wid" '#{@cfg_asked}' 2>/dev/null)" = "$fp" ] && continue
      hact=ask
      say "ask: $sess:$nm ($wid) runs an old configuration or fleet version and is idle"
      [ -n "$DRY" ] && continue
      tmux -L "$sess" set-option -w -t "$wid" @cfg_asked "$fp" 2>/dev/null
      bash "$BIN/fleet-alerts.sh" event -L "$sess" cfg-stale \
        "$nm: $([ "$st" = renew ] && printf 待换新 || printf 配置旧)，空闲中，可重开（fleet-migrate.sh --cfg-stale） · runs an old configuration" >/dev/null 2>&1 || :
      continue
    fi
    [ "$picked" -lt "$MAX" ] || { say "later: $sess:$nm ($wid) — $MAX reopen(s) per fleet per tick"; continue; }
    picked=$((picked + 1)); hact=reopen
    say "reopen: $sess:$nm ($wid) onto the current configuration"
    [ -n "$DRY" ] && continue
    tmux -L "$sess" set-option -w -t "$wid" @cfg_restart_ts "$(date +%s)" 2>/dev/null
    ledger_add "$ident"
    mkdir -p "${LOG%/*}" 2>/dev/null
    printf '%s reopen %s:%s (%s) reason=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$sess" "$nm" "$wid" \
      "$([ "$st" = renew ] && printf ver-stale || printf cfg-stale)" >> "$LOG" 2>/dev/null
    fleet_bg -L "$sess" "bash '$MIGRATE' --cfg-stale --session '$sess' --alert '$wid'"
  done
  [ -z "$hpend" ] || held_settle
done
[ "$HELD$RHELD" = 00 ] || held_flush_all
[ "$MODE" = count ] && printf '%s\n' "$total"
[ "$MODE" = counts ] && printf '%s %s %s\n' "$nstale" "$nrenew" "$nbroken"
exit 0
