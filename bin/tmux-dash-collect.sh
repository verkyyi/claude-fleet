#!/bin/bash
# tmux-dash-collect.sh — background collector for the dash. Owns ALL the slow /
# external status work and writes it to cache files; the dash producer only READS
# these, so the dashboard renders instantly. Run from launchd
# (com.claude-fleet.collect, StartInterval 60s) or a systemd user timer.
# PR status (prmap_<slug>, @prci/@pfg) is NOT written here: its refresher left
# with issue #4899 (a repo with no GitHub gets git's prmap from the cleanup daemon).
# Writes under $C = $TMPDIR/.claude-dash, one directory per fleet (issue #181):
#   global/sessmap        — session<TAB>slug<TAB>repo  (one row per live tmux session)
#   fleets/<slug>/issues  — milestone<TAB>#num<TAB>assignee<TAB>title per repo (gh, ≥90s)
#   fleets/<slug>/labels  — #num<TAB>comma-joined-labels per repo, split from the SAME
#                           issues fetch (no extra gh call). Read by the spawn's
#                           priority read (fleet-lib.sh)
#   fleets/<slug>/parents — child<TAB>parent per repo for sub-issues (issue #335), from
#                           a small separate GraphQL pass (parent isn't in `gh issue
#                           list --json`). Read by fleet-hub-sessions.sh (an EPIC's members)
#   global/git_<key>      — branch<TAB>  per live worktree (budgeted, round-robin —
#                           issue #552). Keyed by a globally-unique worktree path, so it
#                           lives in global/ (not per-fleet) — the reader resolves it
#                           without a slug lookup. Field 2 was a dirty star no reader
#                           ever consumed and is now always empty; see the git phase
#                           below for why `git status` is gone
#   global/collect.git.cursor — the worktree the git phase CLAIMED last; the next tick
#                           resumes after it, so one wedged worktree can't starve the rest
#   global/collect.repoqueue — repo<TAB>slug the sessmap phase resolved, read by the
#                           issues phase. On disk, not in a shell array, because each
#                           phase now runs inside fleet_timebox's subshell and the
#                           phase rotation can reach `issues` in a tick that skipped
#                           `sessmap` (issue #653)
#   global/collect.issues.cursor — repo CLAIMED before its GitHub fetch; after a
#                           timeout the next issues phase resumes after that repo
#   global/banner.cursor — "<socket>TAB<window-id>" the banner phase CLAIMED last among
#                           the non-working windows; the next tick resumes after it
#                           (working windows are scanned first, every tick — #1588)
#   global/collect.phase.cursor — the phase the last tick was TRUNCATED at (whole-tick
#                           budget); the next tick starts there and wraps round, so a
#                           truncated phase waits one round instead of starving. Absent
#                           ⇒ the last tick completed and this one starts at the top
#   global/ctx_<key>      — model<TAB>context-tokens per worktree (every run)
#                           Path-keyed git/ctx entries are pruned from a complete,
#                           nonempty live-worktree inventory in the git phase (#647).
#   global/usage          — token-consumption proxy 5h/7d       (≥300s)
#   global/usage.filecache— per-file raw token sums keyed by (mtime,size) — memoizes
#                           the usage scan so unchanged transcripts aren't re-read
#   global/ratelimit      — last-seen official weekly-% line + epoch (scrape, every run)
#   global/collect.pid    — "pid<TAB>start-epoch" of the running tick (overlap guard, #551)
#   global/collect.heartbeat — key=value: pid/start/phase/phase_ts/phases/over/skipped/
#                           end/dur — the tick's progress + per-phase seconds (last
#                           complete tick), so a slow or wedged phase is visible in one
#                           look (#551). over= names the phases that spent their own
#                           budget and skipped= the ones the whole-tick budget deferred
#                           (#653); fleet-doctor.sh prints both with the slowest phase
#   global/collect.sockets.<pid> — the socket probe's answer, for the length of a tick
#                           (swept on exit)
# Fork budget (bin/collect-forks-selftest.sh): ≤ 125 processes a tick on a quiet login,
# ≤ 310 at 60 session windows — a section costs its box's one job, a phase with nothing
# to do costs none, a session window costs its three git. See run_phase.
# Overlap guard (#551): ONE tick at a time. launchd/systemd never overlap a
# StartInterval job themselves, but a tick can be started by hand / by fleet-up
# while one runs; and a tick wedged on an un-timeboxed `gh` blocked every later
# phase (git/ctx/usage — and, pre-#551, the quota watch) for hours. So: a live
# previous tick younger than FLEET_COLLECT_DEADLINE (600s) ⇒ this one skips; older
# ⇒ it is killed (whole process tree) and superseded.
set -uo pipefail
# The script's own directory from $0 with no process when the path is already normal
# (how the node daemon and the job lock start this) — the same two lines as the
# other periodic scripts. This runs twice a tick, before and after fleet_job_guard's
# re-exec, and was three processes each time.
BIN=${0%/*}; case "$BIN/" in */./*|*/../*|*//*) BIN= ;; /*) [ -d "$BIN" ] || BIN= ;; *) BIN= ;; esac
[ -n "$BIN" ] || BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/fleet-job-lib.sh" || exit 1
fleet_job_guard collect "$@"
[ -f "$BIN/../fleet.conf" ] && . "$BIN/../fleet.conf"
# --- scheduling heartbeat (issue #639) ---------------------------------------
# collect.heartbeat below already proves PROGRESS (phase_ts advances at every
# phase boundary, so a long tick keeps saying it is alive). This stamp proves
# SCHEDULING, which is a different question and the one #639 is about: a tick
# that skips because a younger one holds collect.pid, or bails before its first
# phase, writes no heartbeat at all — yet launchd did spawn it. Stamped before
# every early exit so the two signals can only ever agree upward.
# The source is GUARDED and the stamp is a side errand: liveness instrumentation
# must never be able to kill the daemon it instruments. A half-synced install
# missing the lib then costs this unit its alarm (it reads `never`, which is
# silent by design) instead of costing the fleet the daemon.
# shellcheck source=/dev/null
[ -f "$BIN/fleet-daemon-lib.sh" ] && { . "$BIN/fleet-daemon-lib.sh"
  fleet_daemon_stamp_tick collect "$BIN/.."; }

. "$BIN/fleet-lib.sh"
# shellcheck source=/dev/null
. "$BIN/usage-lib.sh"     # fleet_limit_banner (pure lib, no dispatch)
# (test first: no mkdir process once the directories exist — every tick after the first)
C="${TMPDIR:-/tmp/claude-fleet-$(id -u)}/.claude-dash"; [ -d "$C" ] || mkdir -p "$C"
# Per-fleet cache layout (issue #181): slug-keyed fetches live under fleets/<slug>/
# and machine-wide caches under global/. G is the global bucket.
G="$C/global"; [ -d "$G" ] || mkdir -p "$G"
# Sweep this run's PID-unique temps on exit (across the global/ + fleets/<slug>/
# subdirs now): the per-repo gh fetches only `mv` their temp on success, so a failed
# fetch would otherwise orphan a 0-byte issues.<pid> (and sessmap.<pid>) forever.
# What `find "$C" -maxdepth 3 -name "*.$$" -delete` found, found by the shell's own
# glob (hidden names included, a symlinked directory never entered — find's rules),
# and removed together with our pid file by ONE rm: a tick that leaves nothing
# behind but its pid file used to pay find, cut and rm for it.
collect_exit_sweep() {
  local f par opid='' _r rmf=() rmd=() nullglob=0 dotglob=0
  shopt -q nullglob && nullglob=1; shopt -q dotglob && dotglob=1
  shopt -s nullglob dotglob
  for f in "$C"/*."$$" "$C"/*/*."$$" "$C"/*/*/*."$$"; do
    par=${f%/*}
    while [ "$par" != "$C" ] && [ -n "$par" ]; do
      [ -L "$par" ] && continue 2
      par=${par%/*}
    done
    if [ -d "$f" ] && [ ! -L "$f" ]; then rmd+=("$f"); else rmf+=("$f"); fi
  done
  [ "$nullglob" = 1 ] || shopt -u nullglob; [ "$dotglob" = 1 ] || shopt -u dotglob
  if [ -f "$G/collect.pid" ]; then
    IFS=$'\t' read -r opid _r < "$G/collect.pid" 2>/dev/null || true
    [ "$opid" = "$$" ] && rmf+=("$G/collect.pid")
  fi
  [ "${#rmf[@]}" -eq 0 ] || rm -f -- ${rmf[@]+"${rmf[@]}"} 2>/dev/null
  [ "${#rmd[@]}" -eq 0 ] || rmdir -- ${rmd[@]+"${rmd[@]}"} 2>/dev/null
  return 0
}
trap collect_exit_sweep EXIT
trap 'exit 143' INT TERM   # a supersede's SIGTERM still runs the EXIT trap (temp sweep)
REPO="${FLEET_REPO:-}"
BASE="${FLEET_BASE_BRANCH:-main}"
# The tick's clock: ONE `date`, then bash's own $SECONDS (fleet_now_pin, the daemon
# lib's). `now` printed a fresh `date +%s` — a process, plus the capture around it —
# at every phase boundary and budget check: a dozen a tick before any phase worked.
# Pinned inside one second ($SECONDS read on both sides of the date), so the pinned
# clock IS date's, to the second, for the whole tick; a phase runs in a subshell of
# this shell (same $$), so it reads the same clock. No daemon lib (a half-synced
# install) ⇒ `date` every time, as before.
if command -v fleet_now_pin >/dev/null 2>&1 && command -v _fleet_now_v >/dev/null 2>&1; then
  while :; do _s0=$SECONDS; fleet_now_pin; [ "$_s0" = "$SECONDS" ] && break; done
  # shellcheck disable=SC2154  # _fv_now: _fleet_now_v's result (bin/fleet-daemon-lib.sh)
  now_v() { _fleet_now_v; NOW=$_fv_now; }
else
  now_v() { NOW=$(date +%s); }
fi
now() { now_v; printf '%s\n' "$NOW"; }
# TX / GX: `exec` when tmux / git is a command on PATH and not a shell function, so a
# `$(… tmux …)` capture is ONE process (bash 3.2 forks the capture and then forks
# the command again); empty otherwise, and the capture is what it always was.
TX=''; GX=''
declare -F tmux >/dev/null 2>&1 || { type -P tmux >/dev/null 2>&1 && TX='exec'; }
declare -F git >/dev/null 2>&1 || { type -P git >/dev/null 2>&1 && GX='exec'; }
# ASCII unit separator: the field delimiter for the multi-field `tmux list-windows`
# formats below (a window name can contain anything a tab or colon could, so the
# separator has to be a byte no name carries). Defined HERE, in the head, because
# both the banner and escalate phases read it and the phase rotation (issue #653)
# does not guarantee which of them runs first.
US=$'\x1f'

# utf8_scrub — DROP invalid-UTF-8 byte sequences from stdin (issue #382). A stray
# non-UTF-8 byte in an issue title/milestone (surfaced in the monorepo fleet) makes
# byte-validating ops (cut/sort) abort with "Illegal byte sequence" — both in this
# collector's OWN cut below and in every downstream reader (backlog + dash). Scrub
# the gh fetch here, at the single source, so the issues/labels caches carry clean
# UTF-8 and no consumer ever sees the bad byte. `iconv -c` drops only invalid
# sequences (ASCII tabs/newlines + valid multibyte pass through, so the column/line
# structure is preserved). Fail-open: no iconv ⇒ pass through untouched — the
# reader's LC_ALL=C byte-shuffle ops still tolerate the raw bytes (defense in depth).
if command -v iconv >/dev/null 2>&1; then
  utf8_scrub() { iconv -c -f UTF-8 -t UTF-8; }
else
  utf8_scrub() { cat; }
fi

# Targeted mode (issue #315): `--issues <owner/repo>` refreshes JUST that repo's
# issues/labels cache NOW and exits, skipping the git/ctx/usage/snapshot work of a full 60s
# tick. The collector stays the SINGLE writer of issues_<slug>. Normal (no-arg)
# invocation is byte-for-byte unchanged.
TARGET_ISSUES_REPO=''
while [ "$#" -gt 0 ]; do
  case "$1" in
    --issues) TARGET_ISSUES_REPO="${2:-}"; shift ;;
    -*)       printf 'tmux-dash-collect: unknown flag %s\n' "$1" >&2; exit 2 ;;
    *)        printf 'tmux-dash-collect: unexpected argument %s\n' "$1" >&2; exit 2 ;;
  esac
  shift
done

# atomic_write DEST — stream stdin to a PID-unique temp, then rename into place.
# rename(2) is atomic on one filesystem, so a concurrent reader (the dash) always
# sees either the old file or the complete new one, never a half-written cache.
# The EXIT trap above sweeps any <name>.$$ temp orphaned by a crash mid-write.
atomic_write() {
  local dest="$1" tmp="$1.$$"
  cat > "$tmp" && mv "$tmp" "$dest"
}

# slurp_v FILE → $SLURP: what `$(cat FILE 2>/dev/null)` gave — the whole file less its
# trailing newlines, empty when it is not there — read by the shell. For the
# collector's own one-line state files (cursors, stamps), which hold no NUL.
slurp_v() {
  SLURP=''
  [ -f "$1" ] || return 0
  { IFS= read -r -d '' SLURP < "$1" || true; } 2>/dev/null
  while :; do case "$SLURP" in *$'\n') SLURP=${SLURP%$'\n'} ;; *) break ;; esac; done
}

# cache_key PATH — filesystem-safe, collision-FREE cache key for a worktree path.
# Reversibly escapes the escape char first, then '/' and ' ' to DISTINCT tokens,
# so no two distinct paths ever map to the same git_/ctx_ cache (the old
# tr '/ ' '__' collided '/a b' with '/a/b'). MUST stay byte-identical to the
# reader in bin/tmux-dashboard-rows.sh and the Python encoder further below.
cache_key() {
  local k=${1//_/_u}; k=${k//\//_s}; k=${k// /_w}; printf '%s' "$k"
}

# fetch_issues_for REPO SLUG [FORCE] — the SINGLE issues/labels fetch, shared by the
# per-repo TTL-gated loop below AND the targeted `--issues <repo>` kick
# (issue #315) so the two can never drift on the jq/column contract. FORCE=1
# bypasses the TTL (the kick wants it NOW); else it fetches only when the cache is
# older than GH_TTL. No-op (return) when gh is missing.
#
# ONE fetch, TWO caches. The gh --jq emits a 5-column raw line whose LEADING column
# is the comma-joined labels, FOLLOWED by the historical 4 (milestone, #num,
# assignee, title). Putting the extra column FIRST keeps the title LAST, so a tab
# inside an issue title is absorbed into the title field (harmless) instead of
# shifting the label column and dropping the issue. We then derive:
#   issues_<slug>  — the 4-column backlog (milestone, #num, assignee, title), keeping
#                    its contract EXACTLY (readers `cut`/`read` fields 1-4).
#   labels_<slug>  — #num<TAB>labels for EVERY open issue (fleet-lib.sh).
# Deriving both from one fetch keeps the labels cache zero-extra-token. The raw temp
# is <name>.$$, so the EXIT trap sweeps it if we die mid-split.
# issues_ts_v FILE → $ITS: what `$(cat FILE 2>/dev/null || echo 0)` gave, with no
# process for the two everyday cases — no file (0) and one line of digits.
issues_ts_v() {
  ITS=0
  [ -f "$1" ] || return 0
  ITS=''; { IFS= read -r -d '' ITS < "$1" || true; } 2>/dev/null
  while :; do case "$ITS" in *$'\n') ITS=${ITS%$'\n'} ;; *) break ;; esac; done
  case "$ITS" in ''|*[!0-9]*) ITS=$(cat "$1" 2>/dev/null || echo 0) ;; esac
}
fetch_issues_for() {
  local rp="$1" sg="$2" force="${3:-0}" FD its raw ttl owner name
  ttl="${GH_TTL:-${FLEET_GH_TTL:-90}}"
  # fleets/<slug>/ (issue #181) — fleet_cache_dir's own two lines, no capture
  FD="$FLEET_C/fleets/${sg:-_}"; [ -d "$FD" ] || mkdir -p "$FD" 2>/dev/null
  # The stamp is one line of digits (`now > issues.ts`): read it with the shell. Any
  # other content keeps the old `cat`, so an odd file fails exactly as it did.
  issues_ts_v "$FD/issues.ts"; its=$ITS
  now_v
  [ "$force" = 1 ] || [ $(( NOW - its )) -ge "$ttl" ] || return 0
  command -v gh >/dev/null 2>&1 || return 0
  # A repo not on GitHub has no GitHub backlog to fetch (issue #3600): never gh.
  [ "$(fleet_repo_forge "$rp")" = none ] && return 0
  now_v
  if [ "$force" = 1 ] || [ $(( NOW - its )) -ge "$ttl" ]; then
    raw="$FD/issuesx.$$"
    if gh issue list --repo "$rp" --state open --limit 300 \
      --json number,title,milestone,assignees,labels \
      --jq '.[] | (.labels|map(.name)) as $l | ($l|join(","))+"\t"+(.milestone.title // "· no milestone")+"\t#"+(.number|tostring)+"\t"+((((.assignees|map(.login)|join(","))[0:10]) | if .=="" then "·" else . end))+"\t"+(.title)' \
      2>/dev/null | utf8_scrub > "$raw"; then
      cut -f2-5 "$raw" > "$FD/issues.$$" \
        && mv "$FD/issues.$$" "$FD/issues"
      awk -F'\t' '{n=$3; sub(/^#/,"",n); print n"\t"$1}' "$raw" > "$FD/labels.$$" \
        && mv "$FD/labels.$$" "$FD/labels"
    fi
    rm -f "$raw"
    # parent→child links (issue #335): sub-issues are NOT exposed by the `gh issue
    # list --json` field set (there's no parent field), so fetch them with a tiny
    # SEPARATE GraphQL pass — number + parent.number only, one paginated call per
    # repo per TTL. Best-effort + fail-closed: an old gh, a GraphQL error, or a
    # repo without the sub-issues API just leaves parents_<slug> stale/absent and
    # its readers see no link. Sibling of issues/labels under fleets/<slug>/ (no own .ts —
    # fleet_cache's new-layout fallback serves it exactly like labels). Writes
    # child<TAB>parent for every open issue that HAS a parent; the reader nests a
    # child under its parent row. The <name>.$$ temp is swept by the EXIT trap.
    # Only a parent in THIS repo (issue #1942): an EPIC may span repos, and a member
    # of repo B whose parent is A's #7 must not nest under B's own #7 — numbers
    # repeat across repos. Such a member renders flat in B's backlog.
    owner="${rp%%/*}"; name="${rp#*/}"
    if gh api graphql --paginate \
      -f query='query($owner:String!,$name:String!,$endCursor:String){repository(owner:$owner,name:$name){issues(first:100,states:OPEN,after:$endCursor){pageInfo{hasNextPage endCursor}nodes{number parent{number repository{nameWithOwner}}}}}}' \
      -F owner="$owner" -F name="$name" \
      --jq '.data.repository.issues.nodes[]|select(.parent!=null and ((.parent.repository.nameWithOwner // "")|ascii_downcase) == ("'"$rp"'"|ascii_downcase))|"\(.number)\t\(.parent.number)"' \
      > "$FD/parents.$$" 2>/dev/null; then
      mv "$FD/parents.$$" "$FD/parents"
    else
      rm -f "$FD/parents.$$"
    fi
    now > "$FD/issues.ts"
  fi
}

