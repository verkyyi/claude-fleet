#!/bin/bash
# worktree-autoclean.sh — headless pruning of merged, unattached git worktrees.
# Runs from launchd (com.claude-fleet.worktree-autoclean). Safe by construction:
# a worktree is removed ONLY when ALL of these hold:
#   * it is not the main worktree
#   * its branch is not protected (FLEET_PROTECTED_RE)
#   * no live worker is bound to it: no live pane binds @issue=<N> for an
#     issue-<N> worktree, AND no live pane's cwd is inside it (issue #353 — the
#     @issue identity check is cwd-independent, so a busy worker whose cwd has
#     wandered into a subdir is not false-reaped)
#   * no live fleet tmux SERVER is cwd'd inside it (issue #509 — a server chdir's
#     itself into panes it spawns, and reaping the dir it sits in strands it on a
#     deleted inode, breaking every future spawn on that server)
#   * no account ROTATION is in flight in it, and nothing is running in it under a
#     live tmux pane (issue #550 — every gate above reads tmux metadata, all of
#     which is momentarily false while fleet-migrate.sh closes a walled window and
#     opens its replacement; the janitor caught one such gap and swept a live
#     worker's 15 processes)
#   * it is clean (no uncommitted changes; untracked counts as dirty) — re-checked
#     one last time by fleet_worktree_drop, which refuses a dirty worktree the same
#     way plain `git worktree remove` (no -f) does
#   * it is merged: a MERGED PR exists for the branch on GitHub, OR the branch
#     tip is a strict ancestor of origin/<base> (equal tips need a merged PR), OR
#     git finds its whole change on the base (squash / rebase merge, issue #3601)
#   * for a worktree opened for a hub task record (its git dir's `fleet-task`
#     mark, issue #4897), controlled records always KEEP; their old Outcome is
#     not disposal permission. Legacy closed records retain the prior rule,
#     including conversation scratches. Open or unknown (no hub answer) KEEPs.
#   * for an `issue-<N>` worktree, the bound issue #N is no longer OPEN (issue
#     #1156; a repo with no GitHub — FLEET_FORGE=none — has no issue to ask). A merged branch is not a finished task: a worker can ship a side-fix
#     PR from its own branch while #N stays open. Unknown state (gh failed) KEEPs.
# A Claude Code native worktree (CLAUDE_BASE, a subagent's `.claude/worktrees/agent-*`)
# takes its own gate, native_process (task T1253): idle past FLEET_NATIVE_WORKTREE_IDLE,
# clean, nothing running in it — its branch is kept unless its change is on the base.
# The janitor never closes an issue (issue #1156 removed the old "auto-close #N
# on prune" net): GitHub closes a properly linked issue on merge, and the only
# issues that net ever closed were ones the PR did NOT claim to close.
# A KEPT worktree still gets its detached processes swept (issue #469): the
# liveness gate above has already established that no window is bound to it, so a
# dev/mock server still anchored to the worktree — or to that session's scratchpad
# dir outside it — is by definition an orphan and would otherwise run forever (11
# were found alive 2 days after their window closed, two of them pegging a core).
# Only the KEEP-because-dirty/unmerged paths sweep; a worktree kept as PROTECTED
# never reaches the liveness gate and is never touched. Set FLEET_REAP_KEPT_PROCS=0
# to leave an intentionally long-lived preview server alone.
# Fail-safe: if tmux is not running we cannot tell what's attached, so we SKIP.
# Pass --dry-run to print decisions without removing anything.
#
# Multi-fleet: cleans EVERY fleet — the global fleet.conf default fleet plus each
# per-fleet conf in $FLEET_CONF_DIR (~/.config/claude-fleet/*.conf). The "live
# tmux pane" set is shared across all fleets, so a worktree open in any session
# is protected everywhere.
set -uo pipefail
DRY=0; [ "${1:-}" = "--dry-run" ] && DRY=1

