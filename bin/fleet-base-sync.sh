#!/bin/bash
# fleet-base-sync.sh [--dry-run] [session...] — the BASE-SYNC daemon
# (com.claude-fleet.base-sync, ~60s; issue #327).
#
# Keeps each fleet's LOCAL BASE checkout ($FLEET_MAIN) fast-forwarded to the
# remote default branch — INDEPENDENT of merges. Today the base only advances as
# a SIDE-EFFECT of reaping a merged PR: bin/fleet-cleanup.sh does the
# `git pull --ff-only` under the shared land lease, but ONLY when a merged PR
# still has a local issue-<N> worktree/window to reap. So a merge with no local
# reap — a PR merged on the web, a commit from another machine/contributor, a
# direct push to the default branch — never triggers a base pull, and the local
# base SILENTLY LAGS the remote until the next merge that does have a worktree.
# Fresh worktrees + `cw` then branch off a STALE base. This daemon closes that
# gap with a dedicated, merge-independent ff-only sync ticker.
#
# It is the EXACT ff-only pull the cleaner already performs, just triggered by
# the clock instead of by a reap. It reuses the same machinery, so there is no
# new race:
#   - one base-mover PER REPO, not per fleet — two fleets on one repo share one
#     base checkout, so we dedup on the RESOLVED base path and move it once;
#   - the SHARED land lease (bin/fleet-land-lease.sh, land-<slug>.lock) — the
#     SAME lock every base-mover holds — serializes us against the cleanup
#     daemon's fast-forward. We take it NON-BLOCKING: if a cleaner (or another
#     base-syncer) already holds it, the base is already being advanced, so we
#     skip this tick rather than queue.
#
# Each mover tick: `git -C $FLEET_MAIN fetch origin $BASE` + `git pull --ff-only`.
# `--ff-only` IS the whole safety story: if the local base diverged (someone
# committed to the base checkout — which the read-only hook already forbids, but
# defense-in-depth), the pull refuses; we surface it once like fleet-cleanup.sh
# ("base checkout would not fast-forward — resolve by hand") and move on. Never
# merge, never rebase, never force. An already-current base is a cheap no-op, so
# a quiet repo costs one `fetch` per tick and nothing else. A base checkout that
# is not ON $BASE (a side branch, a detached HEAD) is never pulled at all — the
# pull would follow the wrong branch and report "already current" forever; the
# tick logs "base … is on <branch>, not <base> — not syncing" instead (#1044).
#
# BASE ONLY. It never touches worktrees, windows, branches, issues, or PRs —
# pure `fetch` + `pull --ff-only` on $FLEET_MAIN. Runs OUTSIDE any session (a
# daemon, no $TMUX), so it needs no tmux at all: just git + the lease. It fans
# out over live fleets like the cleanup/ledger daemons but the tmux socket is
# only used (via fleet_hub_sessions) to DISCOVER which fleets are up.
# The one addition at the end of a tick (T673): bin/fleet-repo-follow.py tick —
# a managed login adds the repos its person's other machines host (only adds,
# throttled, its own record); see that script.
#
# A QUIET REPO COSTS ONE `git ls-remote` A TICK. The mover's fetch + pull is two
# trips to the remote and — with the lease around them — some twenty commands, for
# a base that almost never moved: nine hosted repos were ~170 commands (more with
# git's own children) every 60 s on a managed Mac, each tick saying nine times
# «already current» (2026-11-29). So before anything else a repo is asked ONE
# question — `git ls-remote origin 'refs/heads/*' 'refs/tags/*'`, every ref a fetch
# would mirror — and the tick says «already current» without moving anything when
# ALL of these hold (repo_quiet):
#   · the answer is byte for byte the one the last full sync of THIS checkout saw
#     (kept beside the refs it describes: $FLEET_MAIN/.git/fleet-base-sync, written
#     only after a pull that succeeded) — nothing on the remote has moved, so a
#     fetch would fetch nothing;
#   · the checkout is on $BASE (.git/HEAD) at the commit that sync left it on, and
#     that commit is the remote's tip of $BASE — so a pull would move nothing;
#   · nobody holds the land lease (a base-mover is at work: the old road answers);
#   · that full sync is younger than FLEET_BASE_SYNC_FULL_SECS (3600): the full
#     fetch + pull still runs hourly whatever the remote says.
# Anything else — a ref moved, no record yet, an unreadable answer, a side branch,
# --dry-run — is the mover below, unchanged, plus the record. The cadence is the
# same 60 s and the question is asked of the remote itself, so a base is exactly
# as current as before. FLEET_BASE_SYNC_QUIET=0 is the old tick (the rollback).
#
# ON BY DEFAULT for every fleet, like the collector — cost is one `ls-remote`/tick,
# no gh, no LLM (opt out per fleet with FLEET_BASE_SYNC=0). `--dry-run` prints
# "would ff $MAIN <old>..<new>" without moving the base (it fetches to learn the
# remote tip but never pulls, takes no lease, and bypasses the disk gate).
#
# Env knobs (all per-fleet, in $FLEET_CONF_DIR/<session>.conf or global fleet.conf):
#   FLEET_BASE_SYNC             0 to disable for this fleet          (default 1/on)
#   FLEET_BASE_SYNC_LEASE_TTL   land-lease lifetime, seconds         (default 120)
#   FLEET_BASE_SYNC_QUIET       0 = fetch + pull every repo every tick (default 1)
#   FLEET_BASE_SYNC_FULL_SECS   a quiet repo still gets the full fetch + pull this
#                               often, seconds                       (default 3600)
#   FLEET_LAND_LEASE_DIR        SHARED land-lease dir (with the cleaner + landers)
#                                                     (default ~/.claude/leases)
#   LAND_LEASE_DIR             per-tool override of the lease dir (tests)
#   FLEET_BASE_DEPS             1 = after each tick, reinstall base dirs whose
#                               lockfile moved (fleet-deps-link.sh --refresh-base);
#                               unset = on iff FLEET_WORKTREE_SETUP is fleet-deps-link
#                               (fleet_base_deps_on, issue #961); 0 = off
set -uo pipefail