# Targeted issues kick (issue #315): `--issues <owner/repo>` force-refreshes JUST
# that repo's issues/labels cache and exits — an instant kick,
# skipping all the git/ctx/usage/escalation/snapshot work a full tick does. Placed
# BEFORE the tmux/socket enumeration so it stays cheap.
if [ -n "$TARGET_ISSUES_REPO" ]; then
  _tr=$(fleet_norm_repo "$TARGET_ISSUES_REPO")
  # Bounded as a whole here; inside the tick the issues phase's own box bounds it
  # (a nested box would put gh in its own process group, out of the phase's kill).
  [ -n "$_tr" ] && fleet_timebox 60 fetch_issues_for "$_tr" "$(fleet_slug "$_tr")" 1
  exit 0
fi

# --- heartbeat (issue #551): where the tick is + how long each phase took ---------
# global/collect.heartbeat, key=value lines, rewritten atomically: pid, start, phase
# (the one RUNNING; `done` after the tick), phase_ts, phases ("sessmap=1 issues=12 …"
# — seconds, accumulated as they complete), and end + dur once complete.
# `fleet-doctor.sh` reads it (last tick age, duration, slowest phase); a tick that
# died mid-way leaves phase=<where> with no end=.
#
# WHEN it is written. It used to be rewritten at every phase boundary — fourteen
# `cat` + `mv` pairs behind a pipe, 56 processes a tick, to record phases that took
# no time at all. The file is for two questions: «is the tick alive» (the daemon
# watch: minutes) and «which phase is it in» (the doctor: a wedged or slow phase).
# Neither needs a boundary the tick crossed and left within the same second. So the
# file is written
#   · at the tick's first boundary and at its end, always;
#   · at a boundary when the clock's second has moved since the last write;
#   · from inside a running phase's box once the phase has lasted a second
#     (hb_flush, fleet_timebox_fd's one-second wait) — a phase that hangs is named
#     on disk a second after it starts, with its true start in phase_ts.
# What is on disk is therefore never more than about a second behind the tick, and
# the completed file (phases= with every phase, over=, skipped=, end=, dur=) is byte
# for byte what a write at every boundary left.
HB="$G/collect.heartbeat"; HB_PHASE=''; HB_PHASES=''
now_v; HB_START=$NOW; HB_PHASE_TS=$HB_START
HB_OVER=''      # phases that spent their own budget this tick (issue #653)
HB_SKIP=''      # phases the TICK budget truncated away this tick (issue #653)
HB_BSCAN=''; HB_BTOTAL=''   # banner windows scanned / due this tick (issue #1588)
HB_DIRTY=0; HB_WROTE=-1
hb_write() {   # the heartbeat as it stands, to a PID-unique temp, then renamed (one process: mv)
  { printf 'pid=%s\nstart=%s\nphase=%s\nphase_ts=%s\nphases=%s\n' "$$" "$HB_START" "${HB_PHASE:-done}" "$HB_PHASE_TS" "$HB_PHASES"
    # over=/skipped= are APPENDED keys (issue #653): every reader looks its key up
    # with `sed -n 's/^k=//p'`, so adding lines cannot move an existing one.
    printf 'over=%s\nskipped=%s\n' "$HB_OVER" "$HB_SKIP"
    printf 'banner_scanned=%s\nbanner_total=%s\n' "$HB_BSCAN" "$HB_BTOTAL"
    [ -n "$HB_PHASE" ] || printf 'end=%s\ndur=%s\n' "$HB_PHASE_TS" "$(( HB_PHASE_TS - HB_START ))"; } > "$HB.$$" \
    && mv "$HB.$$" "$HB"
  HB_DIRTY=0; HB_WROTE=$SECONDS
}
hb_flush() { [ "$HB_DIRTY" = 0 ] || hb_write; return 0; }
hb_phase() {  # $1 = the phase now starting ('' = the tick is done)
  local t; now_v; t=$NOW
  [ -n "$HB_PHASE" ] && HB_PHASES="${HB_PHASES}${HB_PHASES:+ }${HB_PHASE}=$(( t - HB_PHASE_TS ))"
  # banner_scanned=/banner_total= (issue #1588): how far the banner phase got —
  # its own progress file, since it ran in the box's subshell.
  if [ "$HB_PHASE" = banner ] && [ -f "$G/collect.banner.prog.$$" ]; then
    read -r HB_BSCAN HB_BTOTAL < "$G/collect.banner.prog.$$" || true
    rm -f "$G/collect.banner.prog.$$"
  fi
  HB_PHASE="$1"; HB_PHASE_TS=$t; HB_DIRTY=1
  if [ -z "$1" ] || [ "$HB_WROTE" -lt 0 ] || [ "$SECONDS" -ne "$HB_WROTE" ]; then hb_write; fi
}
# shellcheck disable=SC2034  # read by fleet_timebox_fd (bin/fleet-lib.sh)
_FLEET_TBX_ONWAIT=hb_flush