# its own directory with no process when $0 is already what `cd … && pwd` prints
# — absolute, no `//`, `/./`, `/../`: how the node daemon and launchd spell it
BIN=${0%/*}; case "$BIN/" in */./*|*/../*|*//*) BIN= ;; /*) [ -d "$BIN" ] || BIN= ;; *) BIN= ;; esac
[ -n "$BIN" ] || BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/fleet-job-lib.sh" || exit 1
fleet_job_guard worktree-autoclean "$@"
[ -f "$BIN/../fleet.conf" ] && . "$BIN/../fleet.conf"
# --- scheduling heartbeat (issue #639) ---------------------------------------
# Stamped at the TOP, before any early exit, so "launchd never spawned me" stays
# distinguishable from "I ran and had nothing to do" — a conf-gated tick that
# exits immediately still proves it was scheduled. bin/fleet-daemon-watch.sh
# alarms on, and kicks, a unit whose stamp ages past FLEET_DAEMON_STALE_MULT ×
# this unit's StartInterval; without it, a pended unit is silent (issue #639:
# launchd stopped scheduling EVERY interval unit in this user domain and the only
# daemon anyone noticed was the one collector heartbeat #638 had instrumented).
# The source is GUARDED and the stamp is a side errand: liveness instrumentation
# must never be able to kill the daemon it instruments. A half-synced install
# missing the lib then costs this unit its alarm (it reads `never`, which is
# silent by design) instead of costing the fleet the daemon.
# shellcheck source=/dev/null
[ -f "$BIN/fleet-daemon-lib.sh" ] && { . "$BIN/fleet-daemon-lib.sh"
  fleet_daemon_stamp_tick worktree-autoclean "$BIN/.."; }

. "$BIN/fleet-lib.sh"
LOGDIR="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/logs"; mkdir -p "$LOGDIR"
LOG="$LOGDIR/worktree-autoclean.log"

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG"; }
say() { if [ "$DRY" = 1 ]; then echo "$*"; else log "$*"; fi; }

# --- scratch (@raw) worktrees, issue #290 -------------------------------------
# A `scratch-<N>` worktree (dash-raw-session.sh) has no issue/PR, so the ancestor/
# merged-PR gate below reaps a PRISTINE (never-used) or landed one for free. What it
# must NOT do is silently delete WORK: a scratch worktree that is dirty or has
# unmerged local commits is KEPT and surfaced ONCE (a deduped, best-effort notify to
# whatever fleet client is attached), so the operator knows to dispose of it with
# `dash ⌃x` — and a CLEAN scratch where a real session ran (a Q&A / research
# conversation writes no files, but the conversation IS the work) is kept + surfaced
# the same way rather than silently pruned; see the ancestor arm in process().
# The surface marker lives outside the worktree (a marker inside would
# itself read as untracked → forever "dirty").
SURF_DIR="$LOGDIR/.scratch-surfaced"
scratch_key() { printf '%s' "$1" | LC_ALL=C tr -c 'A-Za-z0-9._-' '_'; }
scratch_surface() {   # $1=worktree-dir  $2=branch  $3=reason-label
  say "KEEP  $2  ($3 — scratch experiment, window gone; ⌃x to dispose)"; kept=$((kept+1))
  [ "$DRY" = 1 ] && return
  local mk; mk="$SURF_DIR/$(scratch_key "$1")"
  [ -e "$mk" ] && return                    # already surfaced once — stay quiet
  mkdir -p "$SURF_DIR" 2>/dev/null || true; : > "$mk" 2>/dev/null || true
  # recorded, not flashed (issue #1617) — the alerts popup keeps it for 30 days
  bash "$BIN/fleet-alerts.sh" event scratch-kept "fleet: scratch $2 kept ($3) — ⌃x to dispose" >/dev/null 2>&1 || true
}

# --- the scratch IDLE age gate, issue #884 --------------------------------------
# #290 keeps a clean scratch where a real session ran FOREVER — the conversation is
# the work, so no git-state rule may reap it. That was right for one scratch and
# wrong for ninety: 53 of 92 worktrees on the operator's machine had not moved in 3
# days, and every one of them costs disk, Spotlight/fseventsd and a collector scan.
# FLEET_SCRATCH_MAX_IDLE (seconds; per fleet; 0 = off = the #290 behaviour exactly)
# adds a clock: once the last session activity is older than that, a CLEAN scratch
# (strict ancestor with a human transcript, or tip == base) is dropped into
# .fleet-trash like any other reap — recoverable, and its /fleet-history row is
# recorded first. A DIRTY / UNMERGED one is never deleted; past the age it leaves
# the surface-once path and joins ONE daily digest instead (all of them in one
# message, not one per worktree), so kept work is re-announced rather than silent.
# Liveness is already settled before any of this runs: every gate in process()
# above the reap gate (live pane / @issue / server cwd / rotation lease / live
# pane procs / fleet_reap_ok's own live probe) has let the worktree through.
SCRATCH_MAX_IDLE=0; NOW="$(date +%s)"
DIGEST=""; DIGEST_N=0
DIGEST_STAMP="$LOGDIR/.scratch-idle-digest"
DIGEST_EVERY=86400
# Seconds since the last session activity in a worktree: the newest HUMAN transcript
# mtime (the fleet's own classifier runs don't count), or the directory's own mtime
# when that is newer / there is no transcript at all. Newer-of-both errs toward KEEP.
scratch_idle_secs() {   # $1=worktree-dir → seconds on stdout; rc 1 = unknown (KEEP)
  local t d
  t="$(fleet_newest_human_mtime "$(fleet_transcript_dir "$1")")"
  d="$(stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo '')"
  case "$t" in ''|*[!0-9]*) t=0 ;; esac
  case "$d" in ''|*[!0-9]*) d=0 ;; esac
  [ "$d" -gt "$t" ] && t="$d"
  [ "$t" -gt 0 ] || return 1
  printf '%s' $((NOW - t))
}
# --- the scratch ARCHIVE age gate --------------------------------------------------
# #884 drops a CLEAN idle scratch and only re-announces a DIRTY / UNMERGED one, so
# those stay forever: on one machine 26 abandoned scratches (4.3 GB) sat KEEP
# «dirty — window gone» hour after hour while the disk filled. Past
# FLEET_SCRATCH_ARCHIVE_AFTER (seconds since the last session activity, the same
# clock as #884; per fleet; default 14 days; 0 = off) a scratch whose window is
# gone has what it holds SAVED, then goes: its uncommitted changes and untracked
# files as a binary patch, its commits no remote has as a bundle, its ignored
# non-build files as a tar (fleet_worktree_space.py archive, every part verified),
# into $FLEET_CONF_DIR/scratch-archive/<repo>/<key>-<time>/, its /fleet-history row
# recorded, the worktree dropped into the trash and its BRANCH KEPT. An archive
# that cannot be made (ignored data over the cap, git failing) keeps the worktree.
# A scratch opened for a hub task record still open (or unknown) is never touched.
SCRATCH_ARCHIVE_AFTER=1209600
ARCHIVE_ROOT="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/scratch-archive"
scratch_archive() {   # $1=worktree-dir $2=branch $3=reason $4=idle → rc 0 = decided here (archived or kept)
  local t dest out drop rp
  if t="$(fleet_worktree_task "$1" 2>/dev/null)" && [ -n "$t" ]; then
    fleet_task_closed "$t" --worktree >/dev/null 2>&1 || return 1
  fi
  dest="$ARCHIVE_ROOT/$(fleet_slug "${REPO:-${REPO_ROOT##*/}}")/$(scratch_key "${1##*/}")-$(date +%Y%m%dT%H%M%S)"
  if [ "$DRY" = 1 ]; then
    echo "ARCHIVE $2  ($3, idle $4)  -> $dest  [branch kept]"; removed=$((removed+1)); return 0
  fi
  if ! out="$(python3 "$BIN/fleet_worktree_space.py" archive "$1" "$dest" 2>&1)"; then
    reap_detached "$1" "$2"
    say "KEEP  $2  ($3 — idle $4, not archived: $(printf '%s' "$out" | tail -n 1))"; kept=$((kept+1)); return 0
  fi
  fleet_reap_record dirty "$REPO" "$REPO_ROOT" "" "$1" "" "" "" "$2"
  rp="$(fleet_reap_worktree_procs "$1")"
  case "$rp" in no\ orphan\ procs) ;; *) log "REAP  $2 — $rp" ;; esac
  if drop="$(fleet_worktree_drop "$REPO_ROOT" "$1" --force)"; then
    log "ARCHIVED $2 ($3, idle $4) — $dest · ${1##*/} $drop · branch kept"
    removed=$((removed+1))
    rm -f "$SURF_DIR/$(scratch_key "$1")" 2>/dev/null || true
  else
    log "FAIL  could not drop archived $1 (branch $2) — $drop · archive $dest"; kept=$((kept+1))
  fi
  return 0
}

