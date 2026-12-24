#!/bin/bash
# dash-raw-session.sh [--name <name>] [--prompt <text>] [--agent <a>] [--pin] [--node <m>] [<fleet-session>] — open a
# RAW (non-issue-bound) scratch Claude window in a fleet: plain `claude` on the
# fleet's socket, with NO GitHub issue and (unless --prompt) NO seed prompt, but in
# its OWN git worktree off the base branch (issue #290). It is the counterpart to the issue-bound spawners
# (dash-issue-session.sh / backlog Enter / prefix+n), every one of which binds a
# window to exactly one issue (issue #214). Use it for ad-hoc exploration,
# experiments, or throwaway commands that may need to WRITE code.
#
# Why a worktree (not $FLEET_MAIN) — the three wins, issue #290:
#   1. WRITABLE — the base checkout is hook-enforced read-only; a scratch sitting
#      there literally can't edit code. In its own `scratch-<N>` worktree it can
#      experiment freely without touching base.
#   2. ESCALATABLE FOR FREE — a scratch that turns real just pushes its branch and
#      opens a PR (`fixes #N` optional). The prmap is repo-wide, so the janitor
#      reaps a merged `scratch-<N>` like any worker on merge — zero new machinery.
#      (Binding a scratch to an issue in place — issue #520 — left
#      with issue #4898.)
#   3. RESOLVABLE TRANSCRIPTS — the unique cwd fixes the "can't resolve the
#      transcript from the shared base checkout" limit (#214): a scratch's own
#      transcript is findable, and (issue #466) it is now CAPTURED in the
#      /fleet-history ledger when its window closes — keyed by the `scratch-<N>`
#      slug this script allocates below — so it browses and RESUMES like a worker.
#
# The window:
#   * runs in a fresh `<repo-parent>/<repo-dir>-scratch-<N>` worktree on a new
#     `scratch-<N>` branch off origin/<base> (mirrors dash-issue-session.sh's
#     worktree mechanics), so it can edit code and land via PR like a worker.
#   * is marked @raw=1, carries @worktree=<path>, and has NO @issue, so the
#     issue machinery leaves it alone.
#   * is named `scratch-<N>` (matching its worktree suffix) by default, OR an
#     optional name via --name (issue #225). The full name also prefills the first
#     input as an UNSENT draft (unless --prompt supplies a seed). Everything
#     downstream keys off @raw=1 / absence
#     of @issue, NOT the window name — but it must not collide with a panel name
#     (plan/dash/backlog), which the dash hides; such a name (or one that empties
#     out after sanitizing) falls back to the auto `scratch-<N>` name.
#
# How the rest of the fleet treats it (all handled gracefully, most for free):
#   * dash        — LISTED (only plan/dash/backlog are excluded from the list),
#                   with `~<N>` in the id column, in indigo against a worker's
#                   green `#<N>` (issue #529). The id is read from @worktree, so
#                   it survives a --name/⌃n rename and a wandered cwd — the two
#                   states where the window name stops carrying `scratch-<N>`.
#   * session cap — COUNTS toward FLEET_MAX_SESSIONS / the global cap (it is a
#                   real Claude session holding a slot), so it is cap-checked here.
#   * classifier — runs normally (its state shows in the dash).
#   * worktree janitor — REAPS it by the scratch rules (issue #290): once the window
#                        is gone, a clean+no-unpushed `scratch-<N>` worktree is
#                        removed silently; a dirty/unpushed one is KEPT and surfaced
#                        once — an experiment is never silently deleted. `dash ⌃x`
#                        force-reap covers manual disposal.
#   * reapers     — SKIP @raw windows (no issue/PR/land → nothing to act on),
#                   and it holds a slot so headroom checks see one fewer free slot.
#   * fleet-restore — snapshots and restores worktree-backed scratch windows with
#                     @raw/@worktree intact (#680); legacy shared-base windows are
#                     excluded. Idle/done sessions resume parked, without a nudge.
#   * /fleet-history — INDEXED on close and resumable (#466): keyed `scratch-<N>`,
#                     listed as `~<N>`, restored with ⌃o into a fresh @raw window.
#
# With no <fleet-session> the window is created in the CALLER's fleet (the
# interactive dash path). A HEADLESS caller — no fleet pane: a script, a daemon, a
# selftest — names the fleet with <fleet-session>; in that mode focus never moves.
# From INSIDE a fleet it may only name that same fleet: a different one is refused
# (issue #980). One fleet per login (EPIC #977) holds every repo, so the old
# spawn-into-another-fleet move is gone — pick the repo with --repo instead.
#
# --repo <owner/name> / --no-repo (issue #789): which repo the scratch belongs to.
# In a fleet hosting 2+ repos an omitted --repo gives the session NO repo (the
# view is always `all`, #1034) — unless the caller names the row the operator
# has highlighted: --selection <row-id> (issue #997; `@<wid>`,
# `hdr:<owner/name>`, `hdr:none`, fleet_selection_repo) takes THAT row's repo, or
# $HOME for a no-repo row, and anything it cannot resolve keeps the rule above.
# A one-repo fleet takes its only repo.
# --no-repo starts the agent with no worktree, for work that spans repos, in the
# login's home base `~/home` when it exists (issue #5716; fleet_norepo_home), else
# in $HOME; a resumed conversation comes back where it ran (fleet_norepo_cwd):
# stamped `@norepo 1` (never mistaken for a legacy untagged window) with no
# @repo/@worktree/@raw, so no reaper ever resolves a worktree to remove; a Claude
# one launches with `--session-id <uuid>`, stamped as @norepo_sid, so fleet-restore
# resumes THAT conversation in $HOME, not whatever else ran there last. No ledger
# row (nothing lands).
# A session the hub's task record owns (`--task T<n>`, issue #3325 — the hub's
# start passes it) is stamped `@task T<n>`: the record is its ticket. (The desk
# ticket of #2676 — a GitHub issue filed for a no-code session — left with issue
# #4898, and its --desk / --no-desk with it.)
#
# --resume <sid> + --seed-file <f> [+ --worktree <dir>] (issue #3387): a PARKED
# session with no issue coming back (a park's wake; the parker left with #4339) — the scratch
# counterpart of dash-issue-session.sh --resume. The window opens on the same
# conversation (`--resume <sid>`, Claude only, and only while its transcript is
# still in the project dir of where it ran — $HOME or ~/home for --no-repo, else the
# worktree) and its first turn is the file's text. --worktree reopens it in its
# OWN kept scratch worktree (with --repo; the dir must be a `*-scratch-<N>`
# worktree that still exists) instead of allocating a new one. No transcript ⇒ a
# fresh session seeded with the file. Always cold, always on this machine.
#
# The dash's ⌃s is a ONE-KEYSTROKE spawn (issue #444): no name popup, no confirm —
# press it and the scratch window is on its way. Naming was a prompt nobody filled
# in (the auto `scratch-<N>` matches the worktree and reads better in the dash), and
# a popup on the tap-first path cost a keyboard round-trip for an empty line. A name
# is still available non-interactively via --name, and any window can be renamed
# after the fact.
#
# --prompt <text>: a SEEDED scratch — a CLI / headless caller's path (e.g.
# `--prompt '/fleet-handoff pickup <file>' --repo <owner/name>`). The
# dash prompt line hands its text over as --name-file: a window name plus an
# editable, unsent draft. Only --prompt is handed to `claude` as its initial prompt,
# exactly how dash-issue-session.sh seeds a worker, so the session starts WORKING on
# it instead of sitting at an empty `❯`. Everything else — worktree, @raw, cap,
# naming, reaping — is the plain scratch. The seed is the launch argument:
# delivering a prompt into a running TUI would mean `send-keys` — the TUI's
# bracketed paste eats the trailing Enter (the same reason inter-agent messaging
# never send-keys), so the only prompt channel that is deterministic is the
# launch argument.
set -uo pipefail

# Args (order-independent): --name <n> / --name=<n> is the optional window name
# and input draft; --prompt <t> / --prompt=<t> is the optional submitted seed;
# --bg backgrounds the slow half of the spawn (the dash ⌃s / typed-↵ path — see
# below); the lone positional is the headless <fleet-session>. --placeholder
# (T652, EPIC T651 C1): the --name is only a blank session's placeholder
# (「新会话」) — never typed into its input; stamped `@title_pending` before the
# agent starts, so its first prompt renames the window (and the record) once
# (set-claude-state.sh's @task_line block).
set_agent() {   # a row of the adapter table (bin/fleet_agent_adapter.py beside this script or its link's target, T620)
  local s=$0 d
  d=$(cd "$(dirname "$s")" && pwd); [ -f "$d/fleet_agent_adapter.py" ] || { [ -L "$s" ] && d=$(cd "$(dirname "$s")" && cd "$(dirname "$(readlink "$s")")" && pwd); }
  # the two the table always has, without an interpreter (T992)
  case "$1" in
    claude|codex) ;;
    *) python3 "$d/fleet_agent_adapter.py" known "$1" 2>/dev/null \
         || { printf 'dash-raw-session: unknown --agent %s (claude|codex)\n' "$1" >&2; exit 2; } ;;
  esac
  [ -z "$AGENT" ] || [ "$AGENT" = "$1" ] || { printf 'dash-raw-session: contradictory --agent values\n' >&2; exit 2; }
  AGENT=$1
}
RAW_ARGV=("$@")   # as called: a prestart that did not hold starts this run again (T992)
PRESTART_DIR=""; NAME=""; PROMPT=""; DRAFT=""; TARGET_SESS=""; BG=0; PIN=0; ORIGIN=""; SOURCE=""; AGENT=""; REPO_ARG=""; NOREPO=0; SEL=""; NODE_ARG=""; ORIGIN_WID=""; PRINT_WIN=0; REAP=""; TEST_ID=0; TASK_REF=""; AS_ARG=""; RESUME_SID=""; SEED_FILE=""; WT_ARG=""; PREV_ID=""; REOPEN_FID=""; ID_TASK=""; ID_PARENT=""; PLACEHOLDER=0; REAP_ORIGIN=""; MODEL_ARG=""; MCP_ONLY=""
CX_HOME=""; STRICT_RESUME=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --name)        NAME="${2:-}"; shift; [ "$#" -gt 0 ] && shift ;;
    --name=*)      NAME="${1#--name=}"; shift ;;
    # compat-1v: 下一批删 — accepted, ignored; no Fleet Parent relationship.
    --origin)      ORIGIN="${2:-}"; shift; [ "$#" -gt 0 ] && shift ;;
    --origin=*)    ORIGIN="${1#--origin=}"; shift ;;
    # --name-file=<f> (issue #304): the BACKGROUND spawn pass — the --bg pass staged
    # the (arbitrary user) name in a temp file and re-exec'd us via fleet_bg; read +
    # delete it. No --bg on that pass, so it falls straight through and spawns.
    --name-file=*) f="${1#--name-file=}"; NAME="$(cat "$f" 2>/dev/null)"; rm -f "$f"; shift ;;
    --prompt)      PROMPT="${2:-}"; shift; [ "$#" -gt 0 ] && shift ;;
    --prompt=*)    PROMPT="${1#--prompt=}"; shift ;;
    --draft)       DRAFT="${2:-}"; shift; [ "$#" -gt 0 ] && shift ;;
    --draft=*)     DRAFT="${1#--draft=}"; shift ;;
    --draft-file=*) f="${1#--draft-file=}"; DRAFT="$(cat "$f")" || exit 1; rm -f "$f"; shift ;;
    # --prompt-file=<f>: same staging as --name-file — the seed is arbitrary user
    # text and is NEVER interpolated into the run-shell string.
    --prompt-file=*) f="${1#--prompt-file=}"; PROMPT="$(cat "$f" 2>/dev/null)"; rm -f "$f"; shift ;;
    # --agent (issue #547): `claude` | `codex` for THIS scratch, overriding the
    # fleet's FLEET_AGENT. Rides the --bg re-exec and lands in the launcher's argv;
    # validated below so only a known token is embedded in a command string.
    --agent)       set_agent "${2:-}"; shift; [ "$#" -gt 0 ] && shift ;;
    --agent=*)     set_agent "${1#--agent=}"; shift ;;
    # --as <name> (issue #3122, EPIC #3111 C11): the standard agent file this
    # session starts as — `claude --agent <name>`, found the way Claude Code finds
    # it (the checkout's .claude/agents > ~/.claude/agents > a plugin); named but
    # not found ⇒ refused, naming where it looked. Its `fleet:` key fills --reap /
    # --repo / --agent when the spawn names none. Opens on THIS machine (the file
    # is here). None = a plain scratch, as before.
    --as)          AS_ARG="${2:-}"; shift; [ "$#" -gt 0 ] && shift ;;
    --as=*)        AS_ARG="${1#--as=}"; shift ;;
    # --model <m> (task J7BN P1): the model chosen at creation — a DeepSeek
    # profile only (deepseek | deepseek-pro): Claude Code on DeepSeek through the
    # credential proxy, so the session is Claude even on a codex fleet, and fixed
    # for its life (@cc_model_fixed 1). Anything else is refused (exit 2).
    --model)       MODEL_ARG="${2:-}"; shift; [ "$#" -gt 0 ] && shift ;;
    --model=*)     MODEL_ARG="${1#--model=}"; shift ;;
    # --mcp <a,b|none>: the MCP servers this session starts, out of what the
    # login has (a scheduled task's list, fleet_schedule_run.py); the fleet's own
    # are always there, `none` = only those. Handed on as FLEET_MCP_ONLY.
    --mcp)         MCP_ONLY="${2:-}"; shift; [ "$#" -gt 0 ] && shift ;;
    --mcp=*)       MCP_ONLY="${1#--mcp=}"; shift ;;
    --bg)          BG=1; shift ;;
    # --pin (issue #1169): stamp @pin 1 so the window sorts to the top of the
    # dash (dash-pin-toggle.sh's tier) — fleet-up's first-fleet guide.
    --pin)         PIN=1; shift ;;
    --repo)        REPO_ARG="${2:-}"; shift; [ "$#" -gt 0 ] && shift ;;
    --repo=*)      REPO_ARG="${1#--repo=}"; shift ;;
    --no-repo)     NOREPO=1; shift ;;
    --selection)   SEL="${2:-}"; shift; [ "$#" -gt 0 ] && shift ;;
    --selection=*) SEL="${1#--selection=}"; shift ;;
    # --node (issues #1425, #1541): which machine opens it — the same word it is
    # for an issue session. `auto` (the hub picks by load, account headroom and
    # the per-person cap), `local`, or a machine name. Default with the hub
    # module on (CCQUOTA_FLEET=1): FLEET_SPAWN_NODE, else auto (#1475). A start
    # the hub itself sent is already placed: fleet-control-read.sh says --node
    # local. With the module off nothing changes unless --node names another
    # machine (refused). See «Which machine opens it» below.
    --node)        NODE_ARG="${2:-}"; shift; [ "$#" -gt 0 ] && shift ;;
    --node=*)      NODE_ARG="${1#--node=}"; shift ;;
    # compat-1v: 下一批删 — accepted, ignored; no Fleet Parent relationship.
    --origin-wid)  ORIGIN_WID="${2:-}"; shift; [ "$#" -gt 0 ] && shift ;;
    --origin-wid=*) ORIGIN_WID="${1#--origin-wid=}"; shift ;;
    # --print (issue #1541): a headless caller's receipt — once the window
    # exists, ONE stdout line `<window_id>\t<name>\t<worktree>\t<fleet_id>`. Foreground pass
    # only (the --bg pass's stdout is silenced, #446). The hub's node reads it.
    --print)       PRINT_WIN=1; shift ;;
    # --reap <policy> (issue #1902): when the fleet may close this session on its
    # own — merged[:<dur>] | done[:<dur>] | idle:<dur> | loop-end | at:<time> | keep.
    # None = the ordinary idle:2h default, including a /loop seed.
    --reap)        REAP="${2:-}"; shift; [ "$#" -gt 0 ] && shift ;;
    --reap=*)      REAP="${1#--reap=}"; shift ;;
    # Legacy origin words remain accepted; only explicit probe selects a test
    # default. Web also stamps its transport provenance, not a retention role.
    # --source <agent|schedule|api> (task DDBQ): who opened it, for the list's
    # groups (@session_source). None = a person's (⌘P, web, the CLI), unless
    # --origin names a session — then a session's tool opened it (agent).
    --source)      SOURCE="${2:-}"; shift; [ "$#" -gt 0 ] && shift ;;
    --source=*)    SOURCE="${1#--source=}"; shift ;;
    --reap-origin)   REAP_ORIGIN="${2:-}"; shift; [ "$#" -gt 0 ] && shift ;;
    --reap-origin=*) REAP_ORIGIN="${1#--reap-origin=}"; shift ;;
    # --test-identity (issue #2505): a session the TEST identity's client placed
    # (`fleet --test-identity`, #1931) — stamped @test_identity 1, named test-…,
    # closed once done 10 minutes unless a --reap says otherwise; the person's
    # list hides it and `fleet ls` marks it.
    --test-identity) TEST_ID=1; shift ;;
    # --task T<n> (issue #3325): the hub's task record this session belongs to —
    # stamped @task (the top bar's number when there is no issue); the record is
    # its ticket.
    --task)        TASK_REF="${2:-}"; shift 2 ;;
    --task=*)      TASK_REF="${1#--task=}"; shift ;;
    # --resume <sid> / --seed-file <f> / --worktree <dir> (issue #3387): see above.
    --strict-resume) STRICT_RESUME=1; shift ;;
    --codex-home) CX_HOME="${2:-}"; export CODEX_HOME="$CX_HOME" FLEET_CODEX_HOME="$CX_HOME"; shift 2 ;;
    --resume)      RESUME_SID="${2:-}"; shift; [ "$#" -gt 0 ] && shift ;;
    --resume=*)    RESUME_SID="${1#--resume=}"; shift ;;
    --seed-file)   SEED_FILE="${2:-}"; shift; [ "$#" -gt 0 ] && shift ;;
    --seed-file=*) SEED_FILE="${1#--seed-file=}"; shift ;;
    --worktree)    WT_ARG="${2:-}"; shift; [ "$#" -gt 0 ] && shift ;;
    --worktree=*)  WT_ARG="${1#--worktree=}"; shift ;;
    # A Claude `--worktree` creation was admitted by the launch proof / the start
    # reservation; both are retired (EPIC T497 C8), and so is the flag.
    --native-worktree) printf 'dash-raw-session: --native-worktree is retired (EPIC T497 C8)\n' >&2; exit 2 ;;
    # --prev <ID> / --fid <ID> (EPIC T497 C4, design §4.4): 「从这一段继续」 opens a
    # NEW ID whose prev is that one; 「恢复这个窗口」 reopens the SAME ID (fleet-id.sh
    # continue / reopen --exec). Both go with --resume.
    --prev)        PREV_ID="${2:-}"; shift; [ "$#" -gt 0 ] && shift ;;
    --prev=*)      PREV_ID="${1#--prev=}"; shift ;;
    --fid)         REOPEN_FID="${2:-}"; shift; [ "$#" -gt 0 ] && shift ;;
    # --id-task keeps the continued task. --id-parent is ignored for old callers.
    --id-task)     ID_TASK="${2:-}"; shift; [ "$#" -gt 0 ] && shift ;;
    --id-task=*)   ID_TASK="${1#--id-task=}"; shift ;;
    --id-parent)   ID_PARENT="${2:-}"; shift; [ "$#" -gt 0 ] && shift ;;
    --id-parent=*) ID_PARENT="${1#--id-parent=}"; shift ;;
    --fid=*)       REOPEN_FID="${1#--fid=}"; shift ;;
    --placeholder) PLACEHOLDER=1; shift ;;
    # --prestart <dir> (T992): fleet-task-record.sh's dispatch runs this beside
    # its record — the steps that do not need the record (admission and where the
    # session opens, the authority's --finish, the worktree and its fill), their
    # answers in <dir>/prep (KEY=VALUE), then exit. The record's own run reads
    # them (FLEET_PRESTART) instead of doing them again.
    --prestart)    PRESTART_DIR="${2:-}"; shift; [ "$#" -gt 0 ] && shift ;;
    *)             TARGET_SESS="$1"; shift ;;
  esac