# --- every phase has a budget, and so does the whole tick (issue #653) ------------
# The tick is a serial chain of phases, and for a long time only ONE of them had a
# budget. That is a losing game: whichever phase is currently the most expensive
# drags the whole tick past its own 60s StartInterval — launchd does not overlap a
# StartInterval job, so "tick duration" IS the collector's real cadence — and then
# we file an issue for that one phase and box it. #552 boxed `git` (571s → 56s) and
# the very next tick measured:
#
#   dur=454  phases=quotawatch=17 sessmap=12 issues=14 git=126 ctx=34 usage=226 …
#
# i.e. the bottleneck had simply moved to `usage`, which had no budget at all, and
# `runs` advanced once in 514s against a 60s interval. So budget them ALL, the same
# way, and bound their sum:
#
#   1. PER-PHASE — every phase runs under fleet_timebox with its own knob. A phase
#      that blows its budget is killed and the tick CONTINUES; it never takes the
#      rest of the tick down with it.
#   2. WHOLE-TICK — FLEET_COLLECT_TICK_BUDGET bounds the sum. Before each phase the
#      remaining time is checked, and each phase's own budget is CLAMPED to what is
#      left, so the tick cannot overrun by more than the last phase's tail. Without
#      the clamp a phase starting one second before the deadline could still add
#      its full budget on top.
#   3. ROUND-ROBIN — truncation is not starvation. The phase the tick stopped at is
#      parked in global/collect.phase.cursor and the NEXT tick starts there, wrapping
#      round. A tick that completes clears the cursor, so a healthy machine always
#      runs the historical order. Better some caches miss a round than the whole
#      tick drifting away from its interval.
#
# This only works because fleet_timebox measures WALL CLOCK (issue #653 again): it
# used to count `sleep 1` iterations, which under this daemon's (then)
# `ProcessType=Background` tier inflated a 30s budget to 126s — the same factor that
# made the work slow. Ten phases each holding an elastic budget would have been ten
# copies of one bug; see bin/fleet-lib.sh. The unit itself is Standard since #651
# (Background made every fork ~8x dearer — see bin/daemon-processtype-selftest.sh);
# the wall-clock budgets stay, because a Standard job on a loaded box can still lag.
#
# What the budgets COST is the other half (the fork budget, bin/collect-forks-
# selftest.sh). Each of the tick's fourteen sections used to pay thirteen processes
# before its phase did anything: three for `tick_left` (a capture, a capture, a
# date), one for `phase_budget`, six for the heartbeat rewrite and three for the
# box (mkfifo, the job, rm). Now a section pays ONE — the box's job, which is what
# makes it killable — and a phase with nothing to do this tick pays none:
#   · the clock is pinned once (now_v); tick_left and phase_budget_v fill a variable;
#   · the heartbeat is written when it has something to say (above);
#   · every box of the tick shares one FIFO (fleet_timebox_open / fleet_timebox_fd,
#     bin/fleet-lib.sh): same process group, same wall-clock deadline, same
#     kill-and-verify, same 124;
#   · `ph_<name>_idle` (optional, builtins only) is the phase's OWN first «nothing
#     to do» test asked in this shell: rc 0 ⇒ the phase would have returned at once,
#     so no box is started for it. It is still a boundary: phases= lists it at 0.
TICK_BUDGET="${FLEET_COLLECT_TICK_BUDGET:-120}"   # 2x the 60s StartInterval
case "$TICK_BUDGET" in ''|*[!0-9]*) TICK_BUDGET=120 ;; esac
PHASE_CURSOR="$G/collect.phase.cursor"
PHASE_MIN=5     # less headroom than this left in the tick ⇒ don't start a phase at all

