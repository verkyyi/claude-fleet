#!/bin/bash
# fleet-ledger-watch.sh [--dry-run] [session...] — the LEDGER-WATCH daemon
# (com.claude-fleet.ledger-watch, ~60s; issue #320).
#
# Records EVERY closed session into the history ledger — not just the landed ones,
# and (issue #466) not just the issue-bound ones. The land path
# (bin/fleet-cleanup.sh → fleet-history.sh record) only indexes a session when its
# merged PR is reaped, so a window you close BY HAND (or that crashes, or an
# abandoned/blocked one that never lands) leaves its Claude transcript UNINDEXED:
# invisible to /fleet-history, not resumable. This daemon closes that gap.
#
# It can't inspect a window AFTER it's gone, so it SNAPSHOT-DIFFS: each tick it
# snapshots every live SESSION window in each fleet to a durable per-fleet
# snapshot, then diffs against the PREVIOUS snapshot. A session whose window
# VANISHED and that is NOT already in the ledger → one `closed-unlanded` ledger row
# (key/title/worktree/transcript-dir/session-id/summary), so its transcript is
# browsable + resumable. Its worktree usually still exists on disk
# (worktree-autoclean keeps unmerged — including a dirty scratch experiment), so
# resume just reuses it; a later reap is covered by the HEAD sha record-closed
# stores while the worktree is still there.
#
# THREE KINDS of window are snapshotted, under one KEY column (the ledger row's key):
#   * issue-bound WORKER  → key = the numeric @issue
#   * @raw SCRATCH (#466) → key = the `scratch-<N>` slug of its @worktree
#     (fleet_scratch_key). A scratch has no issue, but it does have its own
#     worktree + transcript (#290), so it indexes and resumes like any worker.
#   * a TASK session (#4899) with neither — a hub record's session in a native
#     worktree → key = its record, `T<n>` (@task).
#     A @raw window with no scratch worktree and no record has nothing to index →
#     skipped, exactly as every @raw window was before.
# Panels (dash/plan/backlog — no @issue, no @raw) are never snapshotted.
# Each row also carries the window's IDENTITY (@fleet_id, #1646; col 12): a window
# is "vanished" only when neither its key nor its identity is live any more, so a
# window whose key moved (a rebind, a recycled scratch number) is never recorded
# closed while it runs (issue #4899: the ledger keys on the record and identity,
# not the issue number alone).
#
# Design (mirrors the other single-writer, disk-gated fleet daemons — the cleanup
# daemon it sits beside):
#   for each LIVE fleet session (or the ones named on argv):
#     load its conf; skip if FLEET_LEDGER_WATCH=0
#     acquire a per-REPO LEASE (mkdir, steal-if-stale)      → single-writer (it
#                                                             WRITES the ledger)
#     honor the diskguard GATE (fleet-diskguard.sh --gate)  → never append on a full disk
#     snapshot the live session windows (key/win/worktree/title/summary), keyed by
#       ISSUE for a worker and by SCRATCH SLUG for an @raw one — panels excluded
#     diff vs the durable prior snapshot: for every issue that VANISHED, drive
#       bin/fleet-history.sh record-closed (idempotent — dedups on session-id, so
#       a landed session or a prior tick is never double-recorded)
#     overwrite the snapshot with the fresh one
#
# KEY = ISSUE / SCRATCH SLUG, not session-id: /fleet-handoff cycles a session
# through a fresh session-id in the SAME window (a `/clear`), so keying on
# session-id would emit a spurious row on every handoff. Both chosen keys are the
# window's DURABLE identity — an issue number, or the scratch-<N> slug that names
# its branch AND its worktree — so a row is recorded only when the whole window
# goes away, capturing its FINAL session (the newest transcript in the worktree).
# Trade-off: a kill-then-respawn of the SAME key inside one tick is missed (rare);
# the common hand-close / crash / abandon is caught.
#
# WHY NO gh / LLM: detection is pure tmux snapshot + a local transcript lookup;
# the append is a shell `record-closed` (no gh). So — like the collector — it is
# ON BY DEFAULT for every fleet (opt out per fleet with FLEET_LEDGER_WATCH=0).
#
# NOT a reaper: it RECORDS ONLY (transcript indexing). It never removes a worktree
# or closes an issue — a recorded unlanded session leaves its worktree in place for
# resume; worktree-autoclean/cleanup stay the sole reapers. That matters doubly for
# a scratch: #290's rule is that an experiment is never silently deleted, and this
# daemon only ever writes a ledger row about one.
#
# SCOPE: only fleets that are currently LIVE (own a hub window) are diffed. A
# whole-fleet tmux-server crash is handled by fleet-restore.sh (--if-down resumes
# the windows), not here — so this daemon targets a single window vanishing while
# its fleet stays up (the hand-close / abandon / per-window crash case).
#   Restore interaction: a fleet brought back by fleet-up is hub-only until
#   fleet-restore reopens its work windows. A tick that lands in that brief gap
#   sees those workers "vanished" and records them closed-unlanded — CORRECT if
#   they were abandoned, but if restore then resumes one (same session-id) and it
#   later lands, the landed path appends a second (landed) row for that session.
#   The consequence is cosmetic (two /fleet-history rows for one session; resume
#   picks the newest = the landed one). Left as-is deliberately: the alternatives
#   (dedup the append-only landed path, or suppress recording for a worker-less
#   fleet) each break a legitimate case that matters more.
#
# A PASS OVER A TABLE THAT DID NOT MOVE IS HELD (FLEET_LEDGER_WATCH_HELD: 0 off,
# the default · report · 1; bin/fleet-held-lib.sh). Nearly every pass reads the
# table it read a minute ago and then walks it window by window — a subshell for
# the scratch key, a tmux and more for the window's repo — to write the snapshot
# it wrote a minute ago. With the hold on, the one tmux read also carries each
# window's @repo / @norepo, and the pass ends before the per-window work when
# EVERYTHING that work reads is what the last full pass read:
#   · the window table, byte for byte (the same format, the same one process);
#   · each window's @repo and @norepo — what fleet_window_repo answers from;
#   · the fleet's first repo, and its repo list when a window's repo is the
#     fleet's only one;
#   · the durable snapshot: the file still holds, byte for byte, what that pass
#     wrote (so no key of it can have vanished);
#   · FLEET_LEDGER_WATCH_HELD_SECS (600) have not passed: a full pass at least
#     that often, whatever the table says.
# It is refused — the whole pass as before — while a session window's repo would
# be derived from its worktree's git origin (no @repo yet): that is a read no
# builtin can key. The lease, the sweep of dead passes' files, the log line and
# the exit status of a held pass are the full pass's own; the snapshot file is
# not rewritten with the bytes it already holds. --dry-run is never held. No
# clock decides anything in the per-window work, so the hold carries none but its
# cap. `report` runs the whole pass anyway and counts a would-skip that then
# recorded a vanished window, wrote a different snapshot or stamped a window:
# global/ledger-watch.held-report, logs/held-report.log.
#
# Env knobs (all per-fleet, in $FLEET_CONF_DIR/<session>.conf or global fleet.conf):
#   FLEET_LEDGER_WATCH          0 to disable for this fleet          (default 1/on)
#   FLEET_LEDGER_WATCH_LEASE_TTL lease lifetime, seconds             (default 300)
#   FLEET_DISPATCH_LEASE_DIR    lease dir (shared)    (default ~/.claude/leases)
set -uo pipefail

