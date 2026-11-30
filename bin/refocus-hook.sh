#!/bin/bash
# refocus-hook.sh — re-state a worker's task charter right after a context
# compaction (issue #1266, EPIC #1262 C6). Wired to the Claude Code `SessionStart`
# hook with matcher `compact`.
#
# THE GAP. A worker learns what it is for exactly once: its start flow and the
# `brief` tool print it (which issue, which repo, which branch, one-issue-one-PR, how
# to land). A long worker gets auto-compacted, and the summary that replaces its
# history is free to drop that opening brief — after which the session drifts
# out of scope, or forgets to ship the fleet's way (PR → verdict → merge →
# final response). SessionStart(source=compact) fires on the SAME pane right after
# the summary lands, so this hook hands the charter back as
# `hookSpecificOutput.additionalContext`, which Claude Code adds to the very next
# turn's context.
#
# WHAT IT EMITS. A ≤1.5 KB block that opens `[fleet charter] #<N>` (so a human,
# a selftest or a later hook — R1 reuses this one — can spot it): the issue +
# repo + title, worktree + branch + base, the PR the dash's prmap knows for that
# branch, who spawned it, and the rails. For the full read it points at the `brief`
# tool (bin/fleet-brief.sh) rather than inlining it: a SessionStart hook must stay
# small and offline. So this hook makes ZERO gh calls: tmux options, git, and
# the dash's on-disk caches (prmap for the PR, issues for the title).
#
# WHO GETS IT. Only a WORKER (fleet_seat, with the issue-<N> worktree fallback
# fleet-brief.sh uses) gets the charter. A scratch session (@raw=1)
# gets its recovery map back instead, and only after a compaction
# bin/precompact-hook.sh saved a map for (#1321).
# The hub has neither ⇒ zero output, as does a pane outside tmux, a headless `claude -p` child
# (CLAUDE_CODE_ENTRYPOINT ≠ cli, same discriminator as set-claude-state.sh), and
# a multi-repo window whose repo is unknown (skipped, never guessed — CLAUDE.md).
# Belt and braces on the source: the settings matcher already restricts it to
# `compact`, and the script re-checks the payload so a matcher a host ignores
# (or a hand run) never injects on startup/resume/clear.
#
# Kill switch: FLEET_REFOCUS=0 in fleet.conf / the fleet overlay. Test seam: FLEET_REFOCUS_SOURCE overrides the
# stdin source. Always exits 0 (SessionStart can't block, and a broken hook must
# never cost the session its turn).
set -u
[ -n "${TMUX:-}" ] || exit 0
[ -n "${TMUX_PANE:-}" ] || exit 0
case "${CLAUDE_CODE_ENTRYPOINT:-cli}" in cli) : ;; *) exit 0 ;; esac

if [ -n "${FLEET_REFOCUS_SOURCE:-}" ]; then
  src="$FLEET_REFOCUS_SOURCE"
elif [ ! -t 0 ]; then
  src=$(cat 2>/dev/null \
    | sed -n 's/.*"source"[[:space:]]*:[[:space:]]*"\([a-z]*\)".*/\1/p' | head -n1)
else
  src=""
fi
[ "$src" = compact ] || exit 0

# The compaction the fleet saw coming (issue #1321): bin/precompact-hook.sh wrote
# the recovery map itself just before Claude Code's compaction and stamped
# @compact_native. Read back here, and consumed: one compaction, one read-back.
# A stamp older than an hour is stale — the compaction it announced never came.
# (The fleet no longer types `/compact` itself — the automatic context layer is
# retired — so there is no `compacting` stage to complete and no resume to send.)
native=''
nts=$(tmux display-message -p -t "$TMUX_PANE" '#{@compact_native}' 2>/dev/null)
case "$nts" in ''|*[!0-9]*) : ;; *)
  tmux set-window-option -u -t "$TMUX_PANE" @compact_native 2>/dev/null
  [ $(( $(date +%s) - nts )) -le 3600 ] && native=1 ;;