# The rotating body, in the order a healthy tick runs them. Rotation is only safe
# because no phase reads shell state another one set THIS tick: the expensive
# handoff (sessmap → issues) goes through global/collect.repoqueue on disk, so
# `issues` works off the last good queue whatever order it is reached in. $SOCKETS
# and the shared helpers are resolved in the head below, before any of them.
PHASE_LIST=(guide sessmap issues git ctx usage scrape banner escalate agentcfg snapshot)
# hubsess (issue #1423) is NOT in the rotating body: it runs in the tick's fixed
# head, right before it (ph_hubsess, below). It exists only with the cross-machine
# hub on (CCQUOTA_FLEET=1) for at least one fleet — read per fleet since #1539
# (fleet_hub_any: a fleet conf's own line wins over the environment); off
# everywhere, the heartbeat's phases= line is exactly what it was.
# views (issue #2763) exists only while a thin client's 看台 is registered here
# (fleet-remote-view.sh attach --thin): it outlives its client for
# FLEET_VIEW_KEEP_SECS, and with no new attach nothing else would take it after.
# (asked only when a row exists: with no remote-views file the awk was a process a
# tick to read a glob that matched nothing)
for _rv in "$FLEET_CONF_DIR"/remote-views/*; do
  [ -e "$_rv" ] || continue
  awk -F '\t' '$3 == "thin" { f = 1; exit } END { exit !f }' "$FLEET_CONF_DIR"/remote-views/* 2>/dev/null \
    && PHASE_LIST+=(views)
  break
done

# phase_budget NAME — seconds. Each has its own knob so one slow phase can be given
# room without loosening the others; the tick budget is the backstop over all of them.
# phase_budget_v leaves it in $PB (no process, but for the banner's window count).
phase_budget_v() {
  case "$1" in
    sockets)    PB="${FLEET_COLLECT_SOCKETS_BUDGET:-20}" ;;
    guide)      PB="${FLEET_COLLECT_GUIDE_BUDGET:-30}" ;;
    sessmap)    PB="${FLEET_COLLECT_SESSMAP_BUDGET:-30}" ;;
    issues)     PB="${FLEET_COLLECT_ISSUES_BUDGET:-45}" ;;
    git)        PB="${FLEET_COLLECT_GIT_BUDGET:-30}" ;;
    ctx)        PB="${FLEET_COLLECT_CTX_BUDGET:-45}" ;;
    usage)      PB="${FLEET_COLLECT_USAGE_BUDGET:-60}" ;;
    scrape)     PB="${FLEET_COLLECT_SCRAPE_BUDGET:-30}" ;;
    banner)     PB=$(banner_budget) ;;
    escalate)   PB="${FLEET_COLLECT_ESCALATE_BUDGET:-30}" ;;
    agentcfg)   PB="${FLEET_COLLECT_AGENTCFG_BUDGET:-20}" ;;
    snapshot)   PB="${FLEET_COLLECT_SNAPSHOT_BUDGET:-30}" ;;
    hubsess)    PB="${FLEET_COLLECT_HUBSESS_BUDGET:-10}" ;;
    views)      PB="${FLEET_COLLECT_VIEWS_BUDGET:-10}" ;;
    *)          PB=30 ;;
  esac
}
phase_budget() { phase_budget_v "$1"; printf '%s' "$PB"; }

# banner_budget — the banner phase scans every window each tick (issue #1588), so its
# budget follows the window count: max(FLEET_COLLECT_BANNER_BUDGET, windows ×
# FLEET_COLLECT_BANNER_PER_WINDOW_MS). The knob keeps its meaning as the FLOOR; a
# fixed 30s was killed in 10 of 29 ticks on a 20-plus-window machine. 0 stays
# "unbudgeted", and no accounts dir (the phase is a no-op) is just the floor.
banner_budget() {
  local base="${FLEET_COLLECT_BANNER_BUDGET:-30}" per="${FLEET_COLLECT_BANNER_PER_WINDOW_MS:-1500}" n=0 sock c b l
  case "$base" in ''|*[!0-9]*) base=30 ;; esac
  case "$per" in ''|*[!0-9]*) per=1500 ;; esac
  if [ "$base" = 0 ] || [ ! -d "${FLEET_ACCOUNTS_DIR:-$FLEET_CONF_DIR/accounts}" ]; then
    printf '%s' "$base"; return 0
  fi
  for sock in ${SOCKETS:-}; do
    # one tmux a socket and the lines counted here (it was a capture, the list's own
    # capture and awk, and a grep)
    c=0
    if fleet_lw_v 'x' tmux -L "$sock" && [ -n "$FLEET_LW_OUT" ]; then
      while IFS= read -r l; do case "$l" in *x*) c=$((c + 1)) ;; esac; done <<EOF_BB
$FLEET_LW_OUT
EOF_BB
    fi
    n=$((n + c))
  done
  b=$(( (n * per + 999) / 1000 ))
  [ "$b" -gt "$base" ] || b="$base"
  printf '%s' "$b"
}

# phase_knob NAME — the env var that tunes it, named in the over-budget line so the
# log says what to change and not just that something was cut off.
phase_knob() {
  case "$1" in
    git) printf 'FLEET_COLLECT_GIT_BUDGET' ;;   # predates the others (issue #552)
    *)   printf 'FLEET_COLLECT_%s_BUDGET' "$(printf '%s' "$1" | tr 'a-z' 'A-Z')" ;;
  esac
}

# tick_left — seconds of the whole-tick budget still unspent (never negative), in $TL.
tick_left() {
  now_v
  TL=$(( TICK_BUDGET - (NOW - HB_START) ))
  [ "$TL" -gt 0 ] || TL=0
}

# run_phase NAME — mark the boundary, run ph_NAME under its (clamped) budget, and
# account for it. Returns 1 when there was no room left in the tick to start it —
# the driver parks the cursor there and stops.
run_phase() {
  local name="$1" b rc=0
  tick_left
  [ "$TL" -lt "$PHASE_MIN" ] && return 1
  phase_budget_v "$name"; b=$PB
  case "$b" in ''|*[!0-9]*) b=30 ;; esac
  [ "$b" -gt "$TL" ] && b="$TL"        # clamp: the tick budget wins
  hb_phase "$name"
  # nothing to do this tick (the phase's own first test, asked here): no box
  if declare -F "ph_${name}_idle" >/dev/null 2>&1 && "ph_${name}_idle"; then return 0; fi
  fleet_timebox_fd "$b" "ph_$name"; rc=$?
  if [ "$rc" = 124 ]; then
    HB_OVER="${HB_OVER}${HB_OVER:+ }$name"
    printf 'fleet-collect: phase %s hit the %ss budget (%s) — killed; the tick runs on (next tick retries it)\n' \
      "$name" "$b" "$(phase_knob "$name")" >&2
    # Optional per-phase postscript: detail only that phase can give (how far its
    # own round-robin got, say). Runs in the PARENT, because the phase's subshell
    # has just been killed and cannot report anything itself.
    command -v "ph_${name}_over" >/dev/null 2>&1 && "ph_${name}_over"
  fi
  return 0
}


# Each fleet runs on its OWN tmux server/socket now (issue #159), so there is no
# single shared server to probe — enumerate the live fleet sockets ONCE and fan
# every tmux query out across them. NB: we do NOT early-exit when the set is empty
# (unlike the old `tmux info` gate): the per-repo issue fetch below still refreshes
# every CONFIGURED repo's cache even with no live fleet, so the backlog has data
# the moment a fleet opens. The tmux-dependent sections (sessmap, git/ctx, capture,
# escalation, snapshot) each iterate $SOCKETS / lw_all and simply no-op when empty.
#
# This is the tick's one PRECONDITION rather than a rotating phase — every tmux
# phase needs it — so it runs in the head and is never skipped. It is still budgeted
# and still shows up in the heartbeat (issue #653): `fleet_sockets` does a
# `tmux has-session` per configured fleet, and a wedged tmux server used to charge
# that silently to whichever phase happened to follow.
#
# On a timeout the PARTIAL list is discarded rather than used. A truncated
# enumeration is not a smaller fleet, it is an incomplete view of the same one, and
# sessmap's write-guard (#203) only protects against an EMPTY map — a partial one
# would publish, dropping live sessions from the dash's session→repo resolution.
# Empty is a state every consumer already handles ("no live fleet"): the guard keeps
# the last good map and the git/ctx caches keep their last values.
#
# ONE probe a tick. The idle gate below used to enumerate the sockets itself (boxed,
# output dropped) and the tick then enumerated them again a few milliseconds later:
# two `tmux has-session` a fleet and two boxes. The enumeration now runs first, once,
# and the gate is handed its count — what the gate's own argument is for. A probe
# that times out still means «work» (a wedged server is a live one), exactly as the
# gate read its own timeout, and the tick then sees no live fleet, exactly as above.
# Its budget is FLEET_COLLECT_SOCKETS_BUDGET (the gate's own probe had
# FLEET_DAEMON_IDLE_PROBE_BUDGET, the same 20 s by default).
# The list comes back through a PID-unique file (swept by the EXIT trap), not a
# capture: the box must run in THIS shell to share the tick's FIFO.
fleet_timebox_open || true
SOCKF="$G/collect.sockets.$$"
# shellcheck disable=SC2329  # invoked by name through the box
ph_sockets() { fleet_sockets > "$SOCKF"; }
phase_budget_v sockets; SOCK_BUDGET=$PB
fleet_timebox_fd "$SOCK_BUDGET" ph_sockets; sock_rc=$?
SOCKETS=''
if [ "$sock_rc" != 124 ] && [ -f "$SOCKF" ]; then
  IFS= read -r -d '' SOCKETS < "$SOCKF" || true
  while :; do case "$SOCKETS" in *$'\n') SOCKETS=${SOCKETS%$'\n'} ;; *) break ;; esac; done
fi

# --- idle gate (issue #1077) ---------------------------------------------------
# No live fleet socket for FLEET_DAEMON_IDLE_AFTER (300s) ⇒ do a full tick only
# once every IDLE_AFTER, not every 60s; a spawn's wake marker or any live socket
# reopens it at once. After the targeted --issues mode (a kick is always
# wanted) and after the scheduling stamp at the top (so a gated tick still proves
# launchd ran it). Guarded like that stamp: a half-synced install without the
# lib just works every tick.
if [ "$sock_rc" != 124 ] && command -v fleet_idle_gate >/dev/null 2>&1; then
  _live=0; for _s in $SOCKETS; do _live=$((_live + 1)); done
  fleet_idle_gate collect "$BIN/.." "$_live" || exit 0
fi

# --- overlap guard (issue #551): one full tick at a time -------------------------
# global/collect.pid holds "pid<TAB>start-epoch" of the running tick. A live
# holder that really IS a collector (pid recycling: verify the command line, never
# trust a bare `kill -0`) younger than FLEET_COLLECT_DEADLINE ⇒ skip this tick, say
# so on stderr (→ logs/collect.launchd.log). Older ⇒ it is wedged: TERM its whole
# process tree (pipeline subshells, a hung gh/python) and take over. The targeted
# `--issues` kick above bypasses this on purpose (short, single writer of its own
# file, and the caller wants it NOW).
kill_tree() {  # TERM <pid> and every descendant (children first is not needed: TERM, not KILL)
  local ps p kids; ps=$(fleet_ps pid=,ppid=) || { kill -TERM "$1" 2>/dev/null; return 0; }
  set -- "$1"
  while [ $# -gt 0 ]; do
    p=$1; shift
    kids=$(printf '%s\n' "$ps" | awk -v p="$p" '$2==p{print $1}')
    kill -TERM "$p" 2>/dev/null
    # shellcheck disable=SC2086  # deliberate word-split: one pid per word
    set -- "$@" $kids
  done
  return 0
}
PIDF="$G/collect.pid"; DEADLINE="${FLEET_COLLECT_DEADLINE:-600}"
opid=''; ots=''
[ -f "$PIDF" ] && IFS=$'\t' read -r opid ots < "$PIDF"
case "$opid" in ''|*[!0-9]*) opid='';; esac
case "$ots"  in ''|*[!0-9]*) ots=0;;   esac
if [ -n "$opid" ] && [ "$opid" != "$$" ] && kill -0 "$opid" 2>/dev/null \
   && ps -o command= -p "$opid" 2>/dev/null | grep -q 'tmux-dash-collect'; then
  now_v; _age=$(( NOW - ots ))
  if [ "$_age" -lt "$DEADLINE" ]; then
    printf 'fleet-collect: skip — tick %s still running (%ss, deadline %ss)\n' "$opid" "$_age" "$DEADLINE" >&2
    exit 0
  fi
  printf 'fleet-collect: tick %s exceeded the %ss deadline (%ss) — killing it and taking over\n' "$opid" "$DEADLINE" "$_age" >&2
  kill_tree "$opid"
fi
now_v; printf '%s\t%s\n' "$$" "$NOW" > "$PIDF"

hb_phase sockets
if [ "$sock_rc" = 124 ]; then
  printf 'fleet-collect: socket enumeration hit the %ss budget (FLEET_COLLECT_SOCKETS_BUDGET) — dropping the partial list; this tick sees no live fleet and every cache keeps its last value\n' \
    "$SOCK_BUDGET" >&2
  SOCKETS=''
fi
# The configured fleets, read once for the tick's head (the row below, the hub
# switch): fleet_each_conf is a glob over the conf dir, and each reader captured
# its own copy.
EACH_CONF=$(fleet_each_conf)
# This login's session count → the machine-level dir every login reads (issue
# #1301): fleet_session_cap_ok's machine-wide tier and fleet-doctor's `machine`
# line add the logins up. Boxed like the socket probe — a wedged server must not
# stall the tick — and only on a clean enumeration, so a dropped list never
# publishes a false 0 (the file just ages; past the stale bound it reads 0 anyway).
# Every tick, whatever else is skipped: the node daemon's idle-login and session
# gates read this row (`held-v1`) and take a row older than 300 s as «unknown».
# fleet_machine_sessions_publish_socks is fleet_machine_sessions_publish for the
# sockets just enumerated — the same row, about forty processes fewer.
if [ "$sock_rc" != 124 ] && command -v fleet_machine_sessions_publish_socks >/dev/null 2>&1; then
  fleet_timebox_fd "$SOCK_BUDGET" fleet_machine_sessions_publish_socks "$SOCKETS" "$EACH_CONF" >/dev/null 2>&1 || true
fi
# lw_all FMT — the per-fleet-socket replacement for the old `tmux list-windows -a
# -F FMT`: run it against every live fleet socket and concatenate. Reuses the
# cached $SOCKETS (no re-probe). Read-only callers use this; writers loop $SOCKETS
# themselves so they hold the -L label to target (see the escalation block).
lw_all() { local s; for s in $SOCKETS; do fleet_lw "$1" tmux -L "$s"; done; }

# First-login recovery is a library operation so isolated socket tests can run
# the exact tick without invoking the collector's GitHub/cache phases.
ph_guide() { fleet_guide_tick "$SOCKETS"; }
# fleet_guide_tick's own first four returns: switched off, no pending marker, already
# onboarded, no live fleet.
# shellcheck disable=SC2329  # invoked as run_phase's "ph_${name}_idle"
ph_guide_idle() {
  [ "${FLEET_ONBOARD:-1}" != 0 ] || return 0
  [ -f "$FLEET_CONF_DIR/global/onboard.pending" ] || return 0
  [ ! -e "$FLEET_CONF_DIR/global/onboarded" ] || return 0
  [ -n "$SOCKETS" ] || return 0
  return 1
}

# python3 powers the context% and usage caches (below). It's a hard dep for
# those, so guard it once with a diagnostic to stderr (StandardErrorPath →
# logs/collect.launchd.log) rather than letting a `command not found` get
# swallowed and leaving those caches silently empty forever.
py_warned=0
have_py3() {
  command -v python3 >/dev/null 2>&1 && return 0
  [ "$py_warned" = 0 ] && printf 'fleet-collect: python3 not found on PATH (%s) — context%% and usage caches will be empty\n' "$PATH" >&2
  py_warned=1
  return 1
}

# gh fetch TTL (issues + PR map). FLEET_GH_TTL in fleet.conf tunes staleness
# vs API chatter; GH_TTL=0 on a one-off run forces a fetch.
GH_TTL="${GH_TTL:-${FLEET_GH_TTL:-90}}"

# --- resolve the repo set from live tmux sessions (multi-fleet) ---
# Each tmux session ≡ one fleet ≡ one repo. Seed the fetch queue with the global
# FLEET_REPO (so its slug'd cache stays fresh even with no live session), then add
# every other repo a live session resolves to. No fleet is "primary": every fleet's
# cache is issues_<slug> only, and no flat mirror is written as any one fleet's copy
# (issue #180). Write sessmap for the read-side producers.
#
# The (repo,slug) queue this builds is handed to the `issues` phase through
# global/collect.repoqueue rather than a shell array (issue #653). Two reasons, and
# both are requirements now: a budgeted phase runs in fleet_timebox's SUBSHELL, so
# an array it built would not survive; and the phase rotation can reach `issues` in
# a tick where `sessmap` was skipped, which the file handles by simply serving the
# last good queue. The queue is derived state, so a stale one is at worst a round
# late — never wrong.
ph_sessmap() {
declare -a Q_REPO Q_SLUG          # unique (repo,slug) fetch queue (indexed arrays; bash 3.2 ok)
SEEN=' '
# Every lookup below lands in a variable (the lib's _v twins): a fleet's repo, a
# slug and a normalized name were a capture each, per session and per repo, every tick.
# shellcheck disable=SC2154  # _fslug _fnr _frr _frv: those twins' results (bin/fleet-lib.sh)
queue() {                          # $1=repo → add once
  local r="$1" s
  [ -z "$r" ] && return
  _fleet_slug_v "$r"; s=$_fslug
  case "$SEEN" in *" $s "*) return;; esac
  SEEN="$SEEN$s "; Q_REPO+=("$r"); Q_SLUG+=("$s")
}
# shellcheck disable=SC2154
[ -n "$REPO" ] && { _fleet_norm_repo_v "$REPO"; queue "$_fnr"; }
SM="$G/sessmap.$$"; : > "$SM"          # PID-unique tmp: safe if two collectors overlap (global bucket, issue #181)
# Fan the session enumeration across every live fleet socket (issue #159): no
# single shared server sees them all now.
for sock in $SOCKETS; do
  for sess in $($TX tmux -L "$sock" list-sessions -F '#{session_name}' 2>/dev/null); do
    fleet_is_view_session "$sess" && continue      # a shell's view of this fleet (#1489)
    _fleet_resolve_repo_for_session_v "$sess"
    # shellcheck disable=SC2154
    r=$_frr
    [ -z "$r" ] && continue
    _fleet_slug_v "$r"
    printf '%s\t%s\t%s\n' "$sess" "$_fslug" "$r" >> "$SM"
    queue "$r"
  done
done
# Sessmap write-guard (issue #203, mirror of the #160 restore-map shrink-guard):
# NEVER let an EMPTY sessmap replace/shadow a non-empty one. If discovery hiccups
# — fleet_sockets momentarily returns nothing (the very #203 regression, or a
# transient tmux) — a 0-row sessmap makes fleet_slug_cached return empty, so
# fleet_cache falls back to a stale flat file and the backlog renders ANOTHER
# repo's issues. So only publish an empty map when there's nothing good to protect.
# smrows FILE → $SMR: how many lines hold anything (what `grep -c .` counted; only
# «any» and «none» are ever asked of it).
smrows() {
  local l; SMR=0
  [ -f "$1" ] || return 0
  while IFS= read -r l || [ -n "$l" ]; do [ -z "$l" ] || SMR=$((SMR + 1)); done 2>/dev/null < "$1"
  return 0
}
smrows "$SM"; new_rows=$SMR
if [ "${new_rows:-0}" -gt 0 ]; then
  mv "$SM" "$G/sessmap"                 # real rows → publish
else
  rm -f "$SM"
  smrows "$G/sessmap"; g_rows=$SMR      # existing new-layout global map
  smrows "$C/sessmap"; l_rows=$SMR      # legacy flat map (fleet_sessmap_file's fallback)
  if [ "${g_rows:-0}" -eq 0 ] && [ "${l_rows:-0}" -gt 0 ]; then
    # An empty global/sessmap would SHADOW the good legacy flat rows (fleet_sessmap_file
    # prefers global/ once it exists) — drop it so the fallback un-shadows and serves
    # the correct repo. A NON-empty global map is always kept as-is.
    rm -f "$G/sessmap"
  fi
  # else: nothing good anywhere (genuinely no live fleet) — leave the map absent so
  # readers show "loading"/empty rather than a wrong-repo flat leftover.
fi

# Prune dead pre-#180 flat mirrors (issue #203): current code writes issues/prmap/
# labels/parents ONLY under fleets/<slug>/ (never the flat $C root), so a leftover
# unsuffixed issues/prmap/labels/parents is a PRE-#180 artifact that fleet_cache's
# degenerate (unresolved-session) fallback would serve as ANOTHER repo's data —
# worse than empty. Remove them so that fallback reads absent → "loading". The flat
# `sessmap` is deliberately NOT pruned: fleet_sessmap_file dual-reads it as the
# cold-start fallback until global/sessmap is populated.
# (each rm only when its target is there: on a healthy machine none is, and this
# block was six processes a tick to remove nothing)
for _stale in issues prmap labels parents; do
  { [ -e "$C/$_stale" ] || [ -L "$C/$_stale" ] || [ -e "$C/$_stale.ts" ] || [ -L "$C/$_stale.ts" ]; } || continue
  rm -f "$C/$_stale" "$C/$_stale.ts" 2>/dev/null || true
done
# The dash summary cache retired with the summary column (issue #535): sweep the
# per-window summary_* files and the summarizer's sumhash/ change-gate dir. Cheap
# (a glob over global/), idempotent, and gone-for-good once nothing writes them.
for _stale in "$G"/summary_*; do
  { [ -e "$_stale" ] || [ -L "$_stale" ]; } || continue
  rm -f "$G"/summary_* 2>/dev/null || true; break
done
{ [ -e "$G/sumhash" ] || [ -L "$G/sumhash" ]; } && { rm -rf "$G/sumhash" 2>/dev/null || true; }

# pin repos with NO live session so their caches stay fresh (a repo you're
# watching but haven't opened; a fleet-up'd-but-closed fleet): FLEET_REPOS list +
# every configured per-fleet conf.
# shellcheck disable=SC2154
for r in ${FLEET_REPOS:-}; do _fleet_norm_repo_v "$r"; queue "$_fnr"; done
while IFS=$'\t' read -r _s cf; do
  [ -f "$cf" ] || continue
  # every repo the fleet hosts (issue #788) — the conf's own + each repos/ overlay
  fleet_repos_v "$_s"
  # shellcheck disable=SC2154
  for r in $_frv; do queue "$r"; done
done <<EOF_SM
$EACH_CONF
EOF_SM

# Publish the queue for the `issues` phase. Same write-guard reasoning as sessmap
# above: never let an empty queue replace a good one — a momentary discovery hiccup
# would otherwise stop every repo's issues cache refreshing until sessmap next
# succeeds.
if [ "${#Q_REPO[@]}" -gt 0 ]; then
  i=0
  while [ "$i" -lt "${#Q_REPO[@]}" ]; do
    printf '%s\t%s\n' "${Q_REPO[$i]}" "${Q_SLUG[$i]}"; i=$((i+1))
  done > "$G/collect.repoqueue.$$" && mv "$G/collect.repoqueue.$$" "$G/collect.repoqueue"
fi
}

# --- per-repo issues (TTL-gated per repo) ---
# NB: PR status is NOT built here (issue #81); its refresher left with #4899.
# The collector only touches issues/git/usage.
# Reads the (repo,slug) queue `sessmap` published (global/collect.repoqueue) —
# see there for why it travels on disk rather than in an array (issue #653).
ISSUES_CURSOR="$G/collect.issues.cursor"
ph_issues() {
  local rp sg cur n i pos=0 idx
  local repos=() slugs=()
  command -v gh >/dev/null 2>&1 || return 0
  [ -f "$G/collect.repoqueue" ] || return 0
  while IFS=$'\t' read -r rp sg; do
    [ -n "$rp" ] && [ -n "$sg" ] || continue
    repos+=("$rp"); slugs+=("$sg")
  done < "$G/collect.repoqueue"
  n=${#repos[@]}; [ "$n" -gt 0 ] || return 0
  # Phase rotation alone (#653) cannot help when the FIRST repo wedges every
  # time this phase runs (#651). Resume after the last attempted repo, just as
  # the git phase resumes after a wedged worktree. Store identity rather than an
  # index so queue insertion/removal/reordering is harmless.
  slurp_v "$ISSUES_CURSOR"; cur=$SLURP
  for ((i = 0; i < n; i++)); do
    [ "${repos[$i]}" = "$cur" ] && { pos=$(( (i + 1) % n )); break; }
  done
  for ((i = 0; i < n; i++)); do
    idx=$(( (pos + i) % n ))
    rp="${repos[$idx]}"; sg="${slugs[$idx]}"
    # Persist BEFORE either gh call: a killed phase cannot write its cursor
    # afterwards. TTL and targeted --issues refresh semantics remain unchanged.
    # (a redirect and one mv; it was a pipe into cat + mv, four processes a repo)
    printf '%s' "$rp" > "$ISSUES_CURSOR.$$" && mv "$ISSUES_CURSOR.$$" "$ISSUES_CURSOR"
    fetch_issues_for "$rp" "$sg" 0
  done
  rm -f "$ISSUES_CURSOR"   # complete round: healthy ticks keep historical order
}
# Nothing to fetch and nothing to tidy: no gh, no queue — the phase's own first two
# returns — or every queued repo's cache is inside its TTL (the test
# fetch_issues_for opens with), its cache dir is there and no cursor is left from an
# interrupted round. Then the phase would have claimed each repo in the cursor,
# fetched nothing and removed the cursor again: four processes a repo for no change
# on disk. Anything else — a due repo, a leftover cursor, an odd stamp — runs it.
# shellcheck disable=SC2329  # invoked as run_phase's "ph_${name}_idle"
ph_issues_idle() {
  local rp sg ttl
  command -v gh >/dev/null 2>&1 || return 0
  [ -f "$G/collect.repoqueue" ] || return 0
  [ ! -e "$ISSUES_CURSOR" ] || return 1
  ttl="${GH_TTL:-${FLEET_GH_TTL:-90}}"
  case "$ttl" in ''|*[!0-9]*) return 1 ;; esac
  now_v
  while IFS=$'\t' read -r rp sg; do
    [ -n "$rp" ] && [ -n "$sg" ] || continue
    [ -d "$FLEET_C/fleets/$sg" ] && [ -f "$FLEET_C/fleets/$sg/issues.ts" ] || return 1
    issues_ts_v "$FLEET_C/fleets/$sg/issues.ts"
    case "$ITS" in ''|*[!0-9]*) return 1 ;; esac
    [ $(( NOW - ITS )) -lt "$ttl" ] || return 1
  done < "$G/collect.repoqueue"
  return 0
}
# shellcheck disable=SC2329  # invoked as run_phase's "ph_${name}_over"
ph_issues_over() {
  printf 'fleet-collect: issues kept unfinished caches; next tick resumes after %s\n' \
    "$(cat "$ISSUES_CURSOR" 2>/dev/null)" >&2
}

# No flat issues mirror is written (issue #180 — all fleets equal, no primary):
# every reader routes through fleet_cache, which returns issues_<slug> for a
# resolved fleet and only falls back to the un-slug'd name during cold start.

# --- git per live worktree (every run) — BUDGETED + round-robin (issue #552) ------
# This phase was the tick's sinkhole. One `git status --porcelain` on a
# acme-monorepo worktree held the loop for 4m42s, and with ~15 such worktrees
# live the phase alone ran minutes. launchd does NOT overlap a StartInterval job,
# so a tick longer than its own 60s interval degrades the collector's REAL cadence
# to "one tick's duration" — measured at 5.3 min between runs, which is why the
# dash could show a two-hours-stale world (#636). Three changes fix it:
#
#   1. NO `git status`. The dirty column (✱) this loop used to compute is read by
#      NOTHING: tmux-dashboard-rows.sh takes field 1 (`read -r branch _`). So the most expensive call per worktree —
#      a full working-tree scan of a large monorepo — produced a value nobody
#      consumed. The on-disk format is unchanged (branch<TAB>, field 2 now always
#      empty = byte-identical to what a clean worktree already wrote), so no reader
#      moves. A future reader that wants dirtiness back must fetch it INSIDE the
#      budget below, never as an un-timeboxed call here.
#   2. A WALL-CLOCK BUDGET around the whole phase (FLEET_COLLECT_GIT_BUDGET, 30s).
#      Around the whole phase, not each call: fleet_timebox polls at 1s, so
#      per-call it puts a 1s FLOOR on ~50 calls (measured: 53s for a scan whose
#      real work is ~1.5s). One box costs ~1s a tick and still kills the tree.
#      The box is now applied by run_phase like every other phase's (issue #653) —
#      this phase stopped being the only budgeted one. FLEET_COLLECT_GIT_BUDGET is
#      unchanged and still the knob; it is read through phase_budget.
#   3. ROUND-ROBIN, so the budget cannot starve anyone. The cursor
#      (global/collect.git.cursor) is stamped with a worktree BEFORE its git work
#      and the next tick resumes at the one AFTER it — a worktree that wedges is
#      retried once per rotation instead of eating every tick's budget, and the
#      worktrees behind it still refresh.
#
# A worktree slower than FLEET_COLLECT_GIT_SLOW (10s) is named on stderr (→
# logs/collect.launchd.log): the heartbeat only carries the phase total.
GIT_SLOW="${FLEET_COLLECT_GIT_SLOW:-10}"
GIT_CURSOR="$G/collect.git.cursor"
GIT_DONE="$G/collect.git.done.$$"   # how far the scan got; read back after the box
                                    # (it runs in fleet_timebox's subshell, so a
                                    # counter variable would not survive). The $$
                                    # suffix puts it in the EXIT trap's sweep.
# shellcheck disable=SC2329  # invoked as run_phase's "ph_$name", not by name
ph_git() {
  local p n i pos=0 cur key branch ab behind ahead s0 d sock snapshot have
  local inventory='' complete=1
  local -a paths; paths=()
  # Keep every socket's result: lw_all's last exit status cannot prove that an
  # earlier fleet answered. A failed/empty view may still refresh known paths,
  # but it must never authorize deleting another fleet's caches (#647).
  # One process a socket (fleet_lw_v: tmux itself, the filter in builtins) and one
  # for the sort; the read was seven and the sort three.
  for sock in $SOCKETS; do
    if fleet_lw_v '#{pane_current_path}' tmux -L "$sock"; then
      snapshot=$FLEET_LW_OUT
      [ -n "$snapshot" ] || complete=0
      inventory="${inventory}${snapshot}"$'\n'
    else
      complete=0
    fi
  done
  [ -n "$inventory" ] || return 0     # no live socket: no path, nothing below would run
  # the same bytes on sort's stdin: the here-string puts back the newline cut off here
  inventory=$(LC_ALL=C exec sort -u <<< "${inventory%$'\n'}") || return 0
  while IFS= read -r p; do
    case "$p" in /*) paths+=("$p") ;; *) complete=0 ;; esac
  done <<< "$inventory"
  n=${#paths[@]}; [ "$n" -gt 0 ] || return 0
  # Prune BEFORE the budgeted git work: this is the full live list, not just the
  # worktrees the rotation manages to visit. One Python pass avoids a fork per
  # cache. Missing Python or any uncertainty keeps the previous caches intact.
  if [ "$complete" = 1 ] && [ "$sock_rc" = 0 ] && have_py3; then
    python3 - "$G" ${paths[@]+"${paths[@]}"} <<'PY'
import os, sys
root = sys.argv[1]
keys = {p.replace('_', '_u').replace('/', '_s').replace(' ', '_w') for p in sys.argv[2:]}
with os.scandir(root) as entries:
    for entry in entries:
        # Absolute path keys start with _s. In particular, ctx_codex_* belongs
        # to native session identities, not this worktree inventory.
        if not entry.name.startswith(('git__s', 'ctx__s')):
            continue
        key = entry.name[4:]
        if key in keys:
            continue
        # Preserve live entries' atomic-write temporaries as well as their data.
        stem, dot, suffix = key.rpartition('.')
        if dot and stem in keys and suffix.isdigit():
            continue
        try:
            if entry.is_file(follow_symlinks=False):
                os.unlink(entry.path)
        except OSError:
            pass  # A cache disappearing or being unreadable cannot stop refresh.
PY
  fi
  # Resume just AFTER the worktree the last tick was working on (the cursor names
  # the one it CLAIMED, which is the one that wedged if the budget blew).
  slurp_v "$GIT_CURSOR"; cur=$SLURP
  if [ -n "$cur" ]; then
    i=0
    while [ "$i" -lt "$n" ]; do
      [ "${paths[$i]}" = "$cur" ] && { pos=$(( (i + 1) % n )); break; }
      i=$((i+1))
    done
  fi
  # per-worktree timing off $SECONDS with no `date` fork (bash builtin). Read as a
  # difference, never reset: the tick's pinned clock counts on the same variable.
  i=0
  while [ "$i" -lt "$n" ]; do
    p="${paths[$(( (pos + i) % n ))]}"; i=$((i+1))
    printf '%s' "$p" > "$GIT_CURSOR"    # claim BEFORE the work: a wedge rotates back
    printf '%s' "$i" > "$GIT_DONE"
    s0=$SECONDS
    # Three git a worktree and nothing else: the two captures exec git in their own
    # subshell ($GX), the key is built here, and the cache is renamed into place only
    # when the branch line CHANGED — a worktree whose branch and ahead/behind are
    # what the cache holds costs no write (it was a pipe into cat + mv, every
    # worktree, every tick). An unchanged cache keeps its old mtime; no reader asks
    # for it (tmux-dashboard-rows.sh reads field 1).
    if git -C "$p" rev-parse --git-dir >/dev/null 2>&1; then
      key=${p//_/_u}; key=${key//\//_s}; key=${key// /_w}     # cache_key, inline
      branch=$($GX git -C "$p" rev-parse --abbrev-ref HEAD 2>/dev/null)
      ab=$($GX git -C "$p" rev-list --left-right --count "$BASE...HEAD" 2>/dev/null)
      # "<behind>\t<ahead>" → two ints with no awk fork (2 per worktree, every tick)
      behind=0; ahead=0
      case "$ab" in *[0-9]*) behind=${ab%%[!0-9]*}; ahead=${ab##*[!0-9]} ;; esac
      [ "$ahead"  != 0 ] && branch="$branch+$ahead"
      [ "$behind" != 0 ] && branch="$branch-$behind"
      have=$'\n'   # never a branch line: a missing or unreadable cache is always written
      [ -f "$G/git_$key" ] && [ ! -L "$G/git_$key" ] && { IFS= read -r -d '' have < "$G/git_$key" || true; } 2>/dev/null
      [ "$have" = "$branch"$'\t' ] \
        || { printf '%s\t' "$branch" > "$G/git_$key.$$" && mv "$G/git_$key.$$" "$G/git_$key"; }
    fi
    d=$(( SECONDS - s0 ))
    [ "$d" -ge "$GIT_SLOW" ] && printf 'fleet-collect: git took %ss on %s\n' "$d" "$p" >&2
  done
  return 0
}
# ph_git_over — run_phase calls ph_<name>_over (when defined) after a phase spends
# its budget, for detail only that phase can give. The generic line names the phase
# and the budget; this adds how far the rotation got, which is what tells you a
# wedged worktree is being retried once per rotation rather than eating every tick.
# shellcheck disable=SC2329  # invoked as run_phase's "ph_${name}_over", not by name
ph_git_over() {
  printf 'fleet-collect: git covered %s worktree(s) — the rest keep last tick'\''s branch; next tick resumes after %s\n' \
    "$(cat "$GIT_DONE" 2>/dev/null || echo 0)" "$(cat "$GIT_CURSOR" 2>/dev/null)" >&2
  rm -f "$GIT_DONE"
}

# --- per-window context tokens (every run): newest transcript's last-turn input+cache ---
# Claude Code writes transcripts to ~/.claude/projects/<cwd-slug>/*.jsonl; the last
# assistant turn's input+cache tokens = the conversation's current context weight.
# NB: paths passed as ARGV, not stdin — stdin is the heredoc script (can't be both).
# Gather paths into an ARRAY (not a word-split string) so a path containing a
# space stays a single argv entry end-to-end. Guard the length for bash 3.2,
# where "${arr[@]}" on an empty array trips `set -u`. $$ lets Python suffix its
# temp files so the EXIT trap can sweep any it orphans.
ph_ctx() {
local p rows sock seen
if have_py3 && [ -f "$BIN/fleet-codex-session.py" ]; then
  # Exact Codex session identity; Claude's cwd cache below is never consumed by
  # a Codex row. JSON is last, so pipes/spaces inside paths remain untouched.
  # The same rows on its stdin — one tmux a socket, fed from here (it was a subshell
  # around lw_all's capture, tmux and awk a socket, behind a pipe).
  rows=''
  for sock in $SOCKETS; do
    fleet_lw_v '#{session_name}|#{window_id}|#{@cc_agent}|#{@cc_launcher_pid}|#{@codex_identity}' tmux -L "$sock" || continue
    [ -n "$FLEET_LW_OUT" ] && rows="$rows$FLEET_LW_OUT"$'\n'
  done
  if [ -n "$rows" ]; then python3 "$BIN/fleet-codex-session.py" collect --cache "$G" <<< "${rows%$'\n'}"
  else python3 "$BIN/fleet-codex-session.py" collect --cache "$G" < /dev/null; fi
fi
# Each distinct pane path once (the python below writes one cache a path, so their
# order never mattered): told apart here, byte for byte, where it was a sort.
CTX_PATHS=(); seen=$'\n'
for sock in $SOCKETS; do
  fleet_lw_v '#{pane_current_path}' tmux -L "$sock" || continue
  [ -n "$FLEET_LW_OUT" ] || continue
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    case "$seen" in *$'\n'"$p"$'\n'*) continue ;; esac
    seen="$seen$p"$'\n'; CTX_PATHS+=("$p")
  done <<EOF_CTX
$FLEET_LW_OUT
EOF_CTX
done
if [ "${#CTX_PATHS[@]}" -gt 0 ] && have_py3; then
python3 - "$G" "$$" ${CTX_PATHS[@]+"${CTX_PATHS[@]}"} <<'PY'
import json, glob, os, sys, re
C=sys.argv[1]; pid=sys.argv[2]   # C = the global/ cache bucket (ctx_<key> lives here)
for path in sys.argv[3:]:
    if not path: continue
    slug=re.sub(r'[/._]', '-', path)
    files=sorted(glob.glob(os.path.expanduser(f'~/.claude/projects/{slug}/*.jsonl')),
                 key=os.path.getmtime, reverse=True)
    if not files: continue
    ctx=0; model=''
    try: lines=open(files[0], errors='ignore').readlines()[-250:]
    except OSError: continue
    for line in lines:
        if '"usage"' not in line: continue
        try: d=json.loads(line)
        except: continue
        m=d.get('message') or {}; u=m.get('usage')
        if u and d.get('type')=='assistant':
            ctx=u.get('input_tokens',0)+u.get('cache_read_input_tokens',0)+u.get('cache_creation_input_tokens',0)
            model=m.get('model','') or model
    # cache key: keep byte-identical to cache_key() in the shell above
    key=path.replace('_','_u').replace('/','_s').replace(' ','_w')
    tmp=f'{C}/ctx_{key}.{pid}'
    with open(tmp,'w') as fh: fh.write(f'{model}\t{ctx}')  # model<TAB>context-tokens
    os.replace(tmp, f'{C}/ctx_{key}')                     # atomic: readers never see a partial cache
PY
fi
}

# --- token-usage proxy (≥300s): sum across ALL session transcripts, 5h + 7d ---
# The official rate-limit % is not exposed by any API, so this is a local proxy
# over Claude's official limit windows (rolling 5h + 7d), weighted like limits
# meter: output heavy, cache-read light.
#
# Memoized per file: ~/.claude/projects/ grows unbounded (thousands of *.jsonl,
# 1GB+), and re-parsing every in-window transcript each tick costs seconds — yet
# steady-state almost none of them changed. So cache each file's RAW per-file
# token sums keyed by (mtime,size) in $C/usage.filecache; on the next tick reuse
# the cached sums for any file whose (mtime,size) is unchanged and only re-read
# the handful actively being appended. Bucketing into 5h/7d is still done by file
# mtime (a cached-mtime-vs-cutoff compare, no re-read) exactly as before, so the
# rolling cutoffs still move correctly. Weighting is linear, so summing raw tokens
# per file then weighting is identical to weighting per line: warm == cold output.
#
# The scan CHECKPOINTS that memo cache as it goes (issue #653), which is what makes
# it safe to put a budget on this phase at all. This was the tick's biggest
# unbudgeted block — 226s measured, against 0.2s for the same glob+stat at
# foreground priority — and it is otherwise all-or-nothing: a killed scan would
# throw away everything it read, so a budget smaller than one full scan would mean
# the usage cache NEVER refreshed rather than refreshing late. Writing the per-file
# sums out periodically makes progress monotone instead: each tick starts warmer
# than the last and the scan converges. The checkpoint MERGES over the previous
# cache rather than replacing it (a partial `new` would prune every file the scan
# had not reached yet, which is the memo it is trying to keep), so pruning of
# vanished / >7d files still only happens on a pass that completes.
#
# The AGGREGATE is still written only on a complete pass. A partial 5h/7d sum is not
# a stale number, it is a WRONG-LOW one, and this feeds the account rotation
# decisions (FLEET_ACCOUNT_WARN_PCT / FLEET_ACCOUNT_CEILING) — under-reporting usage
# there is worse than reporting it a few minutes late.
# The aggregate is younger than its 300 s: the phase's own gate, asked in the tick's
# shell (4 ticks in 5). An unreadable or odd stamp runs the phase as before.
# shellcheck disable=SC2329  # invoked as run_phase's "ph_${name}_idle"
ph_usage_idle() {
  [ -f "$G/usage.ts" ] || return 1
  slurp_v "$G/usage.ts"
  case "$SLURP" in ''|*[!0-9]*|0?*) return 1 ;; esac
  now_v
  [ $(( NOW - SLURP )) -lt 300 ]
}
ph_usage() {
local uts
uts=$(cat "$G/usage.ts" 2>/dev/null || echo 0)
if [ $(( $(now) - uts )) -ge 300 ] && have_py3; then
  python3 - "$G/usage" "$$" <<'PY'
import json, glob, os, sys, time
out=sys.argv[1]; pid=sys.argv[2]; t=time.time()
cachef=out+'.filecache'                                # $C/usage.filecache
w={'5h':t-5*3600, '7d':t-7*86400}
agg={k:0.0 for k in w}
# load prior per-file cache (path -> {mtime,size,tok:[out,in,cc,cr]}); tolerate any corruption
try:
    old=json.load(open(cachef))
    if not isinstance(old, dict): old={}
except Exception:
    old={}
new={}                                                 # rebuilt fresh → prunes vanished / >7d files
ckpt=cachef+'.'+pid                                    # checkpoint temp (swept by the EXIT trap)
def checkpoint():
    # Merge over the prior cache: `new` is partial mid-scan, and writing it alone
    # would drop the memo for every file not yet visited.
    try:
        merged=dict(old); merged.update(new)
        with open(ckpt,'w') as fh: json.dump(merged, fh)
        os.replace(ckpt, cachef)
    except Exception:
        pass                                           # a checkpoint is an optimisation, never a failure
last_ck=time.time()
for f in glob.glob(os.path.expanduser('~/.claude/projects/*/*.jsonl')):
    if time.time()-last_ck >= 10:                      # ~every 10s of wall clock
        checkpoint(); last_ck=time.time()
    try: st=os.stat(f)
    except OSError: continue
    mt=st.st_mtime
    if mt < w['7d']: continue
    ent=old.get(f)
    if ent and ent.get('mtime')==mt and ent.get('size')==st.st_size:
        tot=ent['tok']                                 # unchanged → reuse cached raw sums, no open()
    else:
        tot=[0,0,0,0]                                  # output / input / cache_creation / cache_read
        try: fh=open(f, errors='ignore')
        except OSError: continue
        with fh:
            for line in fh:
                if '"usage"' not in line: continue     # fast-path prefilter (kept)
                try: d=json.loads(line)
                except: continue
                m=d.get('message') or {}; u=m.get('usage')
                if not u or d.get('type')!='assistant': continue
                tot[0]+=u.get('output_tokens',0)
                tot[1]+=u.get('input_tokens',0)
                tot[2]+=u.get('cache_creation_input_tokens',0)
                tot[3]+=u.get('cache_read_input_tokens',0)
    new[f]={'mtime':mt,'size':st.st_size,'tok':tot}
    tok=tot[0]*1.0 + tot[1]*0.25 + tot[2]*0.25 + tot[3]*0.02
    for k,cut in w.items():
        if mt>=cut: agg[k]+=tok
