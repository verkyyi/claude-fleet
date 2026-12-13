#!/bin/sh
# set-claude-state.sh [--via mod|7501] [--source 7501|hook|classifier] <state> [bell]
# Stamps the current tmux window's @claude_state (semantic: working|done|needs).
# <state> is a hook verb (busy|working|done|needs) or the worker's own `blocked`
# (issue #704) — a red that the hook edges of the same turn do not erase; see below.
# `--via mod` + working|done|ask is the fleet mod's own report (issue #1336).
# The tmux-spinner.sh daemon reads @claude_state and renders ALL the visuals
# (spinner glyph + its pulsing font color + name color) via @spin, so this hook
# only sets the semantic state and (for needs) rings the bell.
# Registered as a Claude Code hook (see hooks/settings-hooks.json).
# Always exits 0 so it never blocks a turn.
set -u  # POSIX sh: pipefail is bash-only (dash has none)
[ -n "${TMUX:-}" ] || exit 0
[ -n "${TMUX_PANE:-}" ] || exit 0
# A HEADLESS claude is NOT this pane's session (issue #571). A `claude -p` helper —
# a fleet helper, or any headless claude a
# worker spawns from its Bash tool — inherits the pane's TMUX/TMUX_PANE *and* the
# global hooks, so its own Stop landed here: it flipped the pane's @claude_state,
# and (worse) read the PANE's @ctx_pct, got the (since retired) auto-handoff block
# decision meant for the TUI, ran /fleet-handoff on ITSELF and /clear-ed the operator's pane —
# 16 cycles in one day, several under the operator's fingers. Claude Code marks
# the entrypoint in the environment its hooks inherit: `cli` for the interactive
# TUI, `sdk-cli` for `-p` (verified on 2.1.269). Only the TUI owns the pane;
# anything else touches nothing. Unset (an older CLI, the selftests' `env -i`) ⇒ TUI.
case "${CLAUDE_CODE_ENTRYPOINT:-cli}" in cli) : ;; *) exit 0 ;; esac

# `--via mod` (issue #1336): the writer is the fleet mod (mod/fleet/hooks/state.ts),
# the session reporting its own state from inside the engine — turn.start, turn.end,
# an open AskUserQuestion. Same verbs, same state write, same sticky `blocked`; but
# the mod is NOT a hook: it has no payload (stdin is pinned to /dev/null here, so no
# branch below can wait on one) and no Stop decision to print, so it stops right
# after the state write. Everything past that point — the transfer release, bell,
# parent report, session id — stays the Stop hook's, which still
# fires for the same turn. Without the flag: byte for byte as before.
via=''
src=''
# `--source 7501|hook|classifier` (issue #2537): the label this write carries in
# @claude_state_src — the rank the priority rule below compares. Unset: `--via
# 7501` is 7501, every other caller (a hook, the mod) is hook.
while :; do
  case "${1:-}" in
    --via)    via=${2:-}; shift; [ $# -gt 0 ] && shift ;;
    --source) src=${2:-}; shift; [ $# -gt 0 ] && shift ;;
    *) break ;;
  esac
done
if [ -n "$via" ]; then
  # …except `ask`, whose stdin is the call in the payload's shape (issue #1951):
  # the question's words, read once by the `ask` branch, never waited on.
  [ "$via" = mod ] && [ "${1:-}" != ask ] && exec </dev/null
  [ "$via" = 7501 ] && exec </dev/null
fi
case "$src" in
  7501|hook|classifier) : ;;
  *) if [ "$via" = 7501 ]; then src=7501; else src=hook; fi ;;
esac
# `--via 7501` (issue #2536, EPIC #2535 C1): the writer is bin/fleet-status-7501.py,
# the agent's OWN report (OSC 7501) read off its output. Like the mod it is no
# hook — no payload, no Stop decision — so it stops right after the state write.
# Its verbs: working · done · exited (the agent said error) · `needs7501 <sub>
# <words>` (blocked: perm | ask | '' and what it asks, ≤200 characters). Any other
# verb from it writes nothing.
if [ "$via" = 7501 ]; then
  case "${1:-}" in working|done|exited|needs7501) : ;; *) exit 0 ;; esac
