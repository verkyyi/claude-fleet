#!/bin/bash
# fleet-cleanup-daemon.sh [--dry-run] [session...] — the CLEANUP daemon
# (com.claude-fleet.cleanup, ~60s; issue #277, closes #260).
#
# THIS DAEMON NEVER MERGES — it cleans up AFTER merges and keeps sessions resumable.
# The worker's pr_merge step merges its own PR on a green gate (#441) —
# or a human on the web, or a collaborator, does; this daemon is what reaps the
# leftover worktree + window + branch and records the resume ledger once the PR is
# final. It runs OUTSIDE every window, so reaping the window whose worker just
# merged is the ordinary case, not a special one. It replaces
# the retired auto-land daemon: same single-writer + disk-gated shape, but it
# drives bin/fleet-cleanup.sh (no merge) instead of bin/fleet-land.sh (merge).
#
# It is NOT an approval-gate relaxation — it merges nothing. So, unlike the
# auto-land daemon it replaces, it is ON BY DEFAULT for every fleet (opt out per
# fleet with FLEET_CLEANUP=0); the janitorial work is the point of the design.
#
# Design (mirrors the other single-writer, disk-gated fleet daemons):
#   for each live fleet session (or the ones named on argv):
#     load its conf; skip a repo whose FLEET_CLEANUP=0 (per repo, #978)
#     acquire a per-REPO LEASE (mkdir, steal-if-stale)      → single-writer
#     honor the diskguard GATE (fleet-diskguard.sh --gate)  → never reap on a full disk
#     read the prmap_<slug> cache (git's, for a repo with no GitHub) → ZERO gh
#     candidates = its MERGED/CLOSED PRs whose head branch STILL has a live
#                  worktree or window (a local git/tmux check — zero gh)
#     clean up to FLEET_CLEANUP_MAX_PER_TICK of them via bin/fleet-cleanup.sh <pr>,
#       each under a FLEET_CLEANUP_CANDIDATE_TIMEOUT wall-clock budget
#     release the lease
#   then, once per tick and BEFORE the disk gate: fleet_trash_sweep, the budgeted
#   delete of the worktrees teardown renamed aside (issue #586)
#
#   Serialization with base-movers is the SHARED per-repo land-lease INSIDE
#   fleet-cleanup.sh (base fast-forward) — this daemon's own lease only stops two
#   cleanup ticks from double-driving one repo. Idempotent: a PR whose worktree +
#   window are already gone short-circuits (skip:nothing) inside fleet-cleanup.sh.
#
# EVERY CANDIDATE RUNS UNDER A WALL-CLOCK BUDGET (issue #587). This daemon is a
# single process on StartInterval=60: launchd starts no new tick while the old one
# is alive, so one wedged candidate does not slow this fleet down — it stops the
# cleanup of EVERY fleet behind it. On 2026-09-13 a tick sat 67 MINUTES inside one
# fleet-cleanup.sh call and froze all three fleets' pipelines. fleet-cleanup.sh has
# several calls that can block indefinitely (gh pr view, git pull --ff-only, the
# land-lease queue), and hardening them one at a time never covers the next one, so
# the budget goes HERE, around the whole call. A timed-out candidate is killed tree
# and all, logged, and skipped; the tick moves on to the next one.
#
# DETECTION IS CACHE + LOCAL ONLY. We read prmap_<slug> (branch<TAB>#num<TAB>state
# <TAB>ci<TAB>ready) — the file the dash + watcher already read, written with
# `gh pr list --state all` so MERGED/CLOSED rows are present — plus a local
# `git worktree list` / `tmux list-windows`. A tick that reaps nothing costs no
# gh. Only fleet-cleanup.sh talks to gh (one pr view per reaped PR).
#
# Env knobs (all per-fleet, in $FLEET_CONF_DIR/<session>.conf or global fleet.conf):
#   FLEET_CLEANUP              0 to disable for this fleet          (default 1/on)
#   FLEET_CLEANUP_MAX_PER_TICK max PRs reaped per fleet per tick    (default 4)
#   FLEET_CLEANUP_CANDIDATE_TIMEOUT  per-candidate budget, seconds   (default 120)
#   FLEET_CLEANUP_SCRATCH_HEADS 1 = ALSO consider a MERGED PR whose head is not
#                              issue-<N> (a scratch that grew into a PR); the
#                              strict gate lives in fleet-cleanup.sh (default 0/off)
#   FLEET_CLEANUP_LEASE_TTL    lease lifetime, seconds              (default 300)
#   FLEET_DISPATCH_LEASE_DIR   lease dir (shared)    (default ~/.claude/leases)
#   FLEET_TRASH_SWEEP_BUDGET   seconds/tick spent deleting trashed worktrees
#                              (default 20; 0 disables the sweep). Read ONCE, before
#                              any per-fleet conf — global fleet.conf / env only.
set -uo pipefail