scratch_digest_add() {   # $1=branch  $2=reason  $3=idle-days
  say "KEEP  $1  ($2 — scratch idle $3, in the daily digest; ⌃x to dispose)"; kept=$((kept+1))
  DIGEST="$DIGEST $1($2,$3)"; DIGEST_N=$((DIGEST_N+1))
}
scratch_digest_flush() {   # once per run, after every fleet: at most one notify / 24h
  [ "$DIGEST_N" -gt 0 ] || return 0
  local msg="fleet: $DIGEST_N idle scratch worktree(s) still hold unsaved work —$DIGEST — ⌃x to dispose"
  if [ "$DRY" = 1 ]; then echo "DIGEST $msg"; return 0; fi
  if [ -e "$DIGEST_STAMP" ]; then
    local m; m="$(stat -c %Y "$DIGEST_STAMP" 2>/dev/null || stat -f %m "$DIGEST_STAMP" 2>/dev/null || echo 0)"
    case "$m" in ''|*[!0-9]*) m=0 ;; esac
    [ $((NOW - m)) -lt "$DIGEST_EVERY" ] && return 0
  fi
  : > "$DIGEST_STAMP" 2>/dev/null || true
  log "DIGEST $msg"
  bash "$BIN/fleet-alerts.sh" event scratch-idle "$msg" >/dev/null 2>&1 || true   # issue #1617
}

command -v git >/dev/null 2>&1 || { say "git not found; abort"; exit 0; }

# Fail-safe: require a live fleet so the "attached" check is meaningful. Each fleet
# is its own tmux server now (issue #159), so gather the live pane paths across
# EVERY fleet socket; no live fleet → skip (we can't tell what's attached).
SOCKETS="$(fleet_sockets)"
if [ -z "$SOCKETS" ]; then
  say "no live fleet — skipping (cannot determine attached sessions)"; exit 0
fi
LIVE="$(for _s in $SOCKETS; do tmux -L "$_s" list-panes -a -F '#{pane_current_path}' 2>/dev/null; done)"
# Also gather @issue across every live pane (issue #353). A worker window binds
# @issue=<N> at spawn (a window user-option, inherited per-pane), so this is a
# proxy for worker IDENTITY that is robust to the pane's cwd — unlike the exact
# pane_current_path match above, which false-negatives a busy worker whenever its
# foreground cwd has wandered into a subdir/scratch dir or has not settled right
# after spawn, and can then false-reap the live worker's worktree.
# Each line carries the window's @repo too (issue #791): a live #12 in repo B does
# not keep repo A's merged issue-12 worktree. A window with no @repo still keeps
# every same-numbered worktree — the unknown case only ever errs toward KEEP.
LIVE_ISSUES="$(for _s in $SOCKETS; do tmux -L "$_s" list-panes -a -F '#{@issue} #{@repo}' 2>/dev/null; done)"

# Also gather each live fleet SERVER's OWN process cwd (issue #509). A tmux server
# chdir's itself into the panes it spawns, so its cwd drifts into a worktree over
# time; reaping THAT worktree strands the server on a deleted inode and every
# window it spawns afterwards is born in a dead cwd — Claude Code aborts at launch
# with "The current working directory was deleted". The drift is cross-fleet (it
# follows pane creation, not the repo), so this reads EVERY fleet server's cwd, and
# a worktree any of them sits in is treated as live below. See fleet_server_cwds.
LIVE_SERVER_CWDS="$(fleet_server_cwds)"

# --- orphan procs of a KEPT worktree, issue #469 -------------------------------
# #151 reaps a worktree's detached processes when it is PRUNED. A dirty/unmerged
# worktree is KEPT forever (correctly — #290 must never silently delete an
# experiment), so before #469 its processes were never swept at all. Call this ONLY
# from past the liveness gate, where "no window is bound to $dir" already holds.
# The age gate matters here in a way it does not at prune time: this runs hourly
# against a live machine, and the reaper's argv matcher would otherwise catch a
# live session's transient command that merely mentions the path.
REAP_MINAGE="${FLEET_REAP_KEPT_MINAGE:-600}"
reap_detached() {   # $1=worktree-dir  $2=branch
  [ "${FLEET_REAP_KEPT_PROCS:-1}" = 1 ] || return 0
  local rp
  if [ "$DRY" = 1 ]; then
    rp="$(fleet_reap_worktree_procs "$1" dry 2 "$REAP_MINAGE")"
    case "$rp" in would\ reap:*) echo "      $rp  (window gone — kept worktree)" ;; esac
    return 0
  fi
  rp="$(fleet_reap_worktree_procs "$1" kill 2 "$REAP_MINAGE")"
  case "$rp" in no\ orphan\ procs) ;; *) log "REAP  $2 — $rp (kept worktree, window gone)" ;; esac
}

