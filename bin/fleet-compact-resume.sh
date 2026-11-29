#!/bin/bash
# fleet-compact-resume.sh --brief — what /fleet-compact-resume prints (issue #1441):
# the line for this seat, the recovery map on disk (bin/precompact-hook.sh saves
# one before every compaction) and git state. Read-only; the `brief` tool's
# `kind: resume` runs it. A person or the session types the command after a
# compaction to re-check where the work stood.
#
# The detached sender this script also was — `<pane>`, spawned by
# bin/refocus-hook.sh after a compaction the FLEET had typed, submitting
# /fleet-compact-resume by itself — is retired with the automatic context layer:
# nothing types `/compact` for a session any more, and Claude Code's own
# compaction carries on by itself. Any other argument exits 0, silently.
set -u
BIN="$(cd "$(dirname "$0")" && pwd)"

if [ "${1:-}" = --brief ]; then
  # shellcheck source=/dev/null
  . "$BIN/fleet-lib.sh" 2>/dev/null || { echo 'fleet-compact-resume: fleet-lib.sh missing'; exit 0; }
  pane="${TMUX_PANE:-}"
  cwd=$(pwd -P 2>/dev/null)
  ir=''
  [ -n "$pane" ] && [ -n "${TMUX:-}" ] && ir=$(tmux display-message -p -t "$pane" '#{@issue}|#{@raw}' 2>/dev/null)
  issue="${ir%%|*}"; issue="${issue//[^0-9]/}"; raw="${ir#*|}"
  if [ -z "$issue" ]; then
    case "$cwd" in */*issue-[0-9]*) issue="${cwd##*issue-}"; issue="${issue%%/*}"; issue="${issue//[^0-9]/}" ;; esac
  fi
  map=''
  [ -n "$pane" ] && map=$(fleet_recovery_map_path "$pane" "$cwd" 2>/dev/null)
  if [ -n "$issue" ]; then
    printf '[fleet compact-resume] worker #%s\n' "$issue"
    printf 'Your context was compacted. CHECK FIRST: compare your recovery map with `git status`, `git log -3` and the PR; fix any drift, then resume its next step.\n'
    printf 'One issue, one worktree, one PR: work ONLY on #%s. Done = verify → push → PR (Closes #%s) → fleet-pr-verdict.sh → fleet-pr-merge.sh → final response with PR and validation → stop.\n' "$issue" "$issue"
  elif [ "$raw" = 1 ]; then
    printf '[fleet compact-resume] scratch\n'
    printf 'Your context was compacted. CHECK FIRST: compare this recovery map with `git status`, `git log -3` and any PR it names; fix any drift, then resume its next step.\n'
  else
    printf '[fleet compact-resume]\n'
    printf 'Context was compacted. Re-check the state below, then continue where you left off.\n'
  fi
  if [ -n "$map" ] && [ -f "$map" ]; then
    printf -- '--- recovery map (%s) ---\n' "$map"
    head -c 4000 "$map" 2>/dev/null; printf '\n'
  else
    printf -- '--- recovery map: none on disk — use the one in the compaction summary ---\n'
  fi
  if git -C "$cwd" rev-parse --git-dir >/dev/null 2>&1; then
    printf -- '--- git status -sb ---\n'; git -C "$cwd" status -sb 2>/dev/null | head -30
    printf -- '--- git log -3 ---\n'; git -C "$cwd" log -3 --oneline 2>/dev/null
  fi
  exit 0
fi

# compat-1v: 下一批删 — `<pane>`, the retired sender's argv: accepted, nothing is
# sent and no ledger row is written.
exit 0