done
if [ -n "$DRAFT" ] && [ -n "$PROMPT$SEED_FILE$RESUME_SID$TASK_REF$AS_ARG" ]; then
  printf 'dash-raw-session: draft cannot be combined with a seed, resume, task or agent role\n' >&2
  exit 2
fi
case "$ORIGIN_WID" in ''|*[!A-Za-z0-9/:._-]*) ORIGIN_WID='' ;; esac
case "$TASK_REF" in T[1-9]*) case "${TASK_REF#T}" in *[!0-9]*) TASK_REF='' ;; esac ;; *) TASK_REF='' ;; esac
if [ -n "$TASK_REF" ] && [ -z "$PROMPT" ]; then
  case "$NAME" in 新会话|'New session'|dispatch_new_title) PLACEHOLDER=1; [ "$NAME" != dispatch_new_title ] || NAME=新会话 ;; esac
fi
case "$RESUME_SID" in *[!0-9a-fA-F-]*) RESUME_SID='' ;; esac
case "$PREV_ID" in *[!0-9a-f-]*) PREV_ID='' ;; esac
case "$REOPEN_FID" in *[!0-9a-f-]*) REOPEN_FID='' ;; esac
case "$ID_TASK" in T[1-9]*) case "${ID_TASK#T}" in *[!0-9]*) ID_TASK='' ;; esac ;; *) ID_TASK='' ;; esac
case "$ID_PARENT" in *[!0-9a-f-]*) ID_PARENT='' ;; esac
[ -z "$TASK_REF" ] || ID_TASK=''   # a dispatch's own record wins
# A parked session's return (issue #3387): its seed is the first turn.
if [ -n "$RESUME_SID" ] || [ -n "$SEED_FILE" ] || [ -n "$WT_ARG" ]; then
  [ -z "$NODE_ARG" ] && NODE_ARG=local          # its transcript and worktree are here
  if [ -z "$PROMPT" ] && [ -n "$SEED_FILE" ] && [ -s "$SEED_FILE" ]; then PROMPT=$(cat "$SEED_FILE"); fi
fi
# Trim the seed; a whitespace-only prompt is no prompt (plain scratch).
PROMPT="${PROMPT#"${PROMPT%%[![:space:]]*}"}"; PROMPT="${PROMPT%"${PROMPT##*[![:space:]]}"}"
# Keep legacy charter text readable without invoking retired orchestration.
# Only its exact leading slash command changes; arguments and body remain intact.
FLEET_EPIC_RUN_LINE='EPIC_RETIRED：Fleet 已取消 EPIC、Batch 和专属 driver；不要执行旧编排命令。以下旧章程仅作任务背景，由当前 Task 的 Agent 按用户授权继续，必要时使用原生 Subagent 或 inline。'
case "$PROMPT" in
  /fleet-epic-run|/fleet-epic-run[[:space:]]*)
    _er_head=${PROMPT%%"
"*}; _er_args=${_er_head#/fleet-epic-run}
    _er_args="${_er_args#"${_er_args%%[![:space:]]*}"}"; _er_args="${_er_args%"${_er_args##*[![:space:]]}"}"
    _er_rest=''; [ "$_er_head" != "$PROMPT" ] && _er_rest=${PROMPT#*"
"}
    PROMPT="$FLEET_EPIC_RUN_LINE${_er_args:+（参数：${_er_args}）}${_er_rest:+
$_er_rest}"
    unset _er_head _er_args _er_rest ;;
esac
# An EPIC member's redo (EPIC T497 C5): the driver's retry words carry
# `<!-- fleet:prev <ID> -->` (fleet-epic-tick.py), the failed baton's ID — this
# window's ledger opens with it as prev, so the member's chain goes on by ID.
if [ -z "$PREV_ID" ] && [ -n "$TASK_REF" ]; then
  case "$PROMPT" in *'fleet:prev '*)
    PREV_ID=$(printf '%s\n' "$PROMPT" | sed -n 's/.*<!-- *fleet:prev \([0-9a-f]\{8\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{12\}\) *-->.*/\1/p' | head -n 1) ;;
  esac
fi
case "$MCP_ONLY" in *[!A-Za-z0-9_.,-]*) printf 'dash-raw-session: --mcp takes MCP server names, comma-separated (got %s)\n' "$MCP_ONLY" >&2; exit 2 ;; esac
case "$AS_ARG" in
  '') ;;
  *[!A-Za-z0-9_.:-]*|[!A-Za-z0-9]*) printf 'dash-raw-session: not an agent name: %s\n' "$AS_ARG" >&2; exit 1 ;;
  *) ;;
esac
# --model opus|sonnet|haiku (an MCP session_new / schedule / worker_start): a
# Claude Code model by name — CC_MODEL, not MODEL_ARG, so none of the DeepSeek
# road (fixed for life, the hub's region placement) applies. It rides the
# launcher's argv (the wrapper keeps it for every resume), is stamped
# @cc_model_pick (fleet-restore.sh's MODEL row brings it back) and goes into
# the ID's record (a cold park's reopen). Opens on THIS machine only.
CC_MODEL=''
if [ -n "$MODEL_ARG" ]; then
  case "$(printf '%s' "$MODEL_ARG" | tr '[:upper:]' '[:lower:]')" in
    opus|sonnet|haiku) CC_MODEL=$(printf '%s' "$MODEL_ARG" | tr '[:upper:]' '[:lower:]'); MODEL_ARG='' ;;
  esac
fi
if [ -n "$CC_MODEL" ]; then
  [ -z "$CX_HOME" ] || { printf 'dash-raw-session: --model %s is a Claude Code session; it cannot resume a Codex home\n' "$CC_MODEL" >&2; exit 2; }
  case "$AGENT" in
    ''|claude) AGENT=claude ;;   # a Claude model is Claude Code, whatever the fleet's agent
    *) printf 'dash-raw-session: --model %s is a Claude Code model; --agent %s cannot run it\n' "$CC_MODEL" "$AGENT" >&2; exit 2 ;;
  esac
fi
if [ -n "$MODEL_ARG" ]; then
  case "$(printf '%s' "$MODEL_ARG" | tr '[:upper:]' '[:lower:]')" in
    deepseek)     MODEL_ARG=deepseek ;;
    deepseek-pro) MODEL_ARG=deepseek-pro ;;
    *) printf 'dash-raw-session: --model must be deepseek, deepseek-pro, opus, sonnet or haiku (got %s)\n' "$MODEL_ARG" >&2; exit 2 ;;
  esac
  [ -z "$CX_HOME" ] || { printf 'dash-raw-session: --model %s is a Claude Code session; it cannot resume a Codex home\n' "$MODEL_ARG" >&2; exit 2; }
  AGENT=claude   # a DeepSeek profile is Claude Code, whatever the fleet's agent
fi
BIN="$(cd "$(dirname "$0")" && pwd)"
EXPLICIT_AGENT=$AGENT
DISPATCH="${FLEET_DISPATCH:-}"
EXECUTION="${FLEET_TASK_EXECUTION:-}"
unset FLEET_TASK_EXECUTION FLEET_TASK_LAUNCH_ID
CONTINUATION_EXIT=${FLEET_TASK_CONTINUATION:-}
CONTINUATION_STOP=${FLEET_TASK_CONTINUATION_STOP:-}
unset FLEET_TASK_CONTINUATION FLEET_TASK_CONTINUATION_STOP
[ -z "$CONTINUATION_EXIT" ] || [ -z "$CONTINUATION_STOP" ] || {
  printf 'dash-raw-session: ambiguous continuation proof\n' >&2; exit 2;
}
CONTINUATION_ID=${CONTINUATION_EXIT:-$CONTINUATION_STOP}
CONTINUATION_ARGS=(--exit-operation-id "$CONTINUATION_EXIT")
[ -z "$CONTINUATION_STOP" ] || CONTINUATION_ARGS=(--stop-operation-id "$CONTINUATION_STOP")
CONTINUATION_PLAN=''
if [ -n "$CONTINUATION_ID" ]; then
  [ -n "$EXECUTION" ] && [ -z "$RESUME_SID$REOPEN_FID$WT_ARG$PREV_ID" ] || {
    printf 'dash-raw-session: continuation requires its fresh controlled start\n' >&2; exit 2;
  }
  [ "$BG" != 1 ] || { printf 'dash-raw-session: controlled continuation cannot redispatch in background\n' >&2; exit 2; }
  NODE_ARG=local
  CONTINUATION_PLAN=$(python3 "$BIN/fleet_task_continuation.py" --snapshot "$EXECUTION" --dispatch "$DISPATCH" "${CONTINUATION_ARGS[@]}") || exit 2
  _cp_value() { python3 -c 'import json,sys; v=json.loads(sys.argv[1])[sys.argv[2]]; print(int(v) if isinstance(v,bool) else v)' "$CONTINUATION_PLAN" "$1"; }
  [ "$(_cp_value repo)" = "$REPO_ARG" ] && [ "$(_cp_value no_repo)" = "$NOREPO" ] || {
    printf 'dash-raw-session: continuation workspace differs from start\n' >&2; exit 2;
  }
  WT_ARG=$(_cp_value worktree); PREV_ID=$(_cp_value source_fid)
  [ -z "$PREV_ID" ] || PROMPT=$(_cp_value seed)
  [ "$NOREPO" != 1 ] || [ "$(_cp_value cwd)" = "$HOME" ] || exit 2
fi
case "${FLEET_TASK_CONTROL_VERSION:-}" in ''|1) ;; *) printf 'dash-raw-session: unsupported task execution control version\n' >&2; exit 2 ;; esac
if [ -n "$DISPATCH" ]; then
  # The envelope is validated once, below (fleet_dispatch.py --with-agent, which
  # resolves it with the template too — T992: a first pass here was a second
  # interpreter for the same answer); its resolved agent is read here so the
  # agent file is looked for as that agent. A contradicting --agent is refused
  # by that one validation.
  case "$DISPATCH" in
    *'"resolved_agent":"'*) _ra=${DISPATCH#*'"resolved_agent":"'}; _ra=${_ra%%'"'*} ;;
    *) _ra='' ;;
  esac
  case "$_ra" in claude|codex) [ -n "$AGENT" ] || AGENT=$_ra ;; *)
    DISPATCH=$(python3 "$BIN/fleet_dispatch.py" --with-agent ${AGENT:+--agent "$AGENT"} --accepted "$DISPATCH") || exit 2
    AGENT=${DISPATCH%%$'\n'*}; DISPATCH=${DISPATCH#*$'\n'} ;;
  esac
  unset _ra
fi

BIN="$(cd "$(dirname "$0")" && pwd)"
case "$SOURCE" in ''|person|agent|schedule|api) ;;
  *) printf 'dash-raw-session: --source takes person|agent|schedule|api\n' >&2; exit 2 ;;