BIN=${0%/*}; case "$BIN/" in */./*|*/../*|*//*) BIN= ;; /*) [ -d "$BIN" ] || BIN= ;; *) BIN= ;; esac
[ -n "$BIN" ] || { case "$0" in */*) BIN="${0%/*}" ;; *) BIN=. ;; esac; BIN="$(cd "${BIN:-/}" && pwd)"; }
. "$BIN/fleet-job-lib.sh" || exit 1
fleet_job_guard ledger-watch "$@"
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
  fleet_daemon_stamp_tick ledger-watch "$BIN/.."; }

# shellcheck source=/dev/null
. "$BIN/fleet-lib.sh"

DRY=0
ARGV_SESS=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run|-n) DRY=1 ;;
    -h|--help)    sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*)           printf 'fleet-ledger-watch: unknown flag %s\n' "$1" >&2; exit 2 ;;
    *)            ARGV_SESS+=("$1") ;;
  esac
  shift
done

LEASE_TTL="${FLEET_LEDGER_WATCH_LEASE_TTL:-300}"
LEASE_DIR="${FLEET_DISPATCH_LEASE_DIR:-$HOME/.claude/leases}"

# All progress goes to stderr — a daemon's stdout is /dev/null; stderr is the log.
now() { date +%s 2>/dev/null || echo 0; }
log() { printf '%s fleet-ledger-watch: %s\n' "$(date '+%H:%M:%S' 2>/dev/null || echo '--:--:--')" "$*" >&2; }