removed=0; kept=0
dir=""; head=""; branch=""
REPO_ROOT=""; REPO=""; BASE=""; PROTECTED_RE=""; MASTER=""; MERGED_PRS=""; FORGE=github

process() {
  [ -n "$dir" ] && [ "$dir" != "$REPO_ROOT" ] && [ -n "$branch" ] || return
  # Same exclusion as migration/transfer, including orphan sweeping on KEEP.
  # Acquire before the fresh liveness/git gates, not after a stale scan verdict.
  local transition_wt
  transition_wt=$(cd "$dir" 2>/dev/null && pwd -P) || transition_wt="$dir"
  if [ "$DRY" = 1 ]; then
    if [ -e "$(fleet_rotate_lease_file "$transition_wt").transfer-lock" ]; then
      say "KEEP  $branch  (transition retained)"; kept=$((kept+1)); return
    fi
    process_locked; return
  fi
  if ! fleet_transition_lock_take "$transition_wt"; then
    say "KEEP  $branch  (transition retained)"; kept=$((kept+1)); return
  fi
  process_locked
  fleet_transition_lock_drop "$transition_wt"
}

# --- Claude Code native worktrees (task T1253) -----------------------------------
# A subagent run with worktree isolation leaves `.claude/worktrees/agent-*` behind
# whenever it committed anything: Claude Code removes only an unchanged one, and the
# fleet never touched a CLAUDE_BASE worktree. One machine held 17 of them, 18 GB,
# each clean and unused for days. Past FLEET_NATIVE_WORKTREE_IDLE (0 = never) a
# native worktree goes when it is clean, no window, tmux server or process is in
# it and no rotation holds it. Its branch stays unless git already finds its change
# on the base, so a commit nobody merged is still there (`git log <branch>`).
# Any process anchored here KEEPs it — native work is never swept for orphans.
NATIVE_IDLE="${FLEET_NATIVE_WORKTREE_IDLE:-86400}"
case "$NATIVE_IDLE" in ''|*[!0-9]*) NATIVE_IDLE=86400 ;; esac
native_idle_secs() {   # $1=worktree-dir → seconds since its last commit / checkout / top-level write
  # Not the index: any `git status` (this janitor's own, hourly) rewrites it.
  local gd t=0 m f
  gd=$(git -C "$1" rev-parse --absolute-git-dir 2>/dev/null) || return 1
  for f in "$1" "$gd/HEAD" "$gd/logs/HEAD"; do
    [ -e "$f" ] || continue
    m="$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null || echo 0)"
    case "$m" in ''|*[!0-9]*) m=0 ;; esac
    [ "$m" -gt "$t" ] && t="$m"
  done
  [ "$t" -gt 0 ] || return 1
  printf '%s' $(( $(date +%s) - t ))
}
native_process() {
  if [ "$NATIVE_IDLE" -le 0 ]; then
    say "KEEP  $branch  (error:native-owned)"; kept=$((kept+1)); return
  fi
  if printf '%s\n' "$LIVE" | grep -qxF "$dir" || printf '%s\n' "$LIVE" | grep -qF "$dir/" \
     || printf '%s\n' "$LIVE_SERVER_CWDS" | grep -qxF "$dir" || printf '%s\n' "$LIVE_SERVER_CWDS" | grep -qF "$dir/"; then
    say "KEEP  $branch  (native: live tmux session)"; kept=$((kept+1)); return
  fi
  if fleet_rotate_lease_held "$dir" >/dev/null; then
    say "KEEP  $branch  (native: rotation in flight)"; kept=$((kept+1)); return
  fi
  local pids st age merged del=0 drop
  pids="$(_fleet_worktree_anchored_pids "$dir" | tr '\n' ' ')"
  if [ -n "${pids// /}" ]; then
    say "KEEP  $branch  (native: in use — pids ${pids% })"; kept=$((kept+1)); return
  fi
  st=$(git -C "$dir" --no-optional-locks status --porcelain 2>/dev/null) || { say "KEEP  $branch  (native: unreadable)"; kept=$((kept+1)); return; }
  if [ -n "$st" ]; then
    say "KEEP  $branch  (native: dirty — uncommitted changes)"; kept=$((kept+1)); return
  fi
  if ! age="$(native_idle_secs "$dir")" || [ "$age" -lt "$NATIVE_IDLE" ]; then
    say "KEEP  $branch  (native: idle ${age:-?}s < ${NATIVE_IDLE}s)"; kept=$((kept+1)); return
  fi
  merged="$(fleet_reap_ok "$dir" "$REPO_ROOT" "$branch" "$head" "$MASTER" "$MERGED_PRS")"
  case "$merged" in ancestor|merged-pr|landed) del=1 ;; esac
  # tip == base reads "unmerged" for a just-made branch (#565); an idle native one
  # sitting there holds nothing the base lacks.
  [ "$del" = 0 ] && [ -n "$head" ] && [ "$head" = "$MASTER" ] && { del=1; merged="at-$BASE"; }
  if [ "$DRY" = 1 ]; then
    echo "PRUNE $branch  (native idle $((age / 3600))h, $merged)  -> ${dir##*/}$([ "$del" = 1 ] || echo '  [branch kept]')"
    removed=$((removed+1)); return
  fi
  if drop="$(fleet_worktree_drop "$REPO_ROOT" "$dir" --native)"; then
    # The drop renamed it into `.claude/worktrees/.fleet-trash`, which no sweep
    # reads: one more rename (same volume) hands it to the base checkout's trash.
    local t="${drop#trashed:}" mt
    if [ "$t" != "$drop" ] && mt="$(fleet_trash_dir "$REPO_ROOT")" && [ "${t%/*}" != "$mt" ] \
       && mkdir -p "$mt" 2>/dev/null && mv "$t" "$mt/" 2>/dev/null; then
      drop="trashed:$mt/${t##*/}"
      rm -f "${t%/*}/.gitignore" 2>/dev/null; rmdir "${t%/*}" 2>/dev/null
    fi
    [ "$del" = 1 ] && git -C "$REPO_ROOT" branch -D "$branch" >/dev/null 2>&1
    log "PRUNED $branch (native idle $((age / 3600))h, $merged) — ${dir##*/} $drop$([ "$del" = 1 ] && echo ' + deleted branch' || echo ' · branch kept')"
    removed=$((removed+1))
  else
    log "FAIL  could not drop native $dir (branch $branch) — $drop"
  fi
}