esac
case "$REAP_ORIGIN" in ''|person|dispatched|member|driver|orchestrator|decide|probe|web) ;;
  *) printf 'dash-raw-session: --reap-origin takes person|dispatched|member|driver|orchestrator|decide|probe\n' >&2; exit 2 ;;
esac
# The reap policy, canonical or refused before anything opens (issue #1902).
# A policy already in its canonical form needs no interpreter (T992: norm prints
# these back unchanged); anything else — a bare `done`, `at:<time>` — is norm's.
if [ -n "$REAP" ] && ! [[ "$REAP" =~ ^((merged|done|idle):[1-9][0-9]{0,3}[smhd]|merged|keep|loop-end)$ ]]; then
  REAP=$(python3 "$BIN/fleet_reap_policy.py" norm "$REAP") || exit 2
fi
# shellcheck source=/dev/null
[ -f "$BIN/../fleet.conf" ] && . "$BIN/../fleet.conf"
# shellcheck source=/dev/null
. "$BIN/fleet-lib.sh"
. "$BIN/fleet-ui-lang.sh"   # fleet_ui_fail — the one failure line (issue #1618)
# A non-login ssh (`fleet claude` from another computer, over fleet-thin.py --run)
# hands this a bare /usr/bin:/bin — no /opt/homebrew/bin, so every bare `tmux`
# below was «command not found». The tools' dirs, appended (fleet_path_fill: a
# PATH that already finds tmux is unchanged); every child inherits it.
PATH=$(fleet_path_fill); export PATH
# The agent file is on this machine — unless the release ships it (the core's or a
# plugin's, e.g. epic-driver), then every machine has it and the hub may place it
# (T672, T742: fleet_agent_file_travels).
[ -n "$AS_ARG" ] && [ -z "$NODE_ARG" ] && ! fleet_agent_file_travels "$AS_ARG" && NODE_ARG=local

# A machine name is one token (it is embedded in the --bg re-exec and handed to
# the hub); anything else is refused rather than guessed.
case "$NODE_ARG" in *[!A-Za-z0-9._-]*)
  printf 'dash-raw-session: --node %s is not a machine name (auto / local / <name>)\n' "$NODE_ARG" >&2
  fleet_ui_fail "raw: --node $NODE_ARG is not a machine name" "auto / local / <name>"
  exit 1 ;;
esac

SESS="${TARGET_SESS:-$(fleet_current_session)}"
[ -z "$SESS" ] && { printf 'dash-raw-session: no target tmux session\n' >&2; fleet_ui_fail "raw: no target tmux session"; exit 1; }
fleet_load_conf "$SESS"                       # multi-fleet: target THIS fleet's checkout
if [ -n "$CONTINUATION_ID" ]; then
  _proof_field=exit_operation_id; [ -z "$CONTINUATION_STOP" ] || _proof_field=stop_operation_id
  _proof=$(python3 -c 'import json,sys; print(json.dumps({"version":1,sys.argv[1]:sys.argv[2]}))' "$_proof_field" "$CONTINUATION_ID") || exit 2
  EXECUTION=$(python3 "$BIN/fleet_task_execution.py" prepare --snapshot "$EXECUTION" --fleet-id "$(fleet_uuid "$SESS")" --continuation "$_proof" --dispatch "$DISPATCH") || exit 2
fi
# Each fleet is its OWN tmux server on a named socket (== session name, issue
# #159). Route EVERY tmux call through TM() so it names the target fleet's socket
# explicitly — correct in-session ($TMUX set) and headless alike.
SOCK=$(fleet_socket "$SESS")
TM() { tmux -L "$SOCK" "$@"; }
# A refusal is a stderr line AND a toast (issue #683): a scratch is spawned
# headless too — a script's seeded scratch, dash-enter's guarded --name-file
# path — and a toast is on no screen that caller can read.
# stderr is the record; the status line is the glance. Exit 2 = at capacity
# (retry later), 1 = infrastructure, matching dash-issue-session.sh; 5 = a
# --strict-resume whose exact transcript is not there (nothing opened — the
# adapter's NOT_RESUMABLE, fleet-control-read.sh `resume`).
refuse() { printf 'dash-raw-session: %s\n' "${1#raw: }" >&2; FLEET_UI_SOCK=$SOCK fleet_ui_fail "$1"; }
# One record, one window (T847): a record a window here still runs is answered
# with THAT window, never a second one — a copy takes the same @fleet_id, and its
# reap once ended the record the first still worked (T842 / T844). A reopen of the
# same ID (--fid) and a parked session's wake (--resume) are that window's own
# return; FLEET_TASK_DUP_OK=1 opens one anyway.
if [ -n "$TASK_REF" ] && [ -z "$REOPEN_FID$RESUME_SID" ] && [ "${FLEET_TASK_DUP_OK:-0}" != 1 ]; then
  _tfid=''; case "${FLEET_TASK_FID:-}" in "$TASK_REF="*) _tfid=${FLEET_TASK_FID#"$TASK_REF="} ;; esac
  _ttask=$TASK_REF
  if [ -n "$CONTINUATION_ID" ]; then
    _tfid=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["execution_owner"].split("/")[1])' "$EXECUTION") || exit 2
    _ttask=''  # The old FID remains historical even if its window lingers.
  fi
  if _run=$(fleet_task_running "$_ttask" "$_tfid"); then
    _rs=${_run%%	*}; _rw=${_run#*	}
    printf 'dash-raw-session: %s 已在 %s:%s 跑 — 不再开第二个窗口\n' "$TASK_REF" "$_rs" "$_rw" >&2
    if [ "$PRINT_WIN" = 1 ]; then
      tmux -L "$_rs" display-message -p -t "$_rw" '#{window_id}	#{window_name}	#{@worktree}	#{@fleet_id}' 2>/dev/null
    fi
    exit 0
  fi
  unset _tfid _ttask _run _rs _rw
fi
# No spawning into ANOTHER fleet (issue #980): a caller sitting in a fleet pane may
# name only its own fleet. A caller outside any fleet (no pane, or an ad-hoc
# session with no fleet conf) is headless and names the fleet it means.
if [ -n "$TARGET_SESS" ] && [ -n "${TMUX:-}" ]; then
  _here=$(fleet_current_session)
  if [ -n "$_here" ] && [ "$_here" != "$TARGET_SESS" ] && [ -f "$(fleet_conf_file "$_here")" ]; then
    printf 'dash-raw-session: refusing to spawn into fleet %s from fleet %s — one fleet per login; pick the repo with --repo\n' "$TARGET_SESS" "$_here" >&2
    fleet_ui_fail "raw: no spawning into another fleet ($TARGET_SESS)" "use --repo"
    exit 1
  fi
  unset _here
fi
# compat-1v: 下一批删 — accept old Parent arguments without making a relationship.
# Caller credentials, repo authority and capacity checks are independent of them.
ORIGIN=''; ORIGIN_WID=''; ID_PARENT=''

# Which machine (issue #1541; the issue path's rule, #1425/#1475): --node, else —
# with the hub module on — FLEET_SPAWN_NODE, else auto. PLACING = the hub may
# send this scratch to another machine; decided for good below, after the repo
# is known (a no-repo or seeded scratch never travels).
NODE="$NODE_ARG"
if [ -z "$NODE" ] && [ "${CCQUOTA_FLEET:-0}" = 1 ]; then
  NODE="${FLEET_SPAWN_NODE:-$(fleet_spawn_node_default)}"   # personal machine → local (#1721)
  # ⌘P's 「新会话」 names where its own starts go (T992: FLEET_NEW_NODE, carried
  # as FLEET_START_NODE); an operator's FLEET_SPAWN_NODE still wins
  [ -z "${FLEET_SPAWN_NODE:-}" ] && [ -n "${FLEET_START_NODE:-}" ] && NODE=$FLEET_START_NODE
  case "$NODE" in ''|*[!A-Za-z0-9._-]*) NODE=auto ;; esac
fi
# A model chosen at creation (--model, task J7BN) is the hub's to place: it
# sends a DeepSeek session to its region's machine — no --node ⇒ auto, never
# the personal-machine / here-first «this machine».
if [ -n "$MODEL_ARG" ] && [ -z "$NODE_ARG" ] && [ -z "$PRESTART_DIR" ] && [ "${CCQUOTA_FLEET:-0}" = 1 ]; then
  NODE=auto
fi
# here-first (T992 — ⌘P's 「新会话」, the person's choice): this machine when its
# admission takes the session — no hub placement, no other machine's road
# (~2–4 s) — and the hub's placement only when it does not (the verdict held as
# CAP_HELD below, exactly as an `auto` start that this machine refused).
# A prestart's answers (T992, beside the record — see --prestart): taken when they
# are this start's — the same fleet and repo, written in the last 30 s, this
# machine admitted it — else nothing, and every step below runs as before.
# Its answers are read where they are needed (prestart_take, before the last
# asks): until then this run does its own steps that need neither — so a
# prestart beside the record means "this machine, admitted" here, and an answer
# that says otherwise (full, another fleet, too old) starts this run again
# without it, the old way (hub placement as `auto` would).
PRE_SLUG='' PRE_WT='' PRE_FILL='' PRE_AUTH='' PRE_USE=0
if [ -z "$PRESTART_DIR" ] && [ -n "${FLEET_PRESTART:-}" ] && [ -d "$FLEET_PRESTART" ] \
   && case "$NODE" in here-first|local) true ;; *) false ;; esac; then
  PRE_USE=1; NODE=local; HERE_ADMITTED=1
fi
# a prestart says it is done however it ends (a refusal too): its reader waits on it
[ -n "$PRESTART_DIR" ] && trap ': > "$PRESTART_DIR/done" 2>/dev/null' EXIT
if [ "$NODE" = here-first ]; then
  if fleet_session_cap_ok "$SESS" >/dev/null 2>&1; then NODE=local; HERE_ADMITTED=1
  else NODE=auto; fi
fi
PLACING=0
[ -n "$NODE" ] && ! fleet_node_is_self "$NODE" && PLACING=1
# @placed (issue T672): `hub` when the hub chose this machine, `fallback-local`
# when it could not be asked and the session opened here anyway; the bg pass
# decides it itself.
PLACED=''

# Session cap (issues #28, #70): a raw session is a real Claude session, so it is
# subject to the SAME global + per-fleet ceilings as an issue spawn. Refuse (with a
# human-readable reason) once a cap is reached, rather than quietly overspend.
# Placing (issue #1541): a scratch the hub may send to ANOTHER machine must not be
# stopped by THIS machine's caps — that is exactly when it should go elsewhere —
# so the verdict is held until placement answers, and enforced only if it opens here.
CAP_HELD=''
# The onboarding guide — the pinned `guide` window seeded /fleet-onboard — is a
# newcomer's first window: the memory room estimate is waived for it, the floor
# and the kernel's pressure are not (issue #3472, fleet_machine_admit). Only this
# admission sees the flag; nothing the window runs inherits it.
_admit_guide=0
[ "$NAME" = guide ] && [ "$PIN" = 1 ] && [ "$PROMPT" = /fleet-onboard ] && _admit_guide=1
if [ "${HERE_ADMITTED:-0}" = 1 ]; then
  :   # admitted a moment ago, by here-first (above): one admission, one reservation
elif ! cap_msg=$(FLEET_ADMIT_GUIDE=$_admit_guide fleet_session_cap_ok "$SESS"); then
  if [ "$PLACING" = 1 ] && [ "${CCQUOTA_FLEET:-0}" = 1 ]; then CAP_HELD=$cap_msg
  else refuse "$cap_msg"; exit 2; fi
elif [ -n "$PRESTART_DIR" ] && [ "$PLACING" = 0 ]; then
  HERE_ADMITTED=1   # this machine took it: the prestart's answer to hand on
fi

# Which repo (issue #789) — see the header. ONE rule, however many repos the fleet
# hosts (issue #1943): --repo, else the selected row's repo, else the fleet's only
# repo; several and none chosen ⇒ a no-repo scratch. The chosen repo's overlay
# replaces what fleet_load_conf resolved (possibly the CALLER window's repo).
# A named agent file's `fleet: repo` is the repo when the spawn names none (#3122).
# A start already known to be Codex never asks the Claude CLI for plugins (#4726).
# what this session's agent can do is asked of its adapter-table row (T620) — never its name
agent_col() { fleet_agent_get "$(fleet_agent_or_default "${AGENT:-${FLEET_AGENT:-}}")" "$1"; }
AS_FOR=$(fleet_agent_or_default "${AGENT:-$(fleet_dispatch_default)}")   # T1381: the asker's agent first
if [ "$NOREPO" != 1 ] && [ -z "$REPO_ARG" ] && [ -z "$SEL" ] && [ -n "$AS_ARG" ]; then
  REPO_ARG=$(python3 "$BIN/fleet-agent-def.py" launch "$AS_ARG" --dir "${FLEET_MAIN:-$PWD}" --for "$AS_FOR" 2>/dev/null \
    | awk -F'\t' '$1 == "repo" { print $2; exit }')
fi
if [ "$NOREPO" != 1 ]; then
  if [ -z "$REPO_ARG" ] && [ -n "$SEL" ]; then
    REPO_ARG=$(fleet_selection_repo "$SESS" "$SEL")
    [ "$REPO_ARG" = none ] && { REPO_ARG=''; NOREPO=1; }
  fi
  if [ -z "$REPO_ARG" ] && [ "$NOREPO" != 1 ]; then
    _all=$(fleet_repos "$SESS")
    case "$(printf '%s' "$_all" | grep -c .)" in
      1) REPO_ARG=$_all ;;
      # A fleet with no repo at all (issue #1937): every session is a no-repo one.
      0) NOREPO=1 ;;
      *) NOREPO=1 ;;
    esac
    unset _all
  fi
  if [ -n "$REPO_ARG" ]; then
    _registered=$(fleet_target_repo "$SESS" "$REPO_ARG") \
      || { refuse "raw: $REPO_ARG is not a uniquely registered repo this fleet hosts"; exit 1; }
    REPO_ARG=$_registered
    fleet_load_repo_conf "$SESS" "$REPO_ARG" \
      || { refuse "raw: $REPO_ARG is not a repo this fleet hosts"; exit 1; }
  fi
fi
[ "$NOREPO" = 1 ] && REPO_ARG=''

