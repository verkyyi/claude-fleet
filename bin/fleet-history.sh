#!/bin/bash
# fleet-history.sh — the closed-session history ledger + its reader/actions.
#
# When the cleanup daemon (bin/fleet-cleanup.sh) reaps a merged worker's PR it removes the
# `issue-<N>` worktree and kills the window — but the worker's Claude transcript
# SURVIVES cleanup under ~/.claude/projects/<encoded-cwd>/<session>.jsonl. This
# tool indexes that survivor at land time (`record`) and surfaces it afterward:
# list closed sessions (`list`/`rows`), and RESUME one by reconstructing the
# removed worktree off the squash SHA (`resume`). See issue #130.
#
# WHAT gets indexed: every closed session in the fleet — issue-bound WORKERS and
# @raw SCRATCH sessions alike (issue #466). A scratch has no GitHub issue, so ledger
# column 2 is a KEY, not an issue number: `<N>` for a worker, `scratch-<N>` for a
# scratch (fleet_scratch_key). Everything downstream — list/rows/resume/path/meta —
# keys off that column, so a scratch row browses and RESUMES exactly like a worker
# row; the renderers print `#<N>` vs `~<N>` so the two kinds stay tellable apart.
#
# Two ways a session enters the ledger (the `state` column, #320, tells them apart):
#   * landed          — recorded on the LAND path (`record`, driven by fleet-cleanup.sh)
#                       when a merged PR is reaped: carries mergedAt/pr/sha.
#   * closed-unlanded — recorded by the ledger-watch daemon (`record-closed`,
#                       bin/fleet-ledger-watch.sh) when a worker window VANISHES
#                       without landing (closed by hand, crashed, abandoned): no
#                       mergedAt/pr/sha — its worktree usually still exists on disk
#                       (worktree-autoclean keeps unmerged), so it stays resumable.
#   * resumed         — a marker, not a session (issue #1474): the closed-unlanded
#                       session before it came back live (`claude --resume`), so
#                       readers skip both rows (ledger_live_rows) and dedup forgets
#                       them (ledger_has_session) until the session ends again.
# This closes the gap where a hand-closed / crashed worker left its transcript
# unindexed (invisible to /fleet-history, not resumable).
#
# Single-writer: BOTH writers serialize per repo (the cleanup daemon's own lease,
# the ledger-watch daemon's own lease) and `record-closed` is idempotent (it
# dedups on session-id / transcript-dir), so a session is recorded at most once —
# a landed row is never shadowed by a later closed-unlanded row for the same
# session. The ledger is append-only and tolerant of missing fields (a row
# degrades to '-' rather than being dropped) — a closed session should always be
# listable even if its PR metadata or transcript can't be resolved.
#
# Subcommands:
#   record  --repo R --main M --pr N --key K --worktree W [--win ID] [--session S] [--summary S] [--title T] [--branch B]
#           Append one LANDED ledger row. Derives title/sha/mergedAt from `gh pr
#           view` (--title is a fallback for when the PR doesn't resolve; with no
#           PR answer, --branch lets git name the landing commit + time), and
#           transcript-dir + session-id from the worktree path. Run it
#           BEFORE `git worktree remove` in the cleanup teardown step.
#   record-closed --repo R --key K --worktree W [--win ID] [--session S] [--title T] [--summary S] [--sha SHA]
#           Append a landed-less CLOSED-UNLANDED row (mergedAt→now, pr='-'). Records
#           the worktree's HEAD sha so the row stays RESUMABLE even after a later
#           reap removes that worktree (issue #466) — resume rebuilds it off the sha.
#           Idempotent: a no-op if a row already exists for this session-id /
#           transcript-dir (so the daemon can call it every tick, and it never
#           shadows a landed row). A window with no resolvable transcript (a Codex
#           worker that never took a turn; a Claude one without a transcript) is recorded with
#           '-' for transcript/session — review-only, deduped on key + worktree/sha.
#           Resolves transcript-dir + session-id + summary the
#           same way `record` does.
#   resumed --session-id S [--repo R] [--session F] | --stdin-json
#           The session is LIVE again (issue #1474): a migrate, /fleet-history
#           resume or a hand `claude --resume` brought back a session the SessionEnd
#           hook had just recorded closed-unlanded. Appends one `resumed` row that
#           supersedes it — the list hides both, and the next close/land of that
#           session records afresh instead of deduping away. The SessionStart hook
#           (matcher `resume`) runs the --stdin-json form; nothing to supersede ⇒
#           nothing written.
#           --reason R [--key K --worktree W --title T] (issue #1783): the fleet
#           itself reopened the session — `fleet-migrate.sh --cfg-stale` passes
#           `cfg-stale`. The `resumed` row is written even when the hook's own
#           already superseded the close, with `reason=R` in its summary column —
#           built from K/W/T when the session has no row yet — so the reopen has
#           its own line. Like every `resumed` row, no listing shows it.
#   list    [--repo R] [--local] [filter]  Human table, newest first (optional substring filter).
#           Merges the rows of workers reaped on the owner's OTHER machines, from
#           the hub (issue #1609, summary `@<machine> …`); --local skips them.
#   rows                             Dash US-delimited rows (closed view of the dashboard).
#           NESTED like the live list: ledger col 11 is the spawning session, so a
#           child renders under its parent (`↳` tag + `└` indent) and the parent
#           carries a `<landed>/<total> ✓` tally for the block. Blocks are FOLDED by
#           default — see `fold`.
#   drafts  [--days N] [--json]   How the writing area is doing, per local day,
#           newest first (issue #1955, EPIC #1949 R2): `drafts` = scratch sessions
#           opened BY HAND that went on to spawn a child — counted from the child
#           ledgers (`children/*scratch-*.ndjson*`, a recycled number's retired
#           books too), one per (key, generation), dated by the generation (its
#           allocation) else its first report; a book whose `pfid` is a session
#           the writing area opened (logs/compose.ndjson) is not by hand, and a
#           keyless session's book is never a scratch. `sends` / `started` /
#           `start_median` = logs/compose.ndjson: sends that left the area, how
#           many saw their session appear, the median seconds from ↵ to it.
#           A child that has not reported yet is not counted (its report is the
#           ledger row). FLEET_COMPOSE_LOG overrides the log's path.
#   fold    <expand|collapse> <landed:… target>
#           The landed view's ←/→. Prints fzf ACTIONS (nothing = a dead keystroke);
#           bin/dash-fold-toggle.sh delegates every `landed:*` target here. The live
#           dash keeps its fold bit on the tmux window (@expand); a landed row has
#           none, so the expanded set is one per-fleet file the dash clears at every
#           (re)launch.
#   ended   [--repo R] <key>         `<local time>\t<result>` for a session that has
#           ended (newest row, this ledger, then the hub's rows from other
#           machines); rc 1 when there is none. fleet-peer-send.sh's «已结束» line.
#   resume  --repo R --main M <key|#pr>     Reconstruct the worktree off the SHA and
#           print how to resume (RESUME/CODEX-RESUME/FROM-PR/REVIEW-ONLY); --exec recreates the worktree.
#           Reuses an already-present worktree (skips the slow `git worktree add`, #319) —
#           which is also how a closed-unlanded row (no SHA) resumes: its worktree
#           is usually still on disk (worktree-autoclean keeps unmerged), #320.
#   path    <key|#pr>                Print "<transcript-dir>\t<session-id>" for a ledger row.
#   row     <key|#pr>                Print the raw ledger row (the hub upload, #1609).
#   meta    <key|#pr>                Print "<key>\t<title>" for a ledger row — lets the
#           restorer name the resumed window from the title + bind @issue (#319).
#   ids [<filter>] [--all] [--json]  By ID (EPIC T497 C4): one row per window ID —
#           code · 状态 · result · closed at · title (fleet-id.sh history).
#   show <ID|code>                 its native segments (agent · id · span · trigger).
#   continue <ID> [--seg N] [--exec] 「从这一段继续」: a new window, a new ID, prev = it.
#   reopen <ID> [--exec]             「恢复这个窗口」: the same ID, its newest segment.
# <key> is an issue number (a worker) or a `scratch-<N>` slug (a scratch, #466).
# `--key` is the flag name for it; `--issue` remains accepted as its alias so an
# older/live install's call sites keep working across a partial sync.
#
# Shell-options policy: this is EXECUTED (not sourced), so `set -uo pipefail` is fine.
set -uo pipefail