fi
# ── The per-tool road: ONE read, and a write only when something changes ─────
# PreToolUse (`busy`) and PostToolUse (`working`) are every tool call of every
# session — most of what this script is run for — and nearly all of them find the
# window already `working`. That edge used to be 12 processes (a subshell and a
# `cat` for the payload, a subshell and a tmux for each of three reads, two
# subshells and two `date`s, the write, the signal). It is now the hook's own
# shell and ONE tmux read (`_snap`): everything the rules below ask the window —
# the state trio, the agent's own report, @prompted, @task_line, @agent_cwd, the
# idle counter's identity — and the clock (`%s`, which display-message runs
# through strftime), in one answer. Each rule below takes its answer from the
# snapshot when there is one and reads the window itself when there is not, so
# what it decides is the same either way; `$(date +%s)` is the snapshot's second.
# The payload is read by the shell itself when it is small (`_slurp`).
#
# And when the write that follows would set every option to the value it already
# holds — same state, source, subtype, turn mark, the same second in
# @claude_state_ts, nothing to clear — it is not sent, and neither is the
# `fleet-state-changed` signal that would publish it: there is no change to
# publish. The idle marks and `<socket>.dirty` are builtin writes and are still
# made. Any difference at all — another second, another writer's value, an option
# this run wrote (@prompted, @agent_cwd, @task_line) — is the full write and the
# signal, in the order they always had.
#
# No snapshot is taken — and every line below is the road it always was — for a
# verb that is not busy|working, for the mod and the agent's own report (`--via`),
# while the tree is still being checked out (FLEET_WT_PENDING), when tmux does not
# answer in the expected shape (a value holding `|` or a newline), and with
# FLEET_STATE_FAST=0. A slow step (python) drops the snapshot: what follows it
# reads the window again, as it did. bin/tool-hook-forks-selftest.sh holds both
# halves: fast against FLEET_STATE_FAST=0 on every option, file and signal, and
# the process budget.
_snap=0; _wrote=0; _in=''; _in_head=''; _in_read=0
_nl='
'
_snap_take() {
  _sq=$(exec tmux display-message -p -t "$TMUX_PANE" \
    "%s|#{@claude_state}|#{@claude_needs}|#{@claude_state_src}|#{@agent_status_ts}|#{@claude_state_ts}|#{@prompted}|#{@turn_activity_state}|#{==:#{@task_line},}|=snap=${_nl}#{@agent_status}${_nl}#{?@fleet_role,=#{@fleet_role},#{window_name}}|#{socket_path}/#{pid}/#{window_id}${_nl}#{@agent_cwd}${_nl}=snap=" \
    \; show-options -w -t "$TMUX_PANE" 2>/dev/null) || return 1
  # five lines of ours, then the window's own options (which ones are SET: an
  # unset option and an empty one read the same through a format)
  _s1=${_sq%%"$_nl"*}; _sr=${_sq#*"$_nl"}; [ "$_sr" != "$_sq" ] || return 1
  S_status=${_sr%%"$_nl"*}; _st=${_sr#*"$_nl"}; [ "$_st" != "$_sr" ] || return 1
  S_idrow=${_st%%"$_nl"*}; _sr=${_st#*"$_nl"}; [ "$_sr" != "$_st" ] || return 1
  S_cwd=${_sr%%"$_nl"*}; _st=${_sr#*"$_nl"}; [ "$_st" != "$_sr" ] || return 1
  case "$_st" in '=snap=') S_set='' ;; "=snap=$_nl"*) S_set=${_st#*"$_nl"} ;; *) return 1 ;; esac
  # line 1: ten `|`-separated fields, the last the sentinel — a value that itself
  # holds a `|` shifts it, and the snapshot is refused
  S_now=${_s1%%|*}; _s1=${_s1#*|}; S_state=${_s1%%|*}; _s1=${_s1#*|}
  S_needs=${_s1%%|*}; _s1=${_s1#*|}; S_src=${_s1%%|*}; _s1=${_s1#*|}
  S_ats=${_s1%%|*}; _s1=${_s1#*|}; S_ts=${_s1%%|*}; _s1=${_s1#*|}
  S_prompted=${_s1%%|*}; _s1=${_s1#*|}; S_tas=${_s1%%|*}; _s1=${_s1#*|}
  S_noline=${_s1%%|*}; _s1=${_s1#*|}
  [ "$_s1" = '=snap=' ] || return 1
  case "$S_now" in ''|*[!0-9]*) return 1 ;; esac
  case "$S_noline" in 0|1) : ;; *) return 1 ;; esac
  return 0
}
# _snap_set <@option> — is it SET on the window (to anything, the empty string too)?
_snap_set() {
  case "$_nl$S_set$_nl" in *"$_nl$1 "*|*"$_nl$1$_nl"*) return 0 ;; esac
  return 1
}
# _slurp — the hook's stdin into $_in, once: what `$(cat)` gives. With a snapshot
# under bash (a Mac's `sh`) the first 8192 characters are read by the shell itself
# — a tool call's payload is usually smaller, and that many cost about what
# starting `cat` does — and only a longer one (or one holding a NUL) has `cat`
# read the rest. $_in_head is that first read.
_slurp() {
  [ "$_in_read" = 1 ] && return 0
  _in_read=1
  if [ "$_snap" = 1 ] && [ -n "${BASH_VERSION:-}" ]; then
    # shellcheck disable=SC3045  # bash only, and only under bash (the test above)
    if IFS= read -r -d '' -n 8192 _in_head 2>/dev/null; then
      _in="$_in_head$(exec cat 2>/dev/null)"
    else
      _in=$_in_head
    fi
    # `$(cat)` drops every trailing newline
    while :; do case "$_in" in *"$_nl") _in=${_in%"$_nl"} ;; *) break ;; esac; done
  else
    _in=$(cat 2>/dev/null)
  fi
}
if [ -z "$via" ] && [ "${FLEET_STATE_FAST:-1}" != 0 ]; then
  case "${1:-}" in busy|working)
    if [ -z "${FLEET_WT_PENDING:-}" ] || [ ! -f "$FLEET_WT_PENDING" ]; then
      _snap_take && _snap=1
    fi ;;
  esac
fi

# A turn ever taken (issue #4000): before any rule below may leave the state alone —
# an empty session (@prompt_track, never @prompted) is the idle reaper's to close.
if [ "${1:-}" = working ]; then
  if [ "$_snap" != 1 ] || [ "$S_prompted" != 1 ]; then
    tmux set-option -wq -t "$TMUX_PANE" @prompted 1 2>/dev/null; _wrote=1
  fi
fi

# The tree is still being checked out (issue #2237): dash-issue-session.sh opened
# this window on a worktree whose files fill in beside the agent's start, and
# FLEET_WT_PENDING is the marker holding the filler's pid. Every hook edge before
# the first turn's work — the first prompt (UserPromptSubmit) and each tool call
# (PreToolUse) — waits here until the marker is gone or its filler has died, at
# most 50 s (under the hook timeout). Afterwards it is one stat; unset, nothing.
if [ -z "$via" ] && [ -n "${FLEET_WT_PENDING:-}" ] && [ -f "$FLEET_WT_PENDING" ]; then
  _wn=0
  while [ -f "$FLEET_WT_PENDING" ] && [ "$_wn" -lt 500 ]; do
    _wp=$(cat "$FLEET_WT_PENDING" 2>/dev/null)
    case "$_wp" in ''|*[!0-9]*) break ;; esac
    kill -0 "$_wp" 2>/dev/null || break
    sleep 0.1; _wn=$((_wn + 1))
  done
fi

handoff_prev=''   # prior @claude_state, captured in the done branch (issue #330)
wstate=''         # what a clean Stop WRITES when it is not `done` (issue #1331: looping)
wwait=''          # WHY it is looping (issue #1370): @claude_wait, loop|bg|tool|human
wprev=''          # the @claude_wait already on the window (cleared when it lapses)

# @claude_needs — WHY this window is red (issues #640, #704):
#
#   ask   an open AskUserQuestion  → answerable from outside the pane
#                                    (bin/fleet-answer.sh / dash ⌃k)
#   perm  an open permission prompt → a human decision by design; nothing in the
#                                    fleet may press Yes for it (bin/fleet-permission.sh
#                                    reads it out of band, and can only ever press No)
#   blocked  the worker declared a blocker → read the issue and send a new prompt
#   ''    anything else (the classifier's WAITING/ERROR verdict, an unrecognised
#         Notification) — the historic, undifferentiated `needs`.
#
# #605 pushed this back as "you'd have to tail a transcript for every needs row".
# Mostly you don't — `ask` still arrives free on the PreToolUse tool_name — but the
# Notification leg DOES have to read one, and #656 is why. The wording was the
# original discriminator, and it cannot work: measured on Claude Code 2.1.272, an open
# AskUserQuestion fires the SAME Notification a blocked Bash call does —
#
#     {"hook_event_name":"Notification","message":"Claude needs your permission",
#      "notification_type":"permission_prompt", …}
#
# — so the `*permission*` match below overwrote the `ask` that PreToolUse had just
# stamped, and the dash showed `⊘` ("only a human can press this") on a question the
# operator could have answered from the dash with ⌃k. That is #640's whole value
# inverted, and it cost a real worker its turn on 2026-09-14.
#
# So the Notification leg asks the TRANSCRIPT what is pending — bin/fleet-pending-tool.sh,
# the same "tool_use with no tool_result" rule bin/fleet-answer.sh and
# bin/fleet-permission.sh already gate on. One python3 read, on the Notification path
# only (never the per-tool hot path), and it is the judgement the two tools that ACT
# on this stamp already use, so the dash can no longer disagree with them. Any
# failure (no python3, no transcript_path, unreadable file) falls back to the wording,
# i.e. exactly today's behaviour.
#
# FRESHNESS BY CONSTRUCTION: it is written on EVERY non-`leave` state write, so it
# can never outlive the @claude_state it describes. The other two writers of
# @claude_state (the spinner's stale-working demote, the native reconcile)
# clear it for the same reason. Readers consult it only while the state is `needs`.
sub=''
# …and WHAT it asks (issue #1951): @claude_needs_detail, the question's own words
# (bin/fleet_needs_detail.py — an AskUserQuestion's first question, a permission's
# `Bash: git push`), written in the SAME tmux call as @claude_needs, so it lives and
# dies with the subtype. fleet-alerts.sh puts it in the needs row's `detail`, which
# the client's bar and notification show. Only a needs path pays the python.
detail=''
_needs_detail() { _db=$(cd "$(dirname "$0")" 2>/dev/null && pwd) && [ -f "$_db/fleet_needs_detail.py" ] \
  && python3 "$_db/fleet_needs_detail.py" "$@" 2>/dev/null; }