BIN=${0%/*}; case "$BIN/" in */./*|*/../*|*//*) BIN= ;; /*) [ -d "$BIN" ] || BIN= ;; *) BIN= ;; esac
[ -n "$BIN" ] || BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/fleet-job-lib.sh" || exit 1
fleet_job_guard base-sync "$@"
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
  fleet_daemon_stamp_tick base-sync "$BIN/.."; }

# shellcheck source=/dev/null
. "$BIN/fleet-lib.sh"
# shellcheck source=/dev/null
. "$BIN/fleet-land-lease.sh"

DRY=0
ARGV_SESS=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run|-n) DRY=1 ;;
    -h|--help)    sed -n '2,49p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*)           printf 'fleet-base-sync: unknown flag %s\n' "$1" >&2; exit 2 ;;
    *)            ARGV_SESS+=("$1") ;;
  esac
  shift
done

LEASE_TTL="${FLEET_BASE_SYNC_LEASE_TTL:-120}"
# The SHARED land-lease dir — resolve it EXACTLY like fleet-cleanup.sh so this
# daemon and the cleaner contend for the SAME land-<slug>.lock in production.
LEASE_DIR="${LAND_LEASE_DIR:-${FLEET_LAND_LEASE_DIR:-$HOME/.claude/leases}}"

QUIET="${FLEET_BASE_SYNC_QUIET:-1}"
FULL_SECS="${FLEET_BASE_SYNC_FULL_SECS:-3600}"; case "$FULL_SECS" in ''|*[!0-9]*) FULL_SECS=3600 ;; esac

# All progress goes to stderr — a daemon's stdout is /dev/null; stderr is the log.
# ONE `date` a tick: a line's clock is that reading plus the shell's own $SECONDS
# (a `date` per line was a process per repo per tick). NOW_E is the same reading.
NOW_E=0 _LOG_T0=''
_log_t=$(date '+%s %H:%M:%S' 2>/dev/null)
case "$_log_t" in
  *[!0-9]*' '[0-9][0-9]:[0-9][0-9]:[0-9][0-9]) ;;
  [0-9]*' '[0-9][0-9]:[0-9][0-9]:[0-9][0-9])
    NOW_E=${_log_t%% *}; _log_t=${_log_t#* }
    _LOG_T0=$(( 10#${_log_t%%:*} * 3600 + 10#${_log_t:3:2} * 60 + 10#${_log_t##*:} - SECONDS )) ;;
esac
log() {
  local t='--:--:--' s
  if [ -n "$_LOG_T0" ]; then
    s=$(( (_LOG_T0 + SECONDS) % 86400 ))
    printf -v t '%02d:%02d:%02d' $(( s / 3600 )) $(( s % 3600 / 60 )) $(( s % 60 ))
  fi
  printf '%s fleet-base-sync: %s\n' "$t" "$*" >&2
}

# --- is there anything to do for this repo? (the header's «a quiet repo») ----------
# repo_quiet <main> <base> <repo> — rc 0: nothing on the remote moved since this
# checkout's last full sync and the checkout still sits where that sync left it;
# RQ_OLD = its short HEAD (what the mover's `rev-parse --short HEAD` printed then).
# rc 1: ask the mover. RQ_ADV = what the remote answered ('' = not asked / no
# answer) — the mover records it once its pull has succeeded. One `git ls-remote`;
# everything else is read with builtins (a packed base ref costs one rev-parse).
RQ_ADV='' RQ_OLD=''
repo_quiet() {
  local main="$1" base="$2" repo="$3" f="$1/.git/fleet-base-sync" h v ts hf hs b r slug rest cur a pre
  RQ_ADV=''; RQ_OLD=''
  [ "$QUIET" != 0 ] && [ "$DRY" = 0 ] || return 1
  # on $base? (a side branch / detached HEAD is the mover's to report, #1044)
  IFS= read -r h 2>/dev/null < "$main/.git/HEAD" || return 1
  [ "$h" = "ref: refs/heads/$base" ] || return 1
  # </dev/null: the caller's loop reads its rows on stdin, and git must not
  RQ_ADV=$(git -C "$main" ls-remote origin 'refs/heads/*' 'refs/tags/*' 2>/dev/null </dev/null) || { RQ_ADV=''; return 1; }
  [ -n "$RQ_ADV" ] || return 1
  [ -f "$f" ] || return 1
  { IFS=' ' read -r v ts hf hs b r slug && { IFS= read -r -d '' rest || :; }; } 2>/dev/null < "$f" || return 1
  [ "$v" = v1 ] && [ "$b" = "$base" ] && [ "$r" = "$repo" ] && [ -n "$hf" ] && [ -n "$hs" ] && [ -n "$slug" ] || return 1
  case "$ts" in ''|*[!0-9]*) return 1 ;; esac
  [ "$NOW_E" -ge "$ts" ] && [ $(( NOW_E - ts )) -lt "$FULL_SECS" ] || return 1
  [ "$rest" = "$RQ_ADV"$'\n' ] || return 1                        # a ref moved (or one came, or went)
  if [ -f "$main/.git/refs/heads/$base" ]; then IFS= read -r cur 2>/dev/null < "$main/.git/refs/heads/$base" || cur=''
  else cur=$(git -C "$main" rev-parse --verify --quiet HEAD 2>/dev/null </dev/null) || cur=''; fi
  [ -n "$cur" ] && [ "$cur" = "$hf" ] || return 1                 # the checkout moved under us
  a="$RQ_ADV"$'\n'; pre=${a%%$'\t'"refs/heads/$base"$'\n'*}
  [ "$pre" != "$a" ] && [ "${pre##*$'\n'}" = "$hf" ] || return 1   # …or is not the remote's tip
  [ ! -e "$LEASE_DIR/land-$slug.lock" ] || return 1               # a base-mover is at work
  RQ_OLD=$hs
  return 0
}
# repo_quiet_record <main> <base> <repo> <slug> <short HEAD> — after a pull that
# succeeded: what the remote answered BEFORE it (RQ_ADV), and where it left HEAD.
# A remote that moved in between is simply asked again next tick (the answers differ).
repo_quiet_record() {
  local f="$1/.git/fleet-base-sync" hf
  [ "$QUIET" != 0 ] && [ -n "$RQ_ADV" ] && [ -n "$5" ] && [ "$NOW_E" -gt 0 ] || return 0
  hf=$(git -C "$1" rev-parse --verify --quiet HEAD 2>/dev/null) && [ -n "$hf" ] || return 0
  printf 'v1 %s %s %s %s %s %s\n%s\n' "$NOW_E" "$hf" "$5" "$2" "$3" "$4" "$RQ_ADV" > "$f.tmp.$$" 2>/dev/null \
    && mv -f "$f.tmp.$$" "$f" 2>/dev/null || rm -f "$f.tmp.$$" 2>/dev/null
  return 0
}
# deps_refresh <sess> <main> <old> — shared deps (issue #961), see sync_repo's tail.
deps_refresh() {
  "$BIN/fleet-deps-link.sh" --refresh-base "$2" ${3:+"$3"} ${3:+HEAD} 2>/dev/null \
    | while IFS= read -r l; do log "$1: deps $l"; done
}

# --- extract ONE fleet's base identities (subshelled so its conf never leaks into
# the discovery loop). Prints TSV: on-flag \t repo \t main \t base-branch \t deps
# — one row PER HOSTED REPO, however many (issues #978, #1941), each read through
# that repo's overlay: its own base checkout, and its own FLEET_WORKTREE_SETUP /
# FLEET_BASE_DEPS deciding whether its deps are refreshed.
fleet_ident() { (
  fleet_load_conf "$1"
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    ( fleet_load_repo_conf "$1" "$r" || exit 0
      deps=0; fleet_base_deps_on && deps=1
      printf '%s\t%s\t%s\t%s\t%s\n' "${FLEET_BASE_SYNC:-1}" "$r" "${FLEET_MAIN:-}" "${FLEET_BASE_BRANCH:-master}" "$deps" )
  done <<EOF
$(fleet_repos "$1")
EOF
) }

# --- move ONE repo's base. Runs in a subshell so its lease trap is scoped to the
# single mover (never leaks across the discovery loop). No conf is sourced here.
sync_repo() { (
  sess="$1"; repo="$2"; main="$3"; base="$4"; slug="$5"; deps="${6:-0}"
  lease="$LEASE_DIR/land-$slug.lock"
  old=$(git -C "$main" rev-parse --short HEAD 2>/dev/null)

  # WRONG BRANCH (issue #1044): `pull --ff-only` follows whatever is checked out,
  # so a base left on a side branch is level with its OWN upstream and would read
  # "already current" every tick while $base runs away. Never pull it — fetch only
  # (keeps origin/$base current, so the behind count here and in the doctor is
  # real), say so, and leave the checkout to the operator. The deps refresh below
  # still runs against the tree that IS checked out; the doctor flags it.
  if cur=$(fleet_base_off_branch "$main" "$base"); then
    git -C "$main" fetch origin "$base" --quiet 2>/dev/null
    behind=$(git -C "$main" rev-list --count "HEAD..refs/remotes/origin/$base" 2>/dev/null)
    log "$sess: base $main is on $cur, not $base${behind:+ ($behind behind origin/$base)} — not syncing; git -C $main checkout $base"
    [ "$DRY" = 1 ] && exit 0
  else
    # DRY-RUN: fetch to learn the remote tip (read-only w.r.t. the base branch —
    # it moves only FETCH_HEAD / remote-tracking refs), report, take no lease, and
    # never pull. This previews EXACTLY what a real tick would fast-forward.
    if [ "$DRY" = 1 ]; then
      [ "$deps" = 1 ] && log "$sess: would keep $main's shared deps current (dry-run)"
      if ! git -C "$main" fetch origin "$base" --quiet 2>/dev/null; then
        log "$sess: fetch failed for $repo ($base) — skip (dry-run)"; exit 0
      fi
      new=$(git -C "$main" rev-parse --short FETCH_HEAD 2>/dev/null)
      if [ -z "$new" ] || [ "$new" = "$old" ]; then
        log "$sess: base $main already current at ${old:-?} (dry-run)"
      else
        log "$sess: would ff $main ${old:-?}..$new (dry-run)"
      fi
      exit 0
    fi

    # Shared land lease — the SAME lock every base-mover holds. NON-BLOCKING: if a
    # cleaner (or another base-syncer) holds it, the base is already being advanced
    # under it, so skip this tick instead of queueing behind it.
    if ! land_lease_acquire "$lease" "$LEASE_TTL" "base-sync:$sess:$$@$(land_lease_host)"; then
      log "$sess: land lease busy (held by $(land_lease_holder "$lease")) — another base-mover has $repo, skip"
      exit 0
    fi
    # shellcheck disable=SC2329  # invoked via the EXIT/INT/TERM traps below
    drop_lease() { land_lease_release "$lease"; }
    trap drop_lease EXIT
    trap 'drop_lease; exit 130' INT
    trap 'drop_lease; exit 143' TERM

    git -C "$main" fetch origin "$base" --quiet 2>/dev/null
    if git -C "$main" pull --ff-only >/dev/null 2>&1; then
      new=$(git -C "$main" rev-parse --short HEAD 2>/dev/null)
      if [ "$new" = "$old" ]; then
        log "$sess: base $main already current at ${old:-?}"
      else
        log "$sess: ff $main ${old:-?}..${new:-?}"
      fi
      repo_quiet_record "$main" "$base" "$repo" "$slug" "$new"
    else
      log "$sess: base checkout $main would not fast-forward — resolve it by hand (something diverged locally)."
    fi
    land_lease_release "$lease"
  fi

  # Shared deps (issue #961): the base's node_modules must follow its lockfiles, or
  # every worktree fleet-deps-link points at it borrows a stale tree. Reinstall what
  # this ff changed (old..HEAD) plus anything still stale from an earlier move — a
  # cleaner's ff, a failed or killed install. AFTER the lease: an install can take
  # minutes and must not hold the cleaner off the base. Never affects the ff.
  if [ "$deps" = 1 ] && [ -x "$BIN/fleet-deps-link.sh" ]; then
    deps_refresh "$sess" "$main" "$old"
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
  log "no fleet sessions found (nothing to sync)$(fleet_wedged_note)"
  exit 0
fi

command -v git >/dev/null 2>&1 || { log "git not on PATH — nothing to sync"; exit 0; }

# Diskguard gate is a MACHINE-WIDE (per-volume) condition, so answer it ONCE per
# tick. A fetch + ff pull is trivial I/O, but don't add even that below the floor.
# Mirrors the other single-writer, disk-gated fleet daemons.
if [ "$DRY" = 0 ] && [ -x "$BIN/fleet-diskguard.sh" ] \
   && ! "$BIN/fleet-diskguard.sh" --gate >/dev/null 2>&1; then
  log "disk gate closed — skipping all fleets this tick"
  exit 0
fi

# One base-mover PER REPO: dedup on the RESOLVED base path so two fleets serving
# the same repo (one shared base checkout) never double-move it in a tick.
synced=$'\n'
for sess in ${SESSIONS[@]+"${SESSIONS[@]}"}; do
  while IFS=$'\t' read -r off repo main base deps; do
    if [ "$off" = 0 ]; then
      log "$sess: base-sync off (FLEET_BASE_SYNC=0) — skip"
      continue
    fi
    [ -z "$repo" ] && { log "$sess: no repo resolved — skip"; continue; }
    [ -d "$main/.git" ] || { log "$sess: FLEET_MAIN is not a git checkout — skip"; continue; }
    # the resolved path, no fork: `cd -P` leaves it in $PWD (and we go straight back)
    cmain=''; _owd=$PWD
    if cd -P "$main" 2>/dev/null; then cmain=$PWD; cd "$_owd" 2>/dev/null || cd / 2>/dev/null || :; fi
    [ -z "$cmain" ] && cmain="$main"
    case "$synced" in
      *$'\n'"$cmain"$'\n'*)
        log "$sess: base $cmain already synced this tick (same repo as an earlier fleet) — skip"
        continue ;;
    esac
    synced="${synced}${cmain}"$'\n'
    # Nothing moved on the remote and the checkout is where the last sync left it:
    # say what the mover would say, refresh the deps as it would, move nothing.
    if repo_quiet "$main" "$base" "$repo"; then
      log "$sess: base $main already current at ${RQ_OLD:-?}"
      if [ "$deps" = 1 ] && [ -x "$BIN/fleet-deps-link.sh" ]; then
        deps_refresh "$sess" "$main" "$RQ_OLD" </dev/null
      fi
      continue
    fi
    slug=$(fleet_slug "$(fleet_norm_repo "$repo")")
    sync_repo "$sess" "$repo" "$main" "$base" "$slug" "$deps" </dev/null
  done < <(fleet_ident "$sess")
done
# Every repo the person's machines host, here too (T673, 节点选择 C): a managed
# login adds what it lacks — throttled to one hub read per FLEET_REPO_FOLLOW_SECS,
# only ever adding; fleet-repo-follow.py records each failure and retries it later.
if [ -f "$BIN/fleet-repo-follow.py" ]; then
  _rf=(); for sess in ${SESSIONS[@]+"${SESSIONS[@]}"}; do _rf+=(--session "$sess"); done
  [ "$DRY" = 1 ] && _rf+=(--dry-run)
  FLEET_REPO_FOLLOW="${FLEET_REPO_FOLLOW:-1}" FLEET_REPO_FOLLOW_SECS="${FLEET_REPO_FOLLOW_SECS:-600}" \
    python3 "$BIN/fleet-repo-follow.py" tick ${_rf[@]+"${_rf[@]}"} </dev/null 2>/dev/null \
    | while IFS= read -r l; do log "repos: $l"; done
fi
# The home base follows its person (claude-fleet#5715): ~/home is synced through the
# hub at most once per FLEET_HOME_SYNC_SECS — committed here, merged with what the
# person's other machines sent, sent back (bin/fleet-home-sync.py). Bounded, so a slow
# hub never holds the base sync up; a login without ~/home or a hub: nothing.
if [ "$DRY" != 1 ] && [ -f "$BIN/fleet-home-sync.py" ]; then
  FLEET_HOME_SYNC="${FLEET_HOME_SYNC:-1}" FLEET_HOME_SYNC_SECS="${FLEET_HOME_SYNC_SECS:-600}" \
    perl -e 'alarm 120; exec @ARGV' python3 "$BIN/fleet-home-sync.py" tick </dev/null 2>&1 \
    | while IFS= read -r l; do log "$l"; done
fi
# The person's own secrets follow them too (fleet secrets): the gh token, the
# secrets.env values and git identity kept sealed at the hub are applied here at most
# once per FLEET_PERSON_SECRETS_SECS (bin/fleet-person-secrets.py) — only on a machine
# the operator trusts; elsewhere the hub refuses and nothing changes.
if [ "$DRY" != 1 ] && [ -f "$BIN/fleet-person-secrets.py" ]; then
  FLEET_PERSON_SECRETS="${FLEET_PERSON_SECRETS:-1}" FLEET_PERSON_SECRETS_SECS="${FLEET_PERSON_SECRETS_SECS:-600}" \
    perl -e 'alarm 120; exec @ARGV' python3 "$BIN/fleet-person-secrets.py" tick </dev/null 2>&1 \
    | while IFS= read -r l; do log "$l"; done
fi
exit 0