esac
# The context ledger (issue #1320): every compaction this pane comes back from
# (reason `auto` — Claude Code's own, which used to leave no trace outside the
# transcript). ctx_pct is `-`: @ctx_pct still holds the PRE-compaction reading
# here — the statusline has not redrawn yet (#1441).
[ -f "$(dirname "$0")/fleet-ladder-log.sh" ] && sh "$(dirname "$0")/fleet-ladder-log.sh" restored \
  --ctx - --reason auto </dev/null >/dev/null 2>&1

BIN=${0%/*}; case "$BIN/" in */./*|*/../*|*//*) BIN= ;; /*) [ -d "$BIN" ] || BIN= ;; *) BIN= ;; esac
[ -n "$BIN" ] || BIN="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
[ -f "$BIN/../fleet.conf" ] && . "$BIN/../fleet.conf"
# shellcheck source=/dev/null
. "$BIN/fleet-lib.sh" 2>/dev/null || exit 0

issue=$(tmux display-message -p -t "$TMUX_PANE" '#{@issue}|#{@raw}' 2>/dev/null)
raw="${issue#*|}"
issue="${issue%%|*}"
issue="${issue//[^0-9]/}"

# A SCRATCH window (@raw=1, no @issue — issue #1318) has no charter to re-state: it
# was never spawned for one issue. What it does have is the recovery map
# bin/precompact-hook.sh saved (fleet_recovery_map_path: its worktree's git dir,
# else the fleet's conf dir) — so restate THAT, inline (the summary may have
# dropped it), with the same "check first" line. A compaction with no saved map
# stays silent, as scratch always was. Same ≤ 1.5 KB contract.
if [ -z "$issue" ] && [ "$raw" = 1 ]; then
  [ -n "$native" ] || exit 0
  sess=$(fleet_current_session)
  [ -n "$sess" ] && fleet_load_conf "$sess" 2>/dev/null
  [ "${FLEET_REFOCUS:-1}" = 0 ] && exit 0
  map=$(fleet_recovery_map_path "$TMUX_PANE" "$(pwd -P 2>/dev/null)")
  [ -n "$map" ] && [ -f "$map" ] || exit 0
  REFOCUS_MAP="$map" python3 - <<'PY' 2>/dev/null
import json, os
path = os.environ["REFOCUS_MAP"]
who = "Claude Code auto-compacted you; the fleet saved this map just before"
try:
    body = open(path, encoding="utf-8", errors="replace").read().strip()
except OSError:
    raise SystemExit(0)
head = "\n".join([
    "[fleet recovery map] scratch",
    "%s. CHECK FIRST: compare this "
    "recovery map (%s) with `git status`, `git log -3` and any PR it names; fix any "
    "drift, then resume its next step." % (who, path),
    "--- map ---",
])
ctx = head + "\n" + body
b = ctx.encode("utf-8")
if len(b) > 1536:                     # the contract: ≤ 1.5 KB — the file holds the rest
    ctx = b[:1533].decode("utf-8", "ignore") + "…"
print(json.dumps({"hookSpecificOutput": {"hookEventName": "SessionStart",
                                         "additionalContext": ctx}},
                 ensure_ascii=False))
PY
  exit 0
fi
[ -n "$issue" ] || exit 0                       # hub / unbound ⇒ silent
cwd=$(pwd -P 2>/dev/null)
seat=$(fleet_seat)
if [ "$seat" != worker ]; then
  case "$cwd" in */*issue-[0-9]*) seat=worker ;; esac
fi
[ "$seat" = worker ] || exit 0

sess=$(fleet_current_session)
[ -n "$sess" ] || exit 0
fleet_load_conf "$sess" 2>/dev/null
repo=$(fleet_window_repo "$sess" "$TMUX_PANE")
[ -n "$repo" ] || exit 0                        # unknown repo ⇒ skip, never guess
fleet_load_repo_conf "$sess" "$repo" 2>/dev/null
[ "${FLEET_REFOCUS:-1}" = 0 ] && exit 0          # the conf (global, fleet, repo overlay) can switch it off
base="${FLEET_BASE_BRANCH:-master}"
main="${FLEET_MAIN:-?}"
merge=$(fleet_merge_method 2>/dev/null); merge="${merge:-squash}"