def fmt(n):
    n=int(n)
    return f"{n/1e6:.1f}M" if n>=1e6 else (f"{n/1e3:.0f}k" if n>=1e3 else str(n))
tmp=f'{out}.{pid}'
with open(tmp,'w') as fh: fh.write(f"5h {fmt(agg['5h'])} · 7d {fmt(agg['7d'])}")
os.replace(tmp, out)                                   # atomic: readers never see a partial cache
ctmp=f'{cachef}.{pid}'
with open(ctmp,'w') as fh: json.dump(new, fh)          # the COMPLETE pass: `new` alone, so it prunes
os.replace(ctmp, cachef)                               # atomic: overlapping collectors can't corrupt it
PY
  now > "$G/usage.ts"
fi
}

# --- opportunistic scrape of the official weekly-% line (every run) ---
# If any session happens to print "N% of your weekly limit", capture it.
# tolerant by design: grep exits 1 when no session shows the line (the common
# case) — that non-zero pipeline status is intentionally discarded; only the
# captured $line matters.
#
# ONE tmux client a socket captures every window (`capture-pane … \; capture-pane …`,
# the windows in the same order) where each window was a client of its own. tmux
# stops a command sequence at the first command that fails — a window that closed
# between the list and its capture — so a sequence that does not exit 0 is followed
# by the old loop, window by window, for that socket: what the sequence printed
# before it stopped is then printed again, in order, and since only the LAST match
# is kept the answer is the old loop's.
ph_scrape() {
local line sock w
local -a cap
line=$(for sock in $SOCKETS; do
  fleet_lw_v '#{session_name}:#{window_index}' tmux -L "$sock" || continue
  cap=()
  for w in $FLEET_LW_OUT; do
    [ "${#cap[@]}" -eq 0 ] || cap+=(';')
    cap+=(capture-pane -p -S -600 -t "$w")
  done
  [ "${#cap[@]}" -gt 0 ] || continue
  tmux -L "$sock" ${cap[@]+"${cap[@]}"} 2>/dev/null && continue
  for w in $FLEET_LW_OUT; do
    tmux -L "$sock" capture-pane -p -S -600 -t "$w" 2>/dev/null
  done
done | grep -aoE "[0-9]+% of your (weekly|[0-9]+-hour) limit[^│]*" | tail -1)
if [ -n "$line" ]; then now_v; printf '%s\t%s' "$NOW" "$line" > "$G/ratelimit.$$" && mv "$G/ratelimit.$$" "$G/ratelimit"; fi
}