BIN=${0%/*}; case "$BIN/" in */./*|*/../*|*//*) BIN= ;; /*) [ -d "$BIN" ] || BIN= ;; *) BIN= ;; esac
[ -n "$BIN" ] || BIN="$(cd "$(dirname "$0")" && pwd)"
# fleet-lib gives fleet_slug / fleet_repo_cached / fleet_load_conf; sourced
# best-effort (record/list work without it as long as --repo is passed).
# shellcheck source=/dev/null
. "$BIN/fleet-lib.sh" 2>/dev/null || true
# Global fleet.conf gives a single-fleet FLEET_REPO fallback (the dash rows
# producer execs into us WITHOUT exporting it — see cmd_rows). Multi-fleet still
# resolves per-session via the sessmap / per-session conf below.
# shellcheck source=/dev/null
[ -f "$BIN/../fleet.conf" ] && . "$BIN/../fleet.conf" 2>/dev/null || true
_fs="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}"; [ -f "$_fs/fleet.settings" ] && . "$_fs/fleet.settings"; [ -f "$_fs/fleet.conf" ] && . "$_fs/fleet.conf"   # the login's settings win (#979); the machine's one file (#1623)


# --- ledger location: per-fleet (a fleet ≡ a repo), durable across reboots -----
# $FLEET_CONF_DIR/logs survives a TMPDIR wipe (and never lands in the install, #4668); keyed by repo slug so two fleets
# on one machine don't share a ledger. Override the whole path for tests.
ledger_path() {
  local repo="${1:-}"
  if [ -n "${FLEET_HISTORY_LEDGER:-}" ]; then printf '%s' "$FLEET_HISTORY_LEDGER"; return; fi
  local slug; slug=$(fleet_slug "$repo" 2>/dev/null)
  [ -z "$slug" ] && slug="default"
  printf '%s' "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/logs/landed_${slug}.tsv"
}

# strip TAB/CR/LF so a free-text field can't break the TSV row layout.
oneline() { printf '%s' "${1:-}" | tr '\t\r\n' '   ' ; }

# ledger key (col 2) → the label the renderers and log lines print: `#<N>` for a
# worker row, `~<N>` for a scratch one (issue #466). `~` is the one-glyph tell that
# a row has no GitHub issue behind it, and it keeps the SAME width as `#<N>` — so
# the dash's 5-wide key column and the CLI list stay aligned for either kind.
key_label() {
  case "${1:-}" in
    scratch-*) printf '~%s' "${1#scratch-}" ;;
    T[1-9]*)   printf '%s' "$1" ;;              # a task session's record (#4899)
    *)         printf '#%s' "${1:-}" ;;
  esac
}
# is this ledger key a scratch (@raw) session rather than an issue-bound worker?
is_scratch_key() { case "${1:-}" in scratch-*) return 0 ;; *) return 1 ;; esac; }

# ledger key (col 2) → the @origin spelling of the SAME session. The two columns
# disagree on purpose and always have: col 2 holds a BARE issue number (`231`)
# while col 11 — the spawning session, #503 — holds the window-key form
# (`issue-231`), because that is what the tmux window option carries. Every
# parent/child lookup below crosses that boundary, so it crosses it here, once.
# A scratch key is already in window-key form (`scratch-5`) and passes through.
lkey_okey() { case "${1:-}" in scratch-*) printf '%s' "$1" ;; *) printf 'issue-%s' "${1:-}" ;; esac; }

# the dash row target for a ledger row — what ⌃o / Enter hand to
# dash-restore-session.sh, and what the fold below matches a keystroke against.
# A scratch row is addressed by its own key (#466) even when it escalated into a
# PR, so the restorer knows to rebuild an @raw window rather than bind a
# nonexistent @issue. In a fleet hosting 2+ repos (issue #804) the target ends in
# `@<owner/name>`, the row's own repo, so a resume lands in THAT repo — a bare
# `landed:12` names a PR number two repos can share. One-repo fleet: no suffix.
landed_target() { # <ledger key> <pr> [<repo>]
  local rs=''; [ -n "${3:-}" ] && [ "$3" != - ] && rs="@$3"
  if is_scratch_key "$1"; then printf 'landed:scratch:%s%s' "$1" "$rs"; return; fi
  case "${2:-}" in ''|-) printf 'landed:issue:%s%s' "$1" "$rs" ;; *) printf 'landed:%s%s' "${2#\#}" "$rs" ;; esac
}

# --- the landed view's fold state --------------------------------------------
# The live dash hangs its fold bit on the tmux WINDOW (`@expand`, #623's pattern:
# it dies with the window, nothing to clean up). A landed row has no window — that
# is what "landed" means — so this view keeps the expanded set in one per-fleet
# file, one ledger key per line, absent ⇒ folded (the same default-collapsed
# polarity). The dash DELETES it on every (re)launch, exactly as it resets
# dash_view_<session>, so the landed peek always opens folded and the file can
# never accumulate keys for sessions nobody will look at again.
# A fleet hosting 2+ repos keeps one per repo, `<file>.<slug>` (issue #790): two
# repos' `issue-12` rows are different sessions. [<slug>] picks that file.
landed_fold_file() { # [<slug>]
  printf '%s/global/dash_fold_landed_%s%s' "${FLEET_C:-${TMPDIR:-/tmp/claude-fleet-$(id -u)}/.claude-dash}" "${FLEET_SESSION:-default}" \
    "${1:+.$1}"
}

# --- the merged landed view (issue #804) ---------------------------------------
# Every hosted repo keeps its own ledger (landed_<slug>.tsv). The landed view
# (`rows`, `fold`) and `list` merge every hosted repo into ONE newest-first list —
# however many the fleet hosts (issue #1940: one road) — and each row keeps its
# repo: a leading column on the stream and the `@<repo>` on its target (so a
# resume lands in its own repo).
# Inside the merged view every session key is REPO-QUALIFIED, `<slug>:issue-<N>`
# — the spelling every spawn stamps into @origin (#789, #1939) — so two repos'
# `issue-12` never join, and a parent in ANOTHER hosted repo still nests its
# child. A bare origin (a row recorded before keys carried their repo) is
# qualified with the row's own repo on the way in.
# LANDED_BADGE=1 when the fleet hosts 2+ repos: only then does a row wear its
# repo's short badge (and `list` its legend + repo column, its filter the repo
# name), the live dash's own #793 rule — one repo has nothing to tell apart.
# A fleet hosting NO repo (or a pinned ledger) has one ledger and nothing to
# qualify with: LANDED_MERGED=0, keys bare.
LANDED_MERGED=0; LANDED_BADGE=0; LANDED_REPOS=''; LANDED_SHORTMAP=$'\n'
landed_scope() { # merges every hosted repo
  LANDED_MERGED=0; LANDED_BADGE=0; LANDED_REPOS=''; LANDED_SHORTMAP=$'\n'
  [ -z "${FLEET_HISTORY_LEDGER:-}" ] || return 0     # a pinned ledger IS one ledger
  [ -n "${FLEET_SESSION:-}" ] && command -v fleet_repo_shorts >/dev/null 2>&1 || return 0
  local r s sh n=0
  while IFS=$'\t' read -r r s sh; do
    [ -n "$r" ] || continue
    LANDED_SHORTMAP+="$s"$'\t'"$sh"$'\n'
    LANDED_REPOS+="$r"$'\n'
    n=$((n + 1))
  done <<EOF
$(fleet_repo_shorts "$FLEET_SESSION")
EOF
  [ "$n" -gt 0 ] && LANDED_MERGED=1
  [ "$n" -gt 1 ] && LANDED_BADGE=1
  return 0
}
# lslug_v <owner/name> → $lslug, fleet_slug's spelling without the fork (the
# dash's rslug_v idiom) — this runs per row.
lslug_v() { lslug=${1//\//-}; lslug=${lslug//[^[:alnum:]._-]/}; }
# lshort_v <slug> → $lshort, that repo's badge (falls back to the slug).
lshort_v() { lshort=${LANDED_SHORTMAP#*$'\n'"$1"$'\t'}
  if [ "$lshort" = "$LANDED_SHORTMAP" ]; then lshort=$1; else lshort=${lshort%%$'\n'*}; fi; }
# landed_stream <repo> [filter] → `<repo>\t<ledger row>` per row, newest first.
# <repo> is the one-repo fleet's; merged, it is ignored and every LANDED_REPOS
# ledger is read, its col-11 origin qualified, and the whole set sorted by
# timestamp — stable, so same-second rows keep their repo's own order. With 2+
# repos the substring filter also sees the repo, so `list tokenledger` narrows to
# it; with one, it filters the ledger row as it always did.
landed_stream() {
  if [ "$LANDED_MERGED" = 0 ]; then
    # An origin recorded since issue #1939 carries its repo (`<slug>:scratch-6`);
    # this one-ledger view keys its rows bare, so its own repo's prefix is dropped
    # on the way in — another repo's stays, and names no row here.
    read_ledger "${1:-}" "${2:-}" | awk -F'\t' -v OFS='\t' -v r="${1:--}" -v s="$(fleet_slug "${1:-}"):" '
      NF >= 11 && s != ":" && index($11, s) == 1 && substr($11, length(s) + 1) ~ /^(issue|scratch)-/ { $11 = substr($11, length(s) + 1) }
      { print r, $0 }'
    return 0
  fi
  if [ -n "${2:-}" ] && [ "$LANDED_BADGE" = 1 ]; then landed_stream "${1:-}" | grep -iF -- "$2"; return 0; fi
  local r
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    read_ledger "$r" "${2:-}" | awk -F'\t' -v OFS='\t' -v r="$r" -v s="$(fleet_slug "$r")" '
      NF >= 11 && $11 ~ /^(issue|scratch)-/ { $11 = s ":" $11 } { print r, $0 }'
  done <<EOF | LC_ALL=C sort -s -t"$(printf '\t')" -k2,2r
$LANDED_REPOS
EOF
}
# lorg_is_sess <origin> → 0 when the origin names a SESSION (a parent to nest
# under), not the hub/autofill/bridge. Merged, the qualified spelling counts too.
lorg_is_sess() {
  case "${1:-}" in issue-*|scratch-*) return 0 ;; esac
  [ "$LANDED_MERGED" = 1 ] || return 1
  case "${1:-}" in *:issue-*|*:scratch-*) return 0 ;; esac
  return 1
}
landed_is_open() { # <root key, @origin spelling> → 0 when its block is unfolded
  local k="${1:-}" s='' f
  if [ "$LANDED_MERGED" = 1 ]; then case "$k" in *:*) s=${k%%:*}; k=${k#*:} ;; esac; fi
  f=$(landed_fold_file "$s")
  [ -f "$f" ] || return 1
  grep -qxF -- "$k" "$f" 2>/dev/null
}

# lchain <parent key> — walk up to the ultimate root PRESENT IN THIS VIEW, ≤4 hops
# (the live dash's own bound), so a grandchild both nests under and counts toward
# the same row. Reads the caller's `$lkeytab` (key → seq · origin) and sets
# $lroot/$lrootseq; $lroot EMPTY ⇒ the chain leaves this list — the parent is still
# live, or was never recorded — and that row is an ORPHAN, rendered top-level with
# its ↳ tag intact. Unlike the live dash an orphan is NOT sunk to the bottom here:
# this list is ordered by when a session FINISHED, and a row whose parent is missing
# finished when it finished.
lchain() { lroot=''; lrootseq=0
  local cur="$1" t m row rseq rorg hops=0
  t=$'\n'"${lkeytab:-}"
  while [ "$hops" -lt 4 ]; do
    m=${t#*$'\n'"$cur"$'\t'}
    [ "$m" = "$t" ] && return
    row=${m%%$'\n'*}
    rseq=${row%%$'\t'*}; rorg=${row#*$'\t'}
    if lorg_is_sess "$rorg"; then cur=$rorg; hops=$((hops+1))
    else lroot=$cur; lrootseq=$rseq; return; fi
  done
}

# worktree path → transcript dir under ~/.claude/projects. The encoding rule
# lives in fleet_transcript_dir (bin/fleet-lib.sh) so this and bin/fleet-context.sh
# share ONE copy of it; the helper honours the same CLAUDE_PROJECTS_DIR override
# this script used to read directly.
transcript_dir_for() {
  fleet_transcript_dir "${1:-}"
}

# newest HUMAN *.jsonl session id in a transcript dir, skipping the fleet's own
# helper (classifier — and the retired summarizer's leftovers) transcripts. The logic — including the
# SIGPIPE-under-pipefail trap and the helper-rubric filter — moved to
# fleet_newest_human_session in fleet-lib.sh so worktree-autoclean.sh (the
# conversation-scratch keep gate) shares ONE copy of it; this local name stays for
# the call sites below (record / record-closed).
newest_session_in() {
  fleet_newest_human_session "${1:-}"
}

# Does the ledger already carry a row for this session? Dedup key: session-id
# (col 8) when known, else transcript-dir (col 7). Used to keep record-closed
# idempotent AND to stop a closed-unlanded row from shadowing an existing landed
# row for the same session (the land path recorded the SAME session-id, resolved
# from the same worktree). Returns 0 (true) when a matching row exists.
ledger_has_session() {   # $1=ledger $2=session-id $3=transcript-dir [$4=key $5=worktree $6=pr $7=sha]
  local ledger="$1" sid="$2" tdir="$3" key="${4:-}" wt="${5:-}" pr="${6:-}" sha="${7:-}"
  [ -f "$ledger" ] || return 1
  # Primary key: session-id, else transcript-dir. A reused scratch slot keeps
  # the SAME directory across DIFFERENT sessions (#543); a known id must never
  # fall through to the directory match and disappear behind an older row.
  #
  # FALLBACK for a TRANSCRIPT-LESS record (both of those land as '-'): the primary
  # key can then never match, so every retry appended ANOTHER row for the same
  # session — in the wild, two `scratch-1` rows identical but for sid/tdir, the
  # second recorded by a caller that passed no --worktree. Match instead on the
  # key PLUS one corroborating identity (pr / sha / worktree), and only against a
  # row that is itself transcript-less. Key alone would be wrong: a scratch slot is
  # reused, so `scratch-1` legitimately recurs. And a row we suppress here has no
  # transcript by definition — there is nothing in it to resume.
  #
  # A `resumed` row (issue #1474) SUPERSEDES the closed-unlanded row before it for
  # the same session: the session is live again, so for dedup purposes it is NOT in
  # the ledger — the next close (or land) of that session records afresh instead
  # of being swallowed as "already in ledger". The newest row for the session, in
  # append order, decides; that is what `resumed` writes last.
  awk -F'\t' -v s="$sid" -v t="$tdir" -v k="$key" -v w="$wt" -v p="$pr" -v h="$sha" '
    function blank(v) { return (v == "" || v == "-") }
    { if (!blank(s) && $8 == s) { found = ($10 != "resumed"); next }
      if (blank(s) && !blank(t) && $7 == t) { found = 1; exit }
      if (blank(s) && blank(t) && !blank(k) && $2 == k && blank($8) && blank($7) &&
          ((!blank(p) && $4 == p) || (!blank(h) && $5 == h) || (!blank(w) && $6 == w))) {
        found = 1; exit }
      # ...and against a RESUMABLE row of the same key, worktree and sha (T72A):
      # the same reaped slot recorded a second time by a caller that could not
      # resolve its session. Both must match — a reused slot moves its HEAD.
      if (blank(s) && blank(t) && !blank(k) && $2 == k && !blank($8) && !blank(h) && $5 == h &&
          !blank(w) && $6 == w) {
        found = 1; exit } }
    END { exit(found ? 0 : 1) }' "$ledger"
}

# ============================================================================
# record — append one ledger row (run BEFORE worktree removal)
# ============================================================================
history_source() {
  # Output HIST_* fields; a captured daemon identity takes precedence over a
  # live window lookup because that window may already be gone or replaced.
  # HIST_TASK / HIST_TASK_LINE are the caller's (--task / --task-line) when set.
  HIST_AGENT="${1:-}"; HIST_HOME=''; HIST_TDIR=''; HIST_SID=''; HIST_TRANSCRIPT=''
  local win="$2" sess="$3" wt="$4" record="$5" owner="$6" raw sock
  if [ -z "$HIST_AGENT" ] && [ -n "$win" ]; then
    if [ -n "$sess" ]; then
      sock=$(fleet_socket "$sess")
      raw=$(tmux -L "$sock" display-message -p -t "$win" '#{@cc_agent}|#{@cc_launcher_pid}|#{?@codex_identity,#{@codex_identity},#{@codex_pending}}' 2>/dev/null)
    elif [ -n "${TMUX:-}" ]; then
      raw=$(tmux display-message -p -t "$win" '#{@cc_agent}|#{@cc_launcher_pid}|#{?@codex_identity,#{@codex_identity},#{@codex_pending}}' 2>/dev/null)
    else raw=''; fi
    IFS='|' read -r HIST_AGENT owner record <<< "$raw"
  fi
  # The hub task record the session belonged to (@task, issue #3387) and its words
  # (@task_line): read off the window while it stands unless the caller captured
  # them (ledger-watch, whose window is gone). None ⇒ the row as before.
  if [ -z "${HIST_TASK:-}" ] && [ -n "$win" ]; then
    if [ -n "$sess" ]; then
      raw=$(tmux -L "$(fleet_socket "$sess")" display-message -p -t "$win" '#{@task}|#{@task_line}' 2>/dev/null)
    elif [ -n "${TMUX:-}" ]; then
      raw=$(tmux display-message -p -t "$win" '#{@task}|#{@task_line}' 2>/dev/null)
    else raw=''; fi
    HIST_TASK=${raw%%|*}; HIST_TASK_LINE=${raw#*|}
    case "$raw" in *'|'*) ;; *) HIST_TASK_LINE='' ;; esac
  fi
  case "${HIST_TASK:-}" in T[1-9]*) case "${HIST_TASK#T}" in *[!0-9]*) HIST_TASK='' ;; esac ;; *) HIST_TASK='' ;; esac
  # The model fixed for the session's life (task J7BN: @cc_model_fixed 1 + @cc_model,
  # a DeepSeek profile): read off the window while it stands unless the caller
  # captured it. Anything else is no fixed model ⇒ the row as before.
  if [ -z "${HIST_MODEL:-}" ] && [ -n "$win" ]; then
    if [ -n "$sess" ]; then
      raw=$(tmux -L "$(fleet_socket "$sess")" display-message -p -t "$win" '#{@cc_model_fixed}|#{@cc_model}' 2>/dev/null)
    elif [ -n "${TMUX:-}" ]; then
      raw=$(tmux display-message -p -t "$win" '#{@cc_model_fixed}|#{@cc_model}' 2>/dev/null)
    else raw=''; fi
    case "$raw" in '1|'*) HIST_MODEL=${raw#1|} ;; esac
  fi
  case "${HIST_MODEL:-}" in deepseek|deepseek-pro) ;; *) HIST_MODEL='' ;; esac
  [ -n "$HIST_TASK" ] || HIST_TASK_LINE=''
  [ -n "$HIST_AGENT" ] || HIST_AGENT="${FLEET_AGENT:-claude}"
  # where its transcript lives is the adapter table's (T629, C5): its own home
  # (the identity names it) or the login's ~/.claude/projects
  if [ "$(fleet_agent_get "$HIST_AGENT" transcript 2>/dev/null)" = home ]; then
    [ -n "$record" ] || record='{}'
    raw=$(python3 "$BIN/fleet-codex-session.py" saved --identity "$record" --owner "$owner" 2>/dev/null) || raw=''
    IFS=$'\t' read -r HIST_SID HIST_HOME HIST_TDIR HIST_TRANSCRIPT <<< "$raw"
  elif [ -n "$wt" ]; then
    HIST_TDIR=$(transcript_dir_for "$wt")
    HIST_SID=$(newest_session_in "$HIST_TDIR")
    [ -n "$HIST_SID" ] || HIST_TDIR=''
  fi
}

history_source_suffix() {
  # Keep old Claude rows byte-compatible. Only an agent whose transcript lives in
  # its own home (the table's transcript=home: Codex) needs the extra provider,
  # account-home and full-rollout fields (12–14); no credentials are stored.
  # Col 15 (issue #3387) is the hub task record `T<n>` the session belonged to —
  # written only when it had one, so a Claude row with one fills 12–14 with '-';
  # without a task record (no hub) the row is byte for byte what it was.
  # Col 16 (task J7BN) is the model the session was fixed to (deepseek[-pro]) —
  # written only then (12–15 filled with '-' as needed), so a reopen comes back on
  # it; every reader tolerates its absence.
  if [ "$(fleet_agent_get "$HIST_AGENT" transcript 2>/dev/null)" = home ]; then
    printf '\t%s\t%s\t%s' "$HIST_AGENT" "$(oneline "${HIST_HOME:--}")" "$(oneline "${HIST_TRANSCRIPT:--}")"
  elif [ -n "${HIST_TASK:-}" ] || [ -n "${HIST_MODEL:-}" ]; then
    printf '\t-\t-\t-'
  fi
  if [ -n "${HIST_TASK:-}" ]; then printf '\t%s' "$HIST_TASK"
  elif [ -n "${HIST_MODEL:-}" ]; then printf '\t-'; fi
  [ -n "${HIST_MODEL:-}" ] && printf '\t%s' "$HIST_MODEL"
  printf '\n'
}

# task_title <title> → the row's title: the session's own words (@task_line, issue
# #3387) when it belonged to a task record and nothing better named it — no title,
# or only the window's default `scratch-<N>` / `我的会话` name.
task_title() {
  local t="${1:-}"
  if [ -n "${HIST_TASK_LINE:-}" ]; then
    case "$t" in ''|-|scratch-[0-9]*|issue-[0-9]*|我的会话*) t=$HIST_TASK_LINE ;; esac
  fi
  printf '%s' "$t"
}

# task_mark <col 15> → `T<n> ` for a row recorded with a hub task record, else "".
task_mark() { case "${1:-}" in T[1-9]*) printf '%s ' "$1" ;; esac; }

cmd_record() {
  local repo="" main="" pr="" key="" wt="" summary="" mergedat="" sess="" title_fb="" origin="" win="" agent="" identity="" owner="" branch=""
  HIST_TASK=''; HIST_TASK_LINE=''; HIST_MODEL=''
  while [ $# -gt 0 ]; do
    case "$1" in
      # the reaped branch (issue #3601): with no PR answer, git names the landing
      --branch) branch="${2:-}"; shift 2;;
      # the hub task record (issue #3387): the caller's capture, else the window's
      --task) HIST_TASK="${2:-}"; shift 2;;
      --task-line) HIST_TASK_LINE="${2:-}"; shift 2;;
      # the model the session was fixed to (task J7BN: deepseek[-pro]), else the window's
      --model) HIST_MODEL="${2:-}"; shift 2;;
      --repo) repo="${2:-}"; shift 2;;
      --main) main="${2:-}"; shift 2;;
      --pr) pr="${2:-}"; shift 2;;
      # col-2 key: an issue number (worker) or a scratch-<N> slug (#466). --issue
      # is the pre-#466 spelling, kept as an alias so a partially-synced install
      # (older caller + newer script, or the reverse) never silently drops a row.
      --key|--issue) key="${2:-}"; shift 2;;
      --worktree) wt="${2:-}"; shift 2;;
      --win) win="${2:-}"; shift 2;;
      --agent) agent="${2:-}"; shift 2;;
      --agent-identity) identity="${2:-}"; shift 2;;
      --launcher-pid) owner="${2:-}"; shift 2;;
      --session) sess="${2:-}"; shift 2;;
      --summary) summary="${2:-}"; shift 2;;
      # FALLBACK title only (e.g. the window name the SessionEnd hook passes): the
      # gh-resolved PR title below still wins — it names the landed work, the
      # window name merely labels where it ran.
      --title) title_fb="${2:-}"; shift 2;;
      --mergedat) mergedat="${2:-}"; shift 2;;
      # spawn provenance (issue #503): who spawned the session this row records —
      # issue-<N> | scratch-<N> | autofill | bridge; absent/empty ≡ hub.
      --origin) origin="${2:-}"; shift 2;;
      *) shift;;
    esac
  done
  # The dash-summary cache is keyed by <session>_<window-id> (issue #208), so a
  # --win lookup needs the fleet session. Default to the caller's fleet when the
  # (in-pane) caller didn't pass --session: land runs in the fleet whose window
  # we're recording, so both resolve to the same session.
  [ -z "$sess" ] && sess="${FLEET_SESSION:-$(fleet_current_session 2>/dev/null)}"
  [ -z "$key" ] && { echo "fleet-history record: --key is required" >&2; return 2; }

  # Derive PR metadata from GitHub (best-effort; tolerate a missing/removed PR).
  local title="" sha="" mergedat_gh=""
  if [ -n "$pr" ] && [ -n "$repo" ] && command -v gh >/dev/null 2>&1; then
    local meta; meta=$(gh pr view "$pr" --repo "$repo" \
      --json title,mergedAt,mergeCommit \
      -q '[.title, (.mergedAt//""), (.mergeCommit.oid//"")] | @tsv' 2>/dev/null)
    if [ -n "$meta" ]; then
      IFS=$'\t' read -r title mergedat_gh sha <<<"$meta"
      [ -z "$mergedat" ] && mergedat="$mergedat_gh"
    fi
  fi
  # No PR answer — a repo with no GitHub, or GitHub silent (issue #3601): the landing
  # commit and its time are git's (fleet_landed), so the row says when it landed.
  if [ -z "$sha" ] && [ -n "$branch" ] && [ -n "$repo" ] && command -v fleet_landed >/dev/null 2>&1; then
    local _land _lsha _lep
    _land=$(fleet_landed "$repo" "$branch" "$main" 2>/dev/null) || _land=''
    case "$_land" in
      landed\ *)
        _lsha=$(printf '%s' "$_land" | cut -d' ' -f2); _lep=$(printf '%s' "$_land" | cut -d' ' -f3)
        sha="$_lsha"
        case "$_lep" in ''|*[!0-9]*) ;; *)
          [ -n "$mergedat" ] || mergedat=$(date -u -r "$_lep" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$_lep" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) ;; esac ;;
    esac
  fi
  # mergedAt fallback: now (UTC). date is fine here — this is a shell tool.
  [ -z "$mergedat" ] && mergedat=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)
  # title fallback: gh's PR title won above when it resolved; else --title.
  [ -z "$title" ] && title="$title_fb"

  # transcript dir + session id from the (still-present) worktree path.
  local tdir="" sid=""
  history_source "$agent" "$win" "$sess" "$wt" "$identity" "$owner"
  tdir="$HIST_TDIR"; sid="$HIST_SID"
  title=$(task_title "$title")

  # summary (col 9): only an explicit --summary lands here — the dash summary
  # cache it used to fall back to retired with the summary column (issue #535).

  local ledger; ledger=$(ledger_path "$repo")
  # Idempotent like record-closed (#384): record-before-remove now runs from TWO
  # reapers — fleet-cleanup.sh on the merged PR AND worktree-autoclean.sh on its
  # scan (both via fleet_reap_record) — so guard on the same session/transcript key
  # to avoid a duplicate landed row when both record the same reap, or when a reaper
  # retries after a failed `git worktree remove`. Same dedup key as ledger-watch's
  # record-closed, so a session is recorded at most once regardless of the reaper.
  if ledger_has_session "$ledger" "$sid" "$tdir" "$key" "$wt" "${pr:-}" "${sha:-}"; then
    printf 'landed %s → already in ledger (session %s) — skipped\n' "$(key_label "$key")" "${sid:-none}"
    return 0
  fi
  mkdir -p "$(dirname "$ledger")" 2>/dev/null || true

  # 11 columns: mergedAt·key·title·pr·sha·worktree·transcript-dir·session-id·summary·state·origin
  # state=landed here; the ledger-watch daemon writes closed-unlanded (#320). Col 1
  # is the merge time for a landed row / the close time for a closed-unlanded one.
  # Col 11 (issue #503) is the spawn provenance ('-' ≡ hub); pre-#503 rows have 10
  # columns and every reader tolerates the missing field as empty.
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s%s\n' \
    "$(oneline "$mergedat")" \
    "$(oneline "$key")" \
    "$(oneline "${title:--}")" \
    "$(oneline "${pr:--}")" \
    "$(oneline "${sha:--}")" \
    "$(oneline "${wt:--}")" \
    "$(oneline "${tdir:--}")" \
    "$(oneline "${sid:--}")" \
    "$(oneline "${summary:--}")" \
    "landed" \
    "$(oneline "${origin:--}")" "$(history_source_suffix)" >> "$ledger" || return 1
  printf 'landed %s → ledger %s (session %s)\n' "$(key_label "$key")" "$ledger" "${sid:-none}"
}

# ============================================================================
# record-closed — append a CLOSED-UNLANDED row (idempotent; #320)
# ============================================================================
# The ledger-watch daemon (and the SessionEnd hook, and worktree-autoclean) calls
# this when a session's window VANISHES without landing — an issue-bound WORKER or
# an @raw SCRATCH alike (issue #466; --key carries which). No PR/merge, so
# mergedAt→close-time and pr degrades to '-'; the resumable fields
# (key/worktree/sha/transcript-dir/session-id/summary) are populated so
# /fleet-history can browse + resume it. Its worktree usually still exists
# (worktree-autoclean keeps unmerged/dirty, incl. scratch experiments) → resume
# reuses it; when a later reap DOES remove it, the recorded HEAD sha rebuilds it.
# Idempotent + non-shadowing: a no-op when the ledger already has a row for this
# session (landed OR a prior tick), and a skip when there is no resolvable
# transcript (nothing to index).
cmd_record_closed() {
  local repo="" key="" wt="" sess="" title="" summary="" closedat="" sha="" origin="" win="" agent="" identity="" owner=""
  HIST_TASK=''; HIST_TASK_LINE=''; HIST_MODEL=''
  while [ $# -gt 0 ]; do
    case "$1" in
      --task) HIST_TASK="${2:-}"; shift 2;;            # issue #3387 — see cmd_record
      --task-line) HIST_TASK_LINE="${2:-}"; shift 2;;
      --model) HIST_MODEL="${2:-}"; shift 2;;          # task J7BN — see cmd_record
      --repo) repo="${2:-}"; shift 2;;
      --key|--issue) key="${2:-}"; shift 2;;   # issue number | scratch-<N> (#466) | T<n> (#4899)
      --sha) sha="${2:-}"; shift 2;;
      --worktree) wt="${2:-}"; shift 2;;
      --win) win="${2:-}"; shift 2;;
      --agent) agent="${2:-}"; shift 2;;
      --agent-identity) identity="${2:-}"; shift 2;;
      --launcher-pid) owner="${2:-}"; shift 2;;
      --session) sess="${2:-}"; shift 2;;
      --title) title="${2:-}"; shift 2;;
      --summary) summary="${2:-}"; shift 2;;
      --closedat) closedat="${2:-}"; shift 2;;
      # spawn provenance (issue #503) — see cmd_record.
      --origin) origin="${2:-}"; shift 2;;
      *) shift;;
    esac
  done
  [ -z "$sess" ] && sess="${FLEET_SESSION:-$(fleet_current_session 2>/dev/null)}"
  [ -z "$key" ] && { echo "fleet-history record-closed: --key is required" >&2; return 2; }

  # transcript dir + session id from the (still-present) worktree path. A window
  # with no transcript used to be SKIPPED ("nothing to index/resume"); since issue
  # #547 it is recorded TRANSCRIPT-LESS (cols 7/8 = '-'), because a Codex worker
  # (FLEET_AGENT=codex) never writes a ~/.claude/projects transcript, and a Claude
  # worker that died before its first turn is a closed session the operator should
  # see too. Such a row is review-only (resume has no session to reopen), and it
  # dedups on key + worktree/sha (ledger_has_session's transcript-less fallback),
  # so the reapers that all reach here stay idempotent. No session ⇒ no transcript
  # dir (the dir key is a dedup key — never store a speculative path, #492).
  local tdir="" sid=""
  history_source "$agent" "$win" "$sess" "$wt" "$identity" "$owner"
  tdir="$HIST_TDIR"; sid="$HIST_SID"
  title=$(task_title "$title")

  # HEAD sha of the STILL-PRESENT worktree (issue #466) — read BEFORE the dedup
  # check, which matches a session-less record on it (T72A). There is no merge commit to
  # record here, but the tip sha is what keeps this row resumable AFTER a later reaper
  # removes the worktree: `resume` reuses a worktree that is still on disk and rebuilds
  # one that is gone off this sha, at the SAME path (the path is what the transcript is
  # keyed to). Without it a reaped-clean session degraded to REVIEW-ONLY — the common
  # fate of a scratch, whose clean worktree worktree-autoclean prunes silently. Cheap
  # and best-effort: no worktree on disk / no git → '-', exactly as before.
  if [ -z "$sha" ] && [ -n "$wt" ] && [ -d "$wt" ] && command -v git >/dev/null 2>&1; then
    sha=$(git -C "$wt" rev-parse HEAD 2>/dev/null)
  fi

  local ledger; ledger=$(ledger_path "$repo")
  if ledger_has_session "$ledger" "$sid" "$tdir" "$key" "$wt" "${pr:-}" "${sha:-}"; then
    printf 'closed %s → already in ledger (session %s) — skipped\n' "$(key_label "$key")" "${sid:-none}"
    return 0
  fi
  mkdir -p "$(dirname "$ledger")" 2>/dev/null || true

  # summary (col 9): only an explicit --summary lands here (no dash-cache fallback, #535).
  # close time in col 1 so the reader's "act" (time-since) column is meaningful.
  [ -z "$closedat" ] && closedat=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)

  # 11 columns: mergedAt·key·title·pr·sha·worktree·transcript-dir·session-id·summary·state·origin (#503)
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s%s\n' \
    "$(oneline "$closedat")" \
    "$(oneline "$key")" \
    "$(oneline "${title:--}")" \
    "-" \
    "$(oneline "${sha:--}")" \
    "$(oneline "${wt:--}")" \
    "$(oneline "${tdir:--}")" \
    "$(oneline "${sid:--}")" \
    "$(oneline "${summary:--}")" \
    "closed-unlanded" \
    "$(oneline "${origin:--}")" "$(history_source_suffix)" >> "$ledger" || return 1
  printf 'closed-unlanded %s → ledger %s (session %s)\n' "$(key_label "$key")" "$ledger" "$sid"
}

# read the ledger newest-first into stdout as raw TSV (optional substring filter).
# usage: read_ledger <repo> [filter]
# stdin → rows sorted newest-first by col 1 (ISO-8601, so lexical == chronological),
# ties broken by reversed append order. Rows with an unparseable/empty col 1 sort
# last but are never dropped (the ledger is tolerant of missing fields by design).
ledger_sort_desc() {
  awk -F'\t' '{ printf "%s\t%s\n", NR, $0 }' \
    | sort -t"$(printf '\t')" -k2,2r -k1,1nr \
    | cut -f2-
}

# ledger_live_rows <ledger> → the ledger minus what a `resumed` row superseded
# (issue #1474). A `resumed` row says "this session is live again": every row for
# that session id up to and including it is history the live dash already shows,
# so none of them is listed, resumed, or found; a row AFTER it (the session closed
# or landed again) is the real record and shows. The ledger stays append-only —
# nothing is rewritten — so a reader of an older install sees one extra row with
# state `resumed` and nothing else changes.
#
# It also drops a TRANSCRIPT-LESS row that a resumable row of the same key,
# worktree AND sha already covers (T72A): a second reaper that could not tell
# the window's agent recorded the same reaped slot again with no session, and
# since every reader keeps only the newest row of a key, that empty row hid the
# real one — the panel then offered 归档 but no 恢复. Same path, same HEAD, no
# session: it is the same closed slot, with nothing in it to resume.
ledger_live_rows() {
  awk -F'\t' '
    function blank(v) { return (v == "" || v == "-") }
    NR == FNR { if ($10 == "resumed" && !blank($8)) last[$8] = FNR
                if (!blank($8) && !blank($5) && !blank($6)) full[$2 SUBSEP $5 SUBSEP $6] = 1
                next }
    { if ($10 == "resumed") next
      if (($8 in last) && FNR <= last[$8]) next
      if (blank($8) && blank($7) && (($2 SUBSEP $5 SUBSEP $6) in full)) next
      print }' "$1" "$1"
}

read_ledger() {
  local repo="${1:-}" filter="${2:-}" ledger
  ledger=$(ledger_path "$repo")
  [ -f "$ledger" ] || return 0
  # Newest first BY TIMESTAMP (col 1), not by file order. Append order is not
  # chronological: a row recorded late for an older session — a backfill, or a
  # closed-unlanded row written long after the window vanished — used to float to
  # the top of the list (a `~1 · 1 mo` row sitting above rows from 3 hours ago).
  # Ties keep append order (reversed), so same-second rows stay stable.
  if [ -n "$filter" ]; then
    ledger_live_rows "$ledger" | grep -iF -- "$filter" 2>/dev/null | ledger_sort_desc
  else
    ledger_live_rows "$ledger" | ledger_sort_desc
  fi
}

# find one ledger row by issue number or #PR (arg like "231" or "#61"); newest wins.
# prints the raw TSV row or nothing.
find_row() {
  local repo="${1:-}" key="${2:-}"
  [ -z "$key" ] && return 0
  local by_pr=""; case "$key" in \#*) by_pr=1; key="${key#\#}";; esac
  read_ledger "$repo" | awk -F'\t' -v k="$key" -v pr="$by_pr" '
    { if (pr=="1") { p=$4; sub(/^#/,"",p); if (p==k) {print; exit} }
      else if ($2==k) {print; exit} }'
}

# ============================================================================
# list — human table, newest first
# ============================================================================
cmd_list() {
  local repo="" filter="" all="" lonly=""
  while [ $# -gt 0 ]; do
    case "$1" in --repo) repo="${2:-}"; shift 2;; --all) all=1; shift;; --local) lonly=1; shift;; *) filter="$1"; shift;; esac
  done
  # Every hosted repo (issue #804) with `--all`, or with no --repo at all — one
  # road however many the fleet hosts (#1940); `--repo R` stays that one ledger.
  if [ -n "$all" ] || [ -z "$repo" ]; then
    [ -n "${FLEET_SESSION:-}" ] || FLEET_SESSION=$(fleet_current_session 2>/dev/null)
    landed_scope
  fi
  local out; out=$(landed_stream "$repo" "$filter")
  # (Rows of workers reaped on another machine came from the hub's worker
  # records, issue #1609 — gone with issue #4898; --local is accepted, the same.)
  : "$lonly"
  if [ -z "$out" ]; then
    echo "no landed sessions recorded yet$( [ -n "$filter" ] && printf ' (filter: %s)' "$filter")."
    return 0
  fi
  # Render the merge time as a friendly relative span ("2 hours", "3 days") rather
  # than a raw ISO timestamp (issue #228), so the CLI list matches the dash's
  # last-activity column. Per-row (a bash loop, not the one-shot awk) since the
  # ISO→relative conversion needs fleet_epoch_from_iso + fleet_reltime.
  # 2+ repos: one legend line first — which repo each badge names, so a row can be
  # resumed with its repo's --repo/--main (fleet_load_repo_conf <sess> <repo>).
  if [ "$LANDED_BADGE" = 1 ]; then
    local lg='' lr lsh
    while IFS=$'\t' read -r lr _ lsh; do [ -n "$lr" ] && lg="${lg:+$lg · }$lsh=$lr"; done <<EOF
$(fleet_repo_shorts "$FLEET_SESSION")
EOF
    printf 'repos: %s\n' "$lg"
  fi
  local now; now=$(date +%s 2>/dev/null)
  printf '%s\n' "$out" | while IFS=$'\t' read -r rrepo when iss title pr sha _ _ sid smry state origin _ _ _ task _; do
    [ -z "$iss" ] && continue
    local ep rel; ep=$(fleet_epoch_from_iso "$when"); fleet_reltime "$ep" "$now"; rel="${reltime_out:-$when}"
    local short="${sha:0:7}"; [ "$sha" = "-" ] && short="-"
    [ "${title:--}" = "-" ] && title="(untitled)"
    [ "${smry:--}" = "-" ] && smry=""
    title="$(task_mark "$task")$title"            # T<n> (issue #3387)
    [ ${#title} -gt 44 ] && title="${title:0:43}…"
    [ ${#smry}  -gt 60 ] && smry="${smry:0:59}…"
    # glyph tells landed (✓) from closed-unlanded (✗); empty state == legacy landed.
    local glyph="✓"; [ "$state" = "closed-unlanded" ] && glyph="✗"
    # key cell: `#<issue>` for a worker, `~<N>` for a scratch (#466) — same width.
    # 2+ repos (issue #804): a repo column after it — the row's short badge.
    if [ "$LANDED_BADGE" = 1 ]; then
      local lslug lshort; lslug_v "$rrepo"; lshort_v "$lslug"
      printf '%s %-5s  %-4s  %-8s  %-44s  PR %-5s  %-7s  %s\n' \
        "$glyph" "$(key_label "$iss")" "$lshort" "$rel" "$title" "$pr" "$short" "$smry"
      continue
    fi
    printf '%s %-5s  %-8s  %-44s  PR %-5s  %-7s  %s\n' \
      "$glyph" "$(key_label "$iss")" "$rel" "$title" "$pr" "$short" "$smry"
  done
}

# ============================================================================
# rows — dash US-delimited closed rows (field1=landed:<pr|issue|scratch>, field3=display)
# ============================================================================
# The landed view shares the SAME aligned column skeleton as the live dash list
# (glyph·issue·window·title·act·PR·ctx) so toggling ⌃t reads as ONE list, not a
# separate ad-hoc format (issue #228). Finished-session specifics: the glyph is an
# indigo ✓ (merged/archived, vs live green ✓ = done); "window" mirrors the tmux
# window name the worker had (kebab of the title); "act" is time-since-merge; PR
# is the merged number; ctx has no live meaning → a muted dot (skeleton parity). A
# SCRATCH row (#466) fills the same skeleton: `~<N>` in the key column instead of
# `#<issue>`, its scratch-<N>/custom window name, and an em-dash PR.
# Column widths MUST match tmux-dashboard-rows.sh (LEFTW/ACTW/RIGHTW) or the two
# lists won't line up.
# Resolve the viewing fleet's repo so we read ITS ledger, not "default". The dash
# execs into us with FLEET_SESSION exported but NOT FLEET_REPO, so try, in order:
# the collector's sessmap (multi-fleet), the per-session conf overlay (fresh fleet
# the collector hasn't mapped yet), then the global FLEET_REPO (single-fleet, from
# the fleet.conf sourced at top). Shared by `rows` and `fold` so a keystroke can
# never read a different ledger than the list it was aimed at.
rows_repo() {
  local repo="${FLEET_REPO:-}"
  if [ -n "${FLEET_SESSION:-}" ]; then
    local r; r=$(fleet_repo_cached "$FLEET_SESSION" 2>/dev/null)
    if [ -n "$r" ]; then repo="$r"
    else fleet_load_conf "$FLEET_SESSION" 2>/dev/null; repo="${FLEET_REPO:-$repo}"; fi
  fi
  printf '%s' "$repo"
}

# rows_render_pl — cmd_rows' row loop as ONE perl process (reads cmd_rows' locals:
# $out, the widths, $now, $prmapn/$prdir, the colours, $_budget). rc 0 = the rows
# are printed; 3 = declined, nothing printed (the bash loop renders); 4 = over
# FLEET_HISTORY_ROWS_SECS, nothing printed. Every rule in it is the loop's rule,
# spelled step for step in the same order — change one, change both
# (fleet-history-selftest.sh R diffs the two on the same ledger).
rows_render_pl() {
  command -v perl >/dev/null 2>&1 || return 3
  local _u='é'; [ "${#_u}" = 1 ] || return 3            # ${#} must count UTF-8 characters
  local _left=0
  if [ "${_budget:-0}" -gt 0 ]; then
    _left=$(( _budget - SECONDS )); [ "$_left" -gt 0 ] || return 4
  fi
  local _prog
  IFS= read -r -d '' _prog <<'PL' || :
use strict;
use utf8;
use Encode ();
my %E = map { $_ => Encode::decode('UTF-8', $ENV{"FHR_$_"} // '') }
  qw(US GN IN TX GY RD R PRMAPN SHORTMAP);
my ($US, $GN, $IN, $TX, $GY, $RD, $R) = @E{qw(US GN IN TX GY RD R)};
my ($USABLE, $LEFTW, $RIGHTW, $ACTW, $now) = map { $ENV{"FHR_$_"} // 0 } qw(USABLE LEFTW RIGHTW ACTW NOW);
my $merged = ($ENV{FHR_MERGED} // '') eq '1';
my $badge  = ($ENV{FHR_BADGE} // '') eq '1';
my $epoch_col = ($ENV{FHR_EPOCH} // '') eq '1';
my $prdir = $ENV{FHR_PRDIR} // '';          # bytes: a path
my $foldbase = $ENV{FHR_FOLD} // '';        # bytes: landed_fold_file ''
my ($prmapn, $shortmap) = @E{qw(PRMAPN SHORTMAP)};
if (my $left = $ENV{FHR_LEFT}) { $SIG{ALRM} = sub { exit 4 }; alarm $left; }

my $raw = do { local $/; <STDIN> } // '';
my $in = eval { Encode::decode('UTF-8', $raw, Encode::FB_CROAK) };
exit 3 unless defined $in;

# `IFS=$'\t' read -r a b …`: tab is IFS whitespace — leading/trailing tabs go and a
# run of tabs is ONE separator, so an empty column shifts the rest left.
sub rd { my $l = shift; $l =~ s/^\t+//; $l =~ s/\t+\z//; return $l eq '' ? () : split /\t+/, $l, 17; }
sub okey { my $k = shift; return $k =~ /^scratch-/ ? $k : "issue-$k"; }
sub slug { my $s = shift; $s =~ s{/}{-}g; $s =~ s/[^[:alnum:]._-]//g; return $s; }  # lslug_v
sub is_sess { my $o = shift // '';
  return 1 if $o =~ /^(?:issue|scratch)-/;
  return $merged && $o =~ /:(?:issue|scratch)-/ ? 1 : 0; }
sub lshort { my $s = shift; my $i = index($shortmap, "\n$s\t");   # lshort_v
  return $s if $i < 0; my $t = substr($shortmap, $i + length($s) + 2); $t =~ s/\n.*//s; return $t; }