# --- per-repo lease (single-writer; steal-if-stale) — same shape as the cleanup daemon.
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

# --- watch ONE fleet. Runs in a subshell so its per-fleet conf never leaks. ------
watch_fleet() { (
  sess="$1"
  fleet_load_conf "$sess"
  if [ "${FLEET_LEDGER_WATCH:-1}" = 0 ]; then
    log "$sess: ledger-watch off (FLEET_LEDGER_WATCH=0) — skip"
    exit 0
  fi

  # The fleet's first repo names the lease; every live window is keyed by its own
  # repo below.
  repo=$(fleet_repo_first "$sess")
  [ -z "$repo" ] && { log "$sess: no repo hosted — skip"; exit 0; }
  repo=$(fleet_norm_repo "$repo")
  slug=$(fleet_slug "$repo")

  # tmux socket helper: the daemon has no $TMUX → target the fleet's OWN socket.
  ftmux() { tmux -L "$(fleet_socket "$sess")" "$@"; }

  # Raw window list (PIPE-delimited: tmux < 3.5 mangles a TAB in -F output; a
  # printable '|' survives — same reasoning as fleet-restore.sh's snapshot).
  #   window-id | @issue | @raw | @worktree | pane_current_path | window_name | @origin
  # The hold (see the header): the same read, and behind a line no window can
  # print, each window's repo stamps and whether its repo would have to be worked
  # out (DERIVE: from its worktree's git origin; ONLY: the fleet's only repo).
  lwh=0 lw_x='' lw_now=0 lw_hold=''
  case "${FLEET_LEDGER_WATCH_HELD:-0}" in
    1|report)
      if [ "$DRY" = 0 ] && [ -f "$BIN/fleet-held-lib.sh" ]; then
        # shellcheck source=/dev/null
        . "$BIN/fleet-held-lib.sh"
        lw_now=$(now)
        if fleet_held_begin ledger-watch "$BIN" "$lw_now"; then
          fleet_held_mode_v "$FLEET_LEDGER_WATCH_HELD"; lwh=$_FHELD_MODE
        fi
      fi ;;
  esac
  LW_FMT='#{window_id}|#{@issue}|#{@raw}|#{@worktree}|#{pane_current_path}|#{window_name}|#{@origin}|#{@cc_agent}|#{@cc_launcher_pid}|#{?@codex_identity,#{@codex_identity},#{@codex_pending}}|#{@task}|#{@fleet_id}|#{@cc_model_fixed}|#{@cc_model}|#{@task_line}'
  LW_FMT2='#{window_id}|#{@repo}|#{@norepo}|#{?#{&&:#{||:#{==:#{@raw},1},#{!=:#{@issue},}},#{&&:#{==:#{@repo},},#{!=:#{@norepo},1}}},#{?#{@worktree},DERIVE,ONLY},}'
  if [ "$lwh" != 0 ]; then
    lw_mark="==ledger-watch:$$:$RANDOM$RANDOM=="
    raw=$(ftmux list-windows -t "$sess" -F "$LW_FMT" \; display-message -p -t "$sess" "$lw_mark" \; \
            list-windows -t "$sess" -F "$LW_FMT2" 2>/dev/null)
    case "$raw" in
      *$'\n'"$lw_mark"$'\n'*) lw_x=${raw#*$'\n'"$lw_mark"$'\n'}; raw=${raw%%$'\n'"$lw_mark"$'\n'*} ;;
      *) lwh=0 ;;      # not the two tables: the plain read, the plain pass
    esac
  fi
  [ "$lwh" != 0 ] || raw=$(ftmux list-windows -t "$sess" -F "$LW_FMT" 2>/dev/null)
  # A LIVE fleet always has ≥1 hub window (dash/plan/backlog). An empty read here
  # means the session is gone or tmux glitched — either way do NOT diff (that would
  # false-record still-live workers as closed) and do NOT overwrite the snapshot.
  if [ -z "$raw" ]; then
    log "$sess: no windows read (session gone / transient) — skip tick (snapshot kept)"
    exit 0
  fi

  # Single-writer per REPO: two sessions serving one repo don't double-append.
  lease="$LEASE_DIR/ledgerwatch-$slug.lock"
  me="ledger-watch:$sess:$$@$(hostname -s 2>/dev/null || echo host)"
  if [ "$DRY" = 0 ]; then
    lease_acquire "$lease" "$me" || { log "$sess: another ledger-watcher holds the lease — skip"; exit 0; }
    trap 'lease_release "$lease" "$me"' EXIT
  fi

  # Build the CURRENT snapshot of session windows, keyed by the window's DURABLE
  # key: the NUMERIC @issue for a worker, the `scratch-<N>` slug for an @raw scratch
  # (issue #466). Hub panels carry neither → skipped. Snapshot row (TAB-delimited on
  # disk): key · window-id · worktree · title · summary · origin. The whole point
  # of a snapshot-diff daemon is that the window can't be inspected once it's gone.
  # col 5 (summary) is kept EMPTY: the dash summary cache it was captured from
  # retired in issue #535; the slot stays so a snapshot written before the upgrade
  # still parses (6 columns) across the land→sync window.
  cur=$(fleet_state_dir "$sess")/.ledgerwatch.$$.snap
  cur_keys=$'\n'
  # A pass that died mid-way (its lease went stale and was stolen — killed, or a
  # hung read) left its half-built snapshot behind, one a pass: 260 of them on one
  # login (T695). Each is swept once its writer is gone; ours goes with us.
  for _old in "${cur%/*}"/.ledgerwatch.*.snap; do
    [ -f "$_old" ] || continue
    _pid=${_old##*/.ledgerwatch.}; _pid=${_pid%.snap}
    case "$_pid" in ''|*[!0-9]*) continue ;; esac
    [ "$_pid" = "$$" ] || kill -0 "$_pid" 2>/dev/null || rm -f "$_old"
  done
  if [ "$DRY" = 0 ]; then trap 'rm -f "$cur" "$cur.err"; lease_release "$lease" "$me"' EXIT
  else trap 'rm -f "$cur" "$cur.err"' EXIT; fi
  # --- the hold: nothing the per-window work reads has moved since the last full pass
  if [ "$lwh" != 0 ]; then
    lw_file="$_FHELD_DIR/$sess.read"; lw_snap="${cur%/*}/ledgerwatch.snap"; lw_key='' lw_old=''
    lw_secs="${FLEET_LEDGER_WATCH_HELD_SECS:-600}"; case "$lw_secs" in ''|*[!0-9]*) lw_secs=600 ;; esac
    case "$sess" in ''|*[!A-Za-z0-9@%._-]*) lwh=0 ;; esac
    # everything but the snapshot's bytes; none while a repo must be derived
    case $'\n'"$lw_x"$'\n' in
      *'|DERIVE'$'\n'*) ;;
      *'|ONLY'$'\n'*) lw_key="v1"$'\n'"repo $repo"$'\n'"repos $(fleet_repos "$sess")"$'\n'"--"$'\n'"$raw"$'\n'"--"$'\n'"$lw_x"$'\n'"--"$'\n' ;;
      *) lw_key="v1"$'\n'"repo $repo"$'\n'"repos -"$'\n'"--"$'\n'"$raw"$'\n'"--"$'\n'"$lw_x"$'\n'"--"$'\n' ;;
    esac
  fi
  if [ "$lwh" != 0 ]; then
    [ ! -f "$lw_snap" ] || IFS= read -r -d '' lw_old < "$lw_snap" 2>/dev/null || :
    if [ -n "$lw_key" ] && [ -f "$lw_file" ] && [ -f "$lw_snap" ]; then
      lw_a='' lw_at='' lw_saved=''
      { read -r lw_a lw_at; IFS= read -r -d '' lw_saved; } < "$lw_file" 2>/dev/null || :
      case "$lw_at" in ''|*[!0-9]*) lw_at='' ;; esac
      if [ "$lw_a" = at ] && [ -n "$lw_at" ] && [ "$lw_saved" = "$lw_key$lw_old--ok" ] \
         && [ "$lw_at" -le "$lw_now" ] && [ $(( lw_now - lw_at )) -lt "$lw_secs" ]; then
        if [ "$lwh" = 1 ]; then
          fleet_held_note skipped; fleet_held_carry_out
          log "$sess: no session window vanished since last tick"
          exit 0
        fi
        fleet_held_note would_skip; lw_hold=1
      fi
    fi
    fleet_held_note ran
  fi
  # Repo-qualified keys, however many repos the fleet hosts (issues #790, #1941):
  # two repos can both have a #12 (and a scratch-3), so the snapshot key is
  # `<owner/name>#<key>` and a vanished row is recorded into ITS repo's ledger. A
  # window whose repo is unknown is skipped — never recorded under a guessed repo
  # (a one-repo fleet's unstamped window answers its only repo, fleet_window_repo).
  : > "$cur"
  while IFS='|' read -r wid iss rawf wt cwd wname worigin wagent wowner widentity wtask wfid wmfix wmodel wtline; do
    local_wt="$wt"; [ -z "$local_wt" ] && local_wt="$cwd"   # @worktree, else the pane cwd
    case "$wtask" in T[1-9]*) ;; *) wtask='' ;; esac
    if [ "$rawf" = 1 ]; then
      # @raw SCRATCH: no issue to key on — use the scratch-<N> slug of its worktree
      # (#466). fleet_scratch_key is STRICT, so a @raw window that is not in a real
      # scratch worktree (nothing to index or reconstruct) is skipped, exactly as
      # every @raw window was before — @raw is never keyed by a stray @issue.
      key=$(fleet_scratch_key "$local_wt")
      [ -z "$key" ] && key=$wtask        # a task session with no scratch worktree (#4899)
      [ -z "$key" ] && continue
    else
      case "$iss" in ''|*[!0-9]*) continue ;; esac    # numeric @issue only (skips panels)
      key="$iss"
    fi
    wrepo=$(fleet_window_repo "$sess" "$wid")
    [ -z "$wrepo" ] && continue
    key="$wrepo#${key##*:}"        # a `<slug>:scratch-N` key (#789) → its bare form
    # dedup within a tick: one window ≡ one key — first seen wins.
    case "$cur_keys" in *$'\n'"$key"$'\n'*) continue ;; esac
    fleet_is_fid "$wfid" || wfid=
    smry=""
    # col 6 = @origin (issue #503): captured while live like the title, so
    # a vanished window's history row still carries its spawn provenance.
    # cols 7-9: the agent (a Claude row leaves them empty, read as claude);
    # cols 10-11 (issue #3387): the hub task record (@task) and its words
    # (@task_line); col 12 (#4899): the window's identity (@fleet_id).
    # (a plain Claude row carried no agent columns before #4899 — kept so)
    [ "$wagent" = codex ] || [ -n "$wtask" ] || { wagent='' wowner='' widentity=''; }
    [ -n "$wtask" ] && wtline=$(printf '%s' "$wtline" | tr '\t\r\n\037' '    ') || wtline=''
    # col 13 (task J7BN): the model the session was fixed to (@cc_model_fixed 1 —
    # deepseek[-pro]), only when it has one: every other row byte for byte as before
    wds=''; [ "$wmfix" = 1 ] && case "$wmodel" in deepseek|deepseek-pro) wds=$'\t'$wmodel ;; esac
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s%s\n' "$key" "$wid" "$local_wt" "$wname" "$smry" "$worigin" \
      "$wagent" "$wowner" "$widentity" "$wtask" "$wtline" "$wfid" "$wds" >> "$cur"
    cur_keys="${cur_keys}${key}"$'\n'"${wfid:+fid:$wfid}"$'\n'
  done <<EOF