MAIN="${FLEET_MAIN:-}"
if [ -n "$PRESTART_DIR" ]; then
  # --prestart (T992): what this start can do before its record exists — the
  # admission ran above (here-first: this machine, or the hub's later); the
  # rest only when it opens here
  {
    printf 'sess=%s\nrepo=%s\nat=%s\nadmitted=%s\nnode=%s\n' "$SESS" "$REPO_ARG" "$(date +%s)" \
      "${HERE_ADMITTED:-0}" "$([ "${HERE_ADMITTED:-0}" = 1 ] && echo local || echo auto)"
  } > "$PRESTART_DIR/prep.part"
  if [ "${HERE_ADMITTED:-0}" = 1 ] && [ "$NOREPO" != 1 ] && [ -d "$MAIN/.git" ]; then
    BASE="${FLEET_BASE_BRANCH:-master}"
    ( fleet_fetch_bounded "$MAIN" "$BASE" ) </dev/null >/dev/null 2>&1 &
    fleet_repo_authority_guard "$REPO_ARG" --finish "$SESS" >/dev/null 2>"$PRESTART_DIR/auth.err"
    printf 'auth=%s\n' "$?" >> "$PRESTART_DIR/prep.part"
    _nco=''; [ "${FLEET_SPAWN_OVERLAP:-1}" != 0 ] && _nco=1
    alloc=$(FLEET_SCRATCH_NOCHECKOUT=$_nco fleet_scratch_alloc "$MAIN" "$BASE" "$SESS") || alloc=""
    if [ -n "$alloc" ]; then
      slug=${alloc%%	*}; wt=${alloc#*	}
      printf 'slug=%s\nwt=%s\n' "$slug" "$wt" >> "$PRESTART_DIR/prep.part"
      if [ -n "$_nco" ]; then
        FILL_MARK="$(fleet_cache_dir "$(fleet_slug "${REPO_ARG:-${FLEET_REPO:-$SESS}}")")/fill_$slug.pid"
        # the fill's own answer in <mark>.rc: the record's run is not its parent
        ( if [ -n "${FLEET_SPAWN_FILL_CMD:-}" ]; then sh -c "$FLEET_SPAWN_FILL_CMD" fill "$wt"
          else fleet_worktree_fill "$MAIN" "$wt"; fi; _r=$?; [ "$_r" = 0 ] && rm -f "$FILL_MARK"
          echo "$_r" > "$FILL_MARK.rc"; [ "$_r" = 0 ] && fleet_timing_at filled ) </dev/null >/dev/null 2>&1 &
        printf '%s\n' "$!" > "$FILL_MARK"
        printf 'fill=%s\n' "$FILL_MARK" >> "$PRESTART_DIR/prep.part"
      fi
    fi
  fi
  mv -f "$PRESTART_DIR/prep.part" "$PRESTART_DIR/prep"
  : > "$PRESTART_DIR/done"
  # Made ahead of its ↵ (⌘P's 「新会话」 box, FLEET_PRESTART_HOLD seconds): held
  # until a start takes it (`claimed`, prestart_take), else given back — the
  # worktree, its branch, its fill — and gone.
  _hold=${FLEET_PRESTART_HOLD:-0}; case "$_hold" in ''|*[!0-9]*) _hold=0 ;; esac
  if [ "$_hold" -gt 0 ]; then
    trap - EXIT
    ( _i=0
      while [ ! -f "$PRESTART_DIR/claimed" ] && [ -d "$PRESTART_DIR" ] && [ "$_i" -lt $((_hold * 4)) ]; do
        sleep 0.25; _i=$((_i + 1))
      done
      if [ -d "$PRESTART_DIR" ] && [ ! -f "$PRESTART_DIR/claimed" ]; then
        if [ -n "${slug:-}" ] && [ -n "${wt:-}" ]; then
          [ -n "${FILL_MARK:-}" ] && { _j=0; while [ ! -f "$FILL_MARK.rc" ] && [ "$_j" -lt 2400 ]; do sleep 0.05; _j=$((_j + 1)); done
                                       rm -f "$FILL_MARK" "$FILL_MARK.rc"; }
          fleet_scratch_free "$MAIN" "$slug" "$wt"
        fi
        rm -rf "$PRESTART_DIR"
      fi ) </dev/null >/dev/null 2>&1 &
  fi
  exit 0
fi
# The agent file it starts as (issue #3122), looked for from where it will run.
AS_KV=''; TEMPLATE_AGENT=''
if [ -n "$AS_ARG" ]; then
  python3 "$BIN/fleet-agent-def.py" check-role "$AS_ARG" || exit 3
  _asdir=$(fleet_norepo_cwd "$RESUME_SID"); [ "$NOREPO" != 1 ] && [ -n "$MAIN" ] && _asdir=$MAIN
  # A file shipped with the release is on every machine (issue T672): it travels;
  # a file only here opens here.
  if [ -n "$NODE_ARG" ] && ! fleet_node_is_self "$NODE_ARG" && ! fleet_agent_file_travels "$AS_ARG"; then
    refuse "raw: --as $AS_ARG opens on this machine (the agent file is here), not on $NODE_ARG"; exit 1
  fi
  # the dispatch that called us read this very file a moment ago (T716): its answer
  if [ -n "${FLEET_AS_KV:-}" ] && [ "${FLEET_AS_KV_FOR:-}" = "$AS_ARG	$AS_FOR	$_asdir" ]; then
    AS_KV=$FLEET_AS_KV
  elif ! AS_KV=$(python3 "$BIN/fleet-agent-def.py" launch "$AS_ARG" --dir "$_asdir" --for "$AS_FOR" 2>&1); then
    refuse "raw: ${AS_KV##*fleet-agent-def: }"; exit 1
  fi
  unset FLEET_AS_KV FLEET_AS_KV_FOR
  unset _asdir
fi
as_kv() { printf '%s\n' "$AS_KV" | awk -F'\t' -v k="$1" '$1 == k { print substr($0, length(k) + 2); exit }'; }
if [ -n "$AS_KV" ]; then
  if [ -z "$REAP" ] && [ -n "$(as_kv reap)" ]; then
    REAP=$(python3 "$BIN/fleet_reap_policy.py" norm "$(as_kv reap)") \
      || { refuse "raw: $(as_kv file): fleet.reap is not a reap policy"; exit 1; }
  fi
  TEMPLATE_AGENT=$(as_kv agent)
  [ -n "$AGENT" ] || AGENT=$TEMPLATE_AGENT
fi
_ra=''
if [ -n "$DISPATCH" ] && [ "${FLEET_DISPATCH_RESOLVED:-x}" = "${EXPLICIT_AGENT}	${TEMPLATE_AGENT}	${FLEET_AGENT:-}" ]; then
  # resolved from these very three by the dispatch that made it (T992): its agent
  case "$DISPATCH" in *'"resolved_agent":"'*) _ra=${DISPATCH#*'"resolved_agent":"'}; _ra=${_ra%%'"'*} ;; esac
fi
case "$_ra" in
  claude|codex) AGENT=$_ra ;;
  *) DISPATCH=$(python3 "$BIN/fleet_dispatch.py" --with-agent ${EXPLICIT_AGENT:+--agent "$EXPLICIT_AGENT"} \
       --template "$TEMPLATE_AGENT" --default "${FLEET_AGENT:-}" --accepted "$DISPATCH") || exit 2
     AGENT=${DISPATCH%%$'\n'*}
     DISPATCH=${DISPATCH#*$'\n'} ;;
esac
unset _ra FLEET_DISPATCH_RESOLVED

# A machine whose launcher starts no session of this agent (fleet_agent_refused_here
# — a Codex-only pod and Claude) never opens a window for it: here-first / a
# prestart / auto go to the hub's placement with this machine said not here (the
# verdict held as CAP_HELD, so no fallback below opens it here either), and a
# no-repo scratch travels like a task's (any of the person's machines) — the hub
# itself refuses Claude on such a pod (computeFor, the pass). A start named at this
# machine, or with no hub to ask, is refused here with the reason. Nothing else
# changes: on any other machine the rule answers rc 1 and this block is skipped.
AGENT_NOT_HERE=''
if AGENT_NOT_HERE=$(fleet_agent_refused_here "$AGENT"); then
  if [ -n "$PRESTART_DIR" ]; then
    refuse "raw: $AGENT_NOT_HERE"; exit 2   # a prestart takes nothing that cannot open here
  fi
  if [ "$PLACING" = 0 ] && [ "${HERE_ADMITTED:-0}" = 1 ] && [ -z "$NODE_ARG" ] && [ -z "${FLEET_SPAWN_NODE:-}" ] \
     && [ "${CCQUOTA_FLEET:-0}" = 1 ]; then
    NODE=auto; PLACING=1; HERE_ADMITTED=0; PRE_USE=0; PRE_SLUG='' PRE_WT='' PRE_FILL='' PRE_AUTH=''
    unset FLEET_PRESTART
  fi
  if [ "$PLACING" = 1 ] && [ "${CCQUOTA_FLEET:-0}" = 1 ]; then
    CAP_HELD=$AGENT_NOT_HERE
  else
    refuse "raw: $AGENT_NOT_HERE"; exit 1
  fi
else
  AGENT_NOT_HERE=''
fi

if [ "$NOREPO" != 1 ]; then
  [ -d "$MAIN/.git" ] || { refuse "raw: FLEET_MAIN is not a git checkout — set it in fleet.conf"; exit 1; }
fi
BASE="${FLEET_BASE_BRANCH:-master}"
# The base is fetched while the hub is asked (T716): the allocation below waits
# for this fetch (or finds it fresh) instead of starting its own after every
# answer is in. Bounded like it (FLEET_POOL_FETCH_SECS); a start that ends
# elsewhere or is refused leaves only a fetched ref behind.
if [ "$NOREPO" != 1 ] && [ -z "$WT_ARG" ] && [ -n "$MAIN" ] && [ -d "$MAIN/.git" ]; then
  ( fleet_fetch_bounded "$MAIN" "$BASE" ) </dev/null >/dev/null 2>&1 &
fi
# The person's authority is asked ONCE a start (T716): a 看台 that asked it a
# moment ago hands its answer down (FLEET_AUTHORITY_SEEN="<mode> <epoch s>", go_new),
# and the --finish below — the last look before the window — is skipped only when
# the hub just placed it (the hub gated that placement itself, a moment ago).
# FLEET_AUTHORITY_FRESH_SECS (30): how long a handed-down answer stands; 0 asks
# every time, as before.
_auth_fresh() {   # <epoch s> → rc 0 when younger than the fresh window
  local f="${FLEET_AUTHORITY_FRESH_SECS:-30}" n
  case "$f$1" in *[!0-9]*|'') return 1 ;; esac
  [ "$f" -gt 0 ] || return 1
  n=$(date +%s); [ $((n - $1)) -ge 0 ] && [ $((n - $1)) -lt "$f" ]
}
_seen=${FLEET_AUTHORITY_SEEN:-} && _seen_mode=${_seen%% *} _seen_at=${_seen##* }
if [ "$NOREPO" != 1 ]; then
  if ! case "$_seen_mode" in hub|legacy) _auth_fresh "$_seen_at" ;; *) false ;; esac; then
    fleet_repo_authority_guard "${REPO_ARG:-${FLEET_REPO:-}}" --gate "$SESS" >/dev/null \
      || { refuse "$FLEET_AUTHORITY_ERROR"; exit 1; }
  fi
fi
unset _seen _seen_mode _seen_at

# Backgrounded spawn (issues #304, #444): the cheap/authoritative checks above (session
# cap, MAIN) have passed synchronously, so a refusal is immediate and lands on the
# status line. Now hand the SLOW half — `git fetch` + the `git worktree add` retry
# loop + the window launch — to the BACKGROUND so the ⌃s keypress returns INSTANTLY
# instead of freezing the dash on checkout. Re-exec ourselves with no --bg (so the
# bg pass just spawns) and any name staged in a temp file (arbitrary user text —
# NEVER interpolated into the run-shell string). Only --bg backgrounds; a headless
# CLI call falls straight through and spawns in the foreground. The dash pane has
# $TMUX on THIS fleet's server, so bare fleet_bg lands correctly.
#
# The trailing `>/dev/null 2>&1` is REQUIRED, not tidiness (issues #192, #446):
# `run-shell` surfaces a backgrounded job's STDOUT as a view-mode overlay on the
# INVOKING pane — which is now the dash itself, not a popup that closes. One stray
# line (`git worktree add`'s "HEAD is now at …") therefore covered the dash until
# the user pressed Esc. Outcomes are reported via `tmux display-message`, so the
# job has nothing to say on stdout; the redirect keeps it that way for good.
if [ "$BG" = 1 ]; then
  nfarg=""; pfarg=""; dfarg=""
  if [ -n "$NAME" ]; then
    nf=$(mktemp "${TMPDIR:-/tmp}/dash-raw.XXXXXX") || { refuse "raw: cannot stage the scratch name"; exit 1; }
    printf '%s' "$NAME" > "$nf"
    nfarg=" --name-file='$nf'"
  fi
  if [ -n "$PROMPT" ]; then
    pf=$(mktemp "${TMPDIR:-/tmp}/dash-raw.XXXXXX") || { refuse "raw: cannot stage the scratch prompt"; exit 1; }
    printf '%s' "$PROMPT" > "$pf"
    pfarg=" --prompt-file='$pf'"
  fi
  if [ -n "$DRAFT" ]; then
    df=$(mktemp "${TMPDIR:-/tmp}/dash-raw.XXXXXX") || { refuse "raw: cannot stage the scratch draft"; exit 1; }
    printf '%s' "$DRAFT" > "$df"
    dfarg=" --draft-file='$df'"
  fi
  # The RESOLVED repo rides along (issue #789), so the bg pass cannot re-resolve
  # the highlighted row the operator moved off in between.
  rarg=''; [ "$NOREPO" = 1 ] && rarg=' --no-repo'; [ -n "$REPO_ARG" ] && rarg=" --repo='$REPO_ARG'"
  pinarg=''; [ "$PIN" = 1 ] && pinarg=' --pin'
  # --node rides along (issue #1541): the placement itself runs in the bg pass, so
  # the keypress returns at once while the hub is asked; the pass must see the
  # same decision whatever its environment. One sanitized token (checked above).
  nodearg=''; [ -n "$NODE" ] && nodearg=" --node=$NODE"
  owarg=''
  # canonical (checked above): no quote or space can be in it
  [ -n "$REAP" ] && owarg="$owarg --reap=$REAP"
  [ -n "$REAP_ORIGIN" ] && owarg="$owarg --reap-origin=$REAP_ORIGIN"   # a word, checked above
  [ -n "$SOURCE" ] && owarg="$owarg --source=$SOURCE"   # a word, checked above
  [ "$TEST_ID" = 1 ] && owarg="$owarg --test-identity"
  [ "$PLACEHOLDER" = 1 ] && owarg="$owarg --placeholder"
  [ -n "$TASK_REF" ] && owarg="$owarg --task=$TASK_REF"   # T<n>, checked above
  [ -n "$MODEL_ARG" ] && owarg="$owarg --model=$MODEL_ARG"   # deepseek[-pro], checked above
  [ -n "$CC_MODEL" ] && owarg="$owarg --model=$CC_MODEL"   # opus|sonnet|haiku, checked above
  [ -n "$MCP_ONLY" ] && owarg="$owarg --mcp=$MCP_ONLY"   # names and commas, checked above
  [ -n "$RESUME_SID" ] && owarg="$owarg --resume=$RESUME_SID"   # hex + dashes, checked above
  case "$WT_ARG" in '') ;; *"'"*) refuse "raw: --worktree path has a quote"; exit 1 ;;
    *) owarg="$owarg --worktree='$WT_ARG'" ;; esac
  _dispatch_q=$(python3 -c 'import shlex,sys; print(shlex.quote(sys.argv[1]))' "$DISPATCH") || exit 2
  _execution_bg=''
  if [ -n "$EXECUTION" ]; then _execution_bg="FLEET_TASK_EXECUTION=$(python3 -c 'import shlex,sys; print(shlex.quote(sys.argv[1]))' "$EXECUTION") "; fi
  [ "${FLEET_TASK_CONTROL_VERSION:-}" != 1 ] || _execution_bg="${_execution_bg}FLEET_TASK_CONTROL_VERSION=1 "
  fleet_bg "${_execution_bg}FLEET_DISPATCH=$_dispatch_q FLEET_SPAWN_FOCUS='${FLEET_SPAWN_FOCUS:-0}' bash '$0'$nfarg$pfarg$dfarg$pinarg$nodearg$owarg${AGENT:+ --agent=$AGENT}${AS_ARG:+ --as=$AS_ARG}$rarg${TARGET_SESS:+ '$TARGET_SESS'} >/dev/null 2>&1" \
    || { [ -n "$nfarg" ] && rm -f "$nf"; [ -n "$pfarg" ] && rm -f "$pf"; [ -n "$dfarg" ] && rm -f "$df"
         refuse "raw: background dispatch failed"; exit 1; }
  exit 0