case "${1:-}" in
  needs)
    # The Notification hook fires this path unconditionally, but Claude Code emits
    # a benign idle_prompt Notification ("Claude is waiting for your input") ~60s
    # after ANY session goes idle. Left unfiltered it flips every finished session
    # to needs+bell and re-flips the classifier's verdict — cry-wolf. Discriminate
    # on the payload (mirrors the AskUserQuestion stdin-inspection in 'busy'). 2.1.272
    # carries a structured `notification_type` beside `message` (#656), so the idle
    # leg matches EITHER spelling — the type survives a rewording of the message, and
    # the message covers CLIs older than the field. Neither matching ⇒ needs+bell,
    # the safe direction (an idle session rings, not a real prompt silently missed).
    # A benign idle prompt -> 'leave': DON'T write state, just drop the bell, so
    # whatever the Stop-hook classifier decided (done for finished, needs for a
    # real pending question) stays authoritative. A real permission/elicitation
    # prompt (and anything unrecognised) keeps needs+bell.
    # What the payload does NOT say is WHICH of the two `needs` this is — every
    # dialog arrives as `permission_prompt`, an AskUserQuestion included — so the
    # subtype is settled against the transcript below (#656). A payload we cannot
    # place at all costs the subtype (→ '' ⇒ today's plain `needs`), never the
    # state — the same fail-safe direction as the idle filter.
    sem="needs"
    if [ ! -t 0 ]; then
      _payload=$(cat 2>/dev/null)
      case "$_payload" in
        *'waiting for your input'*|*'"notification_type":"idle_prompt"'*)
          sem="leave"; set -- "leave" ;;   # idle_prompt: leave state as-is, no bell
        *permission*)
          # No `notification_type` alternative here: 2.1.272's value is literally
          # `permission_prompt`, so the substring already covers the structured form
          # (shellcheck SC2222 says so too). The idle leg above needs both spellings
          # because its message and its type share no substring.
          sub="perm" ;;                    # a dialog is open — WHICH one, the transcript says
      esac
      # …and the transcript overrules the wording. `permission_prompt` is what Claude
      # Code sends for an AskUserQuestion too (#656), so `perm` here is only ever a
      # first guess: if the newest tool_use still waiting for a result IS an
      # AskUserQuestion, this window is answerable from the dash and must say `ask`.
      # Nothing else can flip the guess — a pending Bash/Edit/anything keeps `perm`,
      # and an unresolvable transcript keeps it too (fail-safe: the wording's answer).
      if [ "$sub" = perm ]; then
        _tp=$(printf '%s' "$_payload" \
          | sed -n 's/.*"transcript_path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | sed -n 1p)
        if [ -n "$_tp" ]; then
          _bin0=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
          if [ -n "$_bin0" ] && [ -f "$_bin0/fleet-pending-tool.sh" ]; then
            case "$(sh "$_bin0/fleet-pending-tool.sh" "$_tp" 2>/dev/null)" in
              AskUserQuestion) sub="ask" ;;
            esac
          fi
          detail=$(_needs_detail transcript "$_tp")
        fi
      fi
    fi
    ;;
  blocked)
    # The worker's OWN red (issue #704): the `ask` tool's blocked rail — "put the
    # question on the record, then set the window red". Not a hook verb: the worker
    # runs it from its Bash tool, and that is exactly why it needs its own subtype.
    # A plain `needs` here lived for ONE hook edge (measured on an isolated socket):
    # the same Bash call's PostToolUse wrote `working` over it, Stop wrote `done`,
    # and whether the dash ever showed red again was up to the screen classifier.
    # `blocked` is the subtype the sticky rule below keys on. It rings, like every
    # other `needs` the operator has to act on.
    sem="needs"; sub="blocked"; set -- blocked bell
    ;;
  done)
    sem="done"
    _stop_payload=''
    [ -t 0 ] || _stop_payload=$(cat 2>/dev/null)
    # Auto-handoff (issue #330): capture the PRIOR state BEFORE the write below
    # overwrites @claude_state — the nudge must not hijack a pane that stopped in
    # a needs-attention state (an open operator question). Only the Stop hook
    # passes 'done', so this one extra read never touches the per-tool hot path.
    handoff_prev=$(tmux display-message -p -t "$TMUX_PANE" '#{@claude_state}|#{@claude_needs}|#{@claude_state_src}|#{@cc_session_id}|#{@claude_wait}' 2>/dev/null)
    wprev=${handoff_prev##*|}; _dlg=${handoff_prev#*|}; _dlg=${_dlg%|*}; handoff_prev=${handoff_prev%%|*}
    # A turn that ended while the window is still WAITING on something: the pane is
    # idle but NOT finished, so it is stamped `looping` (↻) instead of `done` (✓) —
    # the reapers retain its native activity. @claude_wait says
    # on what (bin/fleet-lib.sh fleet_window_wait):
    #   loop      a Loop is pending (issue #1331): the agent scheduled its own next
    #             round (ScheduleWakeup / CronCreate → @loop, by the PostToolUse hook;
    #             backfilled from the transcript for a session that scheduled it
    #             before the hook existed) or a fleet-loop.py ledger holds one;
    #   bg        its agent still owns a Bash-tool job (a run_in_background command).
    #   tool      a fleet tool call it made is still running (issue #1880): Claude
    #             Code moves an MCP call past 120 s to a background task and the
    #             turn ends before the `await` / `pr_verdict --wait` answers — the
    #             fleet's MCP server still has the tool's subprocess under it.
    # Only the WRITTEN state changes: everything below keyed on a clean Stop
    # (`sem=done`) still runs. The transcript comes off the Stop payload; the mod's
    # report (`--via mod`) has none, and never needs the backfill (it writes @loop).
    _lbin=$(cd "$(dirname "$0")" && pwd)
    _tp=$(printf '%s' "$_stop_payload" \
      | sed -n 's/.*"transcript_path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | sed -n 1p)
    # A dialog still open is not the end of anything (issue #2958). An
    # AskUserQuestion — or a permission prompt — the hooks said is open
    # (needs/ask · needs/perm) stays `needs` through a Stop (or the mod's
    # turn.complete) that arrives while the transcript still holds it unanswered:
    # a driver asking from inside a /loop wake used to read `looping` here for
    # seven hours, and nobody went to answer it. Its answer's PostToolUse writes
    # `working`, the next Stop the `looping`/`done` it is. The agent's own word
    # (7501) is not second-guessed; an unreadable transcript changes nothing.
    case "$handoff_prev/$_dlg" in
      needs/ask\|hook\|*|needs/ask\|\|*|needs/perm\|hook\|*|needs/perm\|\|*)
        _dsid=${_dlg##*|}; _dtp=$_tp
        if [ -z "$_dtp" ] && [ -n "$_dsid" ]; then
          for _f in "$HOME/.claude/projects"/*/"$_dsid".jsonl; do [ -f "$_f" ] && { _dtp=$_f; break; }; done
        fi
        if [ -n "$_dtp" ] && [ -f "$_dtp" ] && [ -f "$_lbin/fleet-pending-tool.sh" ]; then
          _dpend=$(sh "$_lbin/fleet-pending-tool.sh" "$_dtp" 2>/dev/null)
          case "${_dlg%%|*}/$_dpend" in
            ask/AskUserQuestion|perm/?*) sem="leave"; set -- leave ;;
          esac
        fi ;;
    esac
    if [ "$sem" = 'done' ]; then
      wwait=$(bash -c '. "$1/fleet-lib.sh"; fleet_stop_wait "$2" "$3"' stop-wait \
                "$_lbin" "$TMUX_PANE" "$_tp" 2>/dev/null </dev/null) || wwait=''
      [ -n "$wwait" ] && wstate=looping
    fi
    ;;
  busy)
    # PreToolUse heartbeat = working, EXCEPT the AskUserQuestion tool: it opens a
    # blocking multiple-choice popup mid-turn, so without this the window would
    # masquerade as 'working' the whole time it is really waiting on the user. A
    # Notification DOES follow (~60s later, as `permission_prompt` — #656 measured it;
    # the older note here said none fired), but this stamp is what makes the window
    # red IMMEDIATELY, and the `needs` branch above is careful to keep its `ask`.
    # PreToolUse is the only caller that passes 'busy'; its stdin JSON carries the
    # tool_name. PostToolUse (arg 'working') fires when the user answers -> working.
    sem="working"
    if [ ! -t 0 ]; then
      _slurp; _payload=$_in
      case "$_payload" in
        *'"tool_name":"AskUserQuestion"'*|*'"tool_name": "AskUserQuestion"'*)
          sem="needs"; sub="ask"; set -- needs bell; _snap=0
          detail=$(printf '%s' "$_payload" | _needs_detail payload) ;;
      esac
    fi
    ;;
  needs7501)
    # The agent says it is blocked (OSC 7501 state=blocked): its kind is the
    # subtype (permission → perm, question → ask, auth → auth — issue #2538 —,
    # anything else → ''), its msg the
    # question in its own words — the same @claude_needs / _detail pair the hooks
    # derive from a payload. fleet-status-7501.py is the only caller.
    sem="needs"; sub=${2:-}
    case "$sub" in perm|ask|auth) ;; *) sub='' ;; esac
    detail=$(printf '%s' "${3:-}" | cut -c1-200)
    ;;
  exited)
    # The agent says it hit an error (OSC 7501 state=error): the window reads as
    # the wrapper's `exited`. Only `--via 7501` may write it.
    sem="exited"
    ;;
  ask)
    # An open AskUserQuestion, said by the mod (issue #1336) at the call itself —
    # the same needs/ask the PreToolUse `busy` leg derives from its payload. The
    # mod hands the call as that payload's shape on stdin (issue #1951) for its words.
    sem="needs"; sub="ask"
    [ ! -t 0 ] && detail=$(_needs_detail payload)
    ;;
  *)     sem="working" ;;   # PostToolUse / prompt submitted
esac

# ── A first turn that never reached the model is not `done` (T646) ───────────
# A session opened on a hub task (@task) whose first turn ended with no assistant
# line at all — Claude Code answered it itself (「Unknown command: /fleet-epic-run」:
# a plugin command's bare name) — handed in nothing: as `done` the panel filed a
# driver that never started under 做完待收, and nobody looked. It reads `needs`
# (subtype `nostart`, the words Claude Code said) and rings, whichever writer says
# `done` (Stop, the mod, OSC 7501). Once the transcript holds an assistant line the
# window is stamped @task_started and this costs one tmux read; no @task, or no
# transcript yet (an agent's `idle` before its seed lands): nothing changes.
if [ "$sem" = 'done' ] && [ -z "$wstate" ]; then
  _ft=$(tmux display-message -p -t "$TMUX_PANE" '#{@task}|#{@task_started}|#{@cc_session_id}' 2>/dev/null)
  _ftask=${_ft%%|*}; _fr=${_ft#*|}; _fstarted=${_fr%%|*}; _fsid=${_fr#*|}
  if [ -n "$_ftask" ] && [ "$_fstarted" != 1 ]; then
    _ftp=${_tp:-}
    if [ -z "$_ftp" ] && [ -n "$_fsid" ]; then
      for _f in "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects"/*/"$_fsid".jsonl; do [ -f "$_f" ] && { _ftp=$_f; break; }; done
    fi
    if [ -n "$_ftp" ] && [ -f "$_ftp" ]; then
      _fwhy=$(_needs_detail nostart "$_ftp"); _frc=$?
      case "$_frc" in
        0) sem="needs"; sub="nostart"; detail="首轮没进模型：${_fwhy}"; set -- needs bell ;;
        3) tmux set-window-option -t "$TMUX_PANE" @task_started 1 2>/dev/null ;;
      esac
    fi
  fi