# --- per-model limit banners (every run) ---
# When a window running under a registered account shows a PER-MODEL cap banner
# ("hit your Fable 5 limit"), switch it to the fallback model in place (#524/#569).
# A subscription banner is the pool's to act on (T546). Verify the process token
# against the pool and heal @cc_account before attributing a banner (#511).
# No-op unless accounts are registered — so single-account installs skip it.
# shellcheck disable=SC2329  # invoked as run_phase's "ph_${name}_idle"
ph_banner_idle() { [ ! -d "${FLEET_ACCOUNTS_DIR:-$FLEET_CONF_DIR/accounts}" ]; }
ph_banner() {
local sock wid win acct repair row working i n pos cur scanned=0 total
local -a hot cold order
hot=(); cold=(); order=()
[ -d "${FLEET_ACCOUNTS_DIR:-$FLEET_CONF_DIR/accounts}" ] || return 0
# One verified-row list for the whole phase (issue #1588), so it can be ORDERED and
# COUNTED before any window is scanned: `working` windows first (hot), the rest in
# a rotation that resumes after global/banner.cursor (cold) — the git phase's
# round-robin shape. A tick the budget cuts short costs the windows it did not
# reach ONE tick, never a starve: the next one starts where this one stopped.
for sock in $SOCKETS; do
  working=" $(fleet_lw '#{?#{==:#{@claude_state},working},#{window_id},}' tmux -L "$sock" | tr '\n' ' ') "
  while IFS=$'\t' read -r wid win acct repair; do
    [ -n "$acct" ] || continue
    row="$sock"$'\t'"$wid"$'\t'"$win"$'\t'"$acct"$'\t'"$repair"
    case "$working" in *" $wid "*) hot+=("$row") ;; *) cold+=("$row") ;; esac
  done < <(bash "$BIN/fleet-account-truth.sh" --socket "$sock")