fi

# --- Which machine opens it (issue #1541, EPIC #1529 R3) ------------------------
# `--node` means for a scratch what it means for an issue session (#1425): `auto`
# / `local` / this machine's name open it here; another machine's name — or
# `auto`, when the hub picks another machine — opens it THERE. The hub's pick_node
# chooses among this person's machines that host the repo (offline, >0.8
# load/core, <1 GiB free or at the per-person cap are out, the rest scored on
# account headroom + load); the chosen machine's node runs this script headless
# (fleet-control-read.sh start … scratch), with this scratch's name; nothing opens here
# and we exit 0 with the machine on stderr and the toast. No lease is involved: a
# scratch has no issue, and its scratch-<N> is minted on the machine that opens
# it. REMOTE is waited on (the hub's 30 s) until that machine really opened the
# window or really refused it (#1586): refused ⇒ its reason and the exit a refusal
# here gives (2 full · 1 else); no final state ⇒ exit 1, never a success. A hub
# that cannot be asked, or no machine that can take it, falls back to opening it
# here for `auto` — and refuses for a machine named explicitly. Never placed: a
# draft (--draft: its words are typed, never sent) and a no-repo scratch with no
# task record (⌘N, the guide, a scheduled agent task — nothing on the hub to read
# it back by) — named elsewhere they are refused, under `auto` they open here.
# Hub module off: nothing runs unless --node names another machine.
# A seeded scratch travels (issue T672): its words ride the start as the
# scratch's body — a task's past the hub's 4000 characters cut, the record keeps
# them all. A no-repo one bound to its record travels too (T742: an EPIC driver,
# an orchestrator's no-repo task) — any machine of the person's may take it, no
# repo to filter by. An agent file only this machine has keeps it here.
PLACE_AS=''
if [ "$PLACING" = 1 ] && [ -n "$AS_ARG" ]; then
  if fleet_agent_file_travels "$AS_ARG"; then PLACE_AS=$AS_ARG; else _as_here=1; fi
fi
# A model chosen at creation (--model, task J7BN) rides the placement
# (FLEET_PLACE_MODEL → ccquota place --model) — except where nothing travels.
if [ "$PLACING" = 1 ]; then
  if { [ "$NOREPO" = 1 ] && [ -z "$TASK_REF" ] && [ -z "$AGENT_NOT_HERE" ]; } || [ -n "$DRAFT" ] || [ -n "${_as_here:-}" ] || [ -n "$CC_MODEL$MCP_ONLY" ]; then
    _why='a no-repo scratch with no task record'
    [ -n "$DRAFT" ] && _why='a draft scratch (--draft)'
    [ -n "$CC_MODEL" ] && _why="a session on a chosen model (--model $CC_MODEL)"
    [ -n "$MCP_ONLY" ] && _why="a session with its own MCP list (--mcp $MCP_ONLY)"
    [ -n "${_as_here:-}" ] && _why="a session as $AS_ARG (the agent file is here)"
    if [ "$NODE" != auto ]; then refuse "raw: $_why opens on this machine only — not opening it on $NODE"; exit 1; fi
    PLACING=0
  elif [ "${CCQUOTA_FLEET:-0}" != 1 ]; then
    if [ "$NODE" != auto ]; then refuse "raw: --node $NODE needs the hub (CCQUOTA_FLEET=1) — not opening a scratch elsewhere"; exit 1; fi
    PLACING=0
  fi
  unset _why
fi
if [ "$PLACING" = 1 ]; then
  _prepo="${REPO_ARG:-$(fleet_norm_repo "${FLEET_REPO:-}")}"
  [ "$NOREPO" = 1 ] && _prepo=''   # no repo to place by: any of the person's machines (T742)
  python3 "$BIN/fleet_dispatch.py" --accepted "$DISPATCH" --task "$TASK_REF" --placement-code 0 >/dev/null || exit 2
  _dispatch_result=$(mktemp "${TMPDIR:-/tmp}/fleet-dispatch.XXXXXX") || exit 1
  _body=''
  if [ -n "$PROMPT" ]; then
    _body=$(mktemp "${TMPDIR:-/tmp}/fleet-place-body.XXXXXX") || exit 1
    printf '%s' "$PROMPT" | python3 -c 'import sys
t = sys.stdin.read(); ref = sys.argv[1]
if len(t) > 4000:
    note = "\n\n…（全文见任务记录 %s）" % ref if ref else "\n\n…"
    t = t[:4000 - len(note)].rstrip() + note
sys.stdout.write(t)' "$TASK_REF" > "$_body" || exit 1
  fi
  # the hub's own words when it could not be asked or said no outside the answer
  # line (fleet_hub_place's one stderr note — `placement refused: HTTP 409 — …`):
  # kept, so a refusal says THAT, never a guessed 「hub unreachable」 (T675)
  _place_err=$(mktemp "${TMPDIR:-/tmp}/fleet-place-err.XXXXXX") || _place_err=/dev/null
  # FLEET_PLACE_LOCAL_DISPATCH (T716): an accepted dispatch the hub places HERE
  # is answered LOCAL and opened by this run, not sent back through this
  # machine's node (a second run of this script, a 1 s poll)
  _place_name=$(printf '%s' "$NAME" | python3 -c 'import sys; print(" ".join(sys.stdin.read().replace("#", "").split())[:64], end="")')
  place_out=$(FLEET_DISPATCH_RESULT="$_dispatch_result" FLEET_EXECUTION_RESULT="$_dispatch_result.execution" FLEET_DISPATCH="$DISPATCH" FLEET_PLACE_NOT_HERE="$CAP_HELD" \
    FLEET_PLACE_LOCAL_DISPATCH="${FLEET_PLACE_LOCAL_DISPATCH:-1}" \
    FLEET_PLACE_AS="$PLACE_AS" FLEET_PLACE_BODY_FILE="$_body" FLEET_PLACE_MODEL="$MODEL_ARG" \
    fleet_hub_place "$SESS" "$_prepo" scratch "$NODE" "" "$AGENT" '' '' "$_place_name" "$REAP" 2>"$_place_err"); place_rc=$?
  fleet_timing_at placed   # the hub's placement answered (T716; nothing without a ↵)
  [ -n "$_body" ] && rm -f "$_body"
  _place_note=''
  if [ "$_place_err" != /dev/null ]; then
    cat "$_place_err" >&2
    _place_note=$(sed -n -e 's/^fleet: \(.*\) — placing .*/\1/p' -e 's/^fleet: \(.*\) — opening .*/\1/p' "$_place_err" | tail -n 1)
    rm -f "$_place_err"
  fi
  if [ -s "$_dispatch_result" ]; then
    DISPATCH=$(python3 "$BIN/fleet_dispatch.py" --agent "$AGENT" --accepted "$(cat "$_dispatch_result")") || { rm -f "$_dispatch_result"; exit 2; }
    TASK_REF=$(printf '%s' "$DISPATCH" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("task", ""))')
  fi
  if [ -s "$_dispatch_result.execution" ]; then EXECUTION=$(cat "$_dispatch_result.execution"); fi
  rm -f "$_dispatch_result" "$_dispatch_result.execution"

  _pv=${place_out%%$'\t'*}; _why=''; case "$place_out" in *$'\t'*) _why=${place_out#*$'\t'} ;; esac
  # Issue #1610: machines that declined first (the hub tried the next one).
  case "$_why" in *$'\t'after\ *)
    printf 'dash-raw-session: scratch 先被 %s 拒绝，入口已换下一台\n' "$(printf '%s' "${_why##*$'\t'after }" | sed 's/:[^,]*//g; s/,/、/g')" >&2
    _why=${_why%$'\t'after *} ;;
  esac
  case "$place_rc:$_pv" in
    4:REFUSED\ QUEUED)
      # Still in the person's line for a working slot (claude-fleet#5795):
      # never opened here instead — that would walk past the line.
      refuse "raw: scratch ${_why:-排队中：同时在干活的会话已到上限}"
      exit 2 ;;
    4:REFUSED\ ALL_DECLINED)
      refuse "raw: scratch 每台机器都拒绝了: ${_why:-no reason given}"
      [ -n "$CAP_HELD" ] && exit 2; exit 1 ;;
    0:REMOTE\ *)
      read -r _ _m _op _st _w _wid _ <<<"$_pv"
      if [ "$_st" = 'done' ]; then
        printf 'dash-raw-session: scratch → %s 已开窗 %s (hub operation %s) — %s\n' "$_m" "$_w" "$_op" "$_why" >&2
        # a 看台 goes to it there (T716): `REMOTE <machine> <worker_id> <window>`,
        # the line --print gives instead of a window here
        [ "$PRINT_WIN" = 1 ] && [ -n "${_wid:-}" ] && printf 'REMOTE\t%s\t%s\t%s\n' "$_m" "$_wid" "$_w"
      else
        printf 'dash-raw-session: scratch → %s (hub operation %s, %s) — %s\n' "$_m" "$_op" "$_st" "$_why" >&2
      fi
      exit 0 ;;   # placed: its row on the list is the answer (issue #1618)
    5:DECLINED\ *)
      # That machine's spawn refused it: its reason, its class of exit.
      read -r _ _m _op _x <<<"$_pv"
      refuse "raw: scratch 被 $_m 拒绝 (exit $_x): ${_why:-no reason given}"
      [ "$_x" = 2 ] && exit 2; exit 1 ;;
    6:UNKNOWN\ *)
      read -r _ _m _op <<<"$_pv"
      refuse "raw: scratch 已派到 $_m (hub operation $_op)，但没等到结果 — 未知，不当成功: ${_why:-no final state}"
      exit 1 ;;
    0:LOCAL\ *)
      PLACED=hub
      printf 'dash-raw-session: scratch 开在本机 %s — %s\n' "${_pv#LOCAL }" "$_why" >&2 ;;
    *)
      if [ "$NODE" != auto ]; then
        refuse "raw: scratch 不能开在 $NODE: ${_why:-${_pv:-${_place_note:-入口没有给出回答（exit ${place_rc}）}}}"
        [ "$place_rc" = 4 ] && exit 2; exit 1
      fi
      # A model chosen at creation (task J7BN) is the hub's to place: never this
      # machine's fallback (it would run outside its region).
      if [ -n "$MODEL_ARG" ]; then
        refuse "raw: --model $MODEL_ARG 只由入口安排到它的区域，入口没有安排: ${_why:-${_pv:-${_place_note:-入口没有给出回答（exit ${place_rc}）}}}"
        [ "$place_rc" = 4 ] && exit 2; exit 1
      fi
      # The hub placed it nowhere and this machine already said no (T672): refused,
      # both reasons named — never opened here past its own gate.
      if [ "$place_rc" = 4 ] && [ -n "$CAP_HELD" ]; then
        refuse "raw: scratch 没有机器能接 — 入口: ${_why:-${_pv:-no reason given}}；本机: $CAP_HELD"; exit 2
      fi
      # Never reached (T672, rc 11): nothing was sent, so opening here can double
      # nothing — this machine's fallback, said and stamped. A send that may have
      # arrived (rc 1, a timeout) is not opened here (#4392).
      _pc=$place_rc; [ "$place_rc" = 11 ] && _pc=10
      python3 "$BIN/fleet_dispatch.py" --accepted "$DISPATCH" --placement-code "$_pc" >/dev/null || exit 1
      [ "$place_rc" = 4 ] && printf 'dash-raw-session: 没有机器能接这个 scratch (%s) — 开在本机\n' "$_why" >&2
      if [ "$place_rc" = 11 ]; then
        PLACED=fallback-local
        [ -n "$CAP_HELD" ] || printf 'dash-raw-session: hub 不可达 — scratch 本机兜底 (@placed fallback-local)\n' >&2
      fi
      unset _pc ;;
  esac
  unset _u _pv _why _prepo _body _place_note
fi
unset _as_here
# Opening here after all: this machine's cap verdict, held above, now applies.
if [ -n "$CAP_HELD" ]; then refuse "$CAP_HELD"; exit 2; fi
# Opening here: a node the hub typed client runs no session (issue #4886).
if fleet_client_refuse '开会话' --kept 2>/dev/null; then
  refuse "raw: 这台是客户端，任务在托管节点上跑"; exit 1
fi

# In-flight marker (issue #531). Only the FOREGROUND pass reaches here — the --bg
# dispatcher above re-execs + exits, so its instant return holds no slot. From now
# until this spawn's WINDOW exists (and counts via fleet_session_count) the marker
# makes THIS spawn visible to every other spawn's cap check, so a flood — the
# multi-line paste storm, a wedged Enter/⌃s key — can't all pass the cap before any
# of them lands a window (the 2026-09-03 incident: 244 concurrent `worktree add`s,
# global cap 4 bypassed, disk 30→6 GB). Removed on ANY exit (success, a
# worktree-add failure, a lost-cap race). The cap check already ran above, so this
# spawn is never counted against itself.
_inflight="$(fleet_inflight_mark "$SESS")"
trap 'rm -f "$_inflight" 2>/dev/null' EXIT
# the cold overlap's filler (T992): waited for before the worktree is rolled back
FILL_PID='' FILL_MARK=''
raw_fill_stop() { [ -n "$FILL_PID" ] && { raw_fill_wait; rm -f "$FILL_MARK" "$FILL_MARK.rc"; FILL_PID=''; }; return 0; }
# raw_fill_wait → the fill's exit: our child's `wait`, or a prestart's <mark>.rc
raw_fill_wait() {
  if [ "$FILL_PID" = prestart ]; then
    local i=0
    while [ ! -f "$FILL_MARK.rc" ] && [ "$i" -lt 2400 ]; do sleep 0.05; i=$((i + 1)); done
    return "$(cat "$FILL_MARK.rc" 2>/dev/null || echo 1)"
  fi
  wait "$FILL_PID" 2>/dev/null
}