$raw
EOF

  snap=$(fleet_state_dir "$sess")/ledgerwatch.snap

  # DIFF vs the prior snapshot: every key present LAST tick but gone NOW vanished.
  # Its window closed; unless the ledger already carries that session (a landed row,
  # or a prior closed-unlanded row — record-closed dedups), record it.
  recorded=0; vanished=0
  if [ -f "$snap" ]; then
    # A non-whitespace separator preserves the intentionally empty summary and
    # origin columns. JSON's own control characters are escaped already.
    while IFS=$'\037' read -r p_key p_wid p_wt p_title p_smry p_origin p_agent p_owner p_identity p_task p_tline p_fid p_model; do
      [ -z "$p_key" ] && continue
      case "$cur_keys" in *$'\n'"$p_key"$'\n'*) continue ;; esac   # still live → not vanished
      # …or the same window under another key (its identity, #4899)
      [ -n "$p_fid" ] && case "$cur_keys" in *$'\n'"fid:$p_fid"$'\n'*) continue ;; esac
      # …or cooled (fleet_park_cold.py): its window went, the session did not
      [ -n "$p_fid" ] && [ -f "${FLEET_GATE_DIR:-$FLEET_CONF_DIR/session-gate}/$p_fid/cold.json" ] && continue
      vanished=$((vanished + 1))
      # `<owner/name>#<key>` (#790) → that repo's ledger, bare key.
      p_repo=$repo
      case "$p_key" in *'#'*) p_repo=${p_key%'#'*}; p_key=${p_key##*'#'} ;; esac
      # log label: `#<issue>` for a worker, the bare `scratch-<N>` for a scratch (#466).
      lbl="$p_key"; case "$p_key" in [0-9]*) lbl="#$p_key" ;; esac   # T<n> / scratch-<N> as is
      [ "$p_repo" = "$repo" ] || lbl="$p_repo $lbl"
      if [ "$DRY" = 1 ]; then
        log "$sess: would record closed-unlanded $lbl (win $p_wid, wt ${p_wt##*/})"
        recorded=$((recorded + 1))
        continue
      fi
      # Drive the ledger owner. It resolves transcript-dir + session-id (and the
      # worktree's HEAD sha, so the row survives a later reap) from the worktree,
      # dedups (idempotent); a window with no transcript (a Codex worker, #547) is
      # recorded transcript-less rather than skipped.
      tok=$(bash "$BIN/fleet-history.sh" record-closed 2>"$cur.err" \
              --repo "$p_repo" --session "$sess" --key "$p_key" \
              --worktree "$p_wt" --win "$p_wid" \
              --title "$p_title" --summary "$p_smry" \
              --agent "${p_agent:-claude}" --launcher-pid "${p_owner:-}" --agent-identity "${p_identity:-}" \
              --origin "${p_origin:-}" ${p_task:+--task "$p_task" --task-line "${p_tline:-}"} ${p_model:+--model "$p_model"})
      rcrc=$?
      # nothing on stdout: say what it said on stderr and how it ended (T695 —
      # «record-closed: no output» alone told nobody why scratch-34 was not recorded)
      [ -n "$tok" ] || tok="record-closed: no output (rc $rcrc$(head -n 1 "$cur.err" 2>/dev/null | cut -c1-200 | sed 's/^/: /'))"
      rm -f "$cur.err"
      case "$tok" in
        closed-unlanded*) log "$sess: $tok"; recorded=$((recorded + 1)) ;;
        *)                log "$sess: $lbl — $tok" ;;
      esac
    done < <(tr '\t' '\037' < "$snap")
  fi

  # Overwrite the durable snapshot with the fresh one (atomic). On --dry-run leave
  # the prior snapshot untouched so a real run still sees the same diff.
  if [ "$DRY" = 0 ]; then
    if mv "$cur" "$snap" 2>/dev/null; then lw_moved=1; else lw_moved=''; rm -f "$cur"; fi
  else
    rm -f "$cur"
  fi
  if [ "$lwh" != 0 ]; then
    lw_new=''; [ ! -f "$snap" ] || IFS= read -r -d '' lw_new < "$snap" 2>/dev/null || :
    lw_what=''
    if [ -n "$lw_hold" ]; then   # report: did the pass a hold would have skipped do anything?
      [ "$vanished" -eq 0 ] || lw_what=vanished
      [ "$lw_new" = "$lw_old" ] || lw_what="${lw_what:+$lw_what,}snapshot"
      [ "$(ftmux list-windows -t "$sess" -F "$LW_FMT2" 2>/dev/null)" = "$lw_x" ] || lw_what="${lw_what:+$lw_what,}@repo"
      [ -z "$lw_what" ] || fleet_held_did_work - "$lw_what"
    fi
    # this pass is the next ones' hold — unless it was a would-skip that held
    # (its hold keeps the time of the pass it rests on, as position 1 would)
    if [ -z "$lw_hold" ] || [ -n "$lw_what" ]; then
      if [ -n "$lw_key" ] && [ -n "$lw_moved" ]; then
        printf 'at %s\n%s%s--ok' "$lw_now" "$lw_key" "$lw_new" > "$lw_file" 2>/dev/null || :
      else
        : > "$lw_file" 2>/dev/null || :
      fi
    fi
    fleet_held_carry_out
  fi

  if [ "$vanished" -eq 0 ]; then
    log "$sess: no session window vanished since last tick"
  else
    log "$sess: $vanished vanished → recorded $recorded closed-unlanded row(s)$([ "$DRY" = 1 ] && echo ' (dry-run)')"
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
  log "no fleet sessions found (nothing to watch)$(fleet_wedged_note)"
  exit 0
fi

# Diskguard gate is a MACHINE-WIDE (per-volume) condition, so answer it ONCE per
# tick. Mirrors the other single-writer, disk-gated fleet daemons — don't append
# to a ledger below the floor.
if [ "$DRY" = 0 ] && [ -x "$BIN/fleet-diskguard.sh" ] \
   && ! "$BIN/fleet-diskguard.sh" --gate >/dev/null 2>&1; then
  log "disk gate closed — skipping all fleets this tick"
  exit 0
fi

for s in ${SESSIONS[@]+"${SESSIONS[@]}"}; do
  watch_fleet "$s"
done
# What the passes counted (FLEET_LEDGER_WATCH_HELD): ONE rewrite of the counter
# file a tick, here — a pass counts inside its own subshell and leaves a line.
if [ -s "$FLEET_CONF_DIR/global/ledger-watch.held-report.carry" ] && [ -f "$BIN/fleet-held-lib.sh" ]; then
  # shellcheck source=/dev/null
  . "$BIN/fleet-held-lib.sh"
  if fleet_held_begin ledger-watch "$BIN" 0; then fleet_held_carry_in; fleet_held_flush; fi
fi
exit 0