branch=$(git -C "$cwd" rev-parse --abbrev-ref HEAD 2>/dev/null)
branch="${branch:-issue-$issue}"

slug=$(fleet_slug "$repo")
# The dash's caches, read-only and best-effort: a cold cache just means "unknown".
pr='none yet'
prmap="$FLEET_C/fleets/$slug/prmap"
if [ -f "$prmap" ]; then
  row=$(LC_ALL=C awk -F'\t' -v b="$branch" '$1 == b { print; exit }' "$prmap" 2>/dev/null)
  if [ -n "$row" ]; then
    pr=$(printf '%s\n' "$row" | LC_ALL=C awk -F'\t' '{ s = $2 " " $3; if ($4 != "" && $4 != "·") s = s " ci" $4; print s }')
  fi
fi
title=''
issues="$FLEET_C/fleets/$slug/issues"
[ -f "$issues" ] && title=$(LC_ALL=C awk -F'\t' -v n="#$issue" '$2 == n { print $4; exit }' "$issues" 2>/dev/null)

origin_line="This Task owns its work; use native subagents for internal orchestration."

map=''
if [ -n "$native" ]; then
  map=$(fleet_recovery_map_path "$TMUX_PANE" "$cwd")
  [ -n "$map" ] && [ -f "$map" ] || map=''
fi

REFOCUS_ISSUE="$issue" REFOCUS_REPO="$repo" REFOCUS_TITLE="$title" \
REFOCUS_CWD="$cwd" REFOCUS_BRANCH="$branch" REFOCUS_BASE="$base" \
REFOCUS_MAIN="$main" REFOCUS_MERGE="$merge" REFOCUS_PR="$pr" \
REFOCUS_ORIGIN="$origin_line" REFOCUS_MAP="$map" \
REFOCUS_NATIVE="$native" \
python3 - <<'PY' 2>/dev/null
import json, os
e = os.environ.get
title = (e("REFOCUS_TITLE") or "").strip()
if len(title) > 80:
    title = title[:79] + "…"
n, repo = e("REFOCUS_ISSUE"), e("REFOCUS_REPO")
lines = [
    "[fleet charter] #%s · %s%s" % (n, repo, (" — " + title) if title else ""),
    "Your context was just compacted; this restates the task you were spawned for.",
]
if e("REFOCUS_NATIVE") and e("REFOCUS_MAP"):
    lines.append("- Claude Code auto-compacted you; the fleet saved a recovery map just before "
                 "(%s: git state, PR, latest issue comment, your last prompts). CHECK FIRST: read it, "
                 "compare with `git status` and the PR, then resume." % e("REFOCUS_MAP"))
lines += [
    "- worktree %s · branch %s → base %s · PR: %s"
        % (e("REFOCUS_CWD"), e("REFOCUS_BRANCH"), e("REFOCUS_BASE"), e("REFOCUS_PR")),
    "- One task, one worktree, one PR: work ONLY on #%s here. Adjacent work → "
    "the fleet tool `task` (a new record; add spawn to start it now), never in this worktree." % n,
    "- Base checkout %s is read-only; nothing is written to the issue — ask / send." % e("REFOCUS_MAIN"),
    "- Done = verify → push → PR with `Closes #%s` → fleet-pr-verdict.sh <PR> "
    "(--wait in background) → on READY `gh pr merge --%s --delete-branch` → "  # no-gh-ok: a message
    "confirm MERGED → final response with PR and validation → stop. Never /fleet-sync-install." % (n, e("REFOCUS_MERGE")),
    "- Blocked → the fleet tool `ask` for the missing decision.",
    "- %s" % e("REFOCUS_ORIGIN"),
    "- Full brief: the fleet tool `brief`.",
]
ctx = "\n".join(lines)
b = ctx.encode("utf-8")
if len(b) > 1536:                     # the contract: ≤ 1.5 KB, whatever the paths
    ctx = b[:1533].decode("utf-8", "ignore") + "…"
print(json.dumps({"hookSpecificOutput": {"hookEventName": "SessionStart",
                                         "additionalContext": ctx}},
                 ensure_ascii=False))
PY
exit 0