# Window name (issue #225): an optional --name wins; otherwise the auto
# `scratch-<N>` (N == the worktree suffix, allocated below). A custom name is
# sanitized (trim; strip control chars + `#`, the tmux format char; cap 24 display
# columns — 12 CJK glyphs)
# but its casing/spacing is PRESERVED — it's the user's scratch label, not a kebab
# slug. If it sanitizes to a panel name the dash hides (plan/dash/backlog), or
# empties out, fall back to the auto name with a one-line note (non-blocking: the
# user still gets a window).
note=""
custom=""
if [ -n "$NAME" ]; then
  san=$(printf '%s' "$NAME" \
    | LC_ALL=C tr -d '[:cntrl:]#' \
    | LC_ALL=C sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
  # Cap at 24 DISPLAY columns — not 24 code points, not 24 bytes (issue #534). The
  # dash prompt line hands its text over as this name, so CJK is the everyday case:
  # a CJK glyph is 2 columns (12 glyphs fit), and the old byte-wise `cut -c` under
  # the C locale (the spawn runs under run-shell, whose locale is not ours to
  # assume) split the last glyph in half — a lone lead byte in the status line.
  # fleet_clip_display is wcwidth-aware and locale-independent (the same clip the
  # dash rows use); re-trim, since the clip can land right after a space.
  fleet_clip_display 24 "$san"; san="${clip_out:-}"
  san=$(printf '%s' "$san" | LC_ALL=C sed -e 's/[[:space:]]*$//')
  case "$san" in
    plan|dash|backlog|home) note="'$san' is reserved — named it scratch instead" ;;
    "")                note="name empty after sanitize — named it scratch instead" ;;
    *)                 custom="$san" ;;
  esac
fi

# A task's window is admitted by its own ID (EPIC T497 C8): nothing is claimed,
# a --resume with --task is the same session back (its ID's ledger names the
# conversation), and the gate below asks only the person's authority.
# prestart_take — the prestart's answers, once it is done: this start's (the same
# fleet + repo, this machine admitted it, < 30 s old) ⇒ its worktree, fill and
# --finish are ours; anything else ⇒ this script again, without the prestart.
prestart_take() {
  [ "$PRE_USE" = 1 ] || return 0
  local i=0 ok=0
  while [ ! -f "$FLEET_PRESTART/done" ] && [ "$i" -lt 300 ]; do sleep 0.02; i=$((i + 1)); done
  _pv() { sed -n "s/^$1=//p" "$FLEET_PRESTART/prep" 2>/dev/null | head -n 1; }
  [ "$(_pv sess)" = "$SESS" ] && [ "$(_pv repo)" = "$REPO_ARG" ] && [ "$(_pv admitted)" = 1 ] \
    && [ "$(_pv node)" = local ] && [ $(( $(date +%s) - $(_pv at) )) -lt "${FLEET_PRESTART_HOLD_MAX:-150}" ] && ok=1
  # taken: a hold (⌘P's box made it ahead) gives nothing back now
  [ "$ok" = 1 ] && : > "$FLEET_PRESTART/claimed"
  if [ "$ok" != 1 ]; then
    rm -rf "$FLEET_PRESTART"
    exec env -u FLEET_PRESTART FLEET_START_NODE=auto bash "$0" ${RAW_ARGV[@]+"${RAW_ARGV[@]}"}
  fi
  PRE_SLUG=$(_pv slug); PRE_WT=$(_pv wt); PRE_FILL=$(_pv fill); PRE_AUTH=$(_pv auth); PRE_REPO=$(_pv repo)
  unset -f _pv
}
# These last asks of the hub — the authority's --finish, the task's history and
# its ID's take — run BESIDE the worktree's allocation (T992: one after another
# they were ~1.2 s before the first git command): each writes its answer to a
# file of its own, and pre_wait reads them before anything the window needs.
# Nothing is opened before they answer; a refusal gives the worktree back.
prestart_take   # the prestart's answers (or this run, again, without them)
PRE=$(mktemp -d "${TMPDIR:-/tmp}/raw-pre.XXXXXX") || exit 2
pre_pids='' late_pids=''
# A record THIS start made a moment ago (FLEET_DISPATCH_FRESH, its epoch s — the
# dispatch that made it, T992): nothing else holds its ID and it has no history,
# so its asks — history, take, current — need not hold the window. They run
# beside it, late_wait reads them before this says the window opened, and a "no"
# takes the window and its worktree back before the agent is even up. Anything
# else (a redo, a controlled execution, an older dispatch) asks first, as before.
DEFER=0
case "${FLEET_DISPATCH_FRESH:-}" in ''|*[!0-9]*) ;; *)
  [ -z "$EXECUTION" ] && [ -n "$TASK_REF" ] && [ $(( $(date +%s) - FLEET_DISPATCH_FRESH )) -lt 10 ] \
    && [ "${FLEET_DEFER_ASKS:-1}" != 0 ] && DEFER=1 ;;
esac
unset FLEET_DISPATCH_FRESH
# the wrapper's last current read stands on this one's answer (`<rc> <epoch s>`)
CUR_FILE="${TMPDIR:-/tmp}/raw-cur.$$"; rm -f "$CUR_FILE"
if [ "$NOREPO" != 1 ] && [ "$PLACED" != hub ] && [ "$PRE_AUTH" != 0 ]; then
  ( fleet_repo_authority_guard "${REPO_ARG:-${FLEET_REPO:-}}" --finish "$SESS" >/dev/null 2>"$PRE/auth.err"
    echo $? > "$PRE/auth.rc" ) </dev/null &
  pre_pids="$pre_pids $!"
fi
if [ -z "$EXECUTION" ] && [ -n "$TASK_REF" ] && [ "${FLEET_TASK_CONTROL_VERSION:-}" != 1 ]; then
  ( python3 "$BIN/fleet_task_execution.py" check-history --task-ref "$TASK_REF" >/dev/null 2>"$PRE/hist.err"
    echo $? > "$PRE/hist.rc" ) </dev/null &
  if [ "$DEFER" = 1 ]; then late_pids="$late_pids $!"; else pre_pids="$pre_pids $!"; fi
  if ! fleet_is_fid "$REOPEN_FID"; then
    ( fleet_task_take "$TASK_REF" > "$PRE/take.out"; echo $? > "$PRE/take.rc" ) </dev/null &
    if [ "$DEFER" = 1 ]; then late_pids="$late_pids $!"; else pre_pids="$pre_pids $!"; fi
  fi
fi
# The accepted task is still current (not cancelled, the same attempt): asked
# with the others, answered before the window (a cancelled start never opens
# one). The wrapper asks once more, last, right before the agent's credentials.
# A controlled execution's read keeps its place after the execution's own
# synchronization (below, before the window): its order is the hub's contract.
case "${EXECUTION:+x}:${DISPATCH:-}" in
  :*'"task":"'*|:*'"task": "'*)
    ( python3 "$BIN/fleet_dispatch.py" --accepted "$DISPATCH" --check-current \
        >/dev/null 2>"$PRE/cur.err"; _r=$?; echo "$_r" > "$PRE/cur.rc"
      [ "$_r" = 0 ] && date +%s > "$PRE/cur.at"
      printf '%s %s\n' "$_r" "$(date +%s)" > "$CUR_FILE.part" && mv -f "$CUR_FILE.part" "$CUR_FILE" ) </dev/null &
    if [ "$DEFER" = 1 ]; then late_pids="$late_pids $!"; else pre_pids="$pre_pids $!"; fi ;;
esac
# pre_wait → rc 0 when every early ask said yes (its refusal said, rc 1/2)
pre_wait() {
  local p
  for p in $pre_pids; do wait "$p" 2>/dev/null; done
  pre_pids=''
  if [ -f "$PRE/auth.rc" ] && [ "$(cat "$PRE/auth.rc")" != 0 ]; then
    FLEET_AUTHORITY_ERROR=$(tail -n 1 "$PRE/auth.err" 2>/dev/null)
    [ -n "$FLEET_AUTHORITY_ERROR" ] || FLEET_AUTHORITY_ERROR='repo authority: check failed'
    refuse "$FLEET_AUTHORITY_ERROR"; return 1
  fi
  [ "$DEFER" = 1 ] && return 0   # the record's own asks: late_wait, beside the window
  pre_said
}
# pre_said → the record's asks' answers (history, current): rc 0 · their refusal said
pre_said() {
  if [ -f "$PRE/hist.rc" ] && [ "$(cat "$PRE/hist.rc")" != 0 ]; then
    cat "$PRE/hist.err" >&2 2>/dev/null; return 2
  fi
  [ -f "$PRE/cur.at" ] && PRE_CUR_AT=$(cat "$PRE/cur.at")
  if [ -f "$PRE/cur.rc" ] && [ "$(cat "$PRE/cur.rc")" != 0 ]; then
    cat "$PRE/cur.err" >&2 2>/dev/null
    refuse "raw: accepted task start refused"; return 2
  fi
  return 0
}
# late_wait → rc 0 when a fresh record's asks (beside the window) all said yes —
# and its ID was this machine's to take (`here` / `first`, as assumed when the
# window was stamped with it)
late_wait() {
  local p
  [ "$DEFER" = 1 ] || return 0
  for p in $late_pids; do wait "$p" 2>/dev/null; done
  late_pids=''
  pre_said || return $?
  if [ -f "$PRE/take.rc" ] && [ -n "$TASK_FID" ]; then
    case "$(cat "$PRE/take.rc"):$(cat "$PRE/take.out" 2>/dev/null)" in
      0:*here|0:*first) ;;
      *) refuse "raw: $TASK_REF's ID is held elsewhere — this start stands down"; return 2 ;;
    esac
  fi
  return 0
}
win=""; slug=""; wt=""

# --- allocate a scratch worktree off the base branch (issue #290) -------------
# The branch `scratch-<N>` + worktree `<repo-parent>/<repo-dir>-scratch-<N>` mirror
# dash-issue-session.sh's mechanics. The allocator lives in fleet-lib.sh
# (fleet_scratch_alloc); `git worktree add -b` is itself the serialization point
# vs concurrent ⌃s presses.
if [ "$NOREPO" = 1 ]; then
  # no worktree: the agent runs in the login's home base (issue #5716), or in
  # $HOME — where a conversation it resumes ran, else where a new one belongs
  slug=norepo; wt=$(fleet_norepo_cwd "$RESUME_SID")
elif [ -n "$WT_ARG" ]; then
  # A parked scratch's own kept worktree (issue #3387): reopened, never allocated.
  if [ -n "$CONTINUATION_ID" ]; then
    # Re-prove the receipt/worktree after placement and setup delays.
    _verified=$(python3 "$BIN/fleet_task_continuation.py" --snapshot "$EXECUTION" --dispatch "$DISPATCH" "${CONTINUATION_ARGS[@]}") || exit 2
    [ "$_verified" = "$CONTINUATION_PLAN" ] || { refuse 'raw: continuation workspace changed'; exit 2; }
    # Identity was proved by its Git metadata, not its mutable branch name.
    slug="task-$TASK_REF"
  else
    slug="scratch-${WT_ARG##*-scratch-}"
    case "${slug#scratch-}" in ''|*[!0-9]*) refuse "raw: --worktree $WT_ARG is not a scratch worktree"; exit 1 ;; esac
  fi
  [ -d "$WT_ARG" ] && [ -e "$WT_ARG/.git" ] || { refuse "raw: --worktree $WT_ARG is gone"; exit 1; }
  wt=$WT_ARG
else
  # The cold overlap (T992, the issue road's #2237): the worktree is made with
  # no files but what the agent reads as it starts, the window opens, and the
  # rest fills in beside the agent's start — 1.6 s (this repo) to 9.6 s (a
  # 23k-file monorepo) off every new scratch. The agent's hooks hold its first
  # prompt and every tool call until the tree is whole (set-claude-state.sh,
  # FLEET_WT_PENDING), and this script waits for the fill before it says the
  # window opened: a failed fill takes the window and the worktree with it.
  # FLEET_SPAWN_OVERLAP=0 = the old order. FLEET_SPAWN_FILL_CMD: the selftest seam.
  _nco=''; [ "${FLEET_SPAWN_OVERLAP:-1}" != 0 ] && _nco=1
  if [ -n "$PRE_SLUG" ] && [ "$PRE_REPO" = "$REPO_ARG" ] && [ -d "$PRE_WT" ]; then
    # made beside the record (the prestart, T992): its fill is not our child —
    # raw_fill_stop / the wait below read its answer from <mark>.rc
    slug=$PRE_SLUG; wt=$PRE_WT; FILL_MARK=$PRE_FILL; [ -n "$FILL_MARK" ] && FILL_PID=prestart
    _nco=''
  else
    alloc=$(FLEET_SCRATCH_NOCHECKOUT=$_nco fleet_scratch_alloc "$MAIN" "$BASE" "$SESS") || alloc=""
    if [ -n "$alloc" ]; then slug=${alloc%%	*}; wt=${alloc#*	}; fi
  fi
  [ -n "$slug" ] || { refuse "raw: could not create a scratch worktree"; exit 1; }
  fleet_timing_at worktree   # its worktree and branch made (T992: the stub shows it)
  if [ -n "$_nco" ]; then
    FILL_MARK="$(fleet_cache_dir "$(fleet_slug "${REPO_ARG:-${FLEET_REPO:-$SESS}}")")/fill_$slug.pid"
    ( if [ -n "${FLEET_SPAWN_FILL_CMD:-}" ]; then sh -c "$FLEET_SPAWN_FILL_CMD" fill "$wt"
      else fleet_worktree_fill "$MAIN" "$wt"; fi && rm -f "$FILL_MARK" && fleet_timing_at filled ) </dev/null >/dev/null 2>&1 &
    FILL_PID=$!
    printf '%s\n' "$FILL_PID" > "$FILL_MARK"
  fi
  unset _nco
fi

# Distinct, stable-ish window name. Default is the worktree slug `scratch-<N>` so a
# window and its worktree read alike; a custom --name is deduped against THIS
# fleet's live window names (<name>, <name>-2, …). The name is cosmetic — the
# worktree/branch uniqueness is what git/fs guarantee above.
# No repo tag, even with 2+ repos (issue #1023 dropped #793's `tl·` prefix): the
# dash shows the repo, and identity is `@repo`, never the name.
base="${custom:-$slug}"
# A no-repo session reads `我的会话` (issue #2359, EPIC #2563 约定 3), never
# `norepo-N`: what it is about is its @task_line, the first sentence, beside it.
[ "$NOREPO" = 1 ] && [ -z "$custom" ] && base='我的会话'
[ "$TEST_ID" = 1 ] && case "$base" in test-*) ;; *) base="test-$base" ;; esac
existing=$(TM list-windows -t "$SESS" -F '#{window_name}' 2>/dev/null)
name="$base"; n=2
while printf '%s\n' "$existing" | grep -qxF "$name"; do name="$base-$n"; n=$((n + 1)); done

