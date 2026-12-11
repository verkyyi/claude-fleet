#!/bin/bash
# fleet-diskguard.sh — disk-pressure circuit-breaker + runaway-writer forensics,
# plus a runaway-CPU watchdog.
#
# WHY: the fleet's tmux server is a single point of failure. When the volume that
# holds $TMPDIR/.claude-dash fills to 0 bytes, the collector's writes fail with
# ENOSPC and the tmux SERVER itself dies — taking every Claude session in every
# fleet down at once. A machine-wide disk-full is not isolated between fleets.
# The SAME shared server is also vulnerable to sustained CPU: a detached orphan
# spinning a core (issue #151, crash #3) is a second, non-disk way to overload it.
#
# This guards that in two ways:
#   1. GATE (--gate): a cheap precondition. fleet-up.sh (spawn) and
#      fleet-restore.sh --if-down (auto-restore) call it and REFUSE to add load
#      when free space is below FLEET_DISK_FLOOR_GB. That stops the crash-LOOP
#      where auto-restore rebuilds fleets straight back into a full disk.
#   2. WATCH (--watch): run frequently by launchd/systemd. When free space drops
#      below FLEET_DISK_WARN_GB it captures a forensic INCIDENT — the open-but-
#      deleted files (an unlinked fd is where a runaway's bytes hide and why they
#      vanish the instant the writer is killed), the largest just-written files,
#      and the top RSS processes — to a durable log, and fires FLEET_NOTIFY_CMD.
#      That is how we catch the next runaway red-handed instead of inferring it.
#
# Measures the volume backing $TMPDIR (where the crash actually happens), not "/".
# No sudo, no full-volume scans: lsof/find are scoped to the user + bounded roots.
#
# Modes:
#   --free            print integer GB free on the target volume; exit 0
#   --gate [floor]    exit 0 if free >= floor (default FLEET_DISK_FLOOR_GB), else
#                     print a one-line reason to stderr and exit 3
#   --watch           if free < FLEET_DISK_WARN_GB, capture an incident (cooldown-
#                     gated) + notify; ALSO runs the CPU + ORPHAN watchdogs and,
#                     once a day, the transcript archive (issue #1299); always
#                     exit 0 (a watcher must never fail loud)
#   --cpu-watch       run only the runaway-CPU check (what --watch also does); for
#                     testing or a standalone timer. No-op unless the CPU knobs are set
#   --orphan-watch    run only the orphaned-runaway check (what --watch also does)
#   --cache-watch     run only the rebuildable-cache reclaim (what --watch also does;
#                     under the warn line, every 6 h, detached by fleet-detach.py)
#   --gocache-watch   run only the hourly Go build cache cap (what --watch also does)
#   --space-watch     run only the space tiers (what --watch also does): strip build
#                     output, then release cold-parked worktrees (see space_watch)
#   --dedupe-watch    run only the worktree dedupe (what --watch also does): idle
#                     worktrees' unchanged files become APFS clones (see dedupe_watch)
#   --fseventsd       print macOS fseventsd's "<rss-MB>\t<%cpu>\t<etime>" (issue #889);
#                     empty on Linux / when it is not running. The doctor reads it.
#   --orphans         print the CURRENT orphan candidates — "pid\t%cpu\tetime\trssMB\targv"
#                     (RSS since issue #1292) — one per line, no sustain
#                     filter and no state written — what bin/fleet-doctor.sh reads,
#                     and what a human runs when the machine feels wrong. Exit 0
#                     with no output = nothing flagged.
#   --listeners       print fleet-anchored TCP listeners bound to the LAN (`*`,
#                     0.0.0.0, a LAN address) — "pid\taddrs\tage_s\tcwd\targv" —
#                     what bin/fleet-doctor.sh WARNs on (issue #1154)
#   --resources       print the memory / file-table / pty readings the doctor's
#                     `memory`, `files`, `pty` lines show (issue #1293):
#                       mem <level> <avail%> <compressor%> <swapMB>
#                       top <pid>\t<rssMB>\t<name>      (≤3 fleet processes, by RSS)
#                       files <used> <max>
#                       pty <used> <max>
#                     a row is absent when the machine will not say.
#   --orphan-listeners print the orphaned-listener reap candidates (dry run)
#   --listen-watch    run only the orphaned-listener sweep (what --watch also does)
#   --tree-watch      run only the closed-window orphan-tree backstop (what --watch
#                     also does, issue #4360)
#   --brew-watch      run only the Homebrew keg-permission pass (what --watch also
#                     does, throttled by FLEET_BREW_PERMS_EVERY) — issue #2283
#   --probe           capture an incident right now regardless of free space
#   --metrics         print one machine-metrics row (what --watch appends, issue #1294)
#   --help
#
# Config (fleet.conf; all optional):
#   FLEET_DISK_FLOOR_GB     gate refusal threshold      (default 12)
#   FLEET_DISK_WARN_GB      watch capture threshold     (default 15)
#   FLEET_NOTIFY_CMD        notifier run as `$CMD "<markdown>"` on an incident
# Internal constants (no longer surfaced in conf/fleet.conf.reference / the prefix+c modal
# — issue #237 — but an override in an old conf is still honored for back-compat):
#   FLEET_DISK_TARGET       dir whose volume to measure (default $TMPDIR, else $HOME)
#   FLEET_DISK_COOLDOWN     min seconds between captures (default 300)
#   FLEET_RUNAWAY_CPU_PCT   %CPU that counts as "hot"    (default 0 = watchdog OFF)
#   FLEET_RUNAWAY_CPU_SECS  seconds hot before it's a runaway (default 300)
#   FLEET_RUNAWAY_CPU_ACTION on a runaway: notify | kill (default notify)
#   FLEET_ORPHAN_CPU_PCT    orphan watchdog %CPU floor   (default 50; 0 = OFF)
#   FLEET_ORPHAN_CPU_SECS   seconds hot before flagged   (default 300)
#   FLEET_ORPHAN_CPU_ACTION notify | kill                (default notify)
#   FLEET_ORPHAN_EXTRA_RE   extra ERE OR'd into the fleet fingerprint
#   FLEET_ORPHAN_ALL_USERS  1 = every login's orphans, not only this one's — the
#                           machine's one root watchdog (fleet-node-supervisor.py,
#                           issue #2331); default off = ours only, byte for byte
#   FLEET_FSEVENTSD_WARN_MB fseventsd RSS that counts as bloated (default 1024)
#   FLEET_ORPHAN_LISTEN_SECS  an orphaned fleet listener older than this is reaped
#                           (default 21600 = 6h; 0 = sweep OFF) — issue #1154
#   FLEET_ORPHAN_LISTEN_ACTION kill | notify              (default kill)
#   FLEET_ORPHAN_LISTEN_EVERY  min seconds between sweeps (default 300)
#   FLEET_ORPHAN_TREE_SECS  a closed window's orphaned tree (fleet_orphan_trees) older
#                           than this is reaped by the tick (default 3600; 0 = off)
#   FLEET_ORPHAN_TREE_EVERY min seconds between those sweeps (default 600)
#   FLEET_LISTEN_EXEMPT_RE  extra ERE of argv never counted/reaped as a listener
#   FLEET_FSEVENTSD_WARN_CPU fseventsd %CPU that counts as pegged (default 90)
#   FLEET_METRICS           0 = no per-minute machine-metrics row (default 1) — #1294
#   FLEET_METRICS_KEEP_DAYS metrics-YYYYMMDD.tsv retention in days (default 7)
#   FLEET_FILES_WARN_PCT    file table % used that counts as over (default 80)
#   FLEET_PTY_WARN_PCT      pty table % used that counts as over  (default 80)
#   FLEET_MEM_NOTIFY_COOLDOWN min seconds between two notices of one kind
#                           (memory / files / pty; default 1800) — issue #1293
#   FLEET_BREW_PERMS        0 = no Homebrew keg-permission repair (default 1) — #2283;
#                           FLEET_BREW_PERMS_EVERY min seconds between passes (300)
#   FLEET_TRANSCRIPT_ARCHIVE 0 = no daily transcript archive pass (default 1) —
#                           issue #1299; bin/fleet-transcript-archive.sh has the
#                           rules and its own knobs (FLEET_TRANSCRIPT_KEEP_DAYS, …)
set -uo pipefail
BIN=${BASH_SOURCE[0]%/*}; case "$BIN/" in */./*|*/../*|*//*) BIN= ;; /*) [ -d "$BIN" ] || BIN= ;; *) BIN= ;; esac
[ -n "$BIN" ] || BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$BIN/fleet-job-lib.sh" || exit 1
case "${1:-}" in
  --watch) fleet_job_guard diskguard "$@" ;;
  --orphan-watch|--tree-watch|--listen-watch|--brew-watch)
    _job=${1#--}; fleet_job_guard "diskguard-${_job%-watch}" "$@" ;;
esac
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
# Only the UNIT's own mode counts: `--gate` is called by cleanup / dispatch /
# base-sync / ledger-watch on every one of THEIR ticks, and crediting those
# would keep this stamp fresh while com.claude-fleet.diskguard was never run.
# Sourcing inside the case also keeps `--gate` — four other daemons' hot path —
# from loading a lib it has no use for.
# The source is GUARDED and the stamp is a side errand: liveness instrumentation
# must never be able to kill the daemon it instruments. A half-synced install
# missing the lib then costs this unit its alarm (it reads `never`, which is
# silent by design) instead of costing the fleet the daemon.
# shellcheck source=/dev/null
case " $* " in *' --watch '*) [ -f "$BIN/fleet-daemon-lib.sh" ] && { . "$BIN/fleet-daemon-lib.sh"
  fleet_daemon_stamp_tick diskguard "$BIN/.."; } ;; esac

# shellcheck source=/dev/null
[ -f "$BIN/fleet-lib.sh" ] && . "$BIN/fleet-lib.sh"

FLOOR_GB="${FLEET_DISK_FLOOR_GB:-12}"
WARN_GB="${FLEET_DISK_WARN_GB:-15}"
# fleet_disk_target (fleet-lib.sh): FLEET_DISK_TARGET, else $TMPDIR, else $HOME (#3974).
if command -v fleet_disk_target >/dev/null 2>&1; then TARGET=$(fleet_disk_target)
else TARGET="${FLEET_DISK_TARGET:-${TMPDIR:-${HOME:-/tmp}}}"; fi
COOLDOWN="${FLEET_DISK_COOLDOWN:-300}"
CPU_PCT="${FLEET_RUNAWAY_CPU_PCT:-0}"          # 0 = watchdog OFF (opt-in)
CPU_SECS="${FLEET_RUNAWAY_CPU_SECS:-300}"
CPU_ACTION="${FLEET_RUNAWAY_CPU_ACTION:-notify}"
# The orphan watchdog is ON by default — see orphan_candidates() for why it can
# afford to be where the tty-based one above cannot.
ORPHAN_PCT="${FLEET_ORPHAN_CPU_PCT:-50}"
ORPHAN_SECS="${FLEET_ORPHAN_CPU_SECS:-300}"
ORPHAN_ACTION="${FLEET_ORPHAN_CPU_ACTION:-notify}"
# The fleet fingerprint. `shell-snapshots/snapshot-` is the strong one: Claude
# Code sources a per-session snapshot into every shell it starts, so that literal
# appears in the argv of Claude-spawned shells and of essentially nothing else.
ORPHAN_RE_DEFAULT='shell-snapshots/snapshot-|FLEET_LOADGEN_BURNER#|/\.claude/fleet/bin/|claude-fleet'
ORPHAN_RE="$ORPHAN_RE_DEFAULT${FLEET_ORPHAN_EXTRA_RE:+|$FLEET_ORPHAN_EXTRA_RE}"
FSEV_MB="${FLEET_FSEVENTSD_WARN_MB:-1024}"
LISTEN_SECS="${FLEET_ORPHAN_LISTEN_SECS:-21600}"
LISTEN_ACTION="${FLEET_ORPHAN_LISTEN_ACTION:-kill}"
LISTEN_EVERY="${FLEET_ORPHAN_LISTEN_EVERY:-300}"
TREE_SECS="${FLEET_ORPHAN_TREE_SECS:-3600}"
TREE_EVERY="${FLEET_ORPHAN_TREE_EVERY:-600}"
FSEV_CPU="${FLEET_FSEVENTSD_WARN_CPU:-90}"
FILES_PCT="${FLEET_FILES_WARN_PCT:-80}"
PTY_PCT="${FLEET_PTY_WARN_PCT:-80}"
MEM_COOLDOWN="${FLEET_MEM_NOTIFY_COOLDOWN:-1800}"
FSEV_REMIND=86400   # one reminder per bloat episode per day — it is not ours to fix
GDIR="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/diskguard"
STAMP="$GDIR/last-capture"

now() { date +%s; }

# --- a quiet tick's three small questions, with no process (FLEET_DISK_FAST) -----
# Each throttled watch below opens the same way: make sure the state dir is there,
# read the clock, read its stamp. That was `mkdir`, `$(date +%s)` and `$(cat … ||
# echo 0)` — five processes — eleven times a tick, to learn that nothing is due.
# FLEET_DISK_FAST=0 asks all three the way they were asked before
# (bin/fleet-diskguard-fast-selftest.sh holds the two against each other). The
# disk's own reading, the low-disk branch, and the clocks of the CPU / orphan
# sustain windows and of a memory notice are NOT asked through these: they read
# `date` and `cat` as they always did.
FAST=1; [ "${FLEET_DISK_FAST:-1}" != 0 ] || FAST=0
_DG_T0=''; _DG_S0=''
# _dg_dir — `mkdir -p "$GDIR" 2>/dev/null`: a directory that is there needs none
_dg_dir() {
  if [ "$FAST" = 1 ] && [ -d "$GDIR" ]; then return 0; fi
  mkdir -p "$GDIR" 2>/dev/null
}
# _dg_pin — the tick's one `date`; _dg_now reads it plus the shell's own $SECONDS
# since (fleet_now's rule in fleet-daemon-lib.sh, kept to this script: never ahead
# of the wall clock, behind it by under a second)
_dg_pin() {
  [ "$FAST" = 1 ] || return 0
  _DG_T0=$(date +%s); _DG_S0=$SECONDS
  case "$_DG_T0" in ''|*[!0-9]*) _DG_T0='' ;; esac
}
# _dg_now → _dg_t: "$(now)"
_dg_now() {
  if [ -n "$_DG_T0" ]; then _dg_t=$(( _DG_T0 + SECONDS - _DG_S0 )); else _dg_t="$(now)"; fi
}
# _dg_read <file> <word> → _dg_v: "$(cat <file> 2>/dev/null || echo <word>)". A
# regular file that reads to its end with no NUL byte is its bytes, closing
# newlines dropped as `$(…)` drops them; anything else is asked of `cat`.
_dg_read() {
  local a='' r=9
  if [ "$FAST" = 1 ] && [ -f "$1" ]; then
    { IFS= read -r -d '' a; r=$?; } 2>/dev/null < "$1" || r=9
    if [ "$r" = 1 ]; then
      while [ "${a%$'\n'}" != "$a" ]; do a=${a%$'\n'}; done
      _dg_v=$a; return 0
    fi
  fi
  _dg_v="$(cat "$1" 2>/dev/null || echo "$2")"
}

# Run a command with a hard wall-clock cap so a pathological directory can never
# hang the watcher. perl's alarm is present on macOS + Linux and needs no module;
# if perl is somehow absent the command simply doesn't run (the du is best-effort).
tmo() {
  local secs="$1"; shift
  command -v perl >/dev/null 2>&1 || return 0
  perl -e 'alarm shift; exec @ARGV or exit 127' "$secs" "$@"
}

# Integer GB available on the volume backing $TARGET. Portable: df -Pk yields
# 1024-byte blocks (POSIX), Avail is field 4; macOS Data volume and Linux "/"
# both resolve correctly because we df the DIR, not a hardcoded mount.
free_gb() {
  df -Pk "$TARGET" 2>/dev/null | awk 'NR==2 { printf "%d", int($4/1048576) }'
}

notify() {   # $1=markdown message — best-effort, never fails the caller
  [ -n "${FLEET_NOTIFY_CMD:-}" ] || return 0
  "$FLEET_NOTIFY_CMD" "$1" >/dev/null 2>&1 || true
}

# Write a full forensic snapshot. $1=reason $2=free-GB. Cooldown-gated by the
# caller (--probe bypasses it). Returns the incident path on stdout.
capture() {
  local reason="$1" free="$2" ts inc
  mkdir -p "$GDIR" || return 1
  ts=$(date '+%Y%m%dT%H%M%S')
  inc="$GDIR/incident-$ts.log"
  {
    echo "# fleet-diskguard incident — $ts"
    echo "reason:   $reason"
    echo "free:     ${free}GB on volume backing $TARGET (warn<${WARN_GB} floor<${FLOOR_GB})"
    echo "host:     $(hostname 2>/dev/null)"
    echo
    echo "## df (target volume)"
    df -Ph "$TARGET" 2>/dev/null
    echo
    echo "## live fleets (tmux sessions × windows — how much load is up)"
    # Each fleet is its own tmux server on a named socket (issue #159), so fan the
    # forensic listing out across the live fleet sockets rather than one server.
    dg_socks="$(command -v fleet_sockets >/dev/null 2>&1 && fleet_sockets)"
    if [ -n "$dg_socks" ]; then
      for dg_s in $dg_socks; do
        tmux -L "$dg_s" list-sessions -F '#{session_name} (#{session_windows} windows, created #{t:session_created})' 2>/dev/null
      done
    else
      echo "(no live fleet)"
    fi
    echo
    # lsof is the primary forensic — fast (~0.2s) and it points straight at the
    # PROCESS holding the runaway. We deliberately do NOT walk the filesystem
    # (a full-tree `find` over $TMPDIR/~/.claude can take minutes and would hang
    # the watcher during the very emergency it exists for). Every open file has a
    # PID, so kill = free.
    echo "## open-but-DELETED files, largest first (lsof +L1)"
    echo "#  a runaway's bytes hide in an unlinked fd — this is what frees on kill."
    echo "#  COMMAND / PID / FD / SIZE-bytes / NAME:"
    # +L1 = files whose link count < 1 (deleted). Columns: COMMAND PID USER FD
    # TYPE DEVICE SIZE/OFF NLINK NODE NAME. Sort by SIZE/OFF (field 7) desc.
    lsof -nP +L1 2>/dev/null \
      | awk 'NR>1 && $7 ~ /^[0-9]+$/ { printf "%-14s %-8s %-5s %15d  %s\n", $1,$2,$4,$7,$NF }' \
      | sort -k4,4nr | head -20
    echo
    echo "## largest OPEN regular files >200MB (lsof) — a still-linked grower shows here"
    echo "#  COMMAND / PID / FD / SIZE-bytes / NAME:"
    lsof -nP -w 2>/dev/null \
      | awk '$5=="REG" && $7 ~ /^[0-9]+$/ && $7>209715200 { printf "%-14s %-8s %-5s %15d  %s\n", $1,$2,$4,$7,$NF }' \
      | sort -k4,4nr | awk '!seen[$0]++' | head -20
    echo
    echo "## size of fleet-owned dirs (bounded du, 8s watchdog each — never a full-volume walk)"
    for d in "${TMPDIR:-/tmp/claude-fleet-$(id -u)}/.claude-dash" "$HOME/.claude/projects" "$HOME/.config/claude-fleet" "$HOME/.colima"; do
      [ -d "$d" ] || continue
      printf '%12s  %s\n' "$(tmo 8 du -shx "$d" 2>/dev/null | awk '{print $1}')" "$d"
    done
    echo
    echo "## top processes by RSS"
    fleet_ps pid,rss,comm 2>/dev/null | sort -k2,2nr | head -15 \
      | awk '{ printf "%-8s %8.1fMB  %s\n", $1, $2/1024, $3 }'
  } > "$inc" 2>/dev/null
  printf '%s' "$inc"
}

# --- runaway-CPU watchdog (issue #151) --------------------------------------
# Candidate runaways: OUR-USER processes at/above $1 %CPU with NO controlling
# terminal. The no-tty filter is the safety discriminator — a reparented orphan
# has no tty, while a live worker pane has a pts, so this can never flag (or, in
# kill mode, touch) an interactive session. The shared tmux server + launchd/
# systemd are excluded outright: they are legitimately tty-less and must never be
# killed. Emits "pid|pcpu|comm" lines. Split out so the selftest can drive
# cpu_sustain() with synthetic input (real CPU load is not hermetic).
cpu_candidates() {
  local pct="$1" me; me="$(id -u 2>/dev/null)"
  fleet_ps pid=,uid=,pcpu=,tty=,comm= 2>/dev/null | awk -v me="$me" -v pct="$pct" '
    { if ($2!=me) next;
      if (($3+0) < pct) next;
      t=$4; if (t!="?" && t!="??" && t!="-") next;         # has a tty → skip
      cmd=""; for (i=5;i<=NF;i++) cmd=cmd (i>5?" ":"") $i;
      if (cmd ~ /tmux|launchd|systemd|\/init$|^init$/) next; # protect infra
      print $1"|"($3+0)"|"cmd }'
}

# Sustain filter + cross-tick bookkeeping. Reads "pid|pcpu|comm" candidates on
# stdin, carries a firstseen epoch per pid across ticks in the state file ($3),
# and prints "pid<TAB>pcpu<TAB>comm" for pids continuously hot for >= $1 seconds
# (the runaways). Rewrites the state to exactly the currently-hot set, so a pid
# that cools drops out and its clock resets next time. The clock ($2) and state
# path are injected so the selftest can drive it deterministically.
cpu_sustain() {   # $1=secs  $2=nowt  $3=statefile   (candidates on stdin)
  local secs="$1" nowt="$2" state="$3" pid pcpu comm first tmp
  tmp="$(mktemp "${state}.XXXXXX" 2>/dev/null)" || tmp="${state}.new.$$"
  : > "$tmp"
  while IFS='|' read -r pid pcpu comm; do
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    first="$(awk -F'\t' -v p="$pid" '$1==p{print $2; exit}' "$state" 2>/dev/null)"
    case "$first" in ''|*[!0-9]*) first="$nowt" ;; esac
    printf '%s\t%s\t%s\t%s\n' "$pid" "$first" "$pcpu" "$comm" >> "$tmp"
    [ "$(( nowt - first ))" -ge "$secs" ] && printf '%s\t%s\t%s\n' "$pid" "$pcpu" "$comm"
  done
  mv -f "$tmp" "$state" 2>/dev/null || rm -f "$tmp"
}

# Forensic snapshot for a runaway-CPU incident. $1=runaway lines (pid\tpcpu\tcomm).
capture_cpu() {   # $1=runaways $2=pct $3=secs $4=action $5=killed-pids
  local runaways="$1" pct="$2" secs="$3" action="$4" killed="$5" ts inc pid
  mkdir -p "$GDIR" || return 1
  ts=$(date '+%Y%m%dT%H%M%S'); inc="$GDIR/incident-cpu-$ts.log"
  {
    echo "# fleet-diskguard runaway-CPU incident — $ts"
    echo "threshold: >=${pct}% CPU sustained >=${secs}s, no controlling tty"
    echo "action:    $action${killed:+ (SIGTERM/KILL sent to$killed)}"
    echo "host:      $(hostname 2>/dev/null)"
    echo
    echo "## flagged runaways (pid / %cpu / comm)"
    printf '%s\n' "$runaways" | awk -F'\t' 'NF{printf "%-8s %6s%%  %s\n",$1,$2,$3}'
    echo
    echo "## detail per runaway (ps: pid ppid pgid %cpu etime tty command)"
    printf '%s\n' "$runaways" | awk -F'\t' 'NF{print $1}' | while read -r pid; do
      [ -n "$pid" ] && ps -o pid=,ppid=,pgid=,pcpu=,etime=,tty=,command= -p "$pid" 2>/dev/null
    done
    echo
    echo "## top processes by %CPU"
    fleet_ps pid,pcpu,tty,comm 2>/dev/null | sort -k2,2nr | head -15
  } > "$inc" 2>/dev/null
  printf '%s' "$inc"
}

# The watchdog tick. No-op unless both CPU knobs are positive (opt-in). On a
# runaway: optionally SIGTERM→KILL (never self/parent/pid<=1/tmux), then capture
# forensics + notify (cooldown-gated separately from the disk incident). Always
# returns 0 — a watcher must never fail loud.
cpu_watch() {
  { [ "$CPU_PCT" -gt 0 ] && [ "$CPU_SECS" -gt 0 ]; } 2>/dev/null || return 0
  _dg_dir || return 0
  local state="$GDIR/cpu-seen" nowt runaways; nowt="$(now)"
  runaways="$(cpu_candidates "$CPU_PCT" | cpu_sustain "$CPU_SECS" "$nowt" "$state")"
  [ -n "$runaways" ] || return 0

  local killed="" pid
  if [ "$CPU_ACTION" = kill ]; then
    local list=""
    while IFS=$'\t' read -r pid _; do
      case "$pid" in ''|*[!0-9]*) continue ;; esac
      [ "$pid" -gt 1 ] || continue
      [ "$pid" = "$$" ] && continue
      [ "$pid" = "${PPID:-0}" ] && continue
      list="$list $pid"
    done <<EOF
$runaways
EOF
    if [ -n "$list" ]; then
      kill -TERM $list 2>/dev/null
      sleep 2
      for pid in $list; do kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null; done
      killed="$list"
    fi
  fi

  # Cooldown-gate the capture+notify (a kill, if any, already happened above).
  local cstamp="$GDIR/last-cpu-capture" last age
  last="$(cat "$cstamp" 2>/dev/null || echo 0)"; age=$(( nowt - last ))
  [ "$age" -lt "$COOLDOWN" ] && return 0
  local inc; inc="$(capture_cpu "$runaways" "$CPU_PCT" "$CPU_SECS" "$CPU_ACTION" "$killed")"
  now > "$cstamp" 2>/dev/null || true
  notify "# ⚠ fleet runaway CPU
One or more processes held ≥${CPU_PCT}% CPU for ≥${CPU_SECS}s with no controlling
terminal — a detached/reparented orphan (issue #151) that can overload the shared
tmux server. Action: \`${CPU_ACTION}\`${killed:+ — killed$killed}. Forensics:
\`$inc\`"
  return 0
}

# --- orphaned-runaway watchdog (issue #697) ---------------------------------
# The gap the 8 leaked zsh burners of 2026-09-15 fell through. Every other fleet
# orphan defense — fleet_reap_worktree_procs, the #353 liveness guard, the #550
# pane-ancestor gate — finds its targets THROUGH a worktree or a pane. Those
# burners belonged to neither: `PPID=1`, no cwd in any worktree, no pane above
# them. They held ~70% CPU each for 3h20m, took the machine to load 108 until
# `ps` itself timed out, wedged both daemons, and poisoned the orphan-rate
# evidence in #682 — and nothing in the fleet could see them.
#
# cpu_candidates() above could not cover this, and that is not an oversight: its
# discriminator is "no controlling terminal", which is ALSO true of every healthy
# Claude Bash-tool shell (measured — they run on tty `??`). Flagging those would
# make it cry wolf on every build and every test run, which is exactly why it
# ships OFF.
#
# This one discriminates on `PPID == 1` instead. A live Bash-tool shell's parent
# is its `claude`; only a process whose parent DIED reparents to init. Paired
# with a fleet argv fingerprint (ORPHAN_RE — see above) that is precise enough to
# be on by default, and it stays REPORT-ONLY by default anyway: killing a real
# long-running job by mistake is worse than missing one, so `kill` is opt-in.
#
# Emits "pid|pcpu|comm" — the same shape cpu_sustain() consumes, so the sustain
# bookkeeping is shared rather than reimplemented.
ps_all() {   # shared machine census; refresh has its own bounded deadline
  fleet_ps pid=,ppid=,uid=,pcpu=,command= 2>/dev/null
}

orphan_candidates() {   # $1=pct → "pid|pcpu|comm" lines
  local pct="$1" me; me="$(id -u 2>/dev/null)"
  [ "${FLEET_ORPHAN_ALL_USERS:-0}" = 1 ] && me='*'
  ps_all | awk -v me="$me" -v pct="$pct" -v re="$ORPHAN_RE" '
    { if (me!="*" && $3!=me) next;                         # ours only (or every login)
      if ($2!=1) next;                                     # PPID=1 ⇒ reparented
      if (($4+0) < pct) next;                              # not hot
      cmd=""; for (i=5;i<=NF;i++) cmd=cmd (i>5?" ":"") $i;
      if (cmd !~ re) next;                                 # not a fleet shape
      # Infra is legitimately PPID=1 and must never be flagged, let alone killed.
      if (cmd ~ /(^|\/)tmux |(^|\/)(launchd|systemd)( |$)|\/init$/) next;
      print $1"|"($4+0)"|"cmd }'
}

# Descendants of $1, one "pid pcpu command" row each — the burners of 2026-09-15
# each carried 8 spinning subshells, so the root alone understates the damage.
orphan_kids() {
  ps_all | awk -v p="$1" '$2==p { printf "%s %s%%", $1, $4;
    for (i=5;i<=NF;i++) printf " %s", $i; print "" }'
}

capture_orphan() {   # $1=runaways(pid\tpcpu\tcomm) $2=action $3=killed-pids
  local runaways="$1" action="$2" killed="$3" ts inc pid
  mkdir -p "$GDIR" || return 1
  ts=$(date '+%Y%m%dT%H%M%S'); inc="$GDIR/incident-orphan-$ts.log"
  {
    echo "# fleet-diskguard orphaned-runaway incident — $ts"
    echo "threshold: PPID=1, >=${ORPHAN_PCT}% CPU sustained >=${ORPHAN_SECS}s, argv matching the fleet fingerprint"
    echo "fingerprint: $ORPHAN_RE"
    echo "action:    $action${killed:+ (SIGTERM/KILL sent to$killed)}"
    echo "host:      $(hostname 2>/dev/null)"
    echo "load:      $(machine_load) on $(machine_cores) core(s)"
    echo
    echo "## flagged orphans (pid / %cpu / argv)"
    printf '%s\n' "$runaways" | awk -F'\t' 'NF{printf "%-8s %6s%%  %s\n",$1,$2,$3}'
    echo
    echo "## per-orphan detail + its descendants (each child is more load)"
    printf '%s\n' "$runaways" | awk -F'\t' 'NF{print $1}' | while read -r pid; do
      [ -n "$pid" ] || continue
      ps -o pid=,ppid=,pgid=,pcpu=,etime=,tty=,command= -p "$pid" 2>/dev/null
      orphan_kids "$pid" | sed 's/^/    ↳ /'
    done
    echo
    echo "## top processes by %CPU"
    fleet_ps pid,ppid,pcpu,etime,comm 2>/dev/null | sort -k3,3nr | head -15
  } > "$inc" 2>/dev/null
  printf '%s' "$inc"
}

# The tick. ON by default, report-only by default, always returns 0.
orphan_watch() {
  { [ "$ORPHAN_PCT" -gt 0 ] && [ "$ORPHAN_SECS" -gt 0 ]; } 2>/dev/null || return 0
  _dg_dir || return 0
  local state="$GDIR/orphan-seen" nowt runaways; nowt="$(now)"
  runaways="$(orphan_candidates "$ORPHAN_PCT" | cpu_sustain "$ORPHAN_SECS" "$nowt" "$state")"
  # The doctor reads this marker, so it is refreshed (or cleared) EVERY tick —
  # a stale "runaway!" outlives the runaway and trains the operator to ignore it.
  if [ -n "$runaways" ]; then printf '%s\n' "$runaways" > "$GDIR/orphan-current"
  else rm -f "$GDIR/orphan-current" 2>/dev/null; return 0; fi

  local killed="" pid list=""
  if [ "$ORPHAN_ACTION" = kill ]; then
    while IFS=$'\t' read -r pid _; do
      case "$pid" in ''|*[!0-9]*) continue ;; esac
      [ "$pid" -gt 1 ] || continue
      [ "$pid" = "$$" ] && continue
      [ "$pid" = "${PPID:-0}" ] && continue
      list="$list $pid"
    done <<EOF
$runaways
EOF
    if [ -n "$list" ]; then
      # Kill the GROUP, not the pid: the 2026-09-15 burners each carried spinning
      # subshells that a bare `kill <pid>` would have left behind as the next
      # generation of orphans.
      for pid in $list; do kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null; done
      sleep 2
      for pid in $list; do kill -0 "$pid" 2>/dev/null && { kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null; }; done
      killed="$list"
    fi
  fi

  local cstamp="$GDIR/last-orphan-capture" last age
  last="$(cat "$cstamp" 2>/dev/null || echo 0)"; age=$(( nowt - last ))
  [ "$age" -lt "$COOLDOWN" ] && return 0
  local inc; inc="$(capture_orphan "$runaways" "$ORPHAN_ACTION" "$killed")"
  now > "$cstamp" 2>/dev/null || true
  notify "# ⚠ fleet orphaned runaway
$(printf '%s\n' "$runaways" | grep -c . ) process(es) with **PPID=1** held ≥${ORPHAN_PCT}% CPU for ≥${ORPHAN_SECS}s
with a fleet argv fingerprint — a leaked experiment or a worker's abandoned child
(issue #697). They belong to no worktree and no pane, so nothing else reaps them.
Action: \`${ORPHAN_ACTION}\`${killed:+ — killed$killed}. Forensics: \`$inc\`
Stop leaked load experiments with \`bin/fleet-loadgen.sh --stop\`."
  return 0
}

# --- orphaned listeners (issue #1154) ----------------------------------------
# An agent's `python3 -m http.server` / dev server outlives its window, is
# reparented to init, and keeps serving — by default on `*:<port>`, i.e. to the
# whole LAN. The 2026-09-24 audit found one serving the ENTIRE scratchpad root
# (every session's scratch dir) for two days. Worktree-keyed reapers cannot see a
# cwd that belongs to no session, or one whose worktree is already gone; this
# starts from the LISTEN sockets instead (the matcher lives in fleet-lib.sh:
# fleet_orphan_listeners — anchored cwd, orphaned tree, no live pane there, older
# than LISTEN_SECS).
#
# Unlike the CPU watchdogs this one KILLS by default: its matcher is narrow (a
# listening socket + a fleet/Claude cwd + no tmux/claude ancestor + hours old),
# and what it finds is not waste but exposure. `notify` reports only.
# Throttled to LISTEN_EVERY: the tick is 60s and nothing here is urgent to the
# minute, while a machine under load is exactly when an lsof sweep costs most.
# inbox_watch — what clients sent sessions on this login (issue #2757,
# fleet-client-upload.py): a session's inbox goes once no live window carries
# its @fleet_id (fleet-window-reap.sh does it at the close; this is the belt),
# any file older than FLEET_INBOX_DAYS (7) goes. Every 10 minutes at most.
inbox_watch() {
  [ -d "$HOME/.cache/claude-fleet/inbox" ] || return 0
  _dg_dir || return 0
  local st="$GDIR/last-inbox-sweep" last nowt out
  _dg_now; nowt=$_dg_t; _dg_read "$st" 0; last=$_dg_v
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((nowt - last)) -ge 600 ] 2>/dev/null || return 0
  printf '%s\n' "$nowt" > "$st" 2>/dev/null
  out="$(python3 "$BIN/fleet-client-upload.py" sweep 2>/dev/null)"
  [ -n "$out" ] && printf '%s\n' "$out" | sed "s/^/$(date '+%Y-%m-%dT%H:%M:%S') /" >> "$GDIR/inbox-swept.log" 2>/dev/null
  return 0
}

# selftest_watch — the selftests' tmux debris (issue #2970): a test server left
# running and the dead socket files beside the fleets' own, swept once an hour by
# fleet-selftest-reap.sh (never `default`, never a `fleet*` socket; a live server
# only when it is a test's — `selftest`-named or `-f /dev/null` with no client —
# and past its age gate) — and, since issue #4360, the processes a killed run left
# running from its test root (orphaned, its maker gone, ≥ FLEET_SELFTEST_PROC_SECS).
# FLEET_SELFTEST_REAP=0 turns it off.
selftest_watch() {
  [ "${FLEET_SELFTEST_REAP:-1}" != 0 ] || return 0
  [ -x "$BIN/fleet-selftest-reap.sh" ] || return 0
  _dg_dir || return 0
  local st="$GDIR/last-selftest-reap" last nowt out
  _dg_now; nowt=$_dg_t; _dg_read "$st" 0; last=$_dg_v
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((nowt - last)) -ge 3600 ] 2>/dev/null || return 0
  printf '%s\n' "$nowt" > "$st" 2>/dev/null
  out="$(bash "$BIN/fleet-selftest-reap.sh" 2>/dev/null)"
  case "$out" in *"reaped 0 dead socket(s), 0 live selftest server(s), 0 orphan temp dir(s), 0 orphan process"*|'') ;;
    *) printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$out" >> "$GDIR/selftest-reaped.log" 2>/dev/null ;; esac
  return 0
}

# tree_watch — the close-time sweep's backstop (issue #4360): fleet-window-reap.sh
# kills a closed window's orphaned trees when tmux runs its hook; a close whose
# hook never ran (the server died under it, a reboot, a worktree removed by hand)
# left them running — an issue-3637 web-chat server for 2 days 22 hours. Every
# TREE_EVERY seconds the same targets (fleet_orphan_trees: PPID=1, cwd in a fleet
# worktree / session scratchpad nobody works in, no rotation lease, nothing exempt)
# are reaped once their top is ≥ TREE_SECS old. FLEET_ORPHAN_TREE_SECS=0 turns it off.
tree_watch() {
  { [ "$TREE_SECS" -gt 0 ]; } 2>/dev/null || return 0
  [ -x "$BIN/fleet-window-reap.sh" ] || return 0
  _dg_dir || return 0
  local st="$GDIR/last-tree-sweep" last nowt out
  _dg_now; nowt=$_dg_t; _dg_read "$st" 0; last=$_dg_v
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((nowt - last)) -ge "$TREE_EVERY" ] 2>/dev/null || return 0
  printf '%s\n' "$nowt" > "$st" 2>/dev/null
  out="$(bash "$BIN/fleet-window-reap.sh" --aged "$TREE_SECS" 2>/dev/null)"
  [ -n "$out" ] && printf '%s\n' "$out" | sed "s/^/$(date '+%Y-%m-%dT%H:%M:%S') /" >> "$GDIR/tree-reaped.log" 2>/dev/null
  return 0
}

listen_watch() {
  { [ "$LISTEN_SECS" -gt 0 ]; } 2>/dev/null || return 0
  type fleet_reap_orphan_listeners >/dev/null 2>&1 || return 0
  _dg_dir || return 0
  local st="$GDIR/last-listen-sweep" last nowt mode=kill out
  _dg_now; nowt=$_dg_t; _dg_read "$st" 0; last=$_dg_v
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((nowt - last)) -ge "${LISTEN_EVERY:-300}" ] 2>/dev/null || return 0
  printf '%s\n' "$nowt" > "$st" 2>/dev/null
  [ "$LISTEN_ACTION" = kill ] || mode=dry
  out="$(fleet_reap_orphan_listeners "$mode" "$LISTEN_SECS" 2>/dev/null)"
  [ -n "$out" ] || return 0
  printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$out" >> "$GDIR/listen-reaped.log" 2>/dev/null
  notify "# ⚠ fleet orphaned listener(s)
A detached server from a closed fleet/Claude session was still listening $((LISTEN_SECS/3600))h+ later
(issue #1154) — a \`*:\` bind serves its cwd to the whole LAN. Action: \`${LISTEN_ACTION}\`.
\`\`\`
$out
\`\`\`
Bind temp servers to 127.0.0.1; show the operator a page with the fleet `open` tool."
  return 0
}

# --- transcript archive (issue #1299) ---------------------------------------
# ~/.claude/projects only grows; once a day, archive what is stale and unreferenced
# (bin/fleet-transcript-archive.sh holds every rule). Each call is budgeted so it
# never holds this tick past ~30s: a backlog (6000+ files on first run) drains over
# a few ticks — the stamp is written only once a pass FINISHES (exit 0), so an
# unfinished one (75) simply resumes on the next tick.
# A Homebrew keg poured under umask 077 is readable by its owner only, and every
# OTHER login on the machine loses what links it (python ssl, tmux — #2283). This
# tick runs on every login whatever install-sync is holding, so it is the one that
# can repair it within minutes; bin/fleet-brew-perms.sh changes nothing unless the
# machine has 2+ logins and this login owns the prefix.
brew_watch() {
  [ "${FLEET_BREW_PERMS:-1}" = 0 ] && return 0
  [ -x "$BIN/fleet-brew-perms.sh" ] || return 0
  _dg_dir || return 0
  local st="$GDIR/last-brew-perms" last nowt
  _dg_now; nowt=$_dg_t; _dg_read "$st" 0; last=$_dg_v
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((nowt - last)) -ge "${FLEET_BREW_PERMS_EVERY:-300}" ] 2>/dev/null || return 0
  printf '%s\n' "$nowt" > "$st" 2>/dev/null
  tmo 60 env FLEET_BREW_LOG="${FLEET_BREW_LOG:-$GDIR/brew-perms.log}" "$BIN/fleet-brew-perms.sh" --fix >/dev/null 2>&1
  return 0
}
# The connection certificate (issue #3455) is no longer this tick's
# (claude-fleet#3701): it is renewed when USED — `fleet` before it connects, ssh
# before it reaches a fleet machine (the `Match exec` fleet-login.py writes),
# an open client's keeper before it reads the hub — by `fleet-login.py renew
# --on-use`. A hosting login's own hub reads ride its node token, not the
# certificate, so nothing here needs one fresh: an unused certificate simply
# runs out, and the doctor's cert row says the next use renews it.
#
# ONE exception, the ops service's (issue #4594): a login the managed node's
# daemon took over (fleet_node_manages — `account adopt`) is maintained by the
# fleet, never by its person, and nothing else uses its certificate. Left to
# on-use renewal it ran out, and seven idle days later so did the device
# registration — then only a scan could bring it back, and a probe asked the
# operator to run `fleet login`. So this tick (an account task the node daemon
# runs demoted to the login) calls `fleet-login.py keep` every
# FLEET_MANAGED_CERT_EVERY (900 s): it renews by the device key under the margin
# and at least every two days. What the key cannot renew (exit 3) is ONE
# `breakage` alert per streak, in the ops service's words — never a question to
# the person. FLEET_MANAGED_CERT_KEEP=0 turns it off; not managed ⇒ nothing.
# FLEET_MANAGED_CERT_ALERT_CMD is the alert's seam (bin/fleet-managed-cert-selftest.sh).
managed_cert_watch() {
  [ "${FLEET_MANAGED_CERT_KEEP:-1}" = 0 ] && return 0
  [ -f "$BIN/fleet-login.py" ] && type fleet_node_manages >/dev/null 2>&1 || return 0
  fleet_node_manages || return 0
  _dg_dir || return 0
  local st="$GDIR/last-managed-cert" last nowt
  _dg_now; nowt=$_dg_t; _dg_read "$st" 0; last=$_dg_v
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((nowt - last)) -ge "${FLEET_MANAGED_CERT_EVERY:-900}" ] 2>/dev/null || return 0
  printf '%s\n' "$nowt" > "$st" 2>/dev/null
  ( ( out=$(tmo 60 python3 "$BIN/fleet-login.py" keep --quiet 2>&1 </dev/null); rc=$?
      printf '%s rc=%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$rc" "${out//$'\n'/ | }" >> "$GDIR/managed-cert.log" 2>/dev/null
      streak="$GDIR/managed-cert.alerted"
      if [ "$rc" = 3 ]; then
        [ -e "$streak" ] && exit 0
        : > "$streak"
        sock=$(fleet_sockets 2>/dev/null | head -n 1)
        bash "${FLEET_MANAGED_CERT_ALERT_CMD:-$BIN/fleet-alerts.sh}" event ${sock:+-L "$sock"} breakage \
          "fleet: managed login $(fleet_daemon_login)'s connection certificate can no longer be renewed by its device key — the ops service must re-register it (nobody on this login is asked to log in)" \
          >/dev/null 2>&1 || :
      elif [ "$rc" = 0 ]; then
        rm -f "$streak" 2>/dev/null
      fi ) & ) 2>/dev/null
  return 0
}
# --- rebuildable tool caches (task T1253) ---------------------------------------
# Under the warn line, at most once every 6 hours, hand back the disk that go-build,
# old playwright browsers, yarn / npm / uv and the fleet's stale bytecode hold
# (bin/fleet-cache-reclaim.py holds the list). Detached: emptying an npm cache can
# take minutes and this tick must not — and never through nohup, which exits under
# the node daemon (no console) so this never ran on a managed machine: fleet-detach.py.
# FLEET_DISK_CACHE_RECLAIM=0 turns it off.
cache_watch() {
  [ "${FLEET_DISK_CACHE_RECLAIM:-1}" = 0 ] && return 0
  [ -f "$BIN/fleet-cache-reclaim.py" ] || return 0
  local free st last nowt
  free=$(free_gb); [ -n "$free" ] || return 0
  [ "$free" -lt "$WARN_GB" ] || return 0
  _dg_dir || return 0
  # (below the warn line: this clock is `date`, as the low-disk branch's is)
  st="$GDIR/last-cache-reclaim"; nowt="$(now)"; _dg_read "$st" 0; last=$_dg_v
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((nowt - last)) -ge 21600 ] || return 0
  printf '%s\n' "$nowt" > "$st" 2>/dev/null
  ( cd / && python3 "$BIN/fleet-detach.py" sh -c 'printf "%s free=%sG " "$(date "+%Y-%m-%dT%H:%M:%S")" "$1"; python3 "$2" --run' _ \
      "$free" "$BIN/fleet-cache-reclaim.py" 198<&- >> "$GDIR/cache-reclaim.log" 2>&1 </dev/null & ) >/dev/null 2>&1
  return 0
}
# --- the Go build cache, continuously ---------------------------------------------
# Sessions' Go builds wrote 23.5 GB into one login's go-build in a day (a managed Mac,
# 2026-12-10); Go trims only after 5 days and cache_watch empties it only under the
# warn line. Hourly, at any free space, bin/fleet-gocache-cap.py removes entries
# unused for FLEET_GOCACHE_MAX_AGE_HOURS (24), then oldest first down to
# FLEET_GOCACHE_MAX_GB (8) — entry files only, never one under 2 hours old, never
# `go clean`. Detached, logged in diskguard/gocache-cap.log. FLEET_GOCACHE_CAP=0 off.
gocache_watch() {
  [ "${FLEET_GOCACHE_CAP:-1}" = 0 ] && return 0
  [ -f "$BIN/fleet-gocache-cap.py" ] || return 0
  _dg_dir || return 0
  local st="$GDIR/last-gocache-cap" last nowt
  _dg_now; nowt=$_dg_t; _dg_read "$st" 0; last=$_dg_v
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((nowt - last)) -ge 3600 ] 2>/dev/null || return 0
  printf '%s\n' "$nowt" > "$st" 2>/dev/null
  ( cd / && python3 "$BIN/fleet-detach.py" python3 "$BIN/fleet-gocache-cap.py" --run --log "$GDIR/gocache-cap.log" \
      198<&- >> "$GDIR/gocache-cap.log" 2>&1 </dev/null & ) >/dev/null 2>&1
  return 0
}
# --- the login's temp dir (issue #5883) -----------------------------------------
# macOS empties DARWIN_USER_TEMP_DIR only at boot: a node up 32 days held ~110,000
# entries, 5.8 GB. Hourly, at any free space, bin/fleet-tmp-sweep.py removes the
# top-level entries in which nothing changed for FLEET_TMP_SWEEP_DAYS (3), never a
# socket or one holding one, never tmux-* ssh-* claude-* codex-* fleet-* com.apple.*
# TemporaryItems. Detached (the first pass over 100,000 entries takes a while), one
# line a run in diskguard/tmp-sweep.log. FLEET_TMP_SWEEP=0 turns it off.
tmp_watch() {
  [ "${FLEET_TMP_SWEEP:-1}" = 0 ] && return 0
  [ -f "$BIN/fleet-tmp-sweep.py" ] || return 0
  _dg_dir || return 0
  local st="$GDIR/last-tmp-sweep" last nowt
  _dg_now; nowt=$_dg_t; _dg_read "$st" 0; last=$_dg_v
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((nowt - last)) -ge 3600 ] 2>/dev/null || return 0
  printf '%s\n' "$nowt" > "$st" 2>/dev/null
  ( cd / && python3 "$BIN/fleet-detach.py" sh -c 'printf "%s " "$(date "+%Y-%m-%dT%H:%M:%S")"; python3 "$1" --run' _ \
      "$BIN/fleet-tmp-sweep.py" 198<&- >> "$GDIR/tmp-sweep.log" 2>&1 </dev/null & ) >/dev/null 2>&1
  return 0
}
# --- the tiers (space_watch): give space back well before the floor -----------------
# Relative to the volume, before the warn/floor lines (which stay as they were):
#   strip   free < FLEET_DISK_STRIP_GB (default the larger of 40 GB and 9% of the
#           volume): the regenerable build output (node_modules dist build .next
#           .turbo — ignored dirs only, never one another checkout links into) of
#           every linked worktree of this login's hosted repos with no process
#           inside, not locked, no write for FLEET_DISK_STRIP_IDLE (6 h) —
#           bin/fleet_worktree_space.py strip; at most every FLEET_DISK_STRIP_EVERY
#           (3600 s), its own budget FLEET_DISK_STRIP_BUDGET (600 s)
#   release free < FLEET_DISK_RELEASE_GB (the larger of 25 GB and 5.5%): cold-parked
#           worktrees released, the ones holding the most bytes of their own first
#           (APFS clones counted at their private size — fleet_disk_private.py; a
#           cloned worktree's du is mostly blocks shared with the base), under
#           the cold release's own rules
#           (clean, build output only, every commit on a remote ref, nothing inside;
#           branch kept, a wake makes it again) whatever their age —
#           fleet_park_cold.py release-due --min-age 0, at most
#           FLEET_DISK_RELEASE_MAX (10) a pass, every FLEET_DISK_RELEASE_EVERY (1800 s)
# Both detached (fleet-detach.py: no console needed) and logged in
# diskguard/space.log. FLEET_DISK_TIERS=0 turns both off.
vol_gb() {
  df -Pk "$TARGET" 2>/dev/null | awk 'NR==2 { printf "%d", int($2/1048576) }'
}
tier_gb() {   # <knob value> <floor GB> <per-mille of the volume> <volume GB>
  case "$1" in ''|*[!0-9]*) ;; *) printf '%s' "$1"; return 0 ;; esac
  local v=$(( $4 * $3 / 1000 ))
  [ "$v" -gt "$2" ] && printf '%s' "$v" || printf '%s' "$2"
}
space_mains() {
  local f
  for f in "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}"/fleets/*/repos/*.conf; do
    [ -f "$f" ] || continue
    sed -n 's/^FLEET_MAIN="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "$f"
  done | sort -u
}
space_due() {   # <stamp name> <every> → 0 (and stamp) when that long has passed
  local st="$GDIR/$1" last nowt
  _dg_now; nowt=$_dg_t; _dg_read "$st" 0; last=$_dg_v
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((nowt - last)) -ge "$2" ] 2>/dev/null || return 1
  printf '%s\n' "$nowt" > "$st" 2>/dev/null
}
space_watch() {
  [ "${FLEET_DISK_TIERS:-1}" = 0 ] && return 0
  [ -f "$BIN/fleet_worktree_space.py" ] || return 0
  local free vol strip rel log mains every
  free=$(free_gb); [ -n "$free" ] || return 0
  vol=$(vol_gb); case "$vol" in ''|*[!0-9]*) vol=0 ;; esac
  strip=$(tier_gb "${FLEET_DISK_STRIP_GB:-}" 40 90 "$vol")
  rel=$(tier_gb "${FLEET_DISK_RELEASE_GB:-}" 25 55 "$vol")
  [ "$free" -lt "$strip" ] || [ "$free" -lt "$rel" ] || return 0
  _dg_dir || return 0
  log="$GDIR/space.log"
  if [ "$free" -lt "$strip" ]; then
    every=${FLEET_DISK_STRIP_EVERY:-3600}; case "$every" in ''|*[!0-9]*) every=3600 ;; esac
    if space_due last-space-strip "$every"; then
      mains=$(space_mains)
      if [ -n "$mains" ]; then
        printf '%s free=%sG < strip %sG (volume %sG): strip pass\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$free" "$strip" "$vol" >> "$log" 2>/dev/null
        # shellcheck disable=SC2086  # one main checkout a line, none with a space (fleet_worktree_dir)
        ( cd / && IFS=$'\n' && python3 "$BIN/fleet-detach.py" python3 "$BIN/fleet_worktree_space.py" strip \
            --idle "${FLEET_DISK_STRIP_IDLE:-21600}" --budget "${FLEET_DISK_STRIP_BUDGET:-600}" --lock "$GDIR/space-strip.lock" \
            $mains 198<&- >> "$log" 2>&1 </dev/null & ) >/dev/null 2>&1
      fi
    fi
  fi
  if [ "$free" -lt "$rel" ] && [ -f "$BIN/fleet_park_cold.py" ]; then
    every=${FLEET_DISK_RELEASE_EVERY:-1800}; case "$every" in ''|*[!0-9]*) every=1800 ;; esac
    if space_due last-space-release "$every"; then
      printf '%s free=%sG < release %sG (volume %sG): cold-park release pass\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$free" "$rel" "$vol" >> "$log" 2>/dev/null
      ( cd / && python3 "$BIN/fleet-detach.py" python3 "$BIN/fleet_park_cold.py" release-due --min-age 0 --by-size \
          --limit "${FLEET_DISK_RELEASE_MAX:-10}" 198<&- >> "$log" 2>&1 </dev/null & ) >/dev/null 2>&1
    fi
  fi
  return 0
}
# --- worktree dedupe (APFS clones) -------------------------------------------------
# A worktree made before worktrees were clones (fleet_worktree_populate) holds a
# full copy of every file. Every FLEET_WORKTREE_DEDUPE_EVERY (3600 s), detached,
# bin/fleet_worktree_clone.py convert turns each tracked file of every idle linked
# worktree (no process inside — a pane's shell included —, not locked, nothing
# written for FLEET_WORKTREE_DEDUPE_IDLE, 3600 s) that is byte-identical to the
# repo's clone base into a clone of it, in place; a modified, untracked or ignored
# file is never touched, and a busy worktree waits for a later pass. A main with
# no base yet gets one first. The very first pass on a login is a dry run (what it
# would give back), every later one real; FLEET_WORKTREE_DEDUPE_BUDGET (900 s) a
# pass; one line a worktree in diskguard/worktree-dedupe.log. macOS only;
# FLEET_WORKTREE_DEDUPE=0 (or FLEET_WORKTREE_CLONE=0) turns it off.
dedupe_watch() {
  [ "${FLEET_WORKTREE_CLONE:-1}" = 0 ] && return 0
  [ "${FLEET_WORKTREE_DEDUPE:-1}" = 0 ] && return 0
  [ "$(uname -s 2>/dev/null)" = Darwin ] || [ -n "${FLEET_CLONE_FAKE:-}" ] || return 0
  [ -f "$BIN/fleet_worktree_clone.py" ] || return 0
  _dg_dir || return 0
  local every mains dry='' root=''
  every=${FLEET_WORKTREE_DEDUPE_EVERY:-3600}; case "$every" in ''|*[!0-9]*) every=3600 ;; esac
  space_due last-worktree-dedupe "$every" || return 0
  mains=$(space_mains); [ -n "$mains" ] || return 0
  if [ ! -f "$GDIR/worktree-dedupe.dry-done" ]; then
    dry=--dry-run; : > "$GDIR/worktree-dedupe.dry-done"
  fi
  type fleet_worktree_root >/dev/null 2>&1 && root=$(fleet_worktree_root)
  # shellcheck disable=SC2086  # one main checkout a line, none with a space (fleet_worktree_dir)
  ( cd / && IFS=$'\n' && FLEET_WORKTREE_ROOT="$root" python3 "$BIN/fleet-detach.py" python3 "$BIN/fleet_worktree_clone.py" \
      convert $dry --idle "${FLEET_WORKTREE_DEDUPE_IDLE:-3600}" --budget "${FLEET_WORKTREE_DEDUPE_BUDGET:-900}" \
      $mains 198<&- >> "$GDIR/worktree-dedupe.log" 2>&1 </dev/null & ) >/dev/null 2>&1
  return 0
}
transcript_watch() {
  [ "${FLEET_TRANSCRIPT_ARCHIVE:-1}" = 0 ] && return 0
  [ -x "$BIN/fleet-transcript-archive.sh" ] || return 0
  _dg_dir || return 0
  local st="$GDIR/last-transcript-archive" last nowt out rc
  _dg_now; nowt=$_dg_t; _dg_read "$st" 0; last=$_dg_v
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((nowt - last)) -ge "${FLEET_TRANSCRIPT_ARCHIVE_EVERY:-86400}" ] 2>/dev/null || return 0
  out="$(tmo 120 "$BIN/fleet-transcript-archive.sh" --run --budget "${FLEET_TRANSCRIPT_ARCHIVE_BUDGET:-30}" 2>&1)"; rc=$?
  [ "$rc" = 0 ] && printf '%s\n' "$nowt" > "$st" 2>/dev/null
  [ -n "$out" ] && printf '%s rc=%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$rc" "$out" >> "$GDIR/transcript-archive.log" 2>/dev/null
  return 0
}

# --- machine load (issue #697) ----------------------------------------------
# Shared by --orphans and the incident capture, and re-read by bin/fleet-doctor.sh
# through --orphans. Portable across macOS (sysctl) and Linux (/proc).
machine_cores() {
  { sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null; } \
    | head -1 | awk '{ n=$1+0; print (n>0 ? n : 1) }'
}
machine_load() {   # 1-minute load average, or '' if unreadable
  { sysctl -n vm.loadavg 2>/dev/null | tr -d '{}' \
    || awk '{print $1}' /proc/loadavg 2>/dev/null; } \
    | head -1 | awk '{ print ($1+0) }'
}

# --- fseventsd pressure (issue #889) ------------------------------------------
# On 2026-09-22 every new session froze 6-8s at spawn and it took an hour of
# manual digging to find why: macOS's file-event daemon had grown to 2.9 GB and
# pegged a core, so every process that opened a watch waited on it. Nothing in the
# fleet looked at it, because it is not the fleet's process — it is the machine's.
# Unmanaged logins report it. Managed machines use fleet-fseventsd.py as root
# to recover memory; this legacy reminder does not duplicate its restart alert.
#
# fseventsd_probe → "<rss-MB>\t<%cpu>\t<etime>" for the largest fseventsd, or
# nothing on Linux / when it is absent. The doctor re-reads it through --fseventsd,
# so the watchdog and the doctor share one definition of "the number".
fseventsd_probe() {
  [ "$(uname -s 2>/dev/null)" = Darwin ] || return 0
  fleet_ps rss=,pcpu=,etime=,comm= 2>/dev/null | awk '
    { c = $4; for (i = 5; i <= NF; i++) c = c " " $i }
    c == "fseventsd" || c ~ /\/fseventsd$/ {
      if (!seen || $1+0 > best) { best = $1+0; cpu = $2; et = $3; seen = 1 }
    }
    END { if (seen) printf "%d\t%s\t%s\n", int(best / 1024), cpu, et }'
}
# fseventsd_over <mb> <cpu> → rc 0 iff either reading is over its line.
fseventsd_over() {
  awk -v m="${1:-0}" -v c="${2:-0}" -v wm="$FSEV_MB" -v wc="$FSEV_CPU" \
    'BEGIN{ exit !((m+0 >= wm+0) || (c+0 >= wc+0)) }'
}
# fseventsd_watch — the --watch tick's share: over the line → ONE reminder per
# FSEV_REMIND (to the notifier + a toast on every fleet), never a kill. The stamp
# clears when it recovers, so a fresh episode later the same day is reported.
fseventsd_watch() {
  # A managed login (FLEET_MACHINE_TASKS=off) leaves it to the machine: the node
  # daemon's own `diskguard` task runs this same tick for the whole machine
  # (conf/node-tasks.tsv), the fix is `sudo`, which a tenant has not, and nine
  # logins each scanning every process for one daemon's size was the cost.
  [ "${FLEET_MACHINE_TASKS:-}" = off ] && return 0
  [ "${FLEET_NODE:-}" = 1 ] && return 0
  local line mb cpu et stamp last nowt s
  line="$(fseventsd_probe)"; stamp="$GDIR/last-fseventsd-remind"
  [ -n "$line" ] || return 0
  mb="$(printf '%s' "$line" | cut -f1)"; cpu="$(printf '%s' "$line" | cut -f2)"
  et="$(printf '%s' "$line" | cut -f3)"
  if ! fseventsd_over "$mb" "$cpu"; then rm -f "$stamp" 2>/dev/null; return 0; fi
  nowt="$(now)"; _dg_read "$stamp" 0; last=$_dg_v
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $(( nowt - last )) -lt "$FSEV_REMIND" ] && return 0
  mkdir -p "$GDIR" 2>/dev/null; printf '%s\n' "$nowt" > "$stamp" 2>/dev/null || true
  notify "# ⚠ fseventsd is under pressure
macOS's file-event daemon holds **${mb} MB** RSS at **${cpu}% CPU** (up ${et}); the
warn line is ${FSEV_MB} MB / ${FSEV_CPU}%. This is what froze every new session
6-8s at spawn on 2026-09-22 (issue #889). Fix: \`sudo killall fseventsd\` — launchd
restarts it immediately. Reported once a day; the fleet never kills it."
  # recorded, not flashed (issue #1617): once a day, nothing breaks before you look
  bash "$BIN/fleet-alerts.sh" event fseventsd "fleet: fseventsd at ${mb} MB / ${cpu}% CPU — new sessions stall at spawn; run \`sudo killall fseventsd\` (launchd restarts it)" >/dev/null 2>&1 || true
  return 0
}

# --- one process table per tick ------------------------------------------------
# crash_watch (the metrics row: its claude count and top RSS) and mem_watch (the
# largest fleet processes) each walked the whole process table with argv — over
# ~2000 processes on a machine of many logins, every login, every minute. ps_table
# takes it ONCE, right before them, into the login's own diskguard dir (0600,
# replaced atomically, removed by ps_table_done); _FLEET_PS_TABLE is a plain shell
# variable, never exported, so nothing this tick starts reads a table it did not
# take. No table (refresh busy/failed) ⇒ readers use the shared cache or return unavailable.
ps_table() {
  _FLEET_PS_TABLE=
  _dg_dir || return 0
  local t="$GDIR/ps-table" tmp="$GDIR/ps-table.$$"
  if ( umask 077; fleet_ps pid=,ppid=,uid=,rss=,etime=,command= > "$tmp" 2>/dev/null ) \
     && [ -s "$tmp" ] && mv -f "$tmp" "$t" 2>/dev/null; then
    _FLEET_PS_TABLE="$t"
  else
    rm -f "$tmp" 2>/dev/null
  fi
  return 0
}
ps_table_done() {
  [ -n "${_FLEET_PS_TABLE:-}" ] && rm -f "$_FLEET_PS_TABLE" 2>/dev/null
  _FLEET_PS_TABLE=
  return 0
}

# --- the record a reboot leaves behind (issue #1294) ----------------------------
# Every --watch tick appends one machine-metrics row (fleet_metrics_append;
# memguard adds one every 10s under pressure) — the curve before a freeze.
crash_watch() {
  if [ "${FLEET_METRICS:-1}" != 0 ] && command -v fleet_metrics_append >/dev/null 2>&1; then
    fleet_metrics_append diskguard
  fi
  return 0
}

# --- memory pressure + file / pty tables (issue #1293, EPIC #1291) -------------
# 2026-10-03 the kernel was already killing background processes for a dozen
# minutes before the mini froze, and neither the doctor nor a notifier said a
# word. The readings are fleet-lib's (fleet_mem_probe / fleet_files_probe /
# fleet_pty_probe), so memguard, this tick and the doctor share one number.
#
# resources_report — the --resources rows (see the header). The doctor is /bin/sh
# and cannot source fleet-lib, so it reads them through here like --fseventsd.
resources_report() {
  local m f p
  # Sourced (the selftest), BIN came from $0 = bash and fleet-lib never loaded.
  # shellcheck source=/dev/null
  type fleet_mem_probe >/dev/null 2>&1 \
    || { [ -f "$(dirname "${BASH_SOURCE[0]}")/fleet-lib.sh" ] && . "$(dirname "${BASH_SOURCE[0]}")/fleet-lib.sh"; }
  type fleet_mem_probe >/dev/null 2>&1 || return 0
  # Only all-numeric readings pass: a garbled probe is "no reading", never a level.
  m="$(fleet_mem_probe | awk 'NF == 4 && $0 ~ /^[0-9 ]+$/')"; [ -n "$m" ] && printf 'mem %s\n' "$m"
  fleet_proc_mem_rows 2>/dev/null | awk -F'\t' '$5 == "agent" || $5 == "fleet" {
      split($6, a, " "); n = a[1]; sub(/.*\//, "", n)
      if ((n == "node" || n ~ /^python/ || n == "bash" || n == "sh" || n == "zsh") && a[2] != "") {
        m = a[2]; sub(/.*\//, "", m); n = n " " m }
      printf "top %s\t%s\t%s\n", $1, $3, substr(n, 1, 40); if (++k >= 3) exit }'
  f="$(fleet_files_probe | awk 'NF == 2 && $0 ~ /^[0-9 ]+$/ && $2 > 0')"; [ -n "$f" ] && printf 'files %s\n' "$f"
  p="$(fleet_pty_probe | awk 'NF == 2 && $0 ~ /^[0-9 ]+$/ && $2 > 0')"; [ -n "$p" ] && printf 'pty %s\n' "$p"
  return 0
}
# over_pct <used> <max> <pct> → rc 0 iff used/max ≥ pct%.
over_pct() {
  awk -v u="${1:-0}" -v m="${2:-0}" -v w="${3:-80}" 'BEGIN{ exit !(m > 0 && u * 100 >= w * m) }'
}
# mem_edge <kind> <now-bad 0|1|level> <message> — EDGE-triggered: notify only when
# <kind> goes from fine to bad (or, for memory, to a WORSE level), never on every
# tick it stays bad, and never twice inside MEM_COOLDOWN. The last state is kept
# per kind in $GDIR/res-<kind>.state; the last notice in .notified.
mem_edge() {
  local kind="$1" cur="$2" msg="$3" sf prev last nowt
  sf="$GDIR/res-$kind.state"; _dg_dir
  _dg_read "$sf" ''; prev=$_dg_v; case "$prev" in ''|*[!0-9]*) prev=0 ;; esac
  printf '%s\n' "$cur" > "$sf" 2>/dev/null || true
  # memory's "fine" is level 1 (normal); the tables' is 0
  [ "$kind" = memory ] && { [ "$prev" -le 1 ] && prev=0; [ "$cur" -le 1 ] && cur=0; }
  [ "$cur" -gt "$prev" ] || return 0
  nowt="$(now)"; last="$(cat "$sf.notified" 2>/dev/null)"
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $(( nowt - last )) -lt "$MEM_COOLDOWN" ] && return 0
  printf '%s\n' "$nowt" > "$sf.notified" 2>/dev/null || true
  notify "$msg"
}
# home_watch — a live fleet whose `home` pane is dead gets a fresh shell (issue
# #1801): the backstop for the pane-died hook a lost SIGCHLD never fires.
home_watch() {
  type fleet_home_heal >/dev/null 2>&1 || return 0
  local s out
  for s in $(fleet_sockets 2>/dev/null); do
    # No coordinating seat is reopened here (issue #3118): a closed session
    # stays closed.
    out="$(fleet_home_heal "$s" "$s")"
    [ -n "$out" ] || continue
    mkdir -p "$GDIR" 2>/dev/null
    printf '%s %s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$s" "$out" >> "$GDIR/home-heal.log" 2>/dev/null
  done
  return 0
}

# resident_watch — the hand that watches the spinner (issue #1849): a KeepAlive
# unit taken out of the domain by `launchctl bootout` is never restarted, and the
# spinner is what puts every OTHER unit back (this one included). So each tick
# asks fleet-daemon-watch.sh --resident to bootstrap an unloaded spinner / webhook
# whose plist is still on disk — a managed login and a pure client have none, and
# a loaded unit costs one `launchctl print`. Detached: it may wait out its grace.
resident_watch() {
  [ "${FLEET_RESIDENT_WATCH:-1}" = 0 ] && return 0
  [ -f "$BIN/fleet-daemon-watch.sh" ] || return 0
  ( bash "$BIN/fleet-daemon-watch.sh" --resident >/dev/null 2>&1 & ) 2>/dev/null
  return 0
}

# restore_watch — the --watch tick's share of «the fleet never stays down» (issue
# #1784): fleet-restore.sh --auto rebuilds a fleet whose session vanished (a crash,
# a kill-server, the last window closing) when the machine admits new sessions,
# reopening only the sessions that were still running. Detached: a rebuild takes
# longer than a tick, and the rest of the tick must not wait on it; --auto holds a
# lock, so overlapping ticks never restore twice.
restore_watch() {
  [ "${FLEET_AUTO_RESTORE:-1}" = 0 ] && return 0
  [ -x "$BIN/fleet-restore.sh" ] || return 0
  # A busy machine is left alone: the same gate a new spawn passes. Asked HERE,
  # not in fleet-restore.sh, which an operator runs to re-house running sessions.
  command -v fleet_machine_admit >/dev/null 2>&1 && ! fleet_machine_admit --short >/dev/null && return 0
  ( bash "$BIN/fleet-restore.sh" --auto >/dev/null 2>&1 & ) 2>/dev/null
  return 0
}

# macos_watch — the BSD half on master (issues #2286, #3120, #3143, T889): a red macOS
# nightly is a bug a Mac will meet (Macs still update — nothing holds them back, #4671),
# so bin/fleet-macos-watch.sh says it once per red run, pushes the person once a
# streak is red two nights, and spawns nobody; the log gets a line only on a change. Only a repo whose base checkout carries BOTH the watched
# workflow (selftests-macos.yml, the nightly full run since #4663) and bin/fleet-stable.sh is read (business repos never are); throttled inside the
# watcher (FLEET_MACOS_WATCH_SECS); FLEET_MACOS_WATCH=0 turns it off. Each fleet
# in a subshell, so one conf never colours the next; detached, a read is network.
# The tick itself costs one `date` while nothing can be due (macos_watch_due): the
# last fan-out left `global/macos-watch/.scan` — when it ran, then one
# `<slug>\t<FLEET_MACOS_WATCH_SECS>` line per repo it handed to the watcher — and
# until one of THOSE repos' stamps is an interval old (5 s of slack: the watcher's
# own clock decides, as before) no conf is loaded, no repo listed, no watcher
# started. It was ~40 forks a tick per login for an answer read once in ten
# minutes — and the same again on a login that hosts no such repo at all, which
# now looks once an interval (so a repo that newly carries the workflow is first
# read ≤ FLEET_MACOS_WATCH_SECS later, not ≤ one tick; a red run's alert keeps its
# bound). A watcher that did not stamp (the previous one still holds the lock, no
# gh) leaves its stamp old: fanned out again next tick, as before.
macos_watch_due() {   # <state dir> <now> → 0 fan out · 1 nothing can be due yet
  local sd="$1" now="$2" every line t0='' slug secs last n=0
  every="${FLEET_MACOS_WATCH_SECS:-600}"; case "$every" in ''|*[!0-9]*) every=600 ;; esac
  [ -r "$sd/.scan" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    if [ -z "$t0" ]; then
      t0="$line"; case "$t0" in ''|*[!0-9]*) return 0 ;; esac
      continue
    fi
    slug="${line%%$'\t'*}"; secs="${line#*$'\t'}"
    [ -n "$slug" ] || continue
    case "$secs" in ''|*[!0-9]*) return 0 ;; esac
    n=$((n + 1)); last=''
    [ -r "$sd/$slug.stamp" ] && IFS= read -r last < "$sd/$slug.stamp"
    case "$last" in ''|*[!0-9]*) return 0 ;; esac
    [ $((now - last)) -lt $((secs - 5)) ] || return 0
  done < "$sd/.scan"
  [ -n "$t0" ] || return 0
  [ "$n" -gt 0 ] || [ $((now - t0)) -lt "$every" ] || return 0
  return 1
}
macos_watch() {
  [ "${FLEET_MACOS_WATCH:-1}" = 0 ] && return 0
  [ -f "$BIN/fleet-macos-watch.sh" ] || return 0
  type fleet_load_conf >/dev/null 2>&1 || return 0
  local s sd="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/global/macos-watch" now scan
  now="${EPOCHSECONDS:-}"; [ -n "$now" ] || now=$(date +%s)
  macos_watch_due "$sd" "$now" || return 0
  mkdir -p "$sd" 2>/dev/null
  scan="$sd/.scan.$$"
  ( ( printf '%s\n' "$now" > "$scan" 2>/dev/null
    for s in $(fleet_sockets 2>/dev/null); do
      [ -f "$(fleet_conf_file "$s")" ] || continue
      ( fleet_load_conf "$s" >/dev/null 2>&1
        [ "${FLEET_MACOS_WATCH:-1}" = 0 ] && exit 0
        fleet_repos "$s" | while IFS= read -r r; do
          [ -n "$r" ] || continue
          ( fleet_load_repo_conf "$s" "$r" >/dev/null 2>&1
            main="${FLEET_MAIN:-}"
            [ -n "$main" ] && [ -f "$main/.github/workflows/${FLEET_MACOS_WORKFLOW:-selftests-macos.yml}" ] && [ -f "$main/bin/fleet-stable.sh" ] || exit 0
            [ "${FLEET_MACOS_WATCH:-1}" = 0 ] && exit 0     # this repo's conf turned it off: the watcher would leave at once
            # the watcher's own slug (fleet_slug) and interval: what macos_watch_due reads back
            if type fleet_slug >/dev/null 2>&1; then slug=$(fleet_slug "$r"); else slug="${r//\//-}"; fi
            secs="${FLEET_MACOS_WATCH_SECS:-600}"; case "$secs" in ''|*[!0-9]*) secs=600 ;; esac
            printf '%s\t%s\n' "$slug" "$secs" >> "$scan" 2>/dev/null
            out=$(bash "$BIN/fleet-macos-watch.sh" --repo "$r" --session "$s" 2>&1)
            [ -z "$out" ] || { mkdir -p "$GDIR" 2>/dev/null
              printf '%s %s %s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$s" "$r" "${out//$'\n'/ | }" >> "$GDIR/macos-watch.log" 2>/dev/null; } )
        done )
    done
    mv -f "$scan" "$sd/.scan" 2>/dev/null ) & ) 2>/dev/null
  return 0
}

# node_role_watch — keep the hub's word on what this node is (issue #4886):
# fleet_node_role asks GET /v1/node/self at most once an hour and keeps the answer
# in $FLEET_CONF_DIR/node-role, which a spawn reads without asking. No hub / no
# node token ⇒ nothing asked. FLEET_NODE_ROLE_TICK=0 off.
node_role_watch() {
  [ "${FLEET_NODE_ROLE_TICK:-1}" = 0 ] && return 0
  command -v fleet_node_role >/dev/null 2>&1 || return 0
  fleet_node_role >/dev/null 2>&1
  return 0
}

# mem_watch — the --watch tick's share: one notice per edge, per kind.
mem_watch() {
  local rows mem lvl av co sw top u m w word kind
  rows="$(resources_report)"
  mem="$(printf '%s\n' "$rows" | awk '$1 == "mem" { print $2, $3, $4, $5; exit }')"
  if [ -n "$mem" ]; then
    read -r lvl av co sw <<EOF
$mem
EOF
    case "$lvl" in 4) word=critical ;; 2) word=warn ;; *) word=normal ;; esac
    top="$(printf '%s\n' "$rows" | awk -F'\t' '$1 ~ /^top / { sub(/^top /, "", $1); printf "%s%s (pid %s, %s MB)", (k++ ? ", " : ""), $3, $1, $2 }')"
    mem_edge memory "${lvl:-1}" "# ⚠ memory pressure: ${word}
$(hostname -s 2>/dev/null) is at memory-pressure **${word}** — ${av}% available, compressor ${co}%, swap ${sw} MB.
Largest fleet processes: ${top:-none}.
On 2026-10-03 the kernel was killing background processes for minutes before the machine froze (issue #1293).
\`bin/fleet-memguard.sh --once --dry-run\` shows what memguard would stop; \`fleet-doctor\` → memory."
  fi
  for kind in files pty; do
    read -r u m <<EOF
$(printf '%s\n' "$rows" | awk -v k="$kind" '$1 == k { print $2, $3; exit }')
EOF
    [ -n "${u:-}" ] && [ -n "${m:-}" ] || continue
    if [ "$kind" = files ]; then w="$FILES_PCT"; else w="$PTY_PCT"; fi
    if over_pct "$u" "$m" "$w"; then
      mem_edge "$kind" 1 "# ⚠ ${kind} table at $(( u * 100 / m ))%
$(hostname -s 2>/dev/null): ${u} of ${m} $([ "$kind" = files ] && echo 'open files (kern.num_files / kern.maxfiles)' || echo 'terminals (ptys)') in use — over the ${w}% line.
When it fills, no session can open a file or a pane: the whole machine stalls (EPIC #1291 ④). \`fleet-doctor\` → ${kind}."
    else
      mem_edge "$kind" 0 ""
    fi
  done
  return 0
}

# When sourced by the selftest (FLEET_DISKGUARD_SOURCE=1) stop here: expose the
# functions above, run no mode. `return` is valid because we're being sourced.
[ "${FLEET_DISKGUARD_SOURCE:-}" = 1 ] && return 0 2>/dev/null

case "${1:-}" in
  --free)
    free_gb; echo
    ;;
  --gate)
    floor="${2:-$FLOOR_GB}"
    free=$(free_gb)
    # If df failed (empty), fail OPEN — never block the fleet on a measurement bug.
    [ -z "$free" ] && exit 0
    if [ "$free" -lt "$floor" ]; then
      echo "fleet-diskguard: LOW DISK — ${free}GB free < ${floor}GB floor on $TARGET; refusing to add fleet load" >&2
      exit 3
    fi
    ;;
  --probe)
    free=$(free_gb); [ -z "$free" ] && free=-1
    inc=$(capture "manual --probe" "$free")
    now > "$STAMP" 2>/dev/null || true
    echo "fleet-diskguard: incident written → $inc"
    ;;
  --cpu-watch)
    cpu_watch
    ;;
  --cache-watch)
    cache_watch
    ;;
  --gocache-watch)
    gocache_watch
    ;;
  --space-watch)
    space_watch
    ;;
  --dedupe-watch)
    dedupe_watch
    ;;
  --metrics)
    fleet_metrics_row diskguard
    ;;
  --orphan-watch)
    orphan_watch
    ;;
  --fseventsd)
    fseventsd_probe
    ;;
  --resources)
    resources_report
    ;;
  --listeners)
    # Only the LAN-exposed ones: loopback is private and a tailnet bind is deliberate.
    type fleet_listen_fleet_rows >/dev/null 2>&1 || exit 0
    fleet_listen_fleet_rows | awk -F'\t' '$4=="lan" { printf "%s\t%s\t%s\t%s\t%s\n", $1, $5, $3, $6, $7 }'
    ;;
  --orphan-listeners)
    type fleet_reap_orphan_listeners >/dev/null 2>&1 || exit 0
    fleet_reap_orphan_listeners dry "$LISTEN_SECS"
    ;;
  --brew-watch)
    brew_watch; exit 0 ;;
  --listen-watch)
    listen_watch
    ;;
  --tree-watch)
    tree_watch
    ;;
  --orphans)
    # No sustain filter and no state: "what is hot RIGHT NOW". A human (or the
    # doctor) asking this question wants the current truth, not a 5-minute-old
    # verdict. Columns: pid / %cpu / etime / rss MB / argv. The RSS column (issue
    # #1292) is what lets this list and `fleet-memguard.sh --once` be read side by
    # side: an orphan burning CPU is often the one holding the memory too.
    orphan_candidates "$ORPHAN_PCT" | while IFS='|' read -r opid opcpu ocmd; do
      [ -n "$opid" ] || continue
      read -r oet orss <<EOF2
$(ps -o etime=,rss= -p "$opid" 2>/dev/null)
EOF2
      case "${orss:-}" in ''|*[!0-9]*) orss='?' ;; *) orss=$(( orss / 1024 )) ;; esac
      printf '%s\t%s\t%s\t%s\t%s\n' "$opid" "$opcpu" "${oet:-?}" "$orss" "$ocmd"
    done
    ;;
  --cert)                                       # retired (#3701): renewed when used, never by this tick
    :
    ;;
  --watch)
    _dg_pin                                       # the tick's one clock for its throttles (FLEET_DISK_FAST)
    cpu_watch                                     # runaway-CPU check runs every tick
    orphan_watch                                  # orphaned-runaway check (#697), likewise
    fseventsd_watch                               # fseventsd bloat reminder (#889), report-only
    listen_watch                                  # orphaned-listener sweep (#1154), throttled
    inbox_watch                                   # what clients sent gone sessions (#2757), throttled
    selftest_watch                                # selftests' tmux debris + processes (#2970, #4360), hourly
    tree_watch                                    # a closed window's trees its hook missed (#4360)
    ps_table                                      # ONE process table for the two readers below
    crash_watch                                   # a metrics row every tick (#1294)
    mem_watch                                     # memory / files / pty edges (#1293), notify-only
    ps_table_done
    transcript_watch                              # daily transcript archive (#1299), budgeted
    cache_watch                                   # under the warn line: rebuildable caches (T1253), detached
    gocache_watch                                 # the Go build cache: unused 24 h, then down to 8 GB, hourly, detached
    tmp_watch                                     # the login's temp dir: entries unchanged 3 days (#5883), hourly, detached
    space_watch                                   # the tiers: strip build output < 40G, release cold parks < 25G
    dedupe_watch                                  # idle worktrees' unchanged files → APFS clones of the base, hourly, detached
    home_watch                                    # a home pane left dead: respawn it (#1801)
    restore_watch                                 # a fleet that went down: pull it back up (#1784)
    resident_watch                                # spinner / webhook booted out: bootstrap it back (#1849)
    brew_watch                                    # a keg other logins cannot read: repair it (#2283)
    macos_watch                                   # red macOS on master: file + alert, no spawn (#3120)
    managed_cert_watch                            # a managed login's cert + device kept alive by ops (#4594)
    node_role_watch                               # the hub's client/managed word, kept an hour (#4886)
    free=$(free_gb)
    [ -z "$free" ] && exit 0                      # measurement failed — stay quiet
    [ "$free" -ge "$WARN_GB" ] && exit 0          # healthy
    # Below warn. Cooldown-gate so a sustained low-disk episode captures once, but
    # re-capture immediately if it got materially worse (dropped ≥5GB since last).
    last=$(cat "$STAMP" 2>/dev/null || echo 0)
    lastfree=$(cat "$STAMP.free" 2>/dev/null || echo 999)
    age=$(( $(now) - last ))
    if [ "$age" -lt "$COOLDOWN" ] && [ "$free" -ge $(( lastfree - 5 )) ]; then
      exit 0
    fi
    inc=$(capture "watch: free below ${WARN_GB}GB" "$free")
    now > "$STAMP" 2>/dev/null || true
    echo "$free" > "$STAMP.free" 2>/dev/null || true
    notify "# ⚠ fleet disk low: ${free}GB free
Volume backing \`$TARGET\` is under the ${WARN_GB}GB warn line. Forensic snapshot:
\`$inc\`
Fleet spawn/auto-restore is now gated at ${FLOOR_GB}GB — inspect the incident for the runaway writer."
    # Below the floor spawns are REFUSED — one of the three kinds that still flash
    # (FLEET_ALERT_FLASH_KINDS, issue #1617); above it, the warn line is recorded.
    if [ "$free" -lt "$FLOOR_GB" ]; then kind=disk-red; dmsg="fleet: disk ${free}GB free — below the ${FLOOR_GB}GB floor, new sessions are refused; free space now (incident: $inc)"
    else kind=disk-low; dmsg="fleet: disk ${free}GB free — under the ${WARN_GB}GB warn line (floor ${FLOOR_GB}GB; incident: $inc)"; fi
    socks=""; command -v fleet_sockets >/dev/null 2>&1 && socks=$(fleet_sockets 2>/dev/null)
    if [ -n "$socks" ]; then
      for s in $socks; do bash "$BIN/fleet-alerts.sh" event -L "$s" "$kind" "$dmsg" >/dev/null 2>&1 || true; done
    else bash "$BIN/fleet-alerts.sh" event "$kind" "$dmsg" >/dev/null 2>&1 || true; fi
    ;;
  -h|--help|"")
    sed -n '2,99p' "$0"
    ;;
  *)
    echo "fleet-diskguard: unknown mode '$1' (see --help)" >&2; exit 2
    ;;
esac
exit 0