process_locked() {
  [ -z "$dir" ] && return
  # skip main worktree and detached / no-branch worktrees
  if [ "$dir" = "$REPO_ROOT" ] || [ -z "$branch" ]; then return; fi
  local retirement
  retirement=$(fleet_worktree_retire_metadata "$dir") || {
    [ "$retirement" = error:native-owned ] && { native_process; return; }
    say "KEEP  $branch  ($retirement)"; kept=$((kept+1)); return
  }
  if printf '%s\n' "$branch" | grep -Eq "$PROTECTED_RE"; then
    say "KEEP  $branch  (protected)"; kept=$((kept+1)); return
  fi
  # Liveness (issue #353): key off worker IDENTITY first, cwd only as a fallback.
  if python3 "$BIN/fleet_park_cold.py" protect-worktree --worktree "$dir"; then
    say "KEEP  $branch  (cold parked session owns worktree)"; kept=$((kept+1)); return
  fi
  # A worker window binds @issue=<N> and lives in the issue-<N> worktree, so an
  # exact @issue match KEEPs it whether or not its pane cwd happens to sit at the
  # worktree root — this is what stops a busy worker (cwd in a subdir, a scratch
  # dir, or unsettled just after spawn) from being false-reaped. The cwd check
  # remains for non-issue worktrees (e.g. scratch-*), now a PREFIX match so a pane
  # cd'd into a subdir of the worktree still counts as attached.
  local _inum=""
  case "$branch" in issue-[0-9]*) _inum="${branch#issue-}"; _inum="${_inum%%[!0-9]*}" ;; esac
  if [ -n "$_inum" ] && printf '%s\n' "$LIVE_ISSUES" | awk -v i="$_inum" -v r="$REPO" '
       $1 == i && ($2 == "" || r == "" || $2 == r) { hit=1 } END { exit !hit }'; then
    say "KEEP  $branch  (live worker window @issue=$_inum)"; kept=$((kept+1)); return
  fi
  if printf '%s\n' "$LIVE" | grep -qxF "$dir" || printf '%s\n' "$LIVE" | grep -qF "$dir/"; then
    say "KEEP  $branch  (live tmux session)"; kept=$((kept+1)); return
  fi
  # A tmux SERVER whose own cwd is inside this worktree keeps it (issue #509):
  # reaping it would strand the server on a deleted inode, and every window it
  # spawns after that is born in a dead cwd (Claude Code aborts at launch). Same
  # exact-or-prefix match as the live-pane gate above — a server cwd'd in a subdir
  # still counts. This is a fleet-wide signal (fleet_server_cwds walks every live
  # server), so a claude-fleet server drifted into a acme worktree protects it.
  if printf '%s\n' "$LIVE_SERVER_CWDS" | grep -qxF "$dir" || printf '%s\n' "$LIVE_SERVER_CWDS" | grep -qF "$dir/"; then
    say "KEEP  $branch  (a tmux server is cwd'd here)"; kept=$((kept+1)); return
  fi
  # --- the rotation gap (issue #550) -------------------------------------------
  # Every gate above reads tmux METADATA, and all of it is momentarily false during
  # an account rotation: fleet-migrate.sh closes the walled window and opens a new
  # one seconds later, so for that gap no pane binds @issue=<N>, no pane_current_path
  # sits in the worktree, and the worktree reads as a finished worker. On 2026-09-11
  # the janitor ran inside one such gap and swept all 15 processes of a live worker
  # (claude and the pane's shell included, so the window died with them). Two gates
  # close it, in the order that costs least:
  #
  #   1. the mover's LEASE — it STATES the gap is deliberate, which covers even the
  #      instant when nothing at all is running in the worktree (old claude exited,
  #      new one not yet booted). TTL-bounded, so a dead mover cannot park a
  #      worktree forever.
  #   2. live PANE PROCESSES — the process table, not tmux's metadata: anything
  #      anchored here whose ancestry reaches a live tmux server is running in a
  #      pane, whatever that window's options say about itself right now.
  local _lease _lp
  if _lease="$(fleet_rotate_lease_held "$dir")"; then
    say "KEEP  $branch  (account rotation in flight — lease $_lease)"; kept=$((kept+1)); return
  fi
  _lp="$(fleet_worktree_live_procs "$dir")"
  if [ -n "$_lp" ]; then
    say "KEEP  $branch  (live pane procs here: $_lp)"; kept=$((kept+1)); return
  fi
  # clean + merged? — the shared gate (identical logic in dash-reap.sh).
  local merged is_scratch=0
  case "$branch" in scratch-*) is_scratch=1 ;; esac   # issue #290
  merged="$(fleet_reap_ok "$dir" "$REPO_ROOT" "$branch" "$head" "$MASTER" "$MERGED_PRS")"
  # A worktree opened for a hub task record (issue #4897): its mark names T<n>,
  # controlled bindings KEEP regardless of historical Outcome; legacy records
  # retain the old closed-result rule — never the issue. Asked
  # only once the shared gate let a candidate by (no hub read for a live / dirty one).
  local wtask="" tclosed=0 tv=""
  case "$merged" in live|dirty) ;; *)
    if wtask="$(fleet_worktree_task "$dir" 2>/dev/null)"; then
      tv="$(fleet_task_closed "$wtask" --worktree)" && tclosed=1
    else wtask=""; fi ;;
  esac
  # Past FLEET_SCRATCH_MAX_IDLE? (#884) — only ever computed for a scratch, only when
  # the knob is on, so the default path does not even stat.
  local idle_d="" _age idle_prune=0
  if [ "$is_scratch" = 1 ] && [ "$SCRATCH_MAX_IDLE" -gt 0 ] && [ "$merged" != live ] \
     && _age="$(scratch_idle_secs "$dir")" && [ "$_age" -ge "$SCRATCH_MAX_IDLE" ]; then
    idle_d="$((_age / 86400))d"
  fi
  local arch_d=""
  if [ "$is_scratch" = 1 ] && [ "$SCRATCH_ARCHIVE_AFTER" -gt 0 ] && [ "$merged" != live ] \
     && _age="$(scratch_idle_secs "$dir")" && [ "$_age" -ge "$SCRATCH_ARCHIVE_AFTER" ]; then
    arch_d="$((_age / 86400))d"
  fi
  case "$merged" in
    live)
      say "KEEP  $branch  (shared reap gate: live or unknown)"; kept=$((kept+1)); return ;;
    dirty)
      # The worktree stays, its orphaned processes do not (#469).
      reap_detached "$dir" "$branch"
      # scratch: never silently delete an experiment — keep + surface once (#290).
      if [ "$is_scratch" = 1 ]; then
        [ -n "$arch_d" ] && scratch_archive "$dir" "$branch" "dirty" "$arch_d" && return
        [ -n "$idle_d" ] && { scratch_digest_add "$branch" "dirty" "$idle_d"; return; }
        scratch_surface "$dir" "$branch" "dirty"; return
      fi
      say "KEEP  $branch  (dirty — uncommitted changes)"; kept=$((kept+1)); return ;;
    unmerged)
      # tip == base is "unmerged" only because a just-created branch has that shape
      # (#565); an IDLE scratch sitting exactly on base holds no work at all (#884).
      if [ "$is_scratch" = 1 ] && [ -n "$idle_d" ] && [ -n "$head" ] && [ "$head" = "$MASTER" ]; then
        merged="ancestor-of-$BASE"; idle_prune=1
      else
        if [ "$is_scratch" = 1 ] && [ -n "$arch_d" ] && scratch_archive "$dir" "$branch" "unmerged work" "$arch_d"; then
          return
        fi
        reap_detached "$dir" "$branch"
        if [ "$is_scratch" = 1 ]; then
          [ -n "$idle_d" ] && { scratch_digest_add "$branch" "unmerged work" "$idle_d"; return; }
          scratch_surface "$dir" "$branch" "unmerged work"; return
        fi
        say "KEEP  $branch  (not merged)"; kept=$((kept+1)); return
      fi ;;
    ancestor)
      # Even a clean scratch at a strict ancestor is NOT disposable when a
      # REAL session ran in it: "no file writes" describes most Q&A / research
      # scratches, and the conversation IS the work. The git-state gate alone
      # can't tell that apart from a never-used worktree, so consult the
      # transcript dir: a human session there → KEEP + surface (⌃x remains the
      # deliberate disposal path); helper-only or no transcripts (a warm-pool
      # slot, a spawn nobody typed into) → still pruned silently, as ever.
      # A task scratch whose record is closed holds nothing to keep: its
      # conversation is on the record and in /fleet-history (issue #4897).
      if [ "$is_scratch" = 1 ] && [ "$tclosed" = 0 ]; then
        local hsid; hsid="$(fleet_newest_human_session "$(fleet_transcript_dir "$dir")")"
        [ -n "$hsid" ] && [ -n "$idle_d" ] && idle_prune=1   # #884: past the age → reap
        # past the archive age a clean one goes too: nothing in it to save, and
        # its conversation is in its transcript and the /fleet-history row
        [ -n "$hsid" ] && [ -z "$idle_d" ] && [ -n "$arch_d" ] && { idle_prune=1; idle_d="$arch_d"; }
        if [ -n "$hsid" ] && [ "$idle_prune" = 0 ]; then
          # Still RECORD the /fleet-history row (#466's safety net — SessionEnd /
          # ledger-watch usually beat us here, but a crashed window may have
          # missed both; idempotent, so at most one row). Recording while the
          # worktree stands captures the transcript path + HEAD sha as ever.
          [ "$DRY" = 1 ] || fleet_reap_record "ancestor" "$REPO" "$REPO_ROOT" "" "$dir" "" "" "" "$branch"
          reap_detached "$dir" "$branch"
          scratch_surface "$dir" "$branch" "clean, but a session ran here"
          return
        fi
      fi
      merged="ancestor-of-$BASE" ;;   # restore base-qualified label for the log/comment
    merged-pr) merged="merged-PR" ;;
    landed) ;;   # git's word: a squash / rebase merge, or a booked landing (#3601)
  esac
  # Past the gate: this is a clean+no-unmerged-work scratch NOBODY used (silently) OR
  # a clean+merged (issue or escalated scratch) worktree → prune below.
  # issue number bound to this worktree (branch convention: issue-<N>)
  local inum=""
  case "$branch" in issue-[0-9]*) inum="${branch#issue-}"; inum="${inum%%[!0-9]*}" ;; esac
  # The bound-task gate (issue #4897): a worktree with a task record prunes only
  # once that record is closed — open or unknown KEEPs — and its issue (an issue
  # worker's accepted task) is then not asked at all.
  if [ -n "$wtask" ]; then
    if [ "$tclosed" != 1 ]; then
      reap_detached "$dir" "$branch"
      say "KEEP  $branch  (skip:task-open — $merged but $wtask is ${tv:-unknown})"; kept=$((kept+1)); return
    fi
    inum=""
  fi
  # The bound-issue gate (issue #1156): prune an issue worktree only once #N is
  # CLOSED. One `gh issue view`, spent only on a candidate every gate above let by.
  # A repo with no GitHub (FLEET_FORGE=none, issue #3601) has no issue to ask: gh is
  # never called for it, and the landing the gate saw is the evidence.
  if [ -n "$inum" ] && [ "$FORGE" != none ]; then
    local ist=""
    if [ -n "$REPO" ]; then
      ist="$(gh -R "$REPO" issue view "$inum" --json state -q .state 2>/dev/null)"
    fi
    if [ "$ist" != CLOSED ]; then
      reap_detached "$dir" "$branch"   # past the liveness gate: no window, so orphans (#469)
      say "KEEP  $branch  (skip:issue-open — $merged but #$inum is ${ist:-unknown})"; kept=$((kept+1)); return
    fi
  fi
  if [ "$DRY" = 1 ]; then
    local ex=""
    local dr; dr="$(fleet_reap_worktree_procs "$dir" dry)"
    case "$dr" in would\ reap:*) ex="$ex  [$dr]" ;; esac
    [ "$idle_prune" = 1 ] && ex="$ex  [scratch idle $idle_d]"
    echo "PRUNE $branch  ($merged)  -> ${dir##*/}$ex"; removed=$((removed+1)); return
  fi
  # Record a /fleet-history row BEFORE we remove the worktree (issue #384). The
  # cleanup daemon is not the only reaper, so autoclean must write the row itself —
  # else with FLEET_CLEANUP=0 (and ledger-watch unloaded) every worker reaped here
  # silently vanishes from /fleet-history. The shared helper (also driven by
  # fleet-cleanup.sh) maps a merged-PR reap → a `landed` row (PR resolved from the
  # branch) and a clean-ancestor reap → a `closed-unlanded` row; it is idempotent,
  # so it never double-records when the cleanup daemon is ALSO on. The window is
  # already gone (this worktree passed the liveness gate), so there is no live
  # --win/--session summary to pass — the recorded title still names the row.
  # Scratch too (issue #466): $inum is empty for a `scratch-<N>` branch, and the
  # helper then keys the row by that slug — so the silent prune of a clean scratch
  # worktree below leaves an indexed, resumable /fleet-history row behind instead of
  # dropping the experiment's transcript on the floor. Order matters as ever: this
  # runs BEFORE the remove, which is where the row's transcript path and rebuild sha
  # come from.
  fleet_reap_record "$merged" "$REPO" "$REPO_ROOT" "$inum" "$dir" "" "" "" "$branch"
  # Reap any detached process still anchored to this worktree BEFORE removing it —
  # otherwise a since-fixed hang can outlive the dir and peg a core against the
  # shared tmux server (issue #151). Nothing should outlive its worktree.
  local rp; rp="$(fleet_reap_worktree_procs "$dir")"
  case "$rp" in no\ orphan\ procs) ;; *) log "REAP  $branch — $rp" ;; esac
  # DROP, don't delete (issue #586): a rename into a sibling .fleet-trash/ plus a
  # `worktree prune` — O(1) however many files the tree holds, so a node_modules
  # worktree can't hold this janitor (nor, via fleet-cleanup.sh, a whole daemon
  # tick) for an hour. No --force: this keeps the same dirty gate plain
  # `git worktree remove` had, and the gates above already proved it clean+merged.
  # The bytes are paid for by the budgeted fleet_trash_sweep at the end of the run.
  local drop
  if drop="$(fleet_worktree_drop "$REPO_ROOT" "$dir")"; then
    git -C "$REPO_ROOT" branch -D "$branch" >/dev/null 2>&1
    log "PRUNED $branch ($merged) — ${dir##*/} $drop + deleted branch"
    [ "$idle_prune" = 1 ] && log "autoclean: scratch idle $idle_d → trash ${drop#*:}"
    removed=$((removed+1))
    rm -f "$SURF_DIR/$(scratch_key "$dir")" 2>/dev/null || true   # drop any scratch surface marker (#290)
  else
    log "FAIL  could not drop $dir (branch $branch) — $drop"
  fi
}