# the early asks (above, beside the allocation) answer before anything else
pre_wait; _prc=$?
if [ "$_prc" != 0 ]; then
  [ "$NOREPO" = 1 ] || [ -n "$WT_ARG" ] || { raw_fill_stop; fleet_scratch_free "$MAIN" "$slug" "$wt"; }
  rm -rf "$PRE"; exit "$_prc"
fi
fleet_timing_at checked   # the start's checks passed — the stub's progress (T992)

# A task's window goes by the task's own ID (EPIC T644 C2): the hub minted it with
# the record (C1), so the first window opened for it takes that ID, and a redo
# here — the driver's retry, a re-dispatch — is the same ID's next attempt, never a
# new ID with prev. Stamped before the agent starts (its SessionStart hook would
# otherwise mint one). Another machine holding it, or a hub that cannot say ⇒ a
# new ID whose prev is the task's (the old road); a record with no ID ⇒ as before.
TASK_FID=''; TASK_TAKE=''
if [ -z "$EXECUTION" ]; then
  [ "${FLEET_TASK_CONTROL_VERSION:-}" != 1 ] || { refuse 'controlled task start has no execution grant'; exit 2; }
fi
if [ -n "$EXECUTION" ]; then
  EXECUTION=$(python3 "$BIN/fleet_task_execution.py" prepare --snapshot "$EXECUTION" --fleet-id "$(fleet_uuid "$SESS")") || exit 2
  TASK_FID=$(python3 -c 'import json,sys; x=json.loads(sys.argv[1]); assert x["task_ref"]==sys.argv[2]; print(x["execution_owner"].split("/")[1])' "$EXECUTION" "$TASK_REF") || exit 2
elif [ -n "$TASK_REF" ] && ! fleet_is_fid "$REOPEN_FID"; then
  if [ "$DEFER" = 1 ] && _f=$(fleet_task_fid "$TASK_REF" 2>/dev/null) && fleet_is_fid "$_f"; then
    _tt="$_f	first"; _ttrc=0   # this start's own new record: its ID is ours (late_wait reads the hub's word)
  elif [ -f "$PRE/take.rc" ]; then _tt=$(cat "$PRE/take.out" 2>/dev/null); _ttrc=$(cat "$PRE/take.rc")
  else _tt=$(fleet_task_take "$TASK_REF"); _ttrc=$?; fi
  unset _f
  case "$_ttrc" in
    0) TASK_FID=${_tt%%	*}; TASK_TAKE=${_tt#*	}
       [ "$PREV_ID" = "$TASK_FID" ] && PREV_ID='' ;;   # its own redo: no prev to itself
    2) [ -n "$PREV_ID" ] || PREV_ID=${_tt%%	*} ;;
  esac
  unset _tt _ttrc
fi
[ "$DEFER" = 1 ] || { [ -n "${PRE:-}" ] && rm -rf "$PRE"; }
[ "${PRE_USE:-0}" = 1 ] && rm -rf "$FLEET_PRESTART"   # taken: its answers are ours now

# Spawn non-invasive by default (matches dash-issue-session.sh): -d creates the
# window WITHOUT making it current, so a user attached to $SESS is not yanked over.
# The new session surfaces via the dash. Opt into jump-to-it with FLEET_SPAWN_FOCUS=1
# (the prefix bind sets this — a raw spawn from a keypress is an explicit "take me
# there"); a headless spawn (TARGET_SESS set) never steals focus. Route through
# fleet-claude.sh — no seed prompt, so it is a plain `claude` under the active
# subscription account + the fleet's default model (transparent when single-account).
# On a new-window failure, roll back the just-created worktree + branch so a failed
# spawn leaves no orphan (the janitor would otherwise inherit it).
{
  # A seed prompt rides in a file read AT LAUNCH (`"$(cat …)"`), never inline in the
  # new-window command string — same handoff dash-issue-session.sh uses, so
  # arbitrary user text (quotes, `$`, backticks) can't break or inject into it.
  # Keyed by the scratch slug under this fleet's cache dir; left in place like the
  # worker seed (tiny, and the path is the debug trail for "what did I seed?").
  # `--agent <a>` (issue #547) rides in the command when a caller chose one; the
  # launcher consumes it. Validated to claude|codex above, so bare is safe.
  # --model (task J7BN P1, deepseek[-pro] checked above) rides the launcher's
  # argv — fleet-claude.sh reads it as the DeepSeek profile, the wrapper keeps it
  # for every resume of this window.
  # --model opus|sonnet|haiku (CC_MODEL, checked above) rides the same way:
  # fleet-claude.sh hands it to claude and stamps @cc_model.
  launch="'$BIN/fleet-session-wrap.sh'${AGENT:+ --agent $AGENT}${AS_ARG:+ --as $AS_ARG}${MODEL_ARG:+ --model $MODEL_ARG}${CC_MODEL:+ --model $CC_MODEL}"
  # In the wrapper's environment, so a resume in this window keeps the list.
  [ -n "$MCP_ONLY" ] && launch="FLEET_MCP_ONLY=$MCP_ONLY $launch"
  [ -n "$FILL_MARK" ] && launch="FLEET_WT_PENDING=$(printf '%q' "$FILL_MARK") $launch"
  # A cold park's wake (fleet_park_cold.py warm → fleet-id.sh reopen): the wrapper
  # holds the reopened window parked instead of starting the agent — only for a
  # reopen of that very ID, never handed on to any other spawn.
  if fleet_is_fid "${FLEET_PARK_RESTORE_FID:-}" && [ "$FLEET_PARK_RESTORE_FID" = "$REOPEN_FID" ]; then
    launch="FLEET_PARK_RESTORE_FID=$FLEET_PARK_RESTORE_FID $launch"
  fi
  # The window stamps its own repo identity BEFORE the launcher reads its conf
  # (issue #789 — see fleet_win_stamp_cmd).
  stamp=''; nsid=''
  # A parked session's return (issue #3387): the same conversation when its
  # transcript is still where it ran and the agent comes back into its own
  # conversation through the adapter's transcript source and resume flag.
  rsid=''
  if fleet_resume_transcript_exists "${AGENT:-${FLEET_AGENT:-}}" "$wt" "$RESUME_SID"; then
    rsid=$RESUME_SID
  fi
  if [ "$STRICT_RESUME" = 1 ] && [ -z "$rsid" ]; then
    # before any window: the node reports it as NOT_RESUMABLE, not an unknown outcome
    refuse "raw: exact $(fleet_agent_or_default "${AGENT:-${FLEET_AGENT:-}}") transcript $RESUME_SID unavailable; resume refused, no fresh conversation started"
    exit 5
  fi
  if [ -n "$CX_HOME" ]; then
    _cx_q=$(printf '%s' "$CX_HOME" | python3 -c 'import shlex,sys; print(shlex.quote(sys.stdin.read()))')
    launch="$launch --codex-home $_cx_q"
  fi
  if [ "$NOREPO" = 1 ]; then
    if [ -n "$rsid" ]; then
      nsid=$rsid; launch="$launch --resume $nsid"
    elif [ -n "$(agent_col preset_sid_flag)" ]; then   # a new conversation under an id we chose
      nsid=$(uuidgen 2>/dev/null || python3 -c 'import uuid; print(uuid.uuid4())' 2>/dev/null)
      nsid=$(printf '%s' "$nsid" | tr 'A-F' 'a-f' | LC_ALL=C tr -cd '0-9a-f-')
      [ -n "$nsid" ] && launch="$launch $(agent_col preset_sid_flag) $nsid"
    fi
    stamp=$(fleet_win_stamp_cmd @norepo 1 ${nsid:+@norepo_sid "$nsid"})
  elif [ -n "$REPO_ARG" ]; then
    stamp=$(fleet_win_stamp_cmd @repo "$REPO_ARG" @worktree "$wt")
    # A development task's worktree remembers its record (issue #4897): the
    # reapers ask the record whether the work is over once the window is gone.
    [ -n "$TASK_REF" ] && fleet_worktree_task_mark "$wt" "$TASK_REF"
    # A development task (issue #4897, EPIC #4895 批 0): a repo session bound to
    # the hub's record T<n> and no issue. @task_flow — stamped with @task before
    # the agent starts, as dash-issue-session.sh's @seed_words — tells the
    # SessionStart hook (fleet-worker-start-hook.sh) to show the person the task's
    # grey line; the agent is given no flow (T1470).
    [ -n "$TASK_REF" ] && stamp="$stamp$(fleet_win_stamp_cmd @task "$TASK_REF" @task_flow 1)"
  fi
  [ "$NOREPO" != 1 ] && [ -n "$rsid" ] && launch="$launch --resume $rsid"
  # A session opened with no agent file binds no issue: it may spawn (issue #4334,
  # @agent_spawn the one switch) — stamped before its launcher mounts the dispatch
  # group; an agent file's own grant is the launcher's (fleet-claude.sh).
  [ -z "$AS_ARG" ] && stamp="$stamp$(fleet_win_stamp_cmd @agent_spawn 1)"
  if [ -n "$PROMPT" ]; then
    tf="$(fleet_cache_dir "$(fleet_slug "${REPO_ARG:-${FLEET_REPO:-$SESS}}")")/task_$slug.txt"
    [ "$NOREPO" = 1 ] && tf="$(fleet_cache_dir "$(fleet_slug "$SESS")")/task_norepo-$$.txt"
    printf '%s' "$PROMPT" > "$tf" 2>/dev/null \
      && launch="$launch \"\$(cat '$tf')\""
  fi
  # A task's record rides on the window before its agent starts (EPIC T497 C8:
  # no claim, no launch binding — the window's ID is the session).
  [ -n "$TASK_REF" ] && stamp="$stamp$(fleet_win_stamp_cmd @task "$TASK_REF")"
  [ -n "$PLACED" ] && stamp="$stamp$(fleet_win_stamp_cmd @placed "$PLACED")"
  # a model chosen at creation is the session's for life (J7BN P1): no switch,
  # no transfer; restore carries it (fleet-restore.sh's MODEL row)
  [ -n "$MODEL_ARG" ] && stamp="$stamp$(fleet_win_stamp_cmd @cc_model_fixed 1 @cc_model "$MODEL_ARG")"
  # a Claude model chosen at creation: picked, never fixed — restore's MODEL
  # row carries @cc_model_pick, a cap switch / move still may change it
  [ -n "$CC_MODEL" ] && stamp="$stamp$(fleet_win_stamp_cmd @cc_model_pick "$CC_MODEL" @cc_model "$CC_MODEL")"
  # a blank session's placeholder name, renamed by its first prompt (T652)
  [ "$PLACEHOLDER" = 1 ] && [ -n "$NAME" ] && stamp="$stamp$(fleet_win_stamp_cmd @title_pending "$NAME")"
  # C2: the task's ID, and — a redo here — its next attempt opened before the agent
  # starts, so the new window's first segment is that attempt's (`reopened`, which
  # the hub reads too)
  [ -n "$TASK_FID" ] && stamp="$stamp$(fleet_win_stamp_cmd @fleet_id "$TASK_FID")"
  if [ -n "$EXECUTION" ]; then
    _execution_q=$(python3 -c 'import shlex,sys; print(shlex.quote(sys.argv[1]))' "$EXECUTION") || exit 2
    launch="FLEET_TASK_EXECUTION=$_execution_q $launch"
    stamp="$stamp$(fleet_win_stamp_cmd @task_execution "$EXECUTION")"
  fi
  [ "$TASK_TAKE" = here ] && python3 "$BIN/fleet_id.py" attempt "$TASK_FID" >/dev/null 2>&1
  # a new session is clocked from its ↵ (T684, fleet_timing.py): the window
  # carries it so the agent's start (fleet_id.hook) writes `ready` and its first
  # wait for the person `input` (T716) under that run; a start the hub sent here
  # is a `session.node` run (FLEET_TIMING_WHAT, fleet_control.py)
  case "${FLEET_TIMING_T0:-}" in
    ''|*[!0-9.]*) : ;;
    *) stamp="$stamp$(fleet_win_stamp_cmd @timing_t0 "$FLEET_TIMING_T0")"
       [ "${FLEET_TIMING_WHAT:-}" = session.node ] && stamp="$stamp$(fleet_win_stamp_cmd @timing_what session.node)" ;;
  esac
  # Its currentness was asked with the early asks (pre_wait, before the worktree
  # was taken — T992); the wrapper asks once more, last, right before the
  # agent's credentials exist (fleet-session-wrap.sh).
  # The task field and the quoting are the shell's own (T992: no interpreter):
  # the dispatch is one JSON object whose `task` is T<n> (fleet_dispatch.py).
  case "$DISPATCH" in
    *'"task":"'*) _dispatch_task=${DISPATCH#*'"task":"'}; _dispatch_task=${_dispatch_task%%'"'*} ;;
    *'"task": "'*) _dispatch_task=${DISPATCH#*'"task": "'}; _dispatch_task=${_dispatch_task%%'"'*} ;;
    *) _dispatch_task='' ;;
  esac
  if [ -n "$_dispatch_task" ] && [ -n "$EXECUTION" ]; then
    # a controlled execution's currentness, in its contract's order (see pre_wait)
    if ! python3 "$BIN/fleet_dispatch.py" --accepted "$DISPATCH" --check-current --execution "$EXECUTION" >/dev/null; then
      raw_fill_stop
      [ "$NOREPO" = 1 ] || [ -n "$WT_ARG" ] || fleet_scratch_free "$MAIN" "$slug" "$wt"
      refuse "raw: accepted task start refused"; exit 2
    fi
  fi
  if [ -n "$_dispatch_task" ]; then
    _q="'"; _start_dispatch="'${DISPATCH//$_q/$_q\\$_q$_q}'"; unset _q
    launch="FLEET_START_DISPATCH=$_start_dispatch $launch"
    # when its currentness was last read (T992: the wrapper's own last read may
    # stand on it while it is fresh — FLEET_START_RECHECK_SECS)
    case "${PRE_CUR_AT:-}" in ''|*[!0-9]*) ;; *) launch="FLEET_START_CHECKED_AT=$PRE_CUR_AT $launch" ;; esac
    [ "$DEFER" = 1 ] && launch="FLEET_START_CHECK_FILE=$(printf '%q' "$CUR_FILE") $launch"
    stamp="$stamp$(fleet_win_stamp_cmd @dispatch "$DISPATCH")"
  fi
  if [ -n "$EXECUTION" ]; then
    python3 "$BIN/fleet_task_execution.py" reserve-window --snapshot "$EXECUTION" || exit 2
  fi
  # tmux's own words go into the refusal too (`tmux: command not found` says it all)
  _nwe=$(mktemp "${TMPDIR:-/tmp}/raw-nw.XXXXXX" 2>/dev/null) || _nwe=''
  win=$(TM new-window -d -P -F '#{window_id}' -t "$SESS:" -n "$name" -c "$wt" "$stamp$launch; exec \$SHELL" 2>"${_nwe:-/dev/null}") \
    || { raw_fill_stop
         [ "$NOREPO" = 1 ] || [ -n "$WT_ARG" ] || fleet_scratch_free "$MAIN" "$slug" "$wt"
         # Say WHY when it is the server (issue #2477): the line rides into
         # the hub's DECLINED / UNKNOWN answer as the refusal.
         _why=''; _down=$(fleet_server_down "$SESS") && _why=" — $_down"
         _said=''; [ -z "$_nwe" ] || { _said=$(fleet_tmux_said "$_nwe"); cat "$_nwe" >&2; rm -f "$_nwe"; }
         refuse "raw: new-window failed in $SESS$_why${_said:+ — $_said}"; exit 1; }
  [ -z "$_nwe" ] || { cat "$_nwe" >&2; rm -f "$_nwe"; }