done
n=${#cold[@]}; pos=0
cur=$(cat "$G/banner.cursor" 2>/dev/null)
if [ -n "$cur" ]; then
  i=0
  while [ "$i" -lt "$n" ]; do
    row="${cold[$i]}"
    # the row's first two fields against the cursor's two, no cut (a cursor that is
    # not exactly `<socket>TAB<window id>` matches nothing, as before)
    case "$cur" in
      *$'\t'*$'\t'*) ;;
      *$'\t'*) case "$row" in "$cur"$'\t'*) pos=$(( (i + 1) % n )); break ;; esac ;;
    esac
    i=$((i+1))
  done
fi
order=(${hot[@]+"${hot[@]}"})
i=0
while [ "$i" -lt "$n" ]; do order+=("${cold[$(( (pos + i) % n ))]}"); i=$((i+1)); done
total=${#order[@]}
# "scanned total", read back for the heartbeat (banner_scanned=/banner_total=) and
# by ph_banner_over — this runs in fleet_timebox's subshell, so a counter variable
# would not survive a kill. The $$ suffix puts it in the EXIT trap's sweep.
printf '%s %s' 0 "$total" > "$G/collect.banner.prog.$$"
i=0
while [ "$i" -lt "$total" ]; do
  IFS=$'\t' read -r sock wid win acct repair <<< "${order[$i]}"
  # A cold window is CLAIMED before its scan, so one that wedges is passed over by
  # the next tick's rotation instead of eating its budget again.
  [ "$i" -ge "${#hot[@]}" ] && printf '%s\t%s' "$sock" "$wid" > "$G/banner.cursor"
  banner_scan_one "$sock" "$wid" "$win" "$acct" "$repair"
  i=$((i+1)); scanned=$i
  printf '%s %s' "$scanned" "$total" > "$G/collect.banner.prog.$$"
done
return 0
}

# banner_scan_one SOCK WID PANE ACCT REPAIR — one verified window of the banner phase.
banner_scan_one() {
local sock="$1" wid="$2" win="$3" acct="$4" repair="$5"
local banner kind lm fb muntil mig msw mk muntilt
  # Target the exact pane whose process was checked, on this fleet's socket.
  if [ "$repair" = 1 ]; then
    tmux -L "$sock" set-window-option -t "$win" @cc_account "$acct" 2>/dev/null || return 0
  fi
  # fleet_limit_banner (usage-lib.sh, issue #511) prefers the classic "hit your
  # <session|weekly|Opus> limit · resets …" line — its tail is what model-limited
  # records (issue #490), so the whole banner is passed, not just the head —
  # and falls back to the newer sticky "Usage limit reached · continuing
  # automatically at …" footer, which outlives the classic line on screen.
  banner=$(tmux -L "$sock" capture-pane -p -S -200 -t "$win" 2>/dev/null | fleet_limit_banner)
  [ -n "$banner" ] || return 0
  # The wall this window's session was MOVED away from (issue #870): a
  # `--resume` re-renders it on the new pane, where it is not about $acct.
  fleet_banner_replayed "$banner" \
    "$(tmux -L "$sock" display-message -p -t "$wid" '#{@migrated_banner}' 2>/dev/null)" && return 0
  # A PER-MODEL cap (issue #524) — "hit your Fable 5 limit · resets Sep 6" /
  # "reached your Fable limit" — is NOT the subscription wall: the account keeps
  # its 5h/7d headroom for every other model. Benching it here moved every
  # session onto an account with the same cap (the 2026-09-02 cascade). Instead:
  # record the (account, model) cap (fleet-claude.sh launches new sessions on
  # FLEET_MODEL_FALLBACK while it holds), clear the wall on THIS window IN
  # PLACE (fleet-model-switch.sh types `/model <fallback>` at its prompt: ~5s,
  # process and background agents and context all kept; it falls back to
  # fleet-migrate.sh --model itself when it cannot verify the flip, issue #569),
  # and notify once per episode. @model_migrating guards the window across ticks
  # and is SHARED with the state-reconcile tick's modelcap sweep, which normally
  # gets here first — this branch is the backstop. No usable
  # fallback (knob empty, or it IS the capped model) → left to the pool, as a
  # subscription banner is (below).
  kind=$(printf '%s\n' "$banner" | fleet_limit_kind)
  case "$kind" in
    model:*)
      lm=${kind#model:}; fb="${FLEET_MODEL_FALLBACK-opus}"
      if [ -n "$fb" ] && [ "$fb" != "$lm" ]; then
        muntil=$("$BIN/fleet-account.sh" model-limited "$acct" "$lm" "$banner" 2>/dev/null)
        case "$muntil" in ''|*[!0-9]*) muntil=0;; esac
        mig=$(tmux -L "$sock" display-message -p -t "$wid" '#{@model_migrating}' 2>/dev/null)
        case "$mig" in ''|*[!0-9]*) mig=0;; esac
        if [ $(( $(now) - mig )) -gt 180 ]; then
          tmux -L "$sock" set-window-option -t "$wid" @model_migrating "$(now)" 2>/dev/null
          msw="$BIN/fleet-model-switch.sh"; [ -x "$msw" ] || msw="$BIN/fleet-migrate.sh"
          fleet_bg -L "$sock" "bash '$msw' --model '$fb' --session '$sock' --alert '$wid'"
        fi
        mk="$G/model.limited.$acct.$lm"
        if ! fleet_same_window "$mk" "$muntil"; then
          printf '%s' "$muntil" | atomic_write "$mk"
          muntilt=$(date -r "$muntil" '+%b %d %H:%M' 2>/dev/null || date -d "@$muntil" '+%b %d %H:%M' 2>/dev/null || echo "?")
          bash "$BIN/fleet-alerts.sh" event -L "$sock" model-capped "fleet: $acct hit its $lm cap (until $muntilt) — switching walled sessions to $fb in place; new sessions on it launch on $fb"
          if [ -n "${FLEET_NOTIFY_CMD:-}" ]; then
            $FLEET_NOTIFY_CMD "# model cap reached — falling back to $fb