clean_fleet() {   # $1=main-checkout  $2=owner/name  $3=base-branch  $4=protected-re  $5=scratch-max-idle  $6=worktree root  $7=forge  $8=scratch-archive-after
  REPO_ROOT="$1"; REPO="$2"; BASE="${3:-main}"; WT_ROOT="${6:-}"
  case "${7:-}" in none) FORGE=none ;; *) FORGE=github ;; esac
  # The repo's own conf decides too (the refusal the GitHub layer made before #4899):
  # the default-fleet road above passes whatever FLEET_FORGE the caller had.
  [ -n "$REPO" ] && [ "$(fleet_repo_forge "$REPO")" = none ] && FORGE=none
  PROTECTED_RE="${4:-^(master|main|develop|test)$}"
  SCRATCH_MAX_IDLE="${5:-0}"
  case "$SCRATCH_MAX_IDLE" in ''|*[!0-9]*) SCRATCH_MAX_IDLE=0 ;; esac
  SCRATCH_ARCHIVE_AFTER="${8-1209600}"
  case "$SCRATCH_ARCHIVE_AFTER" in ''|*[!0-9]*) SCRATCH_ARCHIVE_AFTER=1209600 ;; esac
  [ -d "$REPO_ROOT/.git" ] || { say "SKIP  $REPO_ROOT (not a git checkout)"; return; }
  git -C "$REPO_ROOT" fetch -q origin "$BASE" 2>/dev/null
  MASTER="$(git -C "$REPO_ROOT" rev-parse --verify -q "origin/$BASE" 2>/dev/null \
    || git -C "$REPO_ROOT" rev-parse --verify -q "$BASE")"
  [ -z "$MASTER" ] && { say "SKIP  $REPO_ROOT (cannot resolve base $BASE)"; return; }
  MERGED_PRS=""
  [ -n "$REPO" ] && [ "$FORGE" != none ] && MERGED_PRS="$(gh -R "$REPO" pr list \
    --state merged --limit 400 --json headRefName,headRefOid -q '.[] | "\(.headRefName)\t\(.headRefOid)"' 2>/dev/null)"
  say "fleet $REPO_ROOT  (repo=${REPO:-·} base=$BASE)"
  # Stale locks first (fleet_worktree_space.py unlock-stale): a lock whose owner is
  # gone — a dead `claude agent … (pid N)`, a closed `T<n>` record, git's ownerless
  # `added with --lock` idle with nothing inside — is let go, so the rules below
  # decide that worktree like any other. A person's lock is never touched.
  if [ -f "$BIN/fleet_worktree_space.py" ] && [ "${FLEET_WORKTREE_UNLOCK_STALE:-1}" != 0 ]; then
    local ul_dry=''; [ "$DRY" = 1 ] && ul_dry=--dry-run
    while IFS= read -r ul; do
      case "$ul" in UNLOCK*|would-unlock*) say "$ul" ;; esac
    done <<UL_EOF