# a fresh record's asks, answered beside the window (DEFER): a "no" takes it back
if ! late_wait; then
  fleet_win_retire "$win" "$SOCK" spawn-failed 2>/dev/null
  TM kill-window -t "$win" 2>/dev/null
  raw_fill_stop
  [ "$NOREPO" = 1 ] || [ -n "$WT_ARG" ] || fleet_scratch_free "$MAIN" "$slug" "$wt"
  rm -rf "$PRE" "$CUR_FILE"; exit 2
fi
[ "$DEFER" = 1 ] && rm -rf "$PRE"
fleet_timing_at window   # the window is open (T716: its one writer, every road)
fleet_admit_confirm >/dev/null   # the window is open: its admission holds on its own (#2502)
# A session is on its way: wake the idle-gated daemons so the dash is fresh on
# their very next tick, not up to FLEET_DAEMON_IDLE_AFTER later (issue #1077).
[ -f "$BIN/fleet-daemon-lib.sh" ] && ( . "$BIN/fleet-daemon-lib.sh" && fleet_daemon_wake "$BIN/.." ) 2>/dev/null || true
  # the agent asked for, on the window before anyone reads it back (issue #2403):
  # the node's start checks the session it opened runs it — the launcher's own
  # stamp (fleet-codex.sh / fleet-claude.sh) comes later, from inside the pane.
  # Always the resolved one, Claude too (T493): a list never guesses from blank.
  TM set-window-option -t "$win" @cc_agent "${AGENT:-${FLEET_AGENT:-claude}}" 2>/dev/null
  if [ "$NOREPO" = 1 ]; then
    TM set-window-option -t "$win" @norepo 1 2>/dev/null    # deliberately no repo, no worktree
    [ -n "$nsid" ] && TM set-window-option -t "$win" @norepo_sid "$nsid" 2>/dev/null
  else
    TM set-window-option -t "$win" @raw 1 2>/dev/null        # mark: raw/scratch, NOT issue-bound
    TM set-window-option -t "$win" @worktree "$wt" 2>/dev/null
  fi
}
# The session's lifelong identity (issue #1646). Minted once; restore / migrate /
# move carry it.
# 「恢复这个窗口」 (EPIC T497 C4): the same ID goes on here — its ledger says
# `reopened`, and the fleet's earlier close is no longer one restore must honour.
if fleet_is_fid "$REOPEN_FID"; then
  TM set-window-option -t "$win" @fleet_id "$REOPEN_FID" 2>/dev/null
  rm -f "$(fleet_retired_dir)/$REOPEN_FID" 2>/dev/null
  python3 "$BIN/fleet_id.py" reopen "$REOPEN_FID" --window "$win" >/dev/null 2>&1 || :
fi
# A task's own ID (EPIC T644 C2, taken above): on the window from its first moment
# (an earlier attempt's close is no longer one restore must honour).
if fleet_is_fid "$TASK_FID"; then
  TM set-window-option -t "$win" @fleet_id "$TASK_FID" 2>/dev/null
  rm -f "$(fleet_retired_dir)/$TASK_FID" 2>/dev/null
fi
fid=$(fleet_window_fid "$SESS" "$win" "$SOCK" 2>/dev/null) || fid=''
# The ID's ledger opens with the spawn (EPIC T497 C1) — agent, repo, what it is for;
# who opened it (task PV5W: agent / schedule / api) rides along, so the hub's list
# keeps a closed session in its group;
# The local append completes before the spawn returns; only the hub push is
# backgrounded. A hook racing it may fill a lazy opened first.
# Keep only this task's native-session continuity and worktree identity.
_idwt=''; [ -n "${wt:-}" ] && [ "$NOREPO" != 1 ] && _idwt=$wt
# …and its key (PV5W): a task it dispatches names it by that key, and the hub finds
# the session by it even when it has no window (a cold park) or has ended
_idkey=''
if [ -n "$_idwt" ] && [ -n "$REPO_ARG" ] && _k=$(fleet_scratch_key "$_idwt") && [ -n "$_k" ]; then
  _idkey="$(fleet_slug "$REPO_ARG"):$_k"
fi
fleet_is_fid "$fid" && bash "$BIN/fleet-id.sh" open "$fid" --window "$win" --socket "$SOCK" \
  --agent "${AGENT:-claude}" ${REPO_ARG:+--repo "$REPO_ARG"} ${NAME:+--title "$NAME"} \
  ${TASK_REF:+--task "$TASK_REF"} ${ID_TASK:+--task "$ID_TASK"} ${PREV_ID:+--prev "$PREV_ID"} \
  ${RESUME_SID:+--from-native "$RESUME_SID"} ${_idwt:+--worktree "$_idwt"} ${MODEL_ARG:+--model "$MODEL_ARG"} ${CC_MODEL:+--model "$CC_MODEL"} \
  ${SOURCE:+--session_source "$SOURCE"} ${_idkey:+--key "$_idkey"} >/dev/null 2>&1
# The worktree remembers its ID beside its record (C4): `fleet-id` in its git dir.
[ -n "$_idwt" ] && fleet_is_fid "$fid" && fleet_worktree_id_mark "$_idwt" "$fid"
fleet_window_born "$SESS" "$win" "$SOCK" >/dev/null 2>&1 || :   # its place on the list (#1750)
fleet_win_role_stamp "$win" worker "$SOCK"   # what it IS, whatever it is renamed to (#1844)
# The agent file it starts as, before its agent starts (fleet-claude.sh stamps it
# again off the file it launched): whether that file grants `spawn` is recorded
# (issue #3122), never a gate — every session may spawn (issues #4591, #4703).
# All of these stamps precede input delivery. Send one argv command list; values
# stay arguments (including dispatch JSON), never shell/tmux source text.
window_stamps=()
stamp_option() {
  [ "${#window_stamps[@]}" = 0 ] || window_stamps+=(\;)
  window_stamps+=(set-window-option -t "$win" "$@")
}
[ -n "$AS_KV" ] && { stamp_option @agent_def "$AS_ARG"
  stamp_option @agent_def_sha "$(as_kv sha)"
  stamp_option @agent_spawn "$(as_kv spawn)"; }
[ -z "$AS_KV" ] && stamp_option @agent_spawn 1   # no agent file, no issue: may spawn (#4334)
# Every repo scratch carries its repo (issue #789).
[ -n "$REPO_ARG" ] && stamp_option @repo "$REPO_ARG" 2>/dev/null
[ "$PIN" = 1 ] && stamp_option @pin 1 2>/dev/null
# New ordinary sessions share idle:2h and safe parking, regardless of origin.
# Explicit --reap values are preserved; explicit test identities use done:1m.
[ "$TEST_ID" = 1 ] && stamp_option @test_identity 1 2>/dev/null
stamp_option @dispatch "$DISPATCH" 2>/dev/null
[ -n "$TASK_REF" ] && stamp_option @task "$TASK_REF" 2>/dev/null   # the hub's record (#3325)
[ -n "$ID_TASK" ] && stamp_option @task "$ID_TASK" 2>/dev/null    # a continued ID's record (C18)
[ -n "$REAP_ORIGIN" ] || REAP_ORIGIN=$(fleet_reap_origin "$SOCK" "$AS_ARG" "$ORIGIN" "$ORIGIN_WID" \
  "$TEST_ID" "" "" "$NAME")
if [ -z "$REAP" ]; then
  _rk=scratch; case "$PROMPT" in /loop|/loop[[:space:]]*) _rk=loop ;; esac
  REAP=$(python3 "$BIN/fleet_reap_policy.py" origin-default "${REAP_ORIGIN:-person}" --kind "$_rk") || REAP=idle:2h
  unset _rk
fi
[ -n "$REAP" ] && stamp_option @reap_policy "$REAP" 2>/dev/null
[ -n "$REAP_ORIGIN" ] && stamp_option @reap_origin "$REAP_ORIGIN" 2>/dev/null
# Web is transport provenance, not a retention privilege.
[ "$REAP_ORIGIN" = web ] && stamp_option @session_origin web 2>/dev/null
# Who opened it (task DDBQ): a person's session carries nothing.
[ -n "$SOURCE" ] || case "$ORIGIN" in ''|hub) ;; *) SOURCE=agent ;; esac
case "$SOURCE" in agent|schedule|api) stamp_option @session_source "$SOURCE" 2>/dev/null ;; esac
# Who opened it, by ID (task PV5W): the spawn / task tool hands the caller's own
# @fleet_id as $FLEET_FROM_FID, and the lists draw this session under it. Display
# only — nothing routes, reports or reaps by it (the retired Parent stays retired).
fleet_is_fid "${FLEET_FROM_FID:-}" && [ "$FLEET_FROM_FID" != "$fid" ] && stamp_option @from_fid "$FLEET_FROM_FID" 2>/dev/null
# A scheduled run is about its schedule, not the prompt a person wrote once (X24T):
# its name («<schedule> 10-30», fleet_schedule_run.py run_title) is its first
# sentence — set before the agent starts, so set-claude-state.sh's first-prompt
# stamp (only when empty) keeps it, and the inventory's title= / fleet ls say it.
[ "$SOURCE" = schedule ] && [ -n "$custom" ] && stamp_option @task_line "$custom" 2>/dev/null
# A no-repo session opened with no words (⌘N, a plain `fleet` whose last session is
# gone — issue #4000): its first turn is tracked (`@prompted`, set-claude-state.sh's
# `working`), so one nobody ever typed into is closed after its grace
# (fleet-cleanup-idle.py `empty`) — never one resumed, seeded or given words.
[ "$NOREPO" = 1 ] && [ -z "$PROMPT$RESUME_SID$SEED_FILE" ] && [ "$TEST_ID" = 0 ] \
  && stamp_option @prompt_track 1 2>/dev/null
TM ${window_stamps[@]+"${window_stamps[@]}"} 2>/dev/null
if fleet_is_fid "$REOPEN_FID"; then
  python3 "$BIN/fleet_park_cold.py" titles --fid "$REOPEN_FID" --socket "$SOCK" --window "$win"
fi
unset window_stamps
unset -f stamp_option
# Attach only after the task and identity stamps are visible to the reader.
# A version-1 record refuses it (its session is named by identity — the window's
# @fleet_id IS the record's ID, and the hub joins them by that, A4G2); the
# answer goes to logs/task-attach.log rather than nowhere.
[ -n "$TASK_REF" ] \
  && ( mkdir -p "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/logs" 2>/dev/null
       alog="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/logs/task-attach.log"
       printf '%s %s %s\n' "$(date -u +%FT%TZ)" "$TASK_REF" "$win" >> "$alog" 2>/dev/null
       bash "$BIN/fleet-task-record.sh" attach "$TASK_REF" "$win" >/dev/null 2>>"$alog" & )
# Window handle (issue #566). Best-effort — the dash backfills a window that ends
# up without one. Last: its lock + scan is the dearest stamp, and nothing the
# launch reads needs it (issue #2352).
fleet_wid_stamp "$win" "$SOCK" >/dev/null 2>&1 || :

# Keep the full name separate from the clipped/deduplicated window title. The
# helper waits for the agent's input to settle, then pastes WITHOUT Enter. Pin a
# pane id now so a later split/focus change cannot redirect the draft elsewhere.
# Explicit --prompt keeps its existing seeded behavior and takes precedence.
# A RESUMED conversation (--resume: a cold park's wake, `fleet-id.sh reopen` /
# continue) is never prefilled (task MB2A): its --name is only the title it
# already had, and typing it in either landed in a resumed agent's input or, the
# agent already working, raised the yellow «session is already in use» notice.
INPUT_DRAFT=${DRAFT:-$NAME}
[ "$PLACEHOLDER" = 1 ] && INPUT_DRAFT=$DRAFT   # a placeholder name is never typed in (T652)
[ -n "$RESUME_SID" ] && INPUT_DRAFT=''
if [ -n "${INPUT_DRAFT//[[:space:]]/}" ] && [ -z "$PROMPT" ]; then
  df=$(mktemp "${TMPDIR:-/tmp}/scratch-draft.XXXXXX")
  pane=$(TM display-message -p -t "$win" '#{pane_id}' 2>/dev/null)
  if [ -n "$df" ] && [ -n "$pane" ] && printf '%s' "$INPUT_DRAFT" > "$df"; then
    TM run-shell -b "python3 '$BIN/scratch-prefill.py' '$SOCK' '$pane' '$df' 0 >/dev/null 2>&1 || { rm -f '$df'; python3 '$BIN/fleet_notice.py' notify error 'raw: could not prefill the scratch name' --sock '$SOCK' --source dash-raw-session </dev/null >/dev/null 2>&1; }" 2>/dev/null \
      || { rm -f "$df"; FLEET_UI_SOCK=$SOCK fleet_ui_fail 'raw: could not prefill the scratch name'; }
  else
    [ -n "$df" ] && rm -f "$df"
    FLEET_UI_SOCK=$SOCK fleet_ui_fail 'raw: could not stage the scratch input' 
  fi
fi

# The tree the agent is starting in is whole before this says it opened (T992,
# as the issue road, #2237): a fill that failed takes its window and worktree
# with it — a session with half a checkout is no session.
if [ -n "$FILL_PID" ]; then
  raw_fill_wait; _frc=$?
  rm -f "$FILL_MARK.rc"
  if [ "$_frc" != 0 ] || [ -f "$FILL_MARK" ]; then
    fleet_win_retire "$win" "$SOCK" spawn-failed 2>/dev/null
    TM kill-window -t "$win" 2>/dev/null
    rm -f "$FILL_MARK"
    fleet_scratch_free "$MAIN" "$slug" "$wt"
    refuse "raw: could not check out the scratch worktree"; exit 1
  fi
  FILL_PID=''
fi

# The headless caller's receipt (issue #1541, --print): the window, its name, its
# worktree — what the hub's node reads back as the start's window — and its
# @fleet_id (issue #1873), the address `fleet-worker-stop.sh <sess> fid:<id>` stops
# it by later (a no-repo session has no key). Readers split on the tab and take
# the fields they know, so the 4th column is additive.
if [ "$PRINT_WIN" = 1 ]; then
  printf '%s\t%s\t%s\t%s\n' "$win" "$name" "$wt" "$fid"
fi

if [ -z "$TARGET_SESS" ]; then
  # A spawn that worked draws nothing — the new window and its list row are the
  # answer (issue #1618). The one thing still said is a reserved-name fallback:
  # the name typed was NOT used, and the user should learn why.
  [ "${FLEET_SPAWN_FOCUS:-0}" = 1 ] && TM select-window -t "$win" 2>/dev/null
  # An `if`, not `[ … ] &&`: as the script's last command a false test would make
  # a successful spawn exit 1 — and the sidebar's input line reads that code.
  if [ -n "$note" ]; then FLEET_UI_SOCK=$SOCK fleet_ui_fail "$note"; fi
fi