account **$acct** hit its **$lm** cap (until $muntilt); the subscription itself is fine, so the account stays active — sessions showing the wall are switched to **$fb** IN PLACE (\`/model\` typed at their own prompt: same process, same transcript, background agents kept) and new sessions on this account launch on **$fb** until the cap resets
> ${banner}" >/dev/null 2>&1
          fi
        fi
        return 0
      fi ;;
  esac
  # A SUBSCRIPTION banner is the pool's (T546, EPIC T542): the credential proxy
  # changes the subscription when one fills, so nothing is benched, verified or
  # moved from the screen any more: no verdict refetch, no bench, no move of
  # the benched account's windows, no failover reconcile.
return 0
}

# ph_banner_over — how far the banner rotation got when its budget killed it (the
# generic line names only the phase). The windows it did not reach wait one tick;
# the next resumes after the claimed one, working windows first.
# shellcheck disable=SC2329  # invoked as run_phase's "ph_${name}_over", not by name
ph_banner_over() {
  local prog; prog=$(cat "$G/collect.banner.prog.$$" 2>/dev/null)
  [ -n "$prog" ] || prog='0 ?'   # killed before the window list was even built
  printf 'fleet-collect: banner covered %s/%s window(s) — next tick resumes after %s\n' \
    "${prog%% *}" "${prog##* }" "$(tr '\t' ' ' < "$G/banner.cursor" 2>/dev/null)" >&2
}

# NB: the PR/CI attention signal (@prci/@pfg per window) is not the collector's
# (#81); its writer left with #4899.

# --- detached-attention escalation (every run) ---
# A window stuck on 'needs' >FLEET_ESCALATE_AFTER sec while NO tmux client is
# attached → run FLEET_NOTIFY_CMD (fleet.conf) with the message as $1 — plug in
# any notifier (Slack webhook curl, WeCom bot, ntfy, …). One ping per episode.
# Per-fleet-socket now (issue #159): the "no client attached" gate is evaluated
# PER FLEET (its own server), so an unwatched fleet still escalates even while
# you're attached to a DIFFERENT fleet — strictly better than the old shared
# server, where any attached client suppressed escalation for every fleet.
# shellcheck disable=SC2329  # invoked as run_phase's "ph_${name}_idle"
ph_escalate_idle() { [ -z "${FLEET_NOTIFY_CMD:-}" ]; }
ph_escalate() {
local ESC_AFTER nowts sock win name st ts esc wid msg
ESC_AFTER="${FLEET_ESCALATE_AFTER:-300}"
if [ -n "${FLEET_NOTIFY_CMD:-}" ]; then
  nowts=$(now)
  for sock in $SOCKETS; do
  fleet_escalate_watched "$sock" && continue   # someone's watching THIS fleet → skip it (who counts: FLEET_ESCALATE_PERSON_ONLY)
  fleet_lw "#{session_name}:#{window_index}${US}#{window_name}${US}#{@claude_state}${US}#{@claude_state_ts}${US}#{@escalated}${US}#{window_id}" tmux -L "$sock" | \
  while IFS="$US" read -r win name st ts esc wid; do
    [ "$st" = "needs" ] || continue
    case "$ts" in ''|*[!0-9]*) continue;; esac
    [ $(( nowts - ts )) -ge "$ESC_AFTER" ] || continue
    [ "$esc" = "$ts" ] && continue
    msg="# session blocked
**${name}** has been waiting for your input for $(( (nowts-ts)/60 ))m (no client attached)"
    $FLEET_NOTIFY_CMD "$msg" >/dev/null 2>&1 \
      && tmux -L "$sock" set-window-option -t "$win" @escalated "$ts" 2>/dev/null
  done
  done
fi

}

# --- the old sessions a release breaks (every run, issue #2076) -------------------
# Every stale / renew window's START (@agent_cfg_manifest) against the live install,
# with the release gate's own rule (fleet-oldcfg-check.sh --sweep → fleet-oldcfg-
# replay.py --manifest, static): the broken ones land in global/agent-cfg.broken,
# which the rows producer reads per frame (red 会坏·需重开 instead of the yellow
# 配置旧), the doctor counts and the idle reopen honours. Judged here, off the render
# path; install-apply's oldcfg: step runs the same sweep right after a move. No
# fleet-oldcfg-check.sh (an older install) ⇒ nothing, byte for byte.
# The sweep is handed the sockets this tick already found live (its own `-- <session>…`
# form) instead of enumerating them again; with none it asks for itself, as before.
#
# And not started at all on the tick that has nothing for it (nearly every one): no
# session window reads stale / renew (fleet_cfg_stale_any — the sweep's own selection
# over the same row, one tmux a fleet) and the list on disk is already the empty one
# such a sweep writes. A sweep there launched a shell, sourced the lib and rewrote
# an empty file with the same empty file. Anything else — one stale window, a list
# that is missing or holds a row — runs the sweep exactly as before.
ph_agentcfg() {
  [ -f "$BIN/fleet-oldcfg-check.sh" ] || return 0
  local bf="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/global/agent-cfg.broken"
  # shellcheck disable=SC2086  # one socket label a word
  if [ -f "$bf" ] && [ ! -L "$bf" ] && [ ! -s "$bf" ] && command -v fleet_cfg_stale_any >/dev/null 2>&1 \
     && ! fleet_cfg_stale_any $SOCKETS; then
    return 0
  fi
  if [ -n "$SOCKETS" ]; then
    # shellcheck disable=SC2086  # one socket label a word
    bash "$BIN/fleet-oldcfg-check.sh" --sweep -- $SOCKETS >/dev/null 2>&1 || true
  else
    bash "$BIN/fleet-oldcfg-check.sh" --sweep >/dev/null 2>&1 || true
  fi
}
# shellcheck disable=SC2329  # invoked as run_phase's "ph_${name}_idle"
ph_agentcfg_idle() { [ ! -f "$BIN/fleet-oldcfg-check.sh" ]; }

# --- crash-recovery snapshot (every run) ---
# Durably record the live fleet layout (which fleets, work windows, worktrees,
# Claude session ids) so fleet-restore.sh can rebuild every fleet and
# `claude --resume` every session after a tmux-server-wide crash. Cheap; never
# fatal to the collector. --if-changed (issue #3530): a fleet whose windows did
# not change is rewritten only every few ticks.
ph_snapshot() {
  bash "$BIN/fleet-restore.sh" --snapshot --if-changed >/dev/null 2>&1 || true
  # One content-free count per existing minute tick, including zero-session
  # logins. The helper appends/rotates only; historical integration is on demand.
  python3 "$BIN/fleet_park_metrics.py" sample --record >/dev/null 2>&1 || true
}

# --- the other machines' sessions (issue #1423) -----------------------------------
# The dash's remote rows come from global/remote_<sess>, written by
# fleet-hub-sessions.sh off the hub's fleet_sessions. That wants a 10s cadence and
# this tick is 60s, so the phase only makes sure a short-lived refresh loop is
# running (one at a time, ~70s each): no daemon of its own, never on a render path,
# and in the PHASE_LIST only when CCQUOTA_FLEET=1 for some fleet (fleet_hub_any).
# Not on a login nobody uses (issue #4261): no session awake or asleep (the row
# this tick just published) and no client on any of its fleets — nothing here
# reads the other machines' rows, and on a shared machine every spare login ran
# the loop for nobody. A 看台 that opens later starts it itself (fleet_view.py
# hub_fresh), and so does the first tick that sees a session or a client.
# FLEET_HUBSESS_IDLE_SKIP=0 keeps it running regardless (fleet_login_unused).
#
# It runs in the tick's fixed HEAD, after the socket probe and before the
# rotating body — never in PHASE_LIST. Its --ensure is what keeps that loop's
# life (LOOP_SECS, 70 s, past the newest stamp), and at the end of the body it was
# the first phase an overrun deferred: on a node at load 27-43 the log showed 31
# ticks hitting FLEET_COLLECT_TICK_BUDGET, each one skipping it, the gap between
# two --ensure grew past 70 s, the loop ended and ⌘P's other machines froze for
# ~3 minutes. One --ensure costs one bash and a lock probe; the head can afford
# it every tick. Still budgeted (FLEET_COLLECT_HUBSESS_BUDGET) and still on the
# heartbeat's phases= line, like `sockets`.
ph_hubsess() {
  # fleet_login_unused, read off the row with builtins (fleet_login_unused_v, bin/fleet-lib.sh)
  # shellcheck disable=SC2086  # one socket label a word
  fleet_login_unused_v $SOCKETS && return 0
  FLEET_HUBSESS_BY=collector bash "$BIN/fleet-hub-sessions.sh" --ensure >/dev/null 2>&1 || true
}
# hub_any — fleet_hub_any's rule over the conf rows the head already read
# ($EACH_CONF): on for any configured fleet; no fleet configured ⇒ the environment.
hub_any() {
  local s _c n=0
  while IFS=$'\t' read -r s _c; do
    [ -n "$s" ] || continue
    n=1; fleet_hub_on "$s" && return 0
  done <<EOF_HUB
$EACH_CONF
EOF_HUB
  [ "$n" = 0 ] && [ "${CCQUOTA_FLEET:-0}" = 1 ]
}
if hub_any; then
  hb_phase hubsess
  phase_budget_v hubsess
  fleet_timebox_fd "$PB" ph_hubsess
  if [ "$?" = 124 ]; then
    HB_OVER="${HB_OVER}${HB_OVER:+ }hubsess"
    printf 'fleet-collect: phase hubsess hit the %ss budget (FLEET_COLLECT_HUBSESS_BUDGET) — killed; the tick runs on\n' \
      "$PB" >&2
  fi
fi

# --- a thin client's 看台, kept past its client (issue #2763) -----------------------
# rv_prune takes a row + 看台 session FLEET_VIEW_KEEP_SECS after its client left.
ph_views() { bash "$BIN/fleet-remote-view.sh" prune >/dev/null 2>&1 || true; }

# --- run the phases: rotate, budget, truncate (issue #653) -----------------------
# Start where the last tick was truncated and wrap round, so truncation costs a
# phase one ROUND rather than starving it: a tick that ran out of budget at `usage`
# begins the next one at `usage`, and the phases that already ran this tick are the
# ones that wait. A tick that gets all the way round clears the cursor, so a healthy
# machine always runs the historical order and this is invisible.
PH_N=${#PHASE_LIST[@]}
PH_START=0
slurp_v "$PHASE_CURSOR"; _cur=$SLURP
if [ -n "$_cur" ]; then
  _i=0
  while [ "$_i" -lt "$PH_N" ]; do
    [ "${PHASE_LIST[$_i]}" = "$_cur" ] && { PH_START=$_i; break; }
    _i=$((_i+1))
  done
fi

PH_TRUNC=''
_i=0
while [ "$_i" -lt "$PH_N" ]; do
  _name="${PHASE_LIST[$(( (PH_START + _i) % PH_N ))]}"; _i=$((_i+1))
  if [ -z "$PH_TRUNC" ] && run_phase "$_name"; then continue; fi
  # No room left in the tick: this phase and every one after it wait for the next.
  [ -z "$PH_TRUNC" ] && PH_TRUNC="$_name"
  HB_SKIP="${HB_SKIP}${HB_SKIP:+ }$_name"
done

if [ -n "$PH_TRUNC" ]; then
  printf '%s' "$PH_TRUNC" > "$PHASE_CURSOR.$$" && mv "$PHASE_CURSOR.$$" "$PHASE_CURSOR"
  printf 'fleet-collect: tick hit its %ss budget (FLEET_COLLECT_TICK_BUDGET) — deferred to the next tick, resuming at %s: %s\n' \
    "$TICK_BUDGET" "$PH_TRUNC" "$HB_SKIP" >&2
else
  # a full round: the next tick starts at the top again (no rm when there is none)
  { [ -e "$PHASE_CURSOR" ] || [ -L "$PHASE_CURSOR" ]; } && rm -f "$PHASE_CURSOR"
fi

hb_phase ''
exit 0