$(python3 "$BIN/fleet_worktree_space.py" unlock-stale ${ul_dry:+"$ul_dry"} "$REPO_ROOT" 2>/dev/null)
UL_EOF
  fi
  dir=""; head=""; branch=""
  while IFS= read -r line; do
    case "$line" in
      "worktree "*) process; dir="${line#worktree }"; head=""; branch="" ;;
      "HEAD "*)     head="${line#HEAD }" ;;
      "branch "*)   branch="${line#branch refs/heads/}" ;;
    esac
  done <<EOF
$(git -C "$REPO_ROOT" worktree list --porcelain)
EOF
  process   # flush last block
  git -C "$REPO_ROOT" worktree prune 2>/dev/null   # drop stale admin entries
  # Pay for the bytes the drops set aside (issue #586), under a wall-clock budget.
  # The cleanup daemon sweeps every tick; this is the backstop for a fleet with
  # FLEET_CLEANUP=0 (or no cleanup daemon loaded at all), on the hourly cadence.
  if [ "$DRY" = 0 ]; then
    local sw; sw="$(FLEET_WORKTREE_ROOT="$WT_ROOT" fleet_trash_sweep "$REPO_ROOT" "${FLEET_TRASH_SWEEP_BUDGET:-20}")"
    case "$sw" in "swept:0 left:0") ;; *) log "TRASH $REPO_ROOT — $sw" ;; esac
  fi
}