fi

# ── @task_line: the session's first sentence (issue #2359) ───────────────────
# A session bound to no issue has nothing that says what it is about: its name is
# `我的会话` / `scratch-N`. Its first prompt does — so the first UserPromptSubmit
# stamps it, cleaned (control characters → one space, at most 40 characters), and
# the sidebar, `fleet ls` and the node's inventory (`title=`) show it beside the
# name. Rides the `working` entry every installed hook table already calls, told
# apart on the payload's own hook_event_name. Once stamped this is the same one
# tmux read the blocked check below makes; until then a PostToolUse pays a `cat`
# (a session's first event is its first prompt, so that is a turn at most).
_hp=''; _hp_read=0
# (the snapshot says whether the line is empty: S_noline, tmux's own comparison)
if [ "$_snap" = 1 ]; then _noline=$S_noline; else _noline=''; fi
if [ -z "$via" ] && [ "${1:-}" = working ] && [ ! -t 0 ] \
   && { [ "$_noline" = 1 ] || { [ -z "$_noline" ] \
        && [ -z "$(tmux display-message -p -t "$TMUX_PANE" '#{@task_line}' 2>/dev/null)" ]; }; }; then
  _slurp; _hp=$_in; _hp_read=1
  case "$_hp" in *UserPromptSubmit*)
    # the first prompt: python, a rename, a hub record — nothing here is per tool
    _snap=0; _wrote=1
    _tl=$(printf '%s' "$_hp" | python3 -c '
import json, re, sys
try:
    d = json.load(sys.stdin)
except ValueError:
    sys.exit(0)
p = d.get("prompt") if isinstance(d, dict) and d.get("hook_event_name") == "UserPromptSubmit" else None
if isinstance(p, str):
    p = re.sub(r"\s+", " ", re.sub(r"[\x00-\x1f\x7f]", " ", p)).strip()
    # a message from another session (T493): its words, never its envelope —
    # \x01<sender>\x01<words> for the shell to say 「来自 X：…」 in the login'"'"'s language
    m = re.match(r"<cross-session-message\b([^>]*)>\s*(.*)", p)
    if m:
        who = re.search(r"from-name=\"([^\"]*)\"", m.group(1))
        who = (who.group(1) if who else "").replace("\x01", " ").strip()[:16] or "?"
        p = m.group(2).replace("</cross-session-message>", "").strip()
        n = max(8, 36 - len(who))
        p = p if len(p) <= n else p[:n - 1].rstrip() + "…"
        sys.stdout.write(("\x01" + who + "\x01" + p) if p else "")
        sys.exit(0)
    sys.stdout.write(p if len(p) <= 40 else p[:39].rstrip() + "…")
' 2>/dev/null)
    _soh=$(printf '\001'); _tpeer=0
    case "$_tl" in "$_soh"*)
      _tpeer=1
      _tw=${_tl#?}; _tb=${_tw#*"$_soh"}; _tw=${_tw%%"$_soh"*}
      _tl=$(sh "$(cd "$(dirname "$0")" 2>/dev/null && pwd)/fleet-ui-lang.sh" t view_from_fmt "$_tw" "$_tb" 2>/dev/null)
      [ -n "$_tl" ] || _tl="来自 ${_tw}：${_tb}" ;;
    esac
    [ -n "$_tl" ] && tmux set-window-option -t "$TMUX_PANE" @task_line "$_tl" 2>/dev/null
    # A blank new session (T652, EPIC T651 C1) opened on a placeholder name
    # (`@title_pending`, 「新会话」): its first prompt's first line (≤30 characters)
    # becomes the window's name, its @task_line and its hub record's title — once
    # (the stamp goes; the hub compares on the placeholder). A message from another
    # session renames nothing.
    # Persist the same bounded first line the inventory displays (also for web
    # and no-repo sessions without a placeholder). The ID's manual name wins.
    if [ "$_tpeer" = 0 ] && [ -n "$_tl" ] && [ -z "$(tmux display-message -p -t "$TMUX_PANE" '#{@issue}#{@task}' 2>/dev/null)" ]; then
      python3 "$(cd "$(dirname "$0")" 2>/dev/null && pwd)/fleet_id.py" title-window \
        --window "$TMUX_PANE" --title "$_tl" --source auto >/dev/null 2>&1 || :
    fi
    _tp=$(tmux display-message -p -t "$TMUX_PANE" '#{@title_pending}' 2>/dev/null)
    [ "$_tpeer" = 0 ] && [ -n "$_tl" ] || _tp=''
    if [ -n "$_tp" ]; then
      tmux set-window-option -u -t "$TMUX_PANE" @title_pending 2>/dev/null
      _t1=$(printf '%s' "$_hp" | python3 -c '
import json, re, sys
try:
    p = json.load(sys.stdin).get("prompt") or ""
except (ValueError, AttributeError):
    sys.exit(0)
line = next((l for l in (re.sub(r"[\x00-\x08\x0b-\x1f\x7f]", " ", x).strip() for x in str(p).splitlines()) if l), "")
line = re.sub(r"\s+", " ", line)
sys.stdout.write(line if len(line) <= 30 else line[:29].rstrip() + "…")
' 2>/dev/null)
      if [ -n "$_t1" ]; then
        python3 "$(cd "$(dirname "$0")" 2>/dev/null && pwd)/fleet_id.py" name-window \
          --window "$TMUX_PANE" --title "$_t1" --source auto >/dev/null 2>&1 || _t1=''
        [ -n "$_t1" ] && tmux set-window-option -t "$TMUX_PANE" @task_line "$_t1" 2>/dev/null
        _tk=$(tmux display-message -p -t "$TMUX_PANE" '#{@task}' 2>/dev/null)
        [ -n "$_t1" ] || _tk=''
        # The binding can be a display code or UUID as well as legacy T<n>.
        # fleet-task-record.sh owns address validation and hub resolution.
        if [ -n "$_tk" ]; then
          ( bash "$(cd "$(dirname "$0")" 2>/dev/null && pwd)/fleet-task-record.sh" retitle "$_tk" \
              --from "$_tp" --title "$_t1" </dev/null >/dev/null 2>&1 & )
        fi
      fi
    fi ;;
  esac
fi

# ── @agent_cwd: where the agent works right now (issue #3183) ───────────────
# Claude Code never chdirs its own process: a Bash `cd` moves only the cwd it
# keeps, which every hook payload carries (`cwd`). So the PostToolUse of a Bash
# call stamps it on the window, and a shell opened beside the session (the 看台's
# ⌃\, fleet_view.agent_dir / fleet-remote-view.sh shell-here) starts there —
# pane_current_path would only ever say the launch directory. Rides the `working`
# entry every installed hook table already calls; the payload read here is the
# copy the blocked check below parses. A Bash call only, one tmux write, no parse
# beyond the first `"cwd"` (it precedes tool_input in Claude Code's payload).
if [ -z "$via" ] && [ "${1:-}" = working ] && [ ! -t 0 ]; then
  [ "$_hp_read" = 1 ] || { _slurp; _hp=$_in; _hp_read=1; }
  case "$_hp" in *UserPromptSubmit*)
    # The Python reader checks the root event, so tool text mentioning the
    # hook does not invalidate the report made by that very tool call.
    _snap=0; _wrote=1
    printf '%s' "$_hp" | python3 "$(dirname "$0")/fleet_session_gate.py" prompt-input >/dev/null 2>&1 ;;
  esac
  case "$_hp" in *'"tool_name":"Bash"'*|*'"tool_name": "Bash"'*)
    # The first `"cwd"` of the payload, by the shell itself when it stands whole in
    # the first 1024 characters of the snapshot's read (bash strips a prefix in time
    # that grows with the square of where it ends: 28 ms at 8000 characters, nothing
    # at the 150 Claude Code writes it at) and is plain ASCII with no quote,
    # backslash or control character to argue about; anything else is awk's answer,
    # as before.
    _cwd=''; _cwd_ok=0
    if [ "$_snap" = 1 ] && [ -n "$_in_head" ]; then
      # (eval: a substring is bash's, and dash refuses to even parse one)
      eval '_ch=${_in_head:0:1024}'
      # shellcheck disable=SC2154  # _ch is set by the eval above
      case "$_ch" in *'"cwd"'*)
        _cs=${_ch#*'"cwd"'}
        while :; do case "$_cs" in ' '*|'	'*) _cs=${_cs#?} ;; *) break ;; esac; done
        case "$_cs" in :*)
          _cs=${_cs#:}
          while :; do case "$_cs" in ' '*|'	'*) _cs=${_cs#?} ;; *) break ;; esac; done
          case "$_cs" in \"*\"*)
            _cs=${_cs#\"}; _cs=${_cs%%\"*}
            case "$_cs" in ''|*[!A-Za-z0-9/._@+,=:~\ -]*) : ;; *) _cwd=$_cs; _cwd_ok=1 ;; esac ;;
          esac ;;
        esac ;;
      esac
    fi
    if [ "$_cwd_ok" != 1 ]; then
      _cwd=$(printf '%s\n' "$_hp" | awk '{ i = index($0, "\"cwd\""); if (!i) next
        s = substr($0, i + 5); if (!sub(/^[ \t]*:[ \t]*"/, "", s)) exit
        j = index(s, "\""); if (j > 1) print substr(s, 1, j - 1); exit }')
    fi
    case "$_cwd" in /*) case "$_cwd" in *\\*) ;; *)
      # the value it already holds is not written again
      if [ "$_snap" != 1 ] || [ "$S_cwd" != "$_cwd" ]; then
        tmux set-window-option -t "$TMUX_PANE" @agent_cwd "$_cwd" 2>/dev/null; _wrote=1
      fi ;; esac ;; esac ;;
  esac
fi

# ── `blocked` is STICKY (issue #704) ─────────────────────────────────────────
# Every write that is the ordinary traffic of ONE turn — PreToolUse → working,
# PostToolUse → working, Stop → done — leaves a `blocked` pane exactly as it is.
# The charter tells a blocked worker to comment, stamp, report to its parent and
# stop; each of those is a tool call with a `working` on either side of it and a
# `done` at the end, so without this rule the red was gone before the worker had
# finished saying why. What DOES clear it is a new prompt (UserPromptSubmit): the
# operator's answer relayed by the issue bridge, a message typed at the pane — the
# one event that means someone engaged. (A message that was NOT the answer, a
# `[child-report]` say, clears it too; the charter tells a still-blocked worker to
# re-stamp before it stops.) The other `needs` writers are NOT held back: a live
# dialog (a Notification's `perm`, an AskUserQuestion's `ask`) outranks a declaration
# made earlier, and both of those re-settle against the transcript.
#
# PostToolUse and UserPromptSubmit arrive with the same argument (`working` — the
# hook table is installed, and an older install must keep clearing), so the prompt
# is told apart on the hook's own stdin (`hook_event_name`), parsed ONLY once the pane
# is known to be blocked. The ordinary per-tool path pays one tmux read, no JSON parse.
# @claude_state_ts is left alone with the state, so the dash's "Nm ago" is how long
# the worker has been blocked. The spinner's reconcile
# honours the subtype the same way (they skip it; only `dead` clears it).
case "$sem" in
  working|done)
    if [ "$_snap" = 1 ]; then _bcur="$S_state/$S_needs"
    else _bcur=$(tmux display-message -p -t "$TMUX_PANE" '#{@claude_state}/#{@claude_needs}' 2>/dev/null); fi
    if [ "$_bcur" = needs/blocked ]; then
      _ev=''; _snap=0
      # `busy` (PreToolUse) already drained its stdin above and is never a prompt.
      if [ "$sem" = working ] && [ "${1:-}" != busy ] && [ ! -t 0 ]; then
        # Parse the root field: JSON whitespace and a nested tool result mentioning
        # UserPromptSubmit must not change the meaning. Unreadable input stays red.
        # (the @task_line read above may have drained it already: parse its copy)
        if [ "$_hp_read" = 1 ]; then
          _ev=$(printf '%s' "$_hp" | python3 -c 'import json, sys; print(json.load(sys.stdin).get("hook_event_name", ""))' 2>/dev/null)
        else
          _ev=$(python3 -c 'import json, sys; print(json.load(sys.stdin).get("hook_event_name", ""))' 2>/dev/null)
        fi
      fi
      [ "$_ev" = UserPromptSubmit ] || sem="leave"
    fi ;;
esac

# ── ONE primary source (issue #2537, EPIC #2535 C2) ──────────────────────────
# The agent's own report (OSC 7501, `--via 7501`) outranks the hooks, the hooks
# outrank the guessers. While the agent has spoken within FLEET_STATE_PRIMARY_SECS
# (120; 0 = never hold) — @agent_status_ts fresh and its last word not the relay's
# `exited` — a hook's write does not change the state it said: a PreToolUse
# `working` on a permission dialog the agent reported as blocked, a Stop `done`
# that races its `working`. HELD writes nothing to the state trio, but everything
# keyed on the verb below still runs (a Stop's transfer release, the parent re-ask).
# Two hook writes are never held: the worker's own `blocked` (a declaration, not
# a reading), and the new prompt that clears one. Inline copy of
# fleet_primary_fresh (bin/fleet-lib.sh) — KEEP IN SYNC.
# And a lower writer whose value is what the window already says leaves the
# higher LABEL on it: a hook's per-tool `working` during the agent's own
# `working` is no change of source.
held=''
keep_src=''
if [ "$sem" != leave ] && [ "$src" != 7501 ]; then
  if [ "$_snap" = 1 ]; then _pv="$S_ats|$S_state/$S_needs|$S_src|$S_status"
  else _pv=$(tmux display-message -p -t "$TMUX_PANE" '#{@agent_status_ts}|#{@claude_state}/#{@claude_needs}|#{@claude_state_src}|#{@agent_status}' 2>/dev/null); fi
  _pts=${_pv%%|*}; _pr=${_pv#*|}; _pcur=${_pr%%|*}; _pr=${_pr#*|}; _psrc=${_pr%%|*}
  _pmax=${FLEET_STATE_PRIMARY_SECS:-120}
  case "$_pmax" in ''|*[!0-9]*) _pmax=120 ;; esac
  _pfresh=0
  case "$_pts" in
    ''|*[!0-9]*) : ;;
    *) case "$_pv" in *'"state":"exited"'*) : ;;
         *) if [ "$_pmax" -gt 0 ]; then
              if [ "$_snap" = 1 ]; then _pnow=$S_now; else _pnow=$(date +%s); fi
              [ $(( _pnow - _pts )) -lt "$_pmax" ] && _pfresh=1
            fi ;;
       esac ;;
  esac
  if [ "$_pfresh" = 1 ] && [ "${1:-}" != blocked ] && [ "${_ev:-}" != UserPromptSubmit ]; then
    held=1
  elif [ "$_pcur" = "${wstate:-$sem}/$sub" ]; then
    case "$_psrc/$src" in 7501/*|hook/classifier) keep_src=1 ;; esac
  fi
fi

# 'leave' (benign idle_prompt, or a `blocked` pane mid-turn) intentionally writes
# nothing — it preserves the existing @claude_state and its timestamp so the
# classifier (or the worker's own declaration) stays authoritative.
if [ "$sem" != "leave" ] && [ -z "$held" ]; then
  # Every writer using this hook participates, including old hook tables. The
  # marker only changes when a shared idle observer has provisioned it.
  _idle_lib="${0%/*}/fleet-idle-activity.sh"
  if [ -f "$_idle_lib" ]; then
    # shellcheck source=/dev/null
    . "$_idle_lib"
    # the window counter's identity, from the snapshot's row: the same words
    # fleet_idle_window_activity makes of its own read
    if [ "$_snap" = 1 ] && [ -z "${_fiw_identity:-}" ]; then
      case "${S_idrow%%|*}" in
        =worker) _fiw_identity=${S_idrow#*|} ;;
        =*|home|plan|dash|backlog) _fiw_identity=- ;;
        *) _fiw_identity=${S_idrow#*|} ;;
      esac
    fi
    fleet_idle_activity
    fleet_idle_window_activity
  fi
  # What the window said BEFORE this write — only with the cross-machine hub on
  # (issue #1481, below): the nudge is for a CHANGE, and a per-tool `working`
  # re-stamp is not one. Off, no extra fork.
  _hubprev=''
  if [ "${CCQUOTA_FLEET:-0}" = 1 ]; then
    if [ "$_snap" = 1 ]; then _hubprev="$S_state/$S_needs"
    else _hubprev=$(tmux display-message -p -t "$TMUX_PANE" '#{@claude_state}/#{@claude_needs}' 2>/dev/null); fi
  fi
  # Nothing to write (the per-tool road, above): every option the write below sets
  # already holds that value, in this very second, and nothing it clears is set.
  _same=0
  if [ "$_snap" = 1 ] && [ "$_wrote" = 0 ] && [ "$sem" = working ] && [ -z "$wstate" ] \
     && [ -z "$sub" ] && [ -z "$detail" ] \
     && [ "$S_state" = working ] && [ -z "$S_needs" ] && [ "$S_ts" = "$S_now" ] \
     && { [ -n "$keep_src" ] || [ "$S_src" = "$src" ]; } \
     && { [ "$src" = classifier ] || [ "$S_tas" = working ]; } \
     && _snap_set @claude_state && _snap_set @claude_state_ts && _snap_set @claude_needs \
     && _snap_set @claude_state_src && { [ "$src" = classifier ] || _snap_set @turn_activity_state; } \
     && ! _snap_set @agent_transfer_ready && ! _snap_set @sleep_evidence \
     && ! _snap_set @claude_needs_detail; then
    _same=1
  fi
  # A tool, new prompt, or needs-attention event invalidates the previous Stop.
  # In particular, a typing hold must not let a later stale `done` stamp reuse it.
  _write_state() {
    set --
    if [ "$sem" != "done" ]; then
      set -- set-window-option -qu -t "$TMUX_PANE" @agent_transfer_ready \; \
             set-window-option -qu -t "$TMUX_PANE" @sleep_evidence \;
    fi
    set -- "$@" set-window-option -t "$TMUX_PANE" @claude_state "${wstate:-$sem}"
  # …and who said it (issue #2537): the label the rule above ranks.
    [ -n "$keep_src" ] || set -- "$@" \; set-window-option -t "$TMUX_PANE" @claude_state_src "$src"
  # the `needs` subtype, ALWAYS written beside the state it qualifies (issue #640):
  # a working/done write clears it, so no reader can ever pair a fresh state with a
  # stale reason.
  # …and its question (issue #1951), in the same call: unset when there is none,
  # so a window that never asked carries exactly the options it always did.
    set -- "$@" \; set-window-option -t "$TMUX_PANE" @claude_needs "$sub"
    if [ -n "$detail" ]; then
      set -- "$@" \; set-window-option -t "$TMUX_PANE" @claude_needs_detail "$detail"
    else
      set -- "$@" \; set-window-option -qu -t "$TMUX_PANE" @claude_needs_detail
    fi
  # …and WHY a Stop wrote `looping` (issue #1370) beside it; only a Stop decides it,
  # and a window that waits on nothing carries no option at all.
    if [ "$sem" = 'done' ]; then
      if [ -n "$wwait" ]; then set -- "$@" \; set-window-option -t "$TMUX_PANE" @claude_wait "$wwait"
      elif [ -n "$wprev" ]; then set -- "$@" \; set-window-option -qu -t "$TMUX_PANE" @claude_wait; fi
    fi
  # Only a completed native turn advances conversation order. Prompt/tool,
  # attention, classifier and lifecycle writes never count as a completed turn.
    if [ "$src" != classifier ]; then
      case "$sem" in working|done|needs)
        set -- "$@" \; set-window-option -t "$TMUX_PANE" @turn_activity_state "${wstate:-$sem}"
        # …and not the turn the fleet's own stop cut short: fleet-worker-stop.sh
        # (archive's stop, a task stop, a move) stamps @wrap_quiet before its
        # Escape + /exit, and the Stop that interrupt fires is no new activity —
        # counted, it lands after the archive and the hub un-archives the session
        # it just hid (an archive that takes two tries). Read by tmux in the same
        # call, so a stop that begins mid-hook is never missed.
        if [ "$sem" = 'done' ]; then
          set -- "$@" \; if-shell -F -t "$TMUX_PANE" '#{!=:#{@wrap_quiet},1}' \
            "set-window-option -t '$TMUX_PANE' @turn_activity_at $(date +%s)"
        fi ;;
      esac
    fi
  # last-activity stamp (drives the dashboard's "Nm ago" column).
    if [ "$_snap" = 1 ]; then _wts=$S_now; else _wts=$(date +%s); fi
    tmux "$@" \; set-window-option -t "$TMUX_PANE" @claude_state_ts "$_wts" 2>/dev/null
  }
  [ "$_same" = 1 ] || _write_state
  # A task session's turn that ended (done) or waits on a person (needs) goes on
  # its ID ledger — the hub tells the task's dispatcher, once per state (task
  # T9AQ). Backgrounded; the script itself skips a window with no @task.
  case "${wstate:-$sem}" in
    done|needs)
      [ -f "${0%/*}/fleet_task_notify.py" ] \
        && (python3 "${0%/*}/fleet_task_notify.py" turn --pane "$TMUX_PANE" --state "${wstate:-$sem}" \
              --transcript "${_tp:-}" </dev/null >/dev/null 2>&1 &) ;;
    looping)
      # a Stop on a wait: re-asked for a while, the turn written if it clears
      [ "$sem" = 'done' ] && [ -f "${0%/*}/fleet_task_notify.py" ] \
        && (python3 "${0%/*}/fleet_task_notify.py" settle --pane "$TMUX_PANE" </dev/null >/dev/null 2>&1 &) ;;
  esac
  # Web sessions continue at a clean boundary even after their page closes
  # (T943). The shared gate judges the native error; this hook authorizes no
  # exit and never waits for a transfer. Old installs without it keep working.
  if { [ "$sem" = 'done' ] || [ "$sem" = 'exited' ] || [ "$sem" = 'needs' ]; } && [ -f "${0%/*}/fleet_session_fallback.py" ]; then
    _quota_web=$(tmux display-message -p -t "$TMUX_PANE" '#{@session_origin}|#{@cc_agent}|#{@fleet_id}' 2>/dev/null)
    case "$_quota_web" in
      web\|claude\|*)
        _quota_fid=${_quota_web##*|}
        (unset TMUX_PANE; python3 "${0%/*}/fleet_session_gate.py" status --fid "$_quota_fid") </dev/null >/dev/null 2>&1 &
        ;;
    esac
  fi
  command -v fleet_idle_activity >/dev/null 2>&1 && fleet_idle_activity
  command -v fleet_idle_window_activity >/dev/null 2>&1 && fleet_idle_window_activity
  # Wake the spinner (issue #887). It re-reads a QUIET fleet's windows only ~1/s;
  # this marker — `<socket path>.dirty`, beside tmux's own socket, the one path the
  # daemon and this pane are guaranteed to agree on — gets the change drawn on its
  # next tick instead. A builtin redirection: no fork on the per-tool hot path.
  _sockp=${TMUX%%,*}
  [ -n "$_sockp" ] && : > "$_sockp.dirty" 2>/dev/null
  # …and the cross-machine hub (issue #1481): touch the login's nudge file so the
  # ccquota agent reports this window NOW instead of on its next 5 s beat. Only
  # when the state actually changed. Inline copy of fleet_hub_nudge() in
  # bin/fleet-lib.sh (this script is `sh` and cannot source it) — KEEP IN SYNC.
  if [ "${CCQUOTA_FLEET:-0}" = 1 ] && [ "$_hubprev" != "${wstate:-$sem}/$sub" ]; then
    : > "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/global/hub-nudge" 2>/dev/null
  fi
  # Publish after inventory invalidation too (#4357): a woken list must not
  # reuse the pre-change inventory. The same channel broadcasts to all waiters.
  [ "$_same" = 1 ] || tmux wait-for -S fleet-state-changed 2>/dev/null
fi

# The mod's write ends here (issue #1336): the rest belongs to the Stop hook.
# So does the agent's own report (issue #2536).
[ -n "$via" ] && exit 0

# ── What this Stop still does for a context change ───────────────────────────
# The automatic context layer is retired: this Stop no longer blocks a turn at
# FLEET_AUTO_HANDOFF_PCT / _TOKENS (the handoff nudge), asks for a recovery map and
# has `/compact` sent at FLEET_COMPACT_PREP_PCT / _TOKENS (capped by
# FLEET_COMPACT_MAX), or warns the hub pane at the handoff line
# (FLEET_HUB_CTX_ACTION). The native agent owns compaction; the fleet keeps the
# bookkeeping around it (bin/precompact-hook.sh, bin/refocus-hook.sh) and the
# manual /fleet-handoff. A conf that still sets one of those keys is not read
# here: `fleet-conf.sh migrate` comments the line out and fleet-doctor's `handoff`
# row says so. Only 'done' (the Stop hook) reaches here.
if [ "$sem" = "done" ]; then
  # @cc_agent: the completion leg below reads it too.
  _agent=$(tmux display-message -p -t "$TMUX_PANE" '#{@cc_agent}' 2>/dev/null)
  # Explicit cross-agent handoff: only this Stop may release the detached waiter.
  # A stale `done` stamp or spinner demotion is NOT proof the arming turn ended.
  _transfer_until=$(tmux display-message -p -t "$TMUX_PANE" '#{@agent_transfer_pending_until}' 2>/dev/null)
  case "$_transfer_until" in ''|*[!0-9]*) _transfer_until=0 ;; esac
  if [ "$_transfer_until" -gt "$(date +%s)" ]; then
    _transfer_request=$(tmux display-message -p -t "$TMUX_PANE" '#{@agent_transfer_request}' 2>/dev/null)
    if [ -n "$_transfer_request" ]; then
      [ "$handoff_prev" = needs ] || tmux set-window-option -t "$TMUX_PANE" @agent_transfer_ready "$_transfer_request" 2>/dev/null
    fi
  fi
fi

[ "${2:-}" = "bell" ] && printf '\a' > /dev/tty 2>/dev/null

# A child that stopped before ship must still wake its parent once (#565).
# Keep this off the per-tool path and bound the complete report process tree;
# stdout belongs to Stop's JSON response, so reports never print into it.
if [ "$sem" = "done" ] && [ "$handoff_prev" != "looping" ] && [ -z "$wstate" ]; then
  _origin=$(tmux display-message -p -t "$TMUX_PANE" '#{@origin}' 2>/dev/null)
  # Both key shapes (issue #1511): the bare `issue-<N>` / `scratch-<N>` and the
  # repo-qualified `<slug>:issue-<N>` / `<slug>:scratch-<N>` a fleet hosting 2+ repos
  # stamps (#789). Matching the bare shape alone let a monorepo child stop in
  # silence — no `stopped` row in its parent's ledger, the parent's fleet-await left
  # to its stall ladder — while fleet-report-parent.sh itself read the qualified key fine.
  case "$_origin" in issue-*|scratch-*|?*:issue-*|?*:scratch-*)
    _bin=$(cd "$(dirname "$0")" && pwd)
    bash -c '. "$1/fleet-lib.sh"; fleet_timebox 10 bash "$1/fleet-report-parent.sh" --state stopped --only-once --win "$2"' \
      report-stop "$_bin" "$TMUX_PANE" >/dev/null 2>&1 || : ;;
  esac
fi

# The pane's OWN session id (issue #1296) — what crash-restore resumes, instead of
# guessing "newest transcript in the worktree" (which a helper `claude -p` can be).
# SessionStart stamps it too (handoff-latch-reset-hook.sh); this Stop leg reaches
# CLIs started before that hook existed. Only a well-formed id is written.
if [ "$sem" = 'done' ] && [ -n "${_stop_payload:-}" ]; then
  _sid=$(printf '%s' "$_stop_payload" | python3 -c 'import json,sys; v=json.load(sys.stdin).get("session_id"); print(v if isinstance(v,str) else "")' 2>/dev/null)
  case "$_sid" in *[!0-9a-fA-F-]*) _sid="" ;; esac
  case "$_sid" in
    ????????-????-????-????-????????????)
      tmux set-window-option -t "$TMUX_PANE" @cc_session_id "$_sid" 2>/dev/null ;;
  esac
fi

# A separate native proof, never populated by screen classifiers or stale-working
# reconciliation. Reusing this installed hook also reaches already-running CLIs.
if [ "$sem" = 'done' ] && [ -n "${_stop_payload:-}" ]; then
  _bin=$(cd "$(dirname "$0")" && pwd)
  _native_completion=0
  if [ "${FLEET_CODEX_NATIVE_COMPLETION:-}" = 1 ] && [ "${_agent:-}" = codex ]; then
    case "${FLEET_CODEX_REMOTE:-}" in unix:///*) _native_completion=1 ;; esac
  fi
  if [ "$_native_completion" != 1 ] && [ -f "$_bin/fleet_worker_life.py" ]; then
    printf '%s' "$_stop_payload" | python3 "$_bin/fleet_worker_life.py" hook >/dev/null 2>&1 || :
  fi
fi
exit 0