sub nonascii { return $_[0] =~ /[^\x00-\x7f]/ ? 1 : 0; }
sub cw { my $o = ord shift;                 # fleet_clip_display's width table
  return ($o >= 0x1100 && (
      $o <= 0x115F || $o == 0x2329 || $o == 0x232A ||
      ($o >= 0x2E80 && $o <= 0x303E) || ($o >= 0x3041 && $o <= 0x33FF) ||
      ($o >= 0x3400 && $o <= 0x4DBF) || ($o >= 0x4E00 && $o <= 0x9FFF) ||
      ($o >= 0xA000 && $o <= 0xA4CF) || ($o >= 0xAC00 && $o <= 0xD7A3) ||
      ($o >= 0xF900 && $o <= 0xFAFF) || ($o >= 0xFE10 && $o <= 0xFE19) ||
      ($o >= 0xFE30 && $o <= 0xFE6F) || ($o >= 0xFF00 && $o <= 0xFF60) ||
      ($o >= 0xFFE0 && $o <= 0xFFE6) || ($o >= 0x1F000 && $o <= 0x1FAFF) ||
      ($o >= 0x20000 && $o <= 0x3FFFD))) ? 2 : 1; }
sub clip { my ($a, $s) = @_;                # fleet_clip_display → (out, width)
  unless (nonascii($s)) { $s = substr($s, 0, $a) if length($s) > $a; return ($s, length $s); }
  my ($w, $out) = (0, '');
  for my $c (split //, $s) { my $x = cw($c); last if $w + $x > $a; $w += $x; $out .= $c; }
  return ($out, $w); }
sub fld { my ($w, $s) = @_; my $n = length $s; return $n > $w ? substr($s, 0, $w) : $s . (' ' x ($w - $n)); }
sub win_name { my $t = shift; my $s;        # fleet_win_name
  if (nonascii($t)) {
    $s = lc $t; $s =~ s/[^\p{Alnum}\p{M}]+/-/g; $s =~ s/^-+//; $s =~ s/-+\z//;
    $s = '' unless $s =~ /\p{Alnum}/;
  } else {
    $s = $t; $s =~ tr/A-Z/a-z/; $s =~ s/[^a-z0-9\n]/-/g; $s =~ s/-+/-/g; $s =~ s/^-//; $s =~ s/-\z//;
  }
  return '' if $s eq '';
  ($s) = clip(32, $s); $s =~ s/-\z//;
  return $s =~ /\A(?:dash|plan|backlog|home)\z/ ? '' : $s; }
sub runout { my @cmd = @_; my $o = '';      # a command's stdout, its rc
  my $pid = open(my $fh, '-|'); return ('', 1) unless defined $pid;
  if (!$pid) { open STDERR, '>', '/dev/null'; exec @cmd; exit 127; }
  { local $/; $o = <$fh> // ''; } close $fh; return ($o, $? ? 1 : 0); }
sub epoch { my $iso = shift;                # fleet_epoch_from_iso
  return '' if $iso eq '' || $iso eq '-';
  if ($iso =~ /\A(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)Z\z/) {
    my ($y, $m, $d, $H, $M, $S) = ($1, $2, $3, $4, $5, $6);
    my @dim = (31, ($y % 4 == 0 && ($y % 100 != 0 || $y % 400 == 0)) ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31);
    if ($y >= 1970 && $m >= 1 && $m <= 12 && $d >= 1 && $d <= $dim[$m - 1] && $H < 24 && $M < 60 && $S < 60) {
      my ($yy, $mm) = $m <= 2 ? ($y - 1, $m + 9) : ($y, $m - 3);   # days from civil
      my $era = int($yy / 400); my $yoe = $yy - $era * 400;
      my $doy = int((153 * $mm + 2) / 5) + $d - 1;
      my $doe = $yoe * 365 + int($yoe / 4) - int($yoe / 100) + $doy;
      return ((($era * 146097 + $doe - 719468) * 24 + $H) * 60 + $M) * 60 + $S;
    }
  }
  my $b = Encode::encode('UTF-8', $iso);    # anything else: ask date, as the lib does
  my ($o, $rc) = runout('date', '-u', '-d', $b, '+%s');
  unless ($rc == 0) { local $ENV{TZ} = 'UTC'; my ($o2) = runout('date', '-j', '-f', '%Y-%m-%dT%H:%M:%SZ', $b, '+%s'); $o .= $o2; }
  $o =~ s/\n+\z//; return Encode::decode('UTF-8', $o); }
sub reltime { my ($ts, $nw) = @_;           # fleet_reltime
  return '' unless $ts =~ /\A[0-9]+\z/ && $nw =~ /\A[0-9]+\z/;
  my $d = $nw - $ts; $d = 0 if $d < 0;
  my @u = ([60, 0, ''], [3600, 60, 'min'], [86400, 3600, 'hour'], [604800, 86400, 'day'],
           [2592000, 604800, 'wk'], [31536000, 2592000, 'mo']);
  return 'now' if $d < 60;
  for my $x (@u[1 .. $#u]) { if ($d < $x->[0]) { my $n = int($d / $x->[1]); return "$n $x->[2]" . ($n != 1 ? 's' : ''); } }
  my $n = int($d / 31536000); return "$n yr" . ($n != 1 ? 's' : ''); }
my %fold;
sub is_open { my $k = shift; my $s = '';    # landed_is_open
  ($s, $k) = split /:/, $k, 2 if $merged && $k =~ /:/;
  my $f = $foldbase . ($s ne '' ? '.' . Encode::encode('UTF-8', $s) : '');
  unless (exists $fold{$f}) {
    my %set; if (-f $f && open(my $fh, '<', $f)) { while (my $l = <$fh>) { $l =~ s/\n\z//; $set{$l} = 1; } close $fh; }
    $fold{$f} = \%set; }
  return exists $fold{$f}{Encode::encode('UTF-8', $k)}; }
sub after_tab { my $s = shift; my $i = index($s, "\t"); return $i < 0 ? $s : substr($s, $i + 1); }

my @rows = map { [rd($_)] } split /\n/, $in;
# pass A — key → (seq, origin), the first (newest) row of a key wins
my (%seq, %org); my $n = 0;
for my $f (@rows) {
  my $k = $f->[2] // ''; next if $k eq '';
  $n++; my $ko = okey($k); $ko = slug($f->[0] // '') . ":$ko" if $merged;
  next if exists $seq{$ko};
  my $o = $f->[11] // ''; $seq{$ko} = $n; $org{$ko} = $o eq '' ? '-' : $o;
}
sub lchain { my $cur = shift; my $hops = 0;
  while ($hops < 4) {
    return ('', 0) unless exists $seq{$cur};
    my $o = $org{$cur};
    if (is_sess($o)) { $cur = $o; $hops++ } else { return ($cur, $seq{$cur}) }
  }
  return ('', 0); }
# pass A2 — the per-root tally
my (%tot, %land);
for my $f (@rows) {
  my $k = $f->[2] // ''; next if $k eq '';
  my $o = $f->[11] // ''; next unless is_sess($o);
  my ($root) = lchain($o); next if $root eq '';
  $tot{$root}++; $land{$root} += (($f->[10] // '') eq 'closed-unlanded') ? 0 : 1;
}
my @buf; my $lrow = 0;
for my $f (@rows) {
  my ($rrepo, $when, $iss, $title, $pr, $sha, undef, undef, $sid, $smry, $state, $origin, undef, undef, undef, $task)
    = map { $_ // '' } @$f[0 .. 15];
  next if $iss eq '';
  $lrow++;
  my $fzfkey = $sid eq '' ? '-' : $sid;
  my $okey = okey($iss); my $lslug = '';
  my $rs = '';
  if ($merged) { $lslug = slug($rrepo); $okey = "$lslug:$okey"; $rs = ($rrepo ne '' && $rrepo ne '-') ? "\@$rrepo" : ''; }
  my $target = $iss =~ /^scratch-/ ? "landed:scratch:$iss$rs"
             : ($pr eq '' || $pr eq '-') ? "landed:issue:$iss$rs" : 'landed:' . ($pr =~ s/^#//r) . $rs;
  my ($ldepth, $lgrp, $lroot) = (0, $lrow, '');
  if (is_sess($origin)) { my ($r, $rseq) = lchain($origin); if ($r ne '') { ($ldepth, $lgrp, $lroot) = (1, $rseq, $r); } }
  next if $ldepth > 0 && !is_open($lroot);
  my ($glyph, $glyph_c) = $state eq 'closed-unlanded' ? ('✗', $GY) : ('✓', $IN);
  my $wname = ($title ne '' && $title ne '-') ? win_name($title) : '';
  if ($wname eq '') { $wname = $iss =~ /^T[1-9]/ ? "task-$iss" : $iss =~ /^scratch-/ ? $iss : "issue-$iss"; }
  my $dsmry = ($title eq '-' || $title eq '') ? '(untitled)' : $title;
  $dsmry = ($task =~ /^T[1-9]/ ? "$task " : '') . $dsmry;
  my $ep = epoch($when); my $act = reltime($ep, $now); $act = '-' if $act eq '';
  my $prcell = ($pr eq '' || $pr eq '-') ? '—' : '#' . ($pr =~ s/^#//r);
  my ($depc, $depcol, $msha, $dst) = ('·', $GY, '', '');
  unless ($pr eq '' || $pr eq '-') {
    my $num = $pr =~ s/^#//r;
    my $needle = $merged ? "\n$lslug\t#$num\t" : "\t#$num\t";
    my $i = index($prmapn, $needle);
    if ($i >= 0) {
      my $l = substr($prmapn, $i + length $needle); $l =~ s/\n.*//s;
      my $r = after_tab(after_tab($l));
      if ($r =~ /\t/) { $msha = after_tab($r); $msha =~ s/\t.*//s; }
    }
  }
  my $depdir = $merged ? "$prdir/" . Encode::encode('UTF-8', $lslug) : $prdir;
  my $dfile = "$depdir/deploy_" . Encode::encode('UTF-8', $msha);
  if ($msha ne '' && -f $dfile && open(my $fh, '<', $dfile)) {
    my $l = <$fh> // ''; close $fh; $l =~ s/\n.*//s; $l =~ s/^[ \t]+//; ($dst) = split /[ \t]+/, $l; $dst //= '';
  }
  if    ($dst eq 'live')      { ($depc, $depcol) = ('live', $GN) }
  elsif ($dst eq 'deploying') { ($depc, $depcol) = ('…', $TX) }
  elsif ($dst eq 'failed')    { ($depc, $depcol) = ('✗', $RD) }
  my $issd = $iss =~ /^scratch-/ ? '~' . substr($iss, 8) : $iss =~ /^T[1-9]/ ? $iss : "#$iss";
  my $icol = $iss =~ /^scratch-/ ? $IN : $GN;
  my $treed = $ldepth > 0 ? '└' : '';
  my $f_iss = fld(5, $issd);
  my $f_name;
  if (nonascii($wname)) { my ($o, $w) = clip(26, $wname); $f_name = $o . (' ' x (26 - $w)); }
  else { $f_name = fld(26, $wname); }
  my ($f_act, $f_pr, $f_ctx) = (fld($ACTW, $act), fld(7, $prcell), fld(4, $depc));
  my ($tagd, $tagpfx, $torg, $tpre) = ('', '', $origin, '');
  if ($merged) {
    if (index($torg, "$lslug:") == 0) { $torg = substr($torg, length($lslug) + 1); }
    elsif ($torg =~ /:(?:issue|scratch)-/) { my ($s0, $rest) = split /:/, $torg, 2; $tpre = lshort($s0); $torg = $rest; }
  }
  if ($torg eq '' || $torg eq '-') { }
  elsif ($torg =~ /^issue-(.*)\z/s)   { $tagd = "↳$tpre#$1" }
  elsif ($torg =~ /^scratch-(.*)\z/s) { $tagd = "↳$tpre~$1" }
  else { $tagd = "↳$torg" }
  $tagd = '' if $ldepth > 0 && $lroot ne '' && $origin eq $lroot;
  my ($carg, $kidd, $lextra) = ('', '', 0);
  my $ltot = $tot{$okey} // 0;
  if ($ltot > 0) {
    $kidd = ($land{$okey} // 0) . "/$ltot ✓";
    $carg = is_open($okey) ? '▾' : '▸';
    $treed = $carg; $lextra = length($kidd) + 1;
  }
  my $repod = '';
  if ($badge) { $repod = lshort($lslug); $repod =~ s/[^A-Za-z0-9._ ?-]//g; }
  my $avail = $USABLE - $LEFTW - $RIGHTW - 1; $avail = 0 if $avail < 0;
  if ($repod ne '') { $avail -= length($repod) + 1; $avail = 0 if $avail < 0; }
  if ($tagd ne '')  { $avail -= length($tagd) + 1;  $avail = 0 if $avail < 0; }
  $avail -= $lextra; $avail = 0 if $avail < 0;
  my $dw; ($dsmry, $dw) = clip($avail, $dsmry);
  if ($repod ne '') { $tagpfx = "$GY$repod$R "; $dw += length($repod) + 1; }
  if ($tagd ne '')  { $tagpfx .= "$IN$tagd$R "; $dw += length($tagd) + 1; }
  if ($carg ne '')  { $tagpfx .= "$GY$kidd$R "; $dw += $lextra; }
  my $pad = $USABLE - $LEFTW - $dw - $RIGHTW; $pad = 1 if $pad < 1;
  my $line = "$target$US$fzfkey$US$glyph_c$glyph$R $icol$f_iss$R $GY" . ($treed eq '' ? ' ' : $treed)
    . " $R $TX$f_name$R $tagpfx$TX$dsmry$R" . (' ' x $pad) . "$GY$f_act$R $IN$f_pr$R $depcol$f_ctx$R";
  $line .= "$US$ep" if $epoch_col;
  push @buf, [$lgrp, $ldepth, $lrow, $line];
}
alarm 0;
print Encode::encode('UTF-8', join '', map { "$_->[3]\n" } sort { $a->[0] <=> $b->[0] || $a->[1] <=> $b->[1] || $a->[2] <=> $b->[2] } @buf);
PL
  FHR_US="$US" FHR_GN="$GN" FHR_IN="$IN" FHR_TX="$TX" FHR_GY="$GY" FHR_RD="$RD" FHR_R="$R" \
  FHR_PRMAPN="$prmapn" FHR_SHORTMAP="$LANDED_SHORTMAP" FHR_PRDIR="$prdir" FHR_FOLD="$(landed_fold_file '')" \
  FHR_USABLE="$USABLE" FHR_LEFTW="$LEFTW" FHR_RIGHTW="$RIGHTW" FHR_ACTW="$ACTW" FHR_NOW="${now:-}" \
  FHR_MERGED="$LANDED_MERGED" FHR_BADGE="$LANDED_BADGE" FHR_EPOCH="${FLEET_HISTORY_EPOCH:-0}" FHR_LEFT="$_left" \
    perl -e "$_prog" <<< "$out"
  local rc=$?
  case "$rc" in 0|4) return "$rc" ;; esac
  return 3
}

cmd_rows() {
  local repo; repo=$(rows_repo)
  export LANG="${LANG:-en_US.UTF-8}" LC_ALL="${LC_ALL:-en_US.UTF-8}"   # ${#s} counts chars
  local E=$'\033[' US=$'\x1f'
  local GN="${E}38;2;158;206;106m" IN="${E}38;2;187;154;247m" TX="${E}38;2;169;177;214m"
  local GY="${E}38;2;86;95;137m" RD="${E}38;2;247;118;142m" R="${E}0m"

  # Column widths — kept in step with tmux-dashboard-rows.sh so live & landed align.
  local COLS=${FZF_COLUMNS:-}
  case "$COLS" in ''|*[!0-9]*) COLS=$( { tput cols </dev/tty; } 2>/dev/null );; esac
  case "$COLS" in ''|*[!0-9]*) COLS=120;; esac
  # LEFTW = glyph1+sp + issue5+sp + tree2+sp + window26+sp = 38 (tree col, #836;
  # 2 cells since #1328, in step with the live list)
  local LEFTW=38 ACTW=8 RIGHTW=21 USABLE=$(( COLS - 4 ))
  [ "$USABLE" -lt $(( LEFTW + RIGHTW + 1 )) ] && USABLE=$(( LEFTW + RIGHTW + 1 ))
  # pad/truncate to N DISPLAY chars → $fld_out (mirror of the live producer's fld).
  local fld_out
  fld() { local w="$1" s="$2" n=${#2}
    if [ "$n" -gt "$w" ]; then fld_out="${s:0:$w}"
    else printf -v fld_out "%s%*s" "$s" $((w-n)) ''; fi; }
  local now; now=$(date +%s 2>/dev/null)

  landed_scope
  local out; out=$(landed_stream "$repo")
  local lslug='' lshort=''
  # deploy state per landed row (issue #541): the ledger's own sha is the pre-squash
  # worktree HEAD (never on master), so the merge sha comes from this fleet's prmap
  # (field 6, by PR number) and the verdict from the deploy_<sha> file beside it —
  # both read once/fork-free, the same way the live producer does. Rows whose PR
  # fell out of the 100-row prmap window, or fleets without the feature, stay `·`.
  # Narrowed ONCE, not scanned per row (issue #662). The lookup below is
  # `${prmapn#*$'\t'"#<num>"$'\t'}` — a leading-`*` pattern match, which bash walks
  # in time proportional to the string it is handed. Given the whole prmap that
  # makes ONE landed frame O(prmap × rows), and this list is the LONG one: a
  # ledger accumulates every session a fleet ever closed. So pull out just the
  # lines whose PR number some row on this list actually carries — one awk pass,
  # and the per-row logic below is untouched.
  # The wanted set rides the ENVIRONMENT, not `-v`: awk processes escape sequences
  # in a -v assignment.
  # Merged (issue #804): a PR number is only unique per repo, so each repo's own
  # prmap (fleets/<slug>/prmap, deploy_<sha> beside it — the live dash's #792
  # layout) is read, and every haystack line is keyed `<slug>\t#<num>`.
  local _pf prdir prmapn='' prwant=''
  if [ "$LANDED_MERGED" = 1 ]; then
    prdir="${FLEET_C:-${TMPDIR:-/tmp/claude-fleet-$(id -u)}/.claude-dash}/fleets"
    prwant=$(awk -F'\t' '{ p=$5; if (p != "" && p != "-") { sub(/^#/, "", p); r=$1; gsub(/\//, "-", r); print r "\t#" p } }' <<< "$out" | LC_ALL=C sort -u)
    local _r _prf=()
    while IFS= read -r _r; do
      [ -n "$_r" ] || continue; lslug_v "$_r"
      [ -s "$prdir/$lslug/prmap" ] && _prf+=("$prdir/$lslug/prmap")
    done <<< "$LANDED_REPOS"
    [ -n "$prwant" ] && [ "${#_prf[@]}" -gt 0 ] && prmapn=$'\n'$(PRWANT="$prwant" awk -F'\t' '
      BEGIN { n = split(ENVIRON["PRWANT"], a, "\n"); for (i = 1; i <= n; i++) if (a[i] != "") want[a[i]] = 1 }
      { d = FILENAME; sub(/\/prmap$/, "", d); sub(/.*\//, "", d)
        if ((d "\t" $2) in want) print d "\t" substr($0, index($0, "\t") + 1) }' ${_prf[@]+"${_prf[@]}"} 2>/dev/null)
  else
  _pf=$(fleet_cache prmap "${FLEET_SESSION:-}" 2>/dev/null); prdir=${_pf%/*}
  if [ -s "$_pf" ]; then
    prwant=$(awk -F'\t' '{ p=$5; if (p != "" && p != "-") { sub(/^#/, "", p); print "#" p } }' <<< "$out" | LC_ALL=C sort -u)
    [ -n "$prwant" ] && prmapn=$'\n'$(PRWANT="$prwant" awk -F'\t' '
      BEGIN { n = split(ENVIRON["PRWANT"], a, "\n"); for (i = 1; i <= n; i++) if (a[i] != "") want[a[i]] = 1 }
      ($2 in want)' "$_pf" 2>/dev/null)
  fi
  fi

  # header row (fzf --header-lines=1 pins it) — identical column layout to the live
  # list's header so the two read as one table.
  local h_i h_n h_a h_p h_c h_pad h_gap
  fld 5  "issue";  h_i=$fld_out
  fld 26 "window"; h_n=$fld_out
  fld "$ACTW" "act"; h_a=$fld_out
  fld 7  "PR";     h_p=$fld_out
  fld 4  "dep";    h_c=$fld_out   # a landed row has no ctx; the cell carries its deploy state (#541)
  # the flex span is labelled "title" here (a landed row shows its issue title);
  # the live list's flex span is blank since the summary column retired (#535).
  h_pad=$(( USABLE - LEFTW - 5 - RIGHTW )); [ "$h_pad" -lt 1 ] && h_pad=1   # 5 = len("title")
  printf -v h_gap '%*s' "$h_pad" ''
  # the two blanks after the issue column are the empty tree cell (#836) — the live
  # header's own spelling, so the two lists still read as one table.
  printf '%s\n' "hdr${US}hdr${US}${E}4;38;2;86;95;137m  ${h_i}    ${h_n} title${h_gap}${h_a} ${h_p} ${h_c}${R}"

  [ -z "$out" ] && { printf '%s\n' "none${US}none${US}${GY}  (no landed sessions recorded yet — land a PR to populate; ⌃t=back to live)${R}"; return 0; }

  # --- one perl pass renders every row (issue: a 7-minute builder) -------------
  # The loop below is the reference; it forks per row (fleet_win_name's tr/sed or
  # perl, fleet_epoch_from_iso's `date`, the clip's perl on a CJK title) and its
  # nesting walks bash strings with leading-`*` patterns — quadratic in the ledger.
  # On a ledger of ~1400 rows that was 3+ minutes idle and 7 at load 30, rebuilt
  # every minute by the 看台's 已收起 reader. rows_render_pl computes the SAME bytes
  # in one process (fleet-history-selftest.sh R holds the two engines to one
  # output); it declines — rc 3, nothing printed — when it cannot promise that
  # (no perl, ${#} not counting UTF-8 characters, a ledger that is not valid
  # UTF-8), and the loop renders. FLEET_HISTORY_ROWS_ENGINE=bash forces the loop.
  # FLEET_HISTORY_ROWS_SECS bounds one build's wall clock (the background reader
  # sets it): past it the build exits 4 with nothing more printed, so the
  # reader's `&& mv` keeps the last good copy. Unset / 0 = no bound.
  local _rc _budget=${FLEET_HISTORY_ROWS_SECS:-0}
  case "$_budget" in ''|*[!0-9]*) _budget=0 ;; esac
  if [ "${FLEET_HISTORY_ROWS_ENGINE:-}" != bash ]; then
    rows_render_pl; _rc=$?
    case "$_rc" in 0) return 0 ;; 3) ;; *) return "$_rc" ;; esac
  fi

  # --- nesting (issue #503, applied to the closed list) ------------------------
  # Ledger col 11 IS the spawning session — recorded at land/close time from the
  # same @origin the live dash groups by — so the finished list can show the same
  # shape the live one does: a child under the parent that spawned it, `└` indent
  # and `↳` tag, its block folded by default.
  #
  # pass A — the parent table: key → seq · origin, keyed in @origin spelling.
  # `seq` is the row's position in the newest-first list, which is this view's sort
  # the way (rank, index) is the live one's. The ledger is append-only and a key can
  # recur (a reopened issue, a re-landed scratch), so the FIRST row wins — newest
  # first means the newest one, the one a reader means by that number.
  local lkeytab='' lseq=0 lk_o lorg0 lrp0
  while IFS=$'\t' read -r lrp0 _ lk0 _ _ _ _ _ _ _ _ lorg0 _; do
    [ -n "$lk0" ] || continue
    lseq=$((lseq+1))
    lk_o=$(lkey_okey "$lk0")
    [ "$LANDED_MERGED" = 1 ] && { lslug_v "$lrp0"; lk_o="$lslug:$lk_o"; }
    case $'\n'"$lkeytab" in *$'\n'"$lk_o"$'\t'*) continue ;; esac
    lkeytab+="$lk_o"$'\t'"$lseq"$'\t'"${lorg0:--}"$'\n'
  done <<< "$out"

  # pass A2 — per-root subtree tally, the landed twin of the live badge (#624):
  # `<landed>/<total> ✓`, i.e. how many of the block actually merged (a
  # closed-unlanded row, the ✗ glyph, did not). Attribution is pass A's grouping
  # verbatim — a grandchild counts toward the ultimate root, the row it renders
  # under — so the badge always describes exactly the block beneath it, folded or
  # not. Each record carries its own leading AND trailing newline: the counting
  # substitutions below replace non-overlapping matches, so records sharing one
  # separator newline would count two in a row as ONE.
  local lkidtab='' lm
  while IFS=$'\t' read -r _ _ lk0 _ _ _ _ _ _ _ lst0 lorg0 _; do
    [ -n "$lk0" ] || continue
    lorg_is_sess "${lorg0:-}" || continue
    lchain "$lorg0"
    [ -n "$lroot" ] || continue
    case "$lst0" in closed-unlanded) lm=0 ;; *) lm=1 ;; esac
    lkidtab+=$'\n'"$lroot"$'\t'"$lm"$'\n'
  done <<< "$out"

  # Rows are BUFFERED, not printed straight out (they used to be): nesting has to
  # re-order them — a child sorts under its parent rather than at its own merge
  # time — so the emit moved below the loop, behind one sort. `<<<` rather than a
  # pipe for the same reason: a piped `while` is a subshell and $lbuf would not
  # survive it.
  local lbuf='' lrow=0 ldepth lgrp lroot lrootseq
  while IFS=$'\t' read -r rrepo when iss title pr sha _ _ sid smry state origin _ _ _ task _; do
    [ -z "$iss" ] && continue
    if [ "$_budget" -gt 0 ] && [ "$SECONDS" -ge "$_budget" ]; then
      printf 'fleet-history: rows: over the %ss budget (FLEET_HISTORY_ROWS_SECS)\n' "$_budget" >&2
      return 4
    fi
    lrow=$((lrow + 1))
    local target fzfkey okey
    fzfkey="${sid:--}"
    okey=$(lkey_okey "$iss")
    if [ "$LANDED_MERGED" = 1 ]; then
      lslug_v "$rrepo"; okey="$lslug:$okey"
      target=$(landed_target "$iss" "$pr" "$rrepo")
    else
      target=$(landed_target "$iss" "$pr")
    fi
    # --- where this row nests ---------------------------------------------------
    # A child sorts under the ultimate root's slot (depth 1 breaks the tie, then its
    # own position); a root, and an orphan whose parent never reached this list,
    # keeps its own chronological slot at depth 0.
    ldepth=0; lgrp=$lrow; lroot=''
    if lorg_is_sess "${origin:-}"; then
      lchain "$origin"
      [ -n "$lroot" ] && { ldepth=1; lgrp=$lrootseq; }
    fi
    # --- the fold ---------------------------------------------------------------
    # Folded by default, and only a `depth>0` row — one drawn with the `└` indent
    # under the line above — can hide. A root and an orphan carry depth 0 and are
    # never touched, so nothing disappears with no caret-marked row to open it
    # from. The block's tally below is counted over the WHOLE subtree either way,
    # so a shut block still says what is in it.
    if [ "$ldepth" -gt 0 ] && ! landed_is_open "$lroot"; then continue; fi
    # state glyph: indigo ✓ for a landed (merged) row, muted ✗ for a closed-unlanded
    # one (#320). Empty state == a legacy pre-#320 row → landed. The target/key
    # scheme is identical for both so the dash's resume action is unchanged.
    local glyph="✓" glyph_c="$IN"
    [ "$state" = "closed-unlanded" ] && { glyph="✗"; glyph_c="$GY"; }

    # window column: the kebab window name the session had (falls back to the
    # conventional one — issue-<N> for a worker, the scratch-<N> slug for a scratch).
    # `local wname=""` — the EMPTY assignment matters: a bare `local wname` inside
    # this loop does not clear the previous iteration's value (all iterations share
    # one function scope), so every untitled row inherited the row ABOVE's window
    # name and the scratch-<N> fallback below never fired.
    local wname=""; [ "${title:--}" != "-" ] && wname=$(fleet_win_name "$title" 2>/dev/null)
    if [ -z "${wname:-}" ]; then
      case "$iss" in T[1-9]*) wname="task-$iss" ;; *) if is_scratch_key "$iss"; then wname="$iss"; else wname="issue-$iss"; fi ;; esac
    fi
    # flex span: the issue title. The recorded one-liner (col 9) used to take
    # precedence; it retired with the dash's summary column (issue #535) and the
    # column stays in the ledger format unrendered.
    local dsmry="$title"
    { [ "${dsmry:--}" = "-" ] || [ -z "$dsmry" ]; } && dsmry="(untitled)"
    dsmry="$(task_mark "$task")$dsmry"            # its hub task record, T<n> (issue #3387)
    # activity = time since the merge (mergedAt → epoch → friendly span).
    local ep act; ep=$(fleet_epoch_from_iso "$when"); fleet_reltime "$ep" "$now"; act="${reltime_out:--}"
    # PR cell — the merged number (all landed rows merged); em-dash when PR-less.
    local prcell; case "$pr" in ''|-) prcell="—";; *) prcell="#${pr#\#}";; esac
    # dep cell (#541): prmap line for this PR → merge sha → deploy_<sha> verdict.
    local depc='·' depcol=$GY msha='' _t _l _r dst=''
    case "$pr" in ''|-) : ;; *)
      if [ "$LANDED_MERGED" = 1 ]; then _t=${prmapn#*$'\n'"$lslug"$'\t'"#${pr#\#}"$'\t'}
      else _t=${prmapn#*$'\t'"#${pr#\#}"$'\t'}; fi
      if [ "$_t" != "$prmapn" ]; then
        _l=${_t%%$'\n'*}                       # state\tci\tready\tsha
        _r=${_l#*$'\t'}; _r=${_r#*$'\t'}       # ready\tsha (ready may be empty)
        case "$_r" in *$'\t'*) msha=${_r#*$'\t'}; msha=${msha%%$'\t'*};; esac
      fi;;
    esac
    local depdir=$prdir; [ "$LANDED_MERGED" = 1 ] && depdir="$prdir/$lslug"
    [ -n "$msha" ] && [ -f "$depdir/deploy_$msha" ] && { read -r dst _ < "$depdir/deploy_$msha" || :; }
    case "$dst" in
      live)      depc='live'; depcol=$GN;;
      deploying) depc='…';    depcol=$TX;;
      failed)    depc='✗';    depcol=$RD;;
    esac

    # issue cell: `#<issue>` in GREEN for a worker, `~<N>` in INDIGO for a scratch
    # (issue #529). #502 blanked this cell and left a scratch with no id at all;
    # the tell is the COLOUR — green=issue, indigo=scratch — since a GREEN `~<N>`
    # was "indistinguishable from `#<N>` at a glance".
    # Live scratches use their task descriptions. A landed row has no live
    # window, so keep its historical key for CLI lookup and restoration.
    local issd icol=$GN
    issd=$(key_label "$iss")
    is_scratch_key "$iss" && icol=$IN
    # tree cell (issue #836): the fixed 2-cell column between issue and window, the
    # live list's own. `└` marks a nested row — only when the parent really is the
    # line above, which after the fold filter it always is — and the caret below
    # takes the same cell on a row that OWNS a block. It used to be an indent
    # spliced into the name (`wname="└ $wname"`), which cost a child row 2 of the
    # window column's 26 cells and started its name 2 columns right of a root's.
    local treed=''
    [ "$ldepth" -gt 0 ] && treed='└'
    local f_iss f_name f_act f_pr f_ctx
    fld 5  "$issd";   f_iss=$fld_out
    # window cell: pad/clip by DISPLAY width, not code points — the same #534 fix
    # the live dash carries. Since issue #579 fleet_win_name derives CJK names, so a
    # 2-column glyph counted as 1 by fld()'s ${#} pad would shove this list's
    # right-pinned act/PR/dep block over, exactly as it did on the live rows. ASCII
    # stays on fld()'s fork-free path; only a non-ASCII name pays the wcwidth fork.
    case "$wname" in
      *[![:ascii:]]*) fleet_clip_display 26 "$wname"
                      printf -v f_name '%s%*s' "${clip_out:-}" $(( 26 - ${clip_w:-0} )) '' ;;
      *)              fld 26 "$wname"; f_name=$fld_out ;;
    esac
    fld "$ACTW" "$act"; f_act=$fld_out
    fld 7  "$prcell"; f_pr=$fld_out
    fld 4  "$depc";   f_ctx=$fld_out
    # the title flexes into the gap; clip to the same avail the live list uses — by
    # DISPLAY width, via the shared helper the live producer uses (fleet-lib.sh).
    # The old char-clip's comment claimed it "may run a hair short — never
    # overruns"; the opposite was true (a CJK glyph is 1 char / 2 columns, so the
    # clip passed ~2x the width and the pad was computed from the short count).
    # spawn provenance (issue #503): same ↳ tag grammar as the live dash, before
    # the title. col 11 absent (pre-#503 row) / '-' ≡ hub → no tag. The tag
    # borrows its width from the flex span so act/PR/ctx stay pinned.
    local tagd='' tagpfx='' torg="${origin:-}" tpre=''
    # merged (issue #804): the origin arrives qualified. The row's own repo is
    # implied — shed it; a parent in ANOTHER repo keeps that repo's badge.
    if [ "$LANDED_MERGED" = 1 ]; then
      case "$torg" in
        "$lslug":*) torg=${torg#"$lslug":} ;;
        *:issue-*|*:scratch-*) lshort_v "${torg%%:*}"; tpre=$lshort; torg=${torg#*:} ;;
      esac
    fi
    case "$torg" in
      ''|-) : ;;
      issue-*)   tagd="↳$tpre#${torg#issue-}" ;;
      scratch-*) tagd="↳$tpre~${torg#scratch-}" ;;
      *)         tagd="↳$torg" ;;
    esac
    # DROP it where the `└` indent already says the same thing — the row is drawn
    # inside a block AND the session it came from IS the row that block hangs off.
    # It stays wherever the indent cannot say it: a GRANDCHILD (drawn at the same
    # indent as a child, so the tag is the only thing naming its real parent), an
    # ORPHAN (parent never reached this list, so no indent at all), and a
    # non-session origin. Same rule as the live list.
    [ "$ldepth" -gt 0 ] && [ -n "$lroot" ] && [ "${origin:-}" = "$lroot" ] && tagd=''
    # fold caret + subtree tally — ONLY on a row that owns a block, so the list
    # does not grow a mark on every line. `▸` shut / `▾` open, then `<landed>/<total>
    # ✓`: how many of the block merged (a ✗ closed-unlanded row did not). Counted
    # off lkidtab with the same fork-free length-delta idiom the live producer uses.
    # A count > 0 already implies depth 0 — pass A2 attributes every descendant to
    # its ULTIMATE root — so a caret is guaranteed present for every block the fold
    # above can hide.
    local carg='' kidd='' lkn lkt ltot lland lextra=0
    lkn=$'\n'"$okey"$'\t'; lkt=${lkidtab//"$lkn"/}
    ltot=$(( (${#lkidtab} - ${#lkt}) / ${#lkn} ))
    if [ "$ltot" -gt 0 ]; then
      lkn=$'\n'"$okey"$'\t1'$'\n'; lkt=${lkidtab//"$lkn"/}
      lland=$(( (${#lkidtab} - ${#lkt}) / ${#lkn} ))
      kidd="$lland/$ltot ✓"
      if landed_is_open "$okey"; then carg='▾'; else carg='▸'; fi
      # the caret takes the TREE CELL (#836), left of the name it folds, as on the
      # live list; only the tally still borrows width from the flex span. `ltot>0`
      # implies depth 0, so the caret and the `└` can never both want the cell.
      treed=$carg
      lextra=$(( ${#kidd} + 1 ))
    fi
    # repo badge (issue #804): under `all` in a 2+ repo fleet every row names its
    # repo's short tag first — the live dash's #793 badge, same place, same ASCII
    # clamp (so ${#} stays its width).
    local repod=''
    if [ "$LANDED_BADGE" = 1 ]; then lshort_v "$lslug"; repod=${lshort//[^A-Za-z0-9._ ?-]/}; fi
    local avail=$(( USABLE - LEFTW - RIGHTW - 1 )); [ "$avail" -lt 0 ] && avail=0
    [ -n "$repod" ] && { avail=$(( avail - ${#repod} - 1 )); [ "$avail" -lt 0 ] && avail=0; }
    [ -n "$tagd" ] && { avail=$(( avail - ${#tagd} - 1 )); [ "$avail" -lt 0 ] && avail=0; }
    avail=$(( avail - lextra )); [ "$avail" -lt 0 ] && avail=0
    fleet_clip_display "$avail" "$dsmry"; dsmry="${clip_out:-}"
    local dw=${clip_w:-0}
    [ -n "$repod" ] && { tagpfx="${GY}${repod}${R} "; dw=$(( dw + ${#repod} + 1 )); }
    [ -n "$tagd" ] && { tagpfx+="${IN}${tagd}${R} "; dw=$(( dw + ${#tagd} + 1 )); }
    [ -n "$carg" ] && { tagpfx+="${GY}${kidd}${R} "; dw=$(( dw + lextra )); }
    local pad=$(( USABLE - LEFTW - dw - RIGHTW )); [ "$pad" -lt 1 ] && pad=1
    local gap; printf -v gap '%*s' "$pad" ''
    lbuf+="$lgrp"$'\t'"$ldepth"$'\t'"$lrow"$'\t'
    # the tree cell is exactly one cell of source text (glyph, or a space on a
    # root/orphan) and a CONSTANT width inside LEFTW, never a ${#} count — `└`/`▸`/`▾`
    # are East-Asian AMBIGUOUS, so a CJK-wide terminal may draw them 2 cells.
    lbuf+="${target}${US}${fzfkey}${US}${glyph_c}${glyph}${R} ${icol}${f_iss}${R} ${GY}${treed:- } ${R} ${TX}${f_name}${R} ${tagpfx}${TX}${dsmry}${R}${gap}${GY}${f_act}${R} ${IN}${f_pr}${R} ${depcol}${f_ctx}${R}"
    # the close time as an epoch, one more field (issue #3731): only the 看台's
    # 已关闭 group asks for it (FLEET_HISTORY_EPOCH=1) — it keeps the last 48 h and
    # counts the rest; every other reader of these rows gets them byte for byte
    [ "${FLEET_HISTORY_EPOCH:-0}" = 1 ] && lbuf+="${US}${ep:-}"
    lbuf+=$'\n'
  done <<< "$out"

  # Emit newest-first, nested: the group slot first (a root's own position, which a
  # child inherits), then depth, then the row's own position — a lexical pre-order
  # walk, so a child lands directly under its parent and a childless row keeps the
  # chronological place it always had. LC_ALL=C: every sort key is ASCII digits, so
  # C byte order IS the intended numeric order, and it tolerates any invalid-UTF-8
  # byte elsewhere in a rendered title instead of aborting the whole list.
  printf '%s' "$lbuf" | LC_ALL=C sort -t"$(printf '\t')" -k1,1n -k2,2n -k3,3n | cut -f4-
}

# ============================================================================
# resume — reconstruct the removed worktree off the squash SHA, then say how to resume
# ============================================================================
# Prints one machine-parseable verdict line the /fleet-history skill relays:
#   RESUME\t<worktree>\t<session-id>\t<claude-cmd>     — worktree ready, resume by session id
#   FROM-PR\t<pr>\t<claude-cmd>                        — no SHA/transcript, but a PR to try
#   REVIEW-ONLY\t<reason>                              — nothing resumable; review the PR/transcript
# With --exec it actually recreates the worktree (git worktree add off the SHA).
cmd_resume() {
  local repo="" main="" key="" do_exec="" fork="--fork-session"
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo) repo="${2:-}"; shift 2;;
      --main) main="${2:-}"; shift 2;;
      --exec) do_exec=1; shift;;
      --no-fork) fork=""; shift;;
      *) key="$1"; shift;;
    esac
  done
  [ -z "$key" ] && { echo "fleet-history resume: need a <key|#pr> (issue number, scratch-<N>, or #PR)" >&2; return 2; }
  local row; row=$(find_row "$repo" "$key")
  [ -z "$row" ] && { printf 'REVIEW-ONLY\tno ledger row for %s\n' "$key"; return 0; }
  local iss pr sha wt tdir sid agent chome ctrans
  IFS=$'\t' read -r _ iss _ pr sha wt tdir sid _ _ _ agent chome ctrans _ <<<"$row"
  local record_task; record_task=$(printf '%s\n' "$row" | awk -F'\t' '{print $15}')
  case "$record_task" in
    T[1-9]*)
      if ! python3 "$BIN/fleet_task_execution.py" check-history --task-ref "$record_task"; then
        printf 'REVIEW-ONLY\ttask execution needs exit confirmation before history resume; original transcript retained\n'
        return 0
      fi ;;
  esac
  local where; where=$(fleet_agent_get "$(fleet_agent_or_default "$agent")" transcript 2>/dev/null)
  if [ "$where" = home ]; then
    ctrans=$(python3 "$BIN/fleet-codex-session.py" locate --session "$sid" --home "$chome" --transcript "$ctrans" 2>/dev/null) || ctrans=''
    if [ ! -d "${chome:-/nonexistent}" ] || [ -z "$ctrans" ]; then
      printf 'REVIEW-ONLY\tCodex session home or exact rollout is unavailable for %s\n' "$(key_label "$iss")"
      return 0
    fi
    tdir=${ctrans%/*}
  fi

  # Resume-by-session needs BOTH a surviving transcript AND a worktree to run in.
  # The land cleanup removed the worktree, so establish one: REUSE it if it's still
  # on disk (issue #319), else recreate it off the recorded SHA — the squash commit
  # for a landed row, the session's own HEAD for a closed-unlanded one (#466). Either
  # way it is the SHA, not the branch: the branch is usually deleted post-merge (a
  # landed worker) or on reap (a pruned scratch). Only claim RESUME once a
  # worktree actually exists; if it can't be established (no SHA / no --main / add
  # failed), do NOT point at a directory that isn't there — degrade.
  #
  # Reuse-if-present is the "faster" half of #319: `git worktree add` is a full
  # checkout (the dominant cost on a big monorepo), so when a worktree is already
  # at the target path — a not-yet-pruned original, or a prior resume — we skip the
  # add and open the window straight away (repeat resumes become near-instant). We
  # reuse it AS-IS rather than resetting it to the squash SHA: a present worktree
  # may hold in-progress state from an open resume, and the win that matters is the
  # path (claude --resume is cwd-scoped — the transcript is keyed to this path).
  # An idle transcript may have been archived (issue #1299). A ledger row is a
  # reference, so the archiver never takes one — but a row from before, another
  # install's ledger, or a hand-run archive can still miss: bring it back first.
  if [ -n "$do_exec" ] && [ "$where" = project ] && [ -n "$sid" ] && [ "$sid" != "-" ] \
     && [ -n "$tdir" ] && [ "$tdir" != "-" ] && [ ! -f "$tdir/$sid.jsonl" ]; then
    bash "$BIN/fleet-transcript-archive.sh" --restore "$sid" --quiet >/dev/null 2>&1 || true
  fi
  if [ -n "$sid" ] && [ "$sid" != "-" ] && [ -n "$tdir" ] && [ -d "$tdir" ]; then
    local have_wt=""
    if [ -n "$wt" ] && [ "$wt" != "-" ] && [ -d "$wt" ]; then
      have_wt=1                                    # reuse-if-present: on disk already, skip the add (#319)
    elif [ -n "$wt" ] && [ "$wt" != "-" ] && [ -n "$main" ] && [ -n "$sha" ] && [ "$sha" != "-" ]; then
      if [ -n "$do_exec" ]; then                   # recreate for real
        # the files through fleet_worktree_populate (an APFS clone when it can)
        if { if command -v fleet_worktree_populate >/dev/null 2>&1; then
               git -C "$main" worktree add --no-checkout "$wt" "$sha" >/dev/null 2>&1 && [ -d "$wt" ] \
                 && fleet_worktree_populate "$main" "$wt" --hook
             else git -C "$main" worktree add "$wt" "$sha" >/dev/null 2>&1 && [ -d "$wt" ]; fi; }; then
          have_wt=1
        else
          printf 'REVIEW-ONLY\tworktree add failed (SHA %s gone?) — review transcript %s/%s.jsonl\n' "$sha" "$tdir" "$sid"
          return 0
        fi
      else
        have_wt=1                                  # dry preview: reconstructable, not yet recreated
      fi
    fi
    if [ -n "$have_wt" ]; then
      if [ "$where" = home ]; then
        local mode=resume home_q sid_q
        [ -n "$fork" ] && mode=fork
        printf -v home_q '%q' "$chome"; printf -v sid_q '%q' "$sid"
        printf 'CODEX-RESUME\t%s\t%s\t%s\t%s\tCODEX_HOME=%s codex %s %s\n' "$wt" "$sid" "$chome" "$mode" "$home_q" "$mode" "$sid_q"
      else
        printf 'RESUME\t%s\t%s\tclaude --resume %s %s\n' "$wt" "$sid" "$sid" "$fork"
      fi
      return 0
    fi
    # transcript survives but the worktree can't be re-established — fall through.
  fi

  # No resumable worktree — fall back to --from-pr if we have a PR.
  if [ -n "$(fleet_agent_get "$(fleet_agent_or_default "$agent")" from_pr_flag 2>/dev/null)" ] \
     && [ -n "$pr" ] && [ "$pr" != "-" ]; then
    printf 'FROM-PR\t%s\tclaude --from-pr %s %s\n' "${pr#\#}" "${pr#\#}" "$fork"
    return 0
  fi
  printf 'REVIEW-ONLY\tno resumable worktree and no PR recorded for %s\n' "$(key_label "$iss")"
}

# ============================================================================
# path — "<transcript-dir>\t<session-id>" for a landed row (transcript review)
# ============================================================================
cmd_path() {
  local repo="" key=""
  while [ $# -gt 0 ]; do
    case "$1" in --repo) repo="${2:-}"; shift 2;; *) key="$1"; shift;; esac
  done
  local row; row=$(find_row "$repo" "$key")
  [ -z "$row" ] && return 0
  awk -F'\t' '{print $7 "\t" $8}' <<<"$row"
}

# ============================================================================
# meta — "<key>\t<title>" for a ledger row (faithful resume naming + @issue)
# ============================================================================
# The restorer (bin/dash-restore-session.sh) resumes by an issue number, a
# `scratch-<N>` key, OR a #PR, but wants the resumed window to read like the
# ORIGINAL session regardless: the same descriptive name (kebab of the title, #216)
# and @issue binding. The ledger row carries both the key (col 2) and the title
# (col 3), so expose them for EVERY key shape — a #PR resume resolves to its key
# here too (issue #319). A `scratch-<N>` key tells the restorer to rebuild an @raw
# window instead of binding @issue (#466).
# Prints one TSV line; nothing when there's no matching row.
cmd_meta() {
  local repo="" key=""
  while [ $# -gt 0 ]; do
    case "$1" in --repo) repo="${2:-}"; shift 2;; *) key="$1"; shift;; esac
  done
  local row; row=$(find_row "$repo" "$key")
  [ -z "$row" ] && return 0
  # col 4 (task J7BN): the model the session was fixed to — only when the row has
  # one, so every other row's meta is byte for byte the 3 columns it always was
  awk -F'\t' '{print $2 "\t" $3 "\t" $11 ($16 == "" ? "" : "\t" $16)}' <<<"$row"
}

# row — the raw ledger row for a key (newest wins), for the hub upload that hands
# a reaped worker's history to its owner's other machines (issue #1609).
cmd_row() {
  local repo="" key=""
  while [ $# -gt 0 ]; do
    case "$1" in --repo) repo="${2:-}"; shift 2;; *) key="$1"; shift;; esac
  done
  find_row "$repo" "$key"
}

# ended — how a session that is no longer live ENDED (issue #1649): one line,
# `<local time>\t<result>`, from the newest row for <key> in this ledger. rc 1 = no row:
# never live, or not ended. fleet-peer-send.sh prints it as
# `<target> 已于 <time> 结束：<result>` instead of a bare «no live window».
cmd_ended() {
  local repo="" key="" row
  while [ $# -gt 0 ]; do
    case "$1" in --repo) repo="${2:-}"; shift 2;; *) key="$1"; shift;; esac
  done
  case "$key" in issue-*) key=${key#issue-} ;; esac
  [ -n "$key" ] || return 1
  row=$(find_row "$repo" "$key")
  [ -n "$row" ] || return 1
  python3 -c '
import sys, datetime
f = (sys.argv[1].split("\t") + [""] * 11)[:11]
when = f[0]
try:
    when = datetime.datetime.strptime(f[0], "%Y-%m-%dT%H:%M:%SZ").replace(
        tzinfo=datetime.timezone.utc).astimezone().strftime("%Y-%m-%d %H:%M")
except ValueError:
    pass
val = lambda v: "" if v in ("", "-") else v
pr, title, summary, state = val(f[3]).lstrip("#"), val(f[2]), val(f[8]), f[9]
if pr and state != "closed-unlanded":
    res = "已合并 PR #%s" % pr
else:
    res = "未合并就关闭"
detail = summary or title
print("%s\t%s%s" % (when, res, (" — " + detail) if detail else ""))
' "$row"
}

usage() {
  sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
}

# ============================================================================
# fold — the landed view's ←/→ (bin/dash-fold-toggle.sh delegates here)
# ============================================================================
# The live dash hangs its fold bit on the tmux window; a landed row has no window,
# so this side owns the state (landed_fold_file) and this command owns the writes.
# Same contract as the live toggle: print fzf ACTIONS on stdout, print NOTHING for
# a keystroke with nothing to do. The query check already happened upstream — by
# the time a landed target reaches here the prompt line was empty.
cmd_fold() {
  local verb="${1:-}" target="${2:-}"
  case "$verb" in expand|collapse) ;; *) return 0 ;; esac
  case "$target" in landed:*) ;; *) return 0 ;; esac

  local repo; repo=$(rows_repo)
  landed_scope
  local out; out=$(landed_stream "$repo"); [ -n "$out" ] || return 0

  # the same key table cmd_rows builds — and, in the same pass, which key the
  # keystroke landed on, matched through landed_target so the mapping from a row to
  # its target can only ever be defined in one place.
  # Built WITHOUT a subshell per row (no $(lkey_okey) / $(landed_target) fork): this
  # runs on a keystroke, and a fleet with a few hundred landed rows would otherwise
  # pay a few hundred forks before the arrow did anything.
  # Merged (issue #804): keys are `<slug>:`-qualified and a row's target carries
  # `@<repo>`; a target WITHOUT one (a stale render) matches the first — newest —
  # row whose bare target it is.
  local lkeytab='' lseq=0 lk0 pr0 lorg0 lk_o ltgt selfkey='' lroot lrootseq lrp0 lslug=''
  while IFS=$'\t' read -r lrp0 _ lk0 _ pr0 _ _ _ _ _ _ lorg0 _; do
    [ -n "$lk0" ] || continue
    lseq=$((lseq+1))
    case "$lk0" in scratch-*) lk_o=$lk0; ltgt="landed:scratch:$lk0" ;;
      *) lk_o="issue-$lk0"
         case "${pr0:-}" in ''|-) ltgt="landed:issue:$lk0" ;; *) ltgt="landed:${pr0#\#}" ;; esac ;;
    esac
    if [ "$LANDED_MERGED" = 1 ]; then
      lslug_v "$lrp0"; lk_o="$lslug:$lk_o"
      [ -z "$selfkey" ] && [ "$ltgt" = "$target" ] && selfkey=$lk_o
      ltgt="$ltgt@$lrp0"
    fi
    [ -z "$selfkey" ] && [ "$ltgt" = "$target" ] && selfkey=$lk_o
    case $'\n'"$lkeytab" in *$'\n'"$lk_o"$'\t'*) continue ;; esac
    lkeytab+="$lk_o"$'\t'"$lseq"$'\t'"${lorg0:--}"$'\n'
  done <<< "$out"
  [ -n "$selfkey" ] || return 0

  # the block this row is in: itself when it is a root, else the ultimate root.
  # An orphan owns no block and is in none — nothing to fold either way.
  local holder=$selfkey selforg
  selforg=$(awk -F'\t' -v k="$selfkey" '$1==k{print $3; exit}' <<< "$lkeytab")
  if lorg_is_sess "${selforg:-}"; then lchain "$selforg"; [ -n "$lroot" ] || return 0; holder=$lroot; fi

  # does the holder actually have a block? A DIRECT child in the ledger is the
  # test: a grandchild whose own parent never landed has a broken chain and is an
  # orphan in this view, so it is not part of any block here either.
  local haskids=0 korg
  while IFS=$'\t' read -r _ _ korg; do
    [ "$korg" = "$holder" ] && { haskids=1; break; }
  done <<< "$lkeytab"
  [ "$haskids" = 1 ] || return 0

  # the fold file + the key it holds: merged, the holder's own repo's file and
  # its bare key (landed_is_open reads it the same way).
  local f hkey=$holder hslug=''
  if [ "$LANDED_MERGED" = 1 ]; then case "$holder" in *:*) hslug=${holder%%:*}; hkey=${holder#*:} ;; esac; fi
  f=$(landed_fold_file "$hslug")
  # The dash's producer, not this file's `rows`: in the landed view it is what fzf
  # reloads, and it execs straight into us. Kept as a PATH plus a separately built
  # command string so a repo path containing a space can never word-split.
  local ROWSBIN ROWSCMD
  ROWSBIN="$(cd "$(dirname "$0")" && pwd)/tmux-dashboard-rows.sh"
  ROWSCMD="bash $ROWSBIN"

  if [ "$verb" = expand ]; then
    # `→` opens the block the row OWNS; on a row inside one it is a no-op, since
    # that row is only on screen because its block is already open.
    [ "$holder" = "$selfkey" ] || return 0
    landed_is_open "$holder" && return 0
    mkdir -p "$(dirname "$f")" 2>/dev/null || true
    printf '%s\n' "$hkey" >> "$f"
    printf 'reload(%s)\n' "$ROWSCMD"
    return 0
  fi

  # `←` shuts the block the row is IN — from the parent row or from anywhere
  # inside it, which is the gesture that actually gets used.
  landed_is_open "$holder" || return 0
  local tmp="$f.$$"
  grep -vxF -- "$hkey" "$f" > "$tmp" 2>/dev/null || :
  if [ -s "$tmp" ]; then mv -f "$tmp" "$f"; else rm -f "$tmp" "$f"; fi   # empty set ⇒ no file, the pristine state
  if [ "$holder" = "$selfkey" ]; then
    printf 'reload(%s)\n' "$ROWSCMD"
    return 0
  fi
  # Shut from INSIDE: the cursor's row just vanished, so put the cursor on the
  # parent that swallowed it. That needs the parent's new INDEX, which only the
  # row renderer knows — field1 of each row is its target, and the index is its
  # line number minus the one header line fzf consumes via --header-lines=1.
  #
  # ONE render, not two — the same rule the live side keeps (bin/dash-fold-toggle.sh):
  # rendering is the expensive thing (issue #662), so the render done to FIND the
  # index is the one fzf is then pointed at, via a per-fleet snapshot. That also
  # makes the list fzf draws byte-identical to the one the index was computed
  # against, so the two cannot disagree about where the parent is. Written temp+mv
  # so fzf can never cat a half-written file, under one fixed name per fleet so it
  # is overwritten rather than accumulated. Any failure falls back to the plain
  # reload: an extra render is fine, a blank list is not.
  #
  # cmd_rows, NOT a re-exec of the dash producer: that producer picks live-vs-landed
  # off the view toggle file, so asking it would tie this index to state that has
  # nothing to do with the fold — and would re-enter this script for no reason. The
  # FALLBACK action still names the producer, because that is what fzf must run.
  local htgt hpr pos='' US2 snap; US2=$(printf '\037')
  local hrepo=''
  IFS=$'\t' read -r hpr hrepo <<< "$(printf '%s\n' "$out" | awk -F'\t' -v k="$holder" -v m="$LANDED_MERGED" '
    { o=$3; if (o !~ /^scratch-/) o="issue-" o
      if (m == "1") { r=$1; gsub(/\//, "-", r); gsub(/[^A-Za-z0-9._-]/, "", r); o=r ":" o }
      if (o==k) { print $5 "\t" $1; exit } }')"
  [ "$LANDED_MERGED" = 1 ] || hrepo=''
  case "$hkey" in scratch-*) htgt=$(landed_target "$hkey" "$hpr" "$hrepo") ;;
                  *)         htgt=$(landed_target "${hkey#issue-}" "$hpr" "$hrepo") ;; esac
  snap="${FLEET_C:-${TMPDIR:-/tmp/claude-fleet-$(id -u)}/.claude-dash}/global/dash_fold_rows_${FLEET_SESSION:-default}"
  mkdir -p "${snap%/*}" 2>/dev/null || true
  if cmd_rows > "$snap.$$" 2>/dev/null && [ -s "$snap.$$" ]; then
    mv -f "$snap.$$" "$snap"
    pos=$(awk -F"$US2" -v t="$htgt" 'NR>1 && $1==t {print NR-1; exit}' "$snap" 2>/dev/null)
  else
    rm -f "$snap.$$"
  fi
  # An fzf action's argument ends at the matching `)`, and its command is split on
  # whitespace — a snapshot path holding a paren or a space would truncate the
  # action or turn `cat` into a two-file read. Fall back to the plain reload.
  case "$snap" in *' '*|*'('*|*')'*) pos='' ;; esac
  case "$pos" in
    ''|*[!0-9]*) printf 'reload(%s)\n' "$ROWSCMD" ;;
    *)           printf 'reload-sync(cat %s)+pos(%s)\n' "$snap" "$pos" ;;
  esac
}

# ============================================================================
# resumed — a closed-unlanded session is LIVE again (issue #1474)
# ============================================================================
# The SessionEnd hook records a worker/scratch the instant its Claude exits — and
# a migrate (fleet-migrate.sh), /fleet-history resume, or a hand `claude --resume`
# brings that very session back seconds later. Before this the row stayed
# `closed-unlanded` for good: /fleet-history listed a live session as closed, and
# the landed row the session later earned was deduped away as "already in ledger"
# (ledger_has_session keys on the session id). This appends ONE `resumed` row —
# the superseded row's own fields, state `resumed`, col 1 = now — which every
# reader treats as "not in the ledger" (ledger_live_rows / ledger_has_session).
# Append-only: the closed row is never rewritten, so two writers cannot race a
# rewrite, and a session that is NOT in any ledger as closed-unlanded (a normal
# resume, a landed one) writes nothing at all.
#
#   resumed --session-id <sid> [--repo R | every hosted repo] [--session <fleet>]
#   resumed --stdin-json   the SessionStart hook form: session_id + source off the
#                          Claude Code payload; acts on source=resume only; prints
#                          NOTHING on stdout (a SessionStart hook's stdout becomes
#                          model context), a note on stderr.
cmd_resumed() {
  local sid="" repo="" sess="" quiet=0 stdin=0 src="" repos="" r ledger row now n=0
  local why="" rkey="" rwt="" rtitle="" first=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --reason) why=$(printf '%s' "${2:-}" | tr -cd 'A-Za-z0-9._-'); shift 2;;
      --key) rkey="${2:-}"; shift 2;;
      --worktree) rwt="${2:-}"; shift 2;;
      --title) rtitle="${2:-}"; shift 2;;
      --session-id) sid="${2:-}"; shift 2;;
      --repo) repo="${2:-}"; shift 2;;
      --session) sess="${2:-}"; shift 2;;
      --stdin-json) stdin=1; quiet=1; shift;;
      --quiet) quiet=1; shift;;
      *) shift;;
    esac
  done
  if [ "$stdin" = 1 ] && [ ! -t 0 ]; then
    local payload; payload=$(cat 2>/dev/null)
    [ -n "$sid" ] || sid=$(printf '%s' "$payload" \
      | sed -n 's/.*"session_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)
    src=$(printf '%s' "$payload" \
      | sed -n 's/.*"source"[[:space:]]*:[[:space:]]*"\([a-z_]*\)".*/\1/p' | head -n1)
    # settings-hooks.json already matches `resume`; defense in depth — a startup,
    # /clear or compact start is not a session coming back.
    case "$src" in resume) ;; *) return 0 ;; esac
  fi
  sid=$(printf '%s' "$sid" | tr -cd 'A-Za-z0-9._-')
  [ -n "$sid" ] && [ "$sid" != "-" ] || { [ "$quiet" = 1 ] || echo "fleet-history resumed: --session-id is required" >&2; return 2; }
  [ -n "$sess" ] || sess="${FLEET_SESSION:-$(fleet_current_session 2>/dev/null)}"
  [ -n "$sess" ] && command -v fleet_load_conf >/dev/null 2>&1 && fleet_load_conf "$sess" 2>/dev/null
  # Which ledgers: a pinned one (tests), the named repo's, else every repo this
  # fleet hosts (issue #804) — the resumed session's repo is not known here.
  if [ -n "${FLEET_HISTORY_LEDGER:-}" ]; then repos='-'
  elif [ -n "$repo" ]; then repos="$repo"
  else
    [ -n "$sess" ] && command -v fleet_repos >/dev/null 2>&1 && repos=$(fleet_repos "$sess" 2>/dev/null)
    [ -n "$repos" ] || repos="${FLEET_REPO:-}"
  fi
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    [ "$r" = '-' ] && r=''
    ledger=$(ledger_path "$r")
    [ -n "$first" ] || first=$ledger
    [ -f "$ledger" ] || continue
    # the NEWEST row for this session, in append order — only a closed-unlanded one
    # has anything to supersede (a landed row IS the session's final word; a prior
    # `resumed` is already in force). A --reason row (#1783) also follows a
    # `resumed` one: the hook may have superseded the close first.
    row=$(awk -F'\t' -v s="$sid" '$8 == s { last = $0 } END { if (last != "") print last }' "$ledger")
    [ -n "$row" ] || continue
    case "$(printf '%s\n' "$row" | cut -f10)" in
      closed-unlanded) ;;
      resumed) [ -n "$why" ] || continue ;;
      *) continue ;;
    esac
    printf '%s\n' "$row" | awk -F'\t' -v OFS='\t' -v now="$now" -v why="$why" \
      '{ $1 = now; $10 = "resumed"; if (why != "") $9 = "reason=" why; print }' >> "$ledger" || continue
    n=$((n + 1))
    if [ "$quiet" = 1 ]; then
      printf 'fleet-history: resumed %s → ledger %s (session %s): closed-unlanded row superseded\n' "$(key_label "$(printf '%s\n' "$row" | cut -f2)")" "$ledger" "$sid" >&2
    else
      printf 'resumed %s → ledger %s (session %s): closed-unlanded row superseded\n' "$(key_label "$(printf '%s\n' "$row" | cut -f2)")" "$ledger" "$sid"
    fi
    [ -z "$why" ] || break                       # one reopen, one row
  done <<EOF
$repos
EOF
  # A reopen of a session with no row anywhere yet (issue #1783): its own line,
  # built from what the caller knows, in the first ledger this fleet writes.
  if [ "$n" = 0 ] && [ -n "$why" ] && [ -n "$first" ]; then
    case "$rkey" in *:*) rkey=${rkey#*:} ;; esac
    case "$rkey" in issue-[0-9]*) rkey=${rkey#issue-} ;; esac
    mkdir -p "$(dirname "$first")" 2>/dev/null
    printf '%s\t%s\t%s\t-\t-\t%s\t-\t%s\treason=%s\tresumed\t-\n' "$now" "${rkey:--}" \
      "$(printf '%s' "${rtitle:--}" | tr '\t\n' '  ')" "${rwt:--}" "$sid" "$why" >> "$first" && n=1
  fi
  [ "$n" -gt 0 ] || [ "$quiet" = 1 ] || printf 'resumed: no closed-unlanded row for session %s — nothing to supersede\n' "$sid"
  return 0
}

# drafts — the writing area's two numbers (issue #1955): see the header.
cmd_drafts() {
  local days=7 json=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --days) days="${2:-}"; shift 2;;
      --json) json=1; shift;;
      *) echo "fleet-history drafts: unknown argument $1" >&2; return 2;;
    esac
  done
  case "$days" in ''|*[!0-9]*) echo "fleet-history drafts: --days is a number" >&2; return 2;; esac
  DR_CONF="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}" \
  DR_LOG="${FLEET_COMPOSE_LOG:-${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/logs/compose.ndjson}" \
  python3 - "$days" "$json" <<'PY'
import calendar, glob, json, os, re, statistics, sys, time
days, as_json = int(sys.argv[1]), sys.argv[2] == "1"

def day(ts):
    return time.strftime("%Y-%m-%d", time.localtime(ts))

def rows(path):
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                try:
                    r = json.loads(line)
                except ValueError:
                    continue
                if isinstance(r, dict):
                    yield r
    except OSError:
        return

def epoch(iso):
    try:
        return calendar.timegm(time.strptime(iso, "%Y-%m-%dT%H:%M:%SZ"))
    except (TypeError, ValueError):
        return None

# the writing area's log: its sends, and the sessions it opened
sent, started, mine = {}, {}, set()
for r in rows(os.environ["DR_LOG"]):
    ev, cid = r.get("ev"), r.get("id") or ""
    if ev == "sent":
        sent[cid] = int(r.get("at") or r.get("ts") or 0)
    elif ev == "started":
        if r.get("secs") is not None:
            started.setdefault(cid, int(r["secs"]))
        if r.get("fid"):
            mine.add(r["fid"].lower())
    elif ev == "placed" and "/" in (r.get("session") or ""):
        mine.add(r["session"].rsplit("/", 1)[-1].lower())

# the drafts: one per scratch book generation that holds a child's report
books = {}
for path in glob.glob(os.path.join(os.environ["DR_CONF"], "fleets", "*", "children", "*scratch-*.ndjson*")):
    name = os.path.basename(path)
    m = re.fullmatch(r"(.*scratch-[0-9]+)\.ndjson(?:\.(.+))?", name)
    if not m:
        continue
    for r in rows(path):
        if r.get("relayed_from"):
            continue                        # someone else's child, filed here
        gen = r.get("gen") or m.group(2) or "0"
        b = books.setdefault((path.split(os.sep)[-3], m.group(1), gen), {"first": None, "hand": True})
        ts = epoch(r.get("ts"))
        if ts is not None and (b["first"] is None or ts < b["first"]):
            b["first"] = ts
        if r.get("pfid") and r["pfid"] in mine:
            b["hand"] = False
drafts = {}
for (_, _, gen), b in books.items():
    if not b["hand"]:
        continue
    try:
        opened = float(gen.split(".")[0])
    except ValueError:
        opened = 0
    when = opened if opened > 1e9 else b["first"]
    if when:
        drafts[day(when)] = drafts.get(day(when), 0) + 1

now = time.time()
out = []
for n in range(days):
    d = day(now - n * 86400)
    ids = [c for c, at in sent.items() if at and day(at) == d]
    secs = [started[c] for c in ids if c in started]
    out.append({"day": d, "drafts": drafts.get(d, 0), "sends": len(ids), "started": len(secs),
                "start_median": int(statistics.median(secs)) if secs else None})
if as_json:
    print(json.dumps(out, ensure_ascii=False))
else:
    for r in out:
        print("%s\tdrafts=%d\tsends=%d\tstarted=%d\tstart_median=%s" % (
            r["day"], r["drafts"], r["sends"], r["started"],
            "-" if r["start_median"] is None else "%ds" % r["start_median"]))
PY
}

cmd="${1:-}"; shift 2>/dev/null || true
case "$cmd" in
  record)        cmd_record "$@";;
  record-closed) cmd_record_closed "$@";;
  resumed)       cmd_resumed "$@";;
  list)   cmd_list "$@";;
  rows)   cmd_rows "$@";;
  resume) cmd_resume "$@";;
  path)   cmd_path "$@";;
  meta)   cmd_meta "$@";;
  ended)  cmd_ended "$@";;
  row)    cmd_row "$@";;
  fold)   cmd_fold "$@";;
  drafts) cmd_drafts "$@";;
  # By ID (EPIC T497 C4, design §4.4): one row per ID (code · 状态 · result · closed
  # at · title), `show` its native segments, `continue` from one (a new window, a new
  # ID whose prev it is) or `reopen` it (the same ID, its newest segment).
  ids)      exec bash "$BIN/fleet-id.sh" history "$@";;
  show)     exec bash "$BIN/fleet-id.sh" get "$@";;
  continue) exec bash "$BIN/fleet-id.sh" continue "$@";;
  reopen)   exec bash "$BIN/fleet-id.sh" reopen "$@";;
  ''|-h|--help|help) usage;;
  *) echo "fleet-history: unknown subcommand '$cmd' (record|record-closed|resumed|list|rows|resume|path|meta|row|fold|drafts|ids|show|continue|reopen)" >&2; exit 2;;
esac