# Transition locks whose owner died (fleet_worktree_space.py transition-stale): a
# `rotating/<wt>.transfer-lock` holding only a dead pid, older than 10 minutes, is
# freed — else that worktree reads «transition retained» to this janitor and every
# reaper and mover for good (one machine: 17 of them, 5.6 GB, owners dead up to 16
# days). One kept for recovery (a `request` inside) or with a live owner stays.
if [ -f "$BIN/fleet_worktree_space.py" ] && [ "${FLEET_WORKTREE_UNLOCK_STALE:-1}" != 0 ]; then
  _tl_dry=''; [ "$DRY" = 1 ] && _tl_dry=--dry-run
  while IFS= read -r _tl; do
    case "$_tl" in FREE*|would-free*) say "$_tl" ;; esac
  done <<TL_EOF
$(python3 "$BIN/fleet_worktree_space.py" transition-stale ${_tl_dry:+"$_tl_dry"} "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}" 2>/dev/null)
TL_EOF
fi

# --- enumerate fleets: the global/default fleet, then each per-fleet conf ---
DEFAULT_MAIN="${FLEET_MAIN:-}"
[ -n "$DEFAULT_MAIN" ] && clean_fleet "$DEFAULT_MAIN" "${FLEET_REPO:-}" \
  "${FLEET_BASE_BRANCH:-main}" "${FLEET_PROTECTED_RE:-}" "${FLEET_SCRATCH_MAX_IDLE:-0}" "${FLEET_WORKTREE_ROOT:-}" "${FLEET_FORGE:-}" \
  "${FLEET_SCRATCH_ARCHIVE_AFTER:-1209600}"
# Every repo every fleet hosts (issues #791, #1941), each with its own MAIN/base
# read through its overlay; a checkout is cleaned once, however many fleets or
# the global default name it.
_seen_mains=" $DEFAULT_MAIN "
while IFS=$'\t' read -r _s cf; do
  [ -f "$cf" ] || continue
  while IFS= read -r _r; do
    [ -n "$_r" ] || continue
    # 0x1f, not a tab: a tab is IFS WHITESPACE, so an empty field would collapse and
    # slide every later one (the worktree root, usually empty, is last) into its slot.
    IFS=$'\037' read -r rm rr rb rp rx rw rf ra < <( fleet_load_repo_conf "$_s" "$_r" >/dev/null 2>&1
      printf '%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s' "${FLEET_MAIN:-}" "${FLEET_REPO:-}" \
        "${FLEET_BASE_BRANCH:-main}" "${FLEET_PROTECTED_RE:-^(master|main|develop|test)\$}" \
        "${FLEET_SCRATCH_MAX_IDLE:-0}" "${FLEET_WORKTREE_ROOT:-}" "${FLEET_FORGE:-}" \
        "${FLEET_SCRATCH_ARCHIVE_AFTER:-1209600}" )
    [ -n "$rm" ] || continue
    case "$_seen_mains" in *" $rm "*) continue ;; esac
    _seen_mains="$_seen_mains$rm "
    clean_fleet "$rm" "$rr" "$rb" "$rp" "$rx" "$rw" "$rf" "$ra"
  done <<EOF
$(fleet_repos "$_s")
EOF
done < <(fleet_each_conf)
scratch_digest_flush   # #884 — one message for every idle scratch holding work

say "done: pruned=$removed kept=$kept"
# keep the log from growing unbounded
if [ "$DRY" = 0 ] && [ -f "$LOG" ]; then tail -n 500 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"; fi
exit 0