# its own directory with no process when $0 is already what `cd … && pwd` prints
# — absolute, no `//`, `/./`, `/../`: how the node daemon and launchd spell it
BIN=${0%/*}; case "$BIN/" in */./*|*/../*|*//*) BIN= ;; /*) [ -d "$BIN" ] || BIN= ;; *) BIN= ;; esac
[ -n "$BIN" ] || BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/fleet-job-lib.sh" || exit 1
fleet_job_guard cleanup "$@"
# shellcheck source=/dev/null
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
  fleet_daemon_stamp_tick cleanup "$BIN/.."; }

# shellcheck source=/dev/null
. "$BIN/fleet-lib.sh"

DRY=0
ARGV_SESS=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run|-n) DRY=1 ;;
    -h|--help)    sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*)           printf 'fleet-cleanup-daemon: unknown flag %s\n' "$1" >&2; exit 2 ;;
    *)            ARGV_SESS+=("$1") ;;
  esac
  shift
done

LEASE_TTL="${FLEET_CLEANUP_LEASE_TTL:-300}"
LEASE_DIR="${FLEET_DISPATCH_LEASE_DIR:-$HOME/.claude/leases}"

# All progress goes to stderr — a daemon's stdout is /dev/null; stderr is the log.
now() { date +%s 2>/dev/null || echo 0; }
log() { printf '%s fleet-cleanup: %s\n' "$(date '+%H:%M:%S' 2>/dev/null || echo '--:--:--')" "$*" >&2; }

# --- per-repo lease (single-writer; steal-if-stale) ----------------------------
lease_acquire() { # $1 = lease path, $2 = my holder id
  local lease="$1" me="$2" now exp holder
  mkdir -p "$LEASE_DIR" 2>/dev/null
  now=$(now)
  if mkdir "$lease" 2>/dev/null; then
    printf '%s\n%s\n' "$me" "$((now + LEASE_TTL))" > "$lease/holder"
    return 0
  fi
  holder=$(sed -n 1p "$lease/holder" 2>/dev/null)
  exp=$(sed -n 2p "$lease/holder" 2>/dev/null); exp="${exp//[^0-9]/}"; exp="${exp:-0}"
  if [ "$now" -ge "$exp" ]; then                       # stale → steal
    rm -rf "$lease" 2>/dev/null
    if mkdir "$lease" 2>/dev/null; then
      printf '%s\n%s\n' "$me" "$((now + LEASE_TTL))" > "$lease/holder"
      log "stole stale lease (was ${holder:-?})"
      return 0
    fi
  fi
  return 1
}
# shellcheck disable=SC2329  # invoked indirectly via the `trap '…' EXIT` below
lease_release() { # $1 = lease path, $2 = my holder id
  [ "$(sed -n 1p "$1/holder" 2>/dev/null)" = "$2" ] && rm -rf "$1" 2>/dev/null
  return 0
}

# --- FINAL PRs worth a cleanup attempt, from the prmap cache -------------------
# prmap row: branch<TAB>#num<TAB>state<TAB>ci<TAB>ready. Prints "num<TAB>branch":
#   * an issue-<N> head, MERGED or CLOSED — the historic candidate set;
#   * ANY OTHER head, MERGED only, when FLEET_CLEANUP_SCRATCH_HEADS=1 (issue #589).
# CLOSED stays issue-only on purpose: a closed-UNMERGED scratch PR abandoned work
# that is still sitting in its worktree, and #543/#544 exists to keep exactly that.
final_prs() { # $1 = prmap file, $2 = 1 when non-issue heads are armed
  # `pr <TAB> branch <TAB> state` — the state rides along for the CLOSED pre-screen
  # below (issue #544); it is already in the cached row, so it costs nothing.
  local prmf="$1" scratch="${2:-0}"
  [ -s "$prmf" ] || return 0
  awk -F'\t' -v scratch="$scratch" '
    $1 == "" { next }
    ($3=="MERGED" || $3=="CLOSED") && $1 ~ /^issue-[0-9]+$/ {
      n=$2; sub(/^#/,"",n); print n "\t" $1 "\t" $3; next
    }
    scratch=="1" && $3=="MERGED" && $1 !~ /^issue-[0-9]+$/ {
      n=$2; sub(/^#/,"",n); print n "\t" $1 "\t" $3
    }' "$prmf" 2>/dev/null
}

# --- PRs gh could not read: backoff + tombstone (T905) -------------------------
# `prmap.miss` beside the repo's prmap, one row per PR: pr<TAB>absent<TAB>fails
# <TAB>next. A gh failure (limit, network, auth) is not proof the PR is gone: the
# PR waits `next` (2^fails min, ≤ FLEET_CLEANUP_MISS_MAX_SECS) and is asked again.
# GitHub SAYING it is gone FLEET_CLEANUP_MISS_DEAD (3) times tombstones it
# (next=dead) — never asked again. Any other answer deletes the row, so a PR
# that was only unreadable (a merged one too) is cleaned the usual way.
miss_row() { awk -F'\t' -v p="$2" '$1 == p { print; exit }' "$1" 2>/dev/null; }
miss_put() { # $1 file $2 pr [$3 row — empty = delete]
  local f="$1" tmp="$1.$$"
  { awk -F'\t' -v p="$2" '$1 != p' "$f" 2>/dev/null; [ -z "${3:-}" ] || printf '%s\n' "$3"; } > "$tmp" \
    && mv -f "$tmp" "$f"
  rm -f "$tmp"; [ -s "$f" ] || rm -f "$f"
}
# miss_wait <file> <pr> → rc 0 (and a word on stdout) when the PR is not to be asked now.
miss_wait() {
  local row nx
  row=$(miss_row "$1" "$2"); [ -n "$row" ] || return 1
  nx=$(printf '%s' "$row" | cut -f4)
  [ "$nx" = dead ] && { echo dead; return 0; }
  case "$nx" in ''|*[!0-9]*) return 1 ;; esac
  [ "$(now)" -lt "$nx" ] && { echo backoff; return 0; }
  return 1
}
# miss_note <file> <pr> <token> → the row after this answer; prints `dead` on a new tombstone.
miss_note() {
  local f="$1" pr="$2" tok="$3" row ab fl nx dl cap
  row=$(miss_row "$f" "$pr")
  ab=$(printf '%s' "$row" | cut -f2); ab="${ab//[^0-9]/}"; ab="${ab:-0}"
  fl=$(printf '%s' "$row" | cut -f3); fl="${fl//[^0-9]/}"; fl="${fl:-0}"
  dl="${FLEET_CLEANUP_MISS_DEAD:-3}"; case "$dl" in ''|*[!0-9]*|0) dl=3 ;; esac
  cap="${FLEET_CLEANUP_MISS_MAX_SECS:-3600}"; case "$cap" in ''|*[!0-9]*) cap=3600 ;; esac
  case "$tok" in
    error:pr-not-found) ab=$((ab + 1)) ;;
    error:gh-failed|error:gh-rate-limit) fl=$((fl + 1)) ;;
    *) [ -n "$row" ] && miss_put "$f" "$pr"; return 0 ;;
  esac
  mkdir -p "$(dirname "$f")" 2>/dev/null
  if [ "$ab" -ge "$dl" ]; then
    miss_put "$f" "$pr" "$(printf '%s\t%s\t%s\tdead' "$pr" "$ab" "$fl")"; echo dead; return 0
  fi
  nx=$(( ab + fl )); [ "$nx" -gt 12 ] && nx=12
  nx=$(( 60 * (1 << nx) )); [ "$nx" -gt "$cap" ] && nx=$cap
  miss_put "$f" "$pr" "$(printf '%s\t%s\t%s\t%s' "$pr" "$ab" "$fl" "$(( $(now) + nx ))")"
}

# --- the PR pass for ONE repo of a fleet --------------------------------------
# Globals in: sess repo main slug prmf k cto. Reaps up to k of the repo's final
# PRs with debris left, logs its summary, and leaves the slots it spent in $used.
# Every window it looks at is filtered to THIS repo (issue #791) — (repo, issue),
# never the bare number — and the janitor is told the repo, so repo A's merged #12
# cannot reach repo B's #12 window or worktree.
reap_repo_prs() {
  # tmux socket helper: the daemon has no $TMUX → target the fleet's OWN socket.
  ftmux() { tmux -L "$(fleet_socket "$sess")" "$@"; }

  # Each live issue window's own verdict, `<issue> <@claude_state>` per line
  # (issue #544 — the CLOSED pre-screen). Space-separated like every other format
  # in the fleet: a literal TAB is a control byte, and tmux <=3.4 vis-escapes those
  # in format output. Only the windows that belong to THIS repo; a window whose
  # repo is unknown or none is nobody's to reap.
  istate=$(ftmux list-windows -t "$sess" -F '#{window_id} #{@issue} #{@claude_state}' 2>/dev/null |
    while read -r _w _i _st; do
      case "$_i" in (''|*[!0-9]*) continue ;; esac
      [ "$(fleet_norm_repo "$(fleet_window_repo "$sess" "$_w")")" = "$repo" ] && printf '%s %s\n' "$_i" "$_st"
    done)

  # Collect the live BRANCHES ONCE (local, zero gh) — a PR is a cleanup candidate
  # only if its head still has debris to reap. Keyed by branch name rather than by
  # issue number since #589, so one set serves an issue-<N> head and a scratch head
  # alike: every checked-out worktree branch, plus the issue-<N> a live window
  # binds via @issue (identity, cwd-independent — issue #353).
  live=$'\n'
  while IFS= read -r b; do [ -n "$b" ] && live="${live}${b}"$'\n'; done < <(
    git -C "$main" worktree list --porcelain 2>/dev/null | \
      sed -n 's#^branch refs/heads/##p'
    printf '%s\n' "$istate" | awk 'NF{print $1}' | \
      sed 's/[^0-9]//g' | sed -n 's/^[0-9][0-9]*$/issue-&/p'
  )

  repo_args=(--repo "$repo")
  missf="$prmf.miss"
  cleaned=0; considered=0; timedout=0
  while IFS=$'\t' read -r pr branch state; do
    [ -z "$pr" ] && continue
    # live worktree or window for this head branch?
    case "$live" in *$'\n'"$branch"$'\n'*) : ;; *) continue ;; esac

    # A NON-issue head (issue #589): the authoritative gate is in fleet-cleanup.sh,
    # but reaching it costs a `gh pr view` EVERY tick. A scratch window is routinely
    # the operator's own workbench and can sit MERGED-but-busy for hours, so
    # pre-screen with the same LOCAL signal (zero gh) and spend the gh call only on
    # a worktree whose window says it is `done`. A worktree with NO live window in
    # it is not ours either — that one is worktree-autoclean.sh's.
    case "$branch" in
      issue-[0-9]*)
        # A CLOSED issue head now meets an authoritative LIVENESS gate inside
        # fleet-cleanup.sh (issue #544): it defers — correctly, and with no timeout —
        # for as long as someone is working in that worktree, which for a restored
        # session is hours. Reaching that gate costs a `gh pr view` EVERY tick. So
        # screen the loudest case locally first, the same zero-gh shape the scratch
        # arm below uses. Only `working` is screened here: it is unambiguous and
        # cwd-independent. Every subtler signal (the transcript clock, closedAt,
        # dirtiness) stays in the one authoritative gate — a pre-screen may only
        # ever SAVE a call, never decide a reap.
        if [ "$state" = CLOSED ]; then
          ws=$(printf '%s\n' "$istate" | awk -v i="${branch#issue-}" '$1==i{print $2; exit}')
          if [ "$ws" = working ]; then
            log "$sess: PR #$pr ($branch) — CLOSED but its window is 'working'; leaving it alone"
            continue
          fi
        fi ;;
      *) wt=$(fleet_worktree_head "$main" "$branch" | cut -f1)
         [ -n "$wt" ] || continue
         ws=$(fleet_wt_window "$sess" "$wt" | cut -f2)
         if [ "$ws" != "done" ]; then
           log "$sess: PR #$pr ($branch) — its window is '${ws:-none}', not done; leaving it alone"
           continue
         fi ;;
    esac
    # A PR gh could not read waits out its backoff; a tombstoned one is never
    # asked again (T905). Silent: the row says why, and the tick spends no gh.
    if [ "$pr" != - ] && miss_wait "$missf" "$pr" >/dev/null; then continue; fi
    considered=$((considered + 1))

    if [ "$DRY" = 1 ]; then
      log "$sess: would clean PR #$pr ($branch)  [slot $((cleaned + 1))/$k]"
      cleaned=$((cleaned + 1))
      [ "$cleaned" -ge "$k" ] && break
      continue
    fi

    # Drive the shared mechanical janitor. Its ONE stdout line is the result token;
    # its progress notes go to stderr → this daemon's log. Pass FLEET_SESSION so it
    # resolves THIS fleet's repo/main/socket (it has no $TMUX) — via `env`, because
    # fleet_timebox runs its argv directly (no eval, so no VAR=val prefix).
    # A `-` PR is a repo with no GitHub (issue #3601): landed_prmap wrote the row from
    # git, and the janitor is driven by the branch.
    if [ "$pr" = - ]; then target=(--branch "$branch"); else target=("$pr"); fi
    tok=$(fleet_timebox "$cto" env FLEET_SESSION="$sess" bash "$BIN/fleet-cleanup.sh" ${target[@]+"${target[@]}"} --auto \
      ${repo_args[@]+"${repo_args[@]}"})
    rc=$?
    if [ "$rc" = 124 ]; then
      # fleet_timebox TERMs the whole TREE, then KILLs the survivors a second later:
      # fleet-cleanup.sh blocked in a child (gh, git) only reaches its own TERM trap
      # once that child dies, and that trap is what releases the shared land lease.
      # Whatever it still misses is steal-if-stale. The candidate keeps its debris
      # and is re-tried next tick — a slot spent, not a pipeline stalled.
      timedout=$((timedout + 1))
      log "$sess: PR #$pr ($branch) — timeout after ${cto}s (FLEET_CLEANUP_CANDIDATE_TIMEOUT) — killed, next candidate  [slot $((cleaned + timedout))/$k]"
      [ "$((cleaned + timedout))" -ge "$k" ] && break
      continue
    fi
    [ "$pr" = - ] || [ "$(miss_note "$missf" "$pr" "$tok")" != dead ] \
      || log "$sess: PR #$pr — GitHub says it is not there ${FLEET_CLEANUP_MISS_DEAD:-3} times; tombstoned in $(basename "$missf"), not asked again"
    case "$tok" in
      error:gh-rate-limit)
        # One limited answer means every next call is too: stop this repo's pass.
        log "$sess: PR #$pr cleanup error ($tok) — backing off, rest of $repo next tick"
        break ;;
      cleaned:*) log "$sess: $tok  (PR #$pr, $branch)  [slot $((cleaned + timedout + 1))/$k]"; cleaned=$((cleaned + 1)) ;;
      skip:*)    log "$sess: PR #$pr ($branch) — $tok (nothing reaped)" ;;
      error:*)   log "$sess: PR #$pr cleanup error ($tok)" ;;
      *)         log "$sess: PR #$pr cleanup returned rc=$rc token='${tok:-none}'" ;;
    esac
    [ "$((cleaned + timedout))" -ge "$k" ] && break
  done <<EOF
$(final_prs "$prmf" "${FLEET_CLEANUP_SCRATCH_HEADS:-0}")
EOF

  # Summaries name the repo: one fleet logs one line per repo.
  rn=" [$repo]"
  to_note=""
  [ "$timedout" -gt 0 ] && to_note=", $timedout timed out (${cto}s each)"
  if [ "$considered" -eq 0 ]; then
    log "$sess:$rn no MERGED/CLOSED PRs with leftover worktree/window in the prmap cache"
  elif [ "$cleaned" -eq 0 ]; then
    log "$sess:$rn nothing reaped (all candidates already clean$to_note)"
  else
    log "$sess:$rn reaped $cleaned PR(s) (cap/tick=$k$to_note)"
  fi
  used=$((cleaned + timedout))
}

# --- one repo of a fleet (issues #791, #1941). Runs in a subshell so the repo's
# overlay never leaks into the next one; prints the slots it spent on stdout. ----
cleanup_repo() { (
  repo="$1"
  fleet_load_repo_conf "$sess" "$repo" || { log "$sess: $repo is not hosted — skip"; echo 0; exit 0; }
  [ "${FLEET_CLEANUP:-1}" != 0 ] || { log "$sess: [$repo] cleanup off (FLEET_CLEANUP=0) — skip"; echo 0; exit 0; }
  # gh is needed only for a repo on GitHub (issue #3601: FLEET_FORGE=none needs none)
  [ "${FLEET_FORGE:-github}" = none ] || command -v gh >/dev/null 2>&1 \
    || { log "$sess: [$repo] gh not on PATH — skip"; echo 0; exit 0; }
  main="${FLEET_MAIN:-}"
  [ -d "$main/.git" ] || { log "$sess: [$repo] FLEET_MAIN is not a git checkout — skip"; echo 0; exit 0; }
  slug=$(fleet_slug "$repo")
  lease="$LEASE_DIR/cleanup-$slug.lock"
  me="cleanup:$sess:$$@$(hostname -s 2>/dev/null || echo host)"
  if [ "$DRY" = 0 ]; then
    lease_acquire "$lease" "$me" || { log "$sess: [$repo] another cleaner holds the lease — skip"; echo 0; exit 0; }
    trap 'lease_release "$lease" "$me"' EXIT
  fi
  # The repo's OWN prmap (one per hosted repo, #788) — the session-keyed
  # fleet_cache would hand every repo the conf repo's map. A repo with no GitHub
  # (issue #3601) gets git's here, each tick; GitHub's PR map left with its
  # refresher (issue #4899) — those sessions close by their task record.
  prmf="$FLEET_C/fleets/$slug/prmap"
  if [ "${FLEET_FORGE:-github}" = none ]; then
    mkdir -p "$(dirname "$prmf")" 2>/dev/null
    landed_prmap "$repo" "$main" "${FLEET_BASE_BRANCH:-main}" > "$prmf.$$" \
      && mv -f "$prmf.$$" "$prmf" && date +%s > "$prmf.ts"
    rm -f "$prmf.$$"
  fi
  if [ ! -f "$prmf.ts" ] || [ ! -s "$prmf" ]; then
    log "$sess: [$repo] no prmap — skip"
    echo 0; exit 0
  fi
  used=0
  reap_repo_prs >&2
  echo "$used"
) }

# --- a repo with no GitHub (FLEET_FORGE=none, issue #3601) ---------------------
# It has no PRs, so its prmap is git's: one MERGED row per worktree branch whose
# work fleet_landed finds on the base — the same shape, the PR column `-`, the
# landing commit as the sha — and nothing for one still open. gh is never called.
# (Written by the PR-map refresher until it left with issue #4899.)
landed_prmap() {   # $1=repo $2=checkout $3=base → rows on stdout
  local rp="$1" mn="$2" bs="$3" b land
  git -C "$mn" worktree list --porcelain 2>/dev/null | sed -n 's#^branch refs/heads/##p' |
  while IFS= read -r b; do
    case "$b" in issue-[0-9]*|scratch-[0-9]*) ;; *) continue ;; esac
    land=$(fleet_landed "$rp" "$b" "$mn" "$bs") || continue
    printf '%s\t-\tMERGED\t\t\t%s\n' "$b" "$(printf '%s' "$land" | cut -d' ' -f2)"
  done
}

# --- clean up ONE fleet. Runs in a subshell so its per-fleet conf never leaks. ---
cleanup_fleet() { (
  sess="$1"
  fleet_load_conf "$sess"
  # Cleanup is switched per repo (issue #978) — in cleanup_repo, where each
  # repo's overlay may override the fleet's FLEET_CLEANUP.
  # No gh: nothing to do unless a repo here has no GitHub at all (issue #3601) —
  # with every repo on GitHub this is the historic skip, byte for byte.
  if ! command -v gh >/dev/null 2>&1; then
    _nf=0
    while IFS= read -r _r; do
      [ -n "$_r" ] && [ "$(fleet_repo_forge "$_r" "$sess")" = none ] && { _nf=1; break; }
    done <<EOF_FORGE
$(fleet_repos "$sess")
EOF_FORGE
    [ "$_nf" = 1 ] || { log "$sess: gh not on PATH — skip"; exit 0; }
  fi

  # Rate-limit: at most K reaps this tick. 0 → skip.
  k="${FLEET_CLEANUP_MAX_PER_TICK:-4}"
  case "$k" in ''|*[!0-9]*) k=4;; esac
  if [ "$k" -le 0 ]; then
    log "$sess: per-tick cap is 0 (FLEET_CLEANUP_MAX_PER_TICK) — skip"
    exit 0
  fi

  # Per-candidate wall-clock budget. A timed-out candidate spends a SLOT (not just
  # its own budget), so a tick is bounded by k * timeout no matter how many sick
  # candidates the prmap holds — the point of the exercise is that the NEXT tick
  # starts on time. An explicit 0 disables the budget (the pre-#587 behaviour); a
  # non-numeric value is a typo, not a request to disable, so it falls back to 120.
  cto="${FLEET_CLEANUP_CANDIDATE_TIMEOUT:-120}"
  case "$cto" in ''|*[!0-9]*) cto=120 ;; esac

  # Single-writer per REPO: two sessions serving one repo don't double-drive a
  # reap — each repo's lease is taken inside cleanup_repo.

  # Detection is cache-only: the prmap (ZERO gh).
  # The PR pass runs FIRST (issue #3352): a merged PR is the surest reap there is,
  # and before this an idle pass that timed out (`rc=124`) ended the tick ahead of
  # it — on 2026-10-11 mac-c's idle pass timed out every tick from 06:47 and not
  # one merged worker (#3302, #3143, #3321) was looked at for over half an hour.
  # One pass per hosted repo (issue #791), sharing this fleet's per-tick cap.
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    [ "$k" -gt 0 ] || break
    u=$(cleanup_repo "$r"); case "$u" in ''|*[!0-9]*) u=0 ;; esac
    k=$(( k - u ))
  done <<EOF
$(fleet_repos "$sess")
EOF

  # Done raw sessions do not necessarily HAVE a PR/cache row — nor does an issue
  # session that finished with none, or a spawned scratch (issue #1832): the idle
  # pass is the SECOND candidate source, every finished window, PR or not. Same
  # daemon/lease/timebox, with what is left of this tick's cap.
  [ "$k" -gt 0 ] || exit 0
  if [ -f "$BIN/fleet-cleanup-idle.sh" ]; then
    idle_args=(); [ "$DRY" = 1 ] && idle_args=(--dry-run)
    idle_out=$(fleet_timebox "$cto" bash "$BIN/fleet-cleanup-idle.sh" "$sess" \
      --limit "$k" ${idle_args[@]+"${idle_args[@]}"})
    idle_rc=$?
    # One log line per token (issue #1832): `cleaned:done-no-pr` / `skip:<why>`
    # for every finished session no PR will close, so none is invisible again.
    [ -z "$idle_out" ] || printf '%s\n' "$idle_out" | while IFS= read -r l; do log "$sess: $l"; done
    # A timed-out batch is retried next tick. It is the LAST step of the tick, so
    # nothing destructive starts after a partial observation.
    case "$idle_rc" in
      124) log "$sess: idle cleanup deferred (rc=124)" ;;
      75) log "$sess: idle cleanup deferred (rc=75); rate limit stops all fleets"; exit 75 ;;
    esac
  fi
) }

# --- which fleets? argv wins; else every live fleet session on this server. -----
SESSIONS=()
if [ "${#ARGV_SESS[@]}" -gt 0 ]; then
  SESSIONS=(${ARGV_SESS[@]+"${ARGV_SESS[@]}"})
else
  while IFS= read -r s; do
    [ -n "$s" ] && SESSIONS+=("$s")
  done < <(fleet_hub_sessions | sort)
fi

if [ "${#SESSIONS[@]}" -eq 0 ]; then
  log "no fleet sessions found (nothing to clean up)$(fleet_wedged_note)"
  exit 0
fi

# --- pay for the trashed worktrees FIRST, before the disk gate (issue #586) -----
# A teardown no longer deletes a worktree inline: fleet_worktree_drop RENAMES it into
# a sibling .fleet-trash/ (O(1)) so a 308k-file node_modules tree cannot hold a tick
# for 67 minutes and stall the reaping of every fleet behind it. THIS is where those
# bytes are actually paid for — in one budgeted instalment per tick, shared across
# every fleet (distinct base checkouts only; two sessions on one repo share a trash).
# Whatever the budget does not finish stays half-deleted in the trash for the next
# tick, which is harmless: it is already out of `git worktree list` and nothing waits
# on it.
#
# It runs BEFORE the disk gate on purpose. A closed gate means the volume is full,
# and emptying the trash is exactly what unsticks it — gating the sweep on free disk
# would be the one ordering that can deadlock.
#
# The gate is read ONCE here and reused below: a fleet that slows its purge
# (FLEET_TRASH_PURGE_PER_TICK, issue #893) must not keep deferring on load while
# the volume is full, so a closed gate makes the sweep URGENT — no cap, no load
# check.
DISK_OPEN=1
if [ "$DRY" = 0 ] && [ -x "$BIN/fleet-diskguard.sh" ] \
   && ! "$BIN/fleet-diskguard.sh" --gate >/dev/null 2>&1; then
  DISK_OPEN=0
fi
SWEEP_URGENT=0; [ "$DISK_OPEN" = 1 ] || SWEEP_URGENT=1
SWEEP_BUDGET="${FLEET_TRASH_SWEEP_BUDGET:-20}"
case "$SWEEP_BUDGET" in ''|*[!0-9]*) SWEEP_BUDGET=20 ;; esac
if [ "$DRY" = 0 ] && [ "$SWEEP_BUDGET" -gt 0 ]; then
  sweep_deadline=$(( $(now) + SWEEP_BUDGET ))
  swept_mains=""
  for s in ${SESSIONS[@]+"${SESSIONS[@]}"}; do
    # A subshell read: fleet_load_conf in THIS shell would leak one fleet's conf
    # into the next one's cleanup.
    # The worktree root rides along (issue #886): a fleet that parks its worktrees
    # under FLEET_WORKTREE_ROOT drops them into THAT root's trash.
    # So does the slow-purge pair (issue #893): per-fleet knobs, read the same way.
    mr=$(fleet_load_conf "$s" >/dev/null 2>&1
         printf '%s\037%s\037%s\037%s' "${FLEET_MAIN:-}" "${FLEET_WORKTREE_ROOT:-}" \
           "${FLEET_TRASH_PURGE_PER_TICK:-}" "${FLEET_TRASH_PURGE_MAX_LOAD:-}")
    # \037, not a tab: IFS whitespace would collapse an empty field (no root set)
    # and shift the knobs one to the left.
    IFS=$'\037' read -r m r pcap pload <<EOF
$mr
EOF
    [ -n "$m" ] || continue
    case " $swept_mains " in *" $m "*) continue ;; esac
    swept_mains="$swept_mains $m"
    budget_left=$(( sweep_deadline - $(now) ))
    [ "$budget_left" -gt 0 ] || break
    sweep=$(FLEET_WORKTREE_ROOT="$r" FLEET_TRASH_PURGE_PER_TICK="$pcap" \
            FLEET_TRASH_PURGE_MAX_LOAD="$pload" FLEET_TRASH_PURGE_URGENT="$SWEEP_URGENT" \
            fleet_trash_sweep "$m" "$budget_left")
    case "$sweep" in "swept:0 left:0") ;; *) log "$s: worktree trash $sweep ($m)" ;; esac
  done
fi

# --- a child's @origin follows its parent's key (issue #1646) --------------------
# A parent found by its identity (@origin_fid) whose key moved — a scratch bound to
# an issue by a road that did not heal it at once — gets its children re-pointed,
# so the dash nests them and the digest below books them under the key it
# answers to now. One list-windows a fleet; a child with no @origin_fid is skipped.
if [ "$DRY" != 1 ]; then
  for s in ${SESSIONS[@]+"${SESSIONS[@]}"}; do
    hout=$(fleet_origin_heal "$s" "$(fleet_socket "$s")" 2>/dev/null)
    [ -z "$hout" ] || log "$s: $(printf '%s' "$hout" | paste -sd';' -)"
  done
fi

# --- a live session's window never stays labelled a shell (task PV5W) --------------
# A window marked a panel that still carries its session and its own wrapper pane
# (fleet-window-carry.sh stripped it before it learned to refuse) gets its role and
# name back, so the lists show it and the 看台 can open it again.
if [ "$DRY" != 1 ] && [ -f "$BIN/fleet-window-carry.sh" ]; then
  for s in ${SESSIONS[@]+"${SESSIONS[@]}"}; do
    hout=$(fleet_timebox 20 bash "$BIN/fleet-window-carry.sh" --heal "$(fleet_socket "$s")" 2>/dev/null)
    [ -z "$hout" ] || log "$s: $(printf '%s' "$hout" | paste -sd';' -)"
  done
fi

# --- the peer queue (issue #1647) ---------------------------------------------------
# A report or message whose recipient could not take it (no live Claude, an inbox
# that would not answer, a failed wake) waits in fleets/<sess>/peer-queue for the
# recipient's @fleet_id; this tick delivers what can go now and expires what waited
# 7 days, each outcome a row in the fleet's delivery book. Nothing queued ⇒ one
# directory test per fleet.
if [ "$DRY" != 1 ] && [ -f "$BIN/fleet-peer-queue.sh" ]; then
  for s in ${SESSIONS[@]+"${SESSIONS[@]}"}; do
    if [ -d "$FLEET_CONF_DIR/fleets/$s/peer-queue" ]; then
      qout=$(fleet_timebox 30 bash "$BIN/fleet-peer-queue.sh" drain -L "$s")
      [ -z "$qout" ] || log "$s: $qout"
    fi
    # A send still QUEUED past FLEET_PEER_QUEUE_ALERT_SECS — here or through the hub —
    # is said once in ⌘P's 消息 (issue T756).
    [ -f "$FLEET_CONF_DIR/fleets/$s/delivery.ndjson" ] || continue
    qout=$(fleet_timebox 30 bash "$BIN/fleet-peer-queue.sh" stale -L "$s")
    [ -z "$qout" ] || log "$s: $qout"
  done
fi


# --- the hub's ID mirror (EPIC T497 C2) ---------------------------------------------
# Every window's ID ledger handed to the hub from where the hub is: a window opened,
# reported or closed while the hub was away lands now, in (ID, seq) order, once.
# Exit 3 (no hub, no node token) and 75 (the hub did not answer) say nothing — the
# next tick resumes.
if [ "$DRY" != 1 ] && [ -f "$BIN/fleet-id.sh" ] && [ -d "$FLEET_CONF_DIR/ids" ]; then
  iout=$(fleet_timebox 60 bash "$BIN/fleet-id.sh" push 2>&1); irc=$?
  [ -z "$iout" ] || log "ids: $iout"
  # …then which IDs this login's windows carry now (task BCYB): the hub closes this
  # machine's open IDs no window carries any more (quiet 10 min — hub:gone /
  # hub:probe), the reserved IDs of ended tasks, and reopens one named again. Only
  # after a push that went through (the node's own closes land first, with their
  # reasons); FLEET_ID_RECONCILE=0 turns it off.
  if [ "$irc" = 0 ] && [ "${FLEET_ID_RECONCILE:-1}" != 0 ]; then
    lout=$(fleet_timebox 30 bash "$BIN/fleet-id.sh" live 2>/dev/null | head -n 1)
    case "$lout" in ''|'closed 0 · reopened 0 '*) ;; *) log "ids live: $lout" ;; esac
  fi
  # …and every machine's records back into this one's ID cache (EPIC T644 C7): the
  # panel shows another machine's session — its code, its EPIC parent, its result —
  # off the same record that machine's panel reads, whichever machine is home.
  fleet_timebox 60 bash "$BIN/fleet-id.sh" pull >/dev/null 2>&1 || :
  # The hub's ID switch, written down for this tick's readers (EPIC T497 C6):
  # a spawn and a report read ids/.switch, never the network.
  fleet_timebox 20 bash "$BIN/fleet-id.sh" switch >/dev/null 2>&1 || :
fi

# --- the views' reachability for the status page (task FQAR) ------------------
# This login's view-switch / peerlink ledgers folded into hourly counts and sent
# to the hub (POST /v1/fleet/reach-stats); the script keeps its own once-an-hour
# clock and is silent on a machine with no ledgers. FLEET_REACH_REPORT=0 is off.
if [ "$DRY" != 1 ] && [ -f "$BIN/fleet-reach-report.py" ]; then
  fleet_timebox 30 python3 "$BIN/fleet-reach-report.py" tick >/dev/null 2>&1 || :
fi

# Diskguard gate is a MACHINE-WIDE (per-volume) condition, so answer it ONCE per
# tick. A cleanup does a base-checkout pull + worktree teardown; don't add that
# I/O below the floor. Mirrors the other single-writer, disk-gated fleet daemons.
# Re-read a closed gate: the sweep above may just have freed the volume.
if [ "$DISK_OPEN" = 0 ] && "$BIN/fleet-diskguard.sh" --gate >/dev/null 2>&1; then
  DISK_OPEN=1
fi
# A closed gate stops the base pulls, never the reaps (task T1253): parking ends an
# idle agent, and a teardown only renames its worktree into the trash the sweep
# above empties — the very bytes a full volume needs back. Skipping the whole tick
# (as before) left a machine under the floor for a day and a half with 20+
# finished agents and their worktrees in place: the gate kept itself closed.
if [ "$DISK_OPEN" = 0 ]; then
  log "disk gate closed — reaping without base pulls this tick"
  export FLEET_CLEANUP_NO_PULL=1
fi

for s in ${SESSIONS[@]+"${SESSIONS[@]}"}; do
  cleanup_fleet "$s"
  [ "$?" = 75 ] && break
done
exit 0
