#!/bin/bash
# collect-forks-selftest.sh — the collector's fork budget, and what its tick must
# still guarantee after the scaffolding around every phase stopped costing processes.
#
# `bin/tmux-dash-collect.sh` runs every 60 s for every login. A full fork/exec trace
# of a busy machine (2026-11-29) put it at ~20 process creations a second across two
# logins — one of them with almost nothing running: a tick cost about 500 processes
# whatever was going on, because each of its fourteen budgeted sections paid thirteen
# (a clock, a budget lookup, a heartbeat rewrite behind a pipe, a FIFO for its box)
# before the phase did any work. It had no fork budget and no test of one.
#
#   A. quiet   — a login with 2 session windows: one whole tick, the TRUE process
#                count (the kernel pid counter's advance across it, so `$(…)`,
#                pipeline and `( )` subshells count), ≤ QUIET_MAX. It was 388.
#   B. busy    — 60 session windows: ≤ BUSY_MAX (it was 1200), and what a window
#                adds is the phase's real work — three `git` a worktree — and
#                nothing else: (busy − quiet) / 58 ≤ 3.5.
#   C. boxes   — what the scaffolding is FOR, on the real tick:
#                1 a phase that hangs is killed at its own budget, its process tree
#                  gone, the tick runs on to its last phase, and while it hangs the
#                  heartbeat ON DISK names it (within two seconds of its start);
#                2 the whole tick is capped: past FLEET_COLLECT_TICK_BUDGET the
#                  remaining phases are deferred and the cursor parked;
#                3 the row the node daemon's idle-login and session gates read
#                  (fleet_machine_sessions_publish's `<n> <epoch>` + `held-v1`) is
#                  written by EVERY tick — the hung one and the truncated one too;
#                4 fleet_timebox_fd (the box on the tick's one FIFO): a wake line
#                  that is not the running job's is dropped, never believed; a job
#                  past its budget is 124 and gone; a job's own status comes back.
#   D. same    — DIFFERENTIAL, old tree against new, whole ticks on identical
#                fixtures (COLLECT_OLD_BIN=<a checkout of the commit before>/bin;
#                skipped without it): stdout, stderr, exit status, every tmux option
#                on the server and on every window, every file under the conf and
#                cache dirs BY CONTENT, every tmux command that writes, every `git`
#                and `gh` argv in order, every child script started, and which
#                processes a kill left alive — two ticks a case, eleven cases
#                (see `cases` below). Clock values, pids and the sandbox path are
#                masked; nothing else is.
#   E. shape   — without an old tree: the completed heartbeat lists every phase in
#                order at whole seconds, and a quiet tick leaves exactly the cache
#                files pinned here from the implementation before the change.
#
# Real tmux on an isolated TMUX_TMPDIR, a sandbox HOME / conf / cache, the tree's
# own child scripts (restore, the agent-config sweep, the park sample) except the
# ones that would leave the machine (the hub loop, gh) or act on an account. The
# counted runs intercept nothing; D's tmux recorder execs the real tmux by its
# absolute path, so it cannot find itself. Every tick runs under a process cap
# (ulimit -u) and a wall-clock box. Exit 0 = pass.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
. "$BIN/selftest-repo-fixture.sh"
st_need python3
st_real_tmux
. "$BIN/fleet-lib.sh"      # fleet_timebox (the test's own wall-clock box), fleet_timebox_fd (leg C4)

QUIET_MAX=${COLLECT_QUIET_MAX:-125}
BUSY_MAX=${COLLECT_BUSY_MAX:-310}
OLD_BIN=${COLLECT_OLD_BIN:-}
LEGS=${*:-A B C D E}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/cfk.XXXXXX") || exit 2
WORK=$(cd "$WORK" && pwd -P)
SB="$WORK/sb"                       # the fixture: always this path, so two trees see the same names
HANG="cfk-hang-$$"
unset TMUX TMUX_PANE FLEET_SESSION CCQUOTA_FLEET FLEET_HUB_URL GH_TTL FLEET_REPOS FLEET_NOTIFY_CMD
RT=$REAL_TMUX
case "$RT" in /*) ;; *) RT=$(command -v tmux) ;; esac
export TMUX_TMPDIR="$WORK/tt"; mkdir -p "$TMUX_TMPDIR"
PY_DIR=$(dirname "$(command -v python3)")
BASE_PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PY_DIR:$(dirname "$RT")"
# the cap: what this user runs now plus room for a tick (a 60-window fixture is ~70
# sleeping panes and a tick a few hundred short-lived processes)
CAP=$(( $(ps -U "$(id -u)" 2>/dev/null | wc -l) + 2500 ))
_lim=$(ulimit -u 2>/dev/null || echo unlimited)
case "$_lim" in ''|*[!0-9]*) ;; *) [ "$CAP" -lt "$_lim" ] || CAP=$_lim ;; esac

fx_down() {
  local i=0
  "$RT" -L cfk kill-server 2>/dev/null
  # kill-server answers before the server is gone: wait for its socket to go, or the
  # next fixture's client finds a server that is still leaving («server exited
  # unexpectedly» on a Linux runner, after the 60-window fixture)
  while [ "$i" -lt 100 ] && "$RT" -L cfk has-session 2>/dev/null; do sleep 0.05; i=$((i + 1)); done
  i=0; while [ "$i" -lt 100 ] && [ -S "$TMUX_TMPDIR/tmux-$(id -u)/cfk" ] && pgrep -f "tmux.* -L cfk " >/dev/null 2>&1; do sleep 0.05; i=$((i + 1)); done
  pkill -9 -f "$HANG" >/dev/null 2>&1
  rm -rf "$SB"
}
trap 'fx_down; rm -rf "$WORK"' EXIT INT TERM

# mk_tree <bin dir> <root> — <root>/bin: a link to every file of the tree's bin (so
# each script finds its siblings and `$BIN/..`), with the scripts that would leave
# the sandbox replaced by recorders; <root>/conf and <root>/hooks beside it.
mk_tree() {
  local src=$1 root=$2 s
  rm -rf "$root"; mkdir -p "$root/bin"
  python3 - "$src" "$root" <<'PY' || st_fail "tree: could not link $src"
import os, sys
src, root = sys.argv[1], sys.argv[2]
for f in os.listdir(src):
    if f != '__pycache__':
        os.symlink(os.path.join(src, f), os.path.join(root, 'bin', f))
for d in ('conf', 'hooks'):
    p = os.path.join(os.path.dirname(src.rstrip('/')), d)
    if os.path.isdir(p):
        os.symlink(p, os.path.join(root, d))
PY
  for s in fleet-hub-sessions.sh fleet-model-switch.sh fleet-migrate.sh fleet-alerts.sh; do
    rm -f "$root/bin/$s"
    printf '#!/bin/bash\nprintf "%%s|by=%%s\\n" "${0##*/} $*" "${FLEET_HUBSESS_BY:-}" >> "$CFK_SB/children.log"\nexit 0\n' > "$root/bin/$s"
    chmod +x "$root/bin/$s"
  done
  rm -f "$root/bin/fleet-account.sh"
  cat > "$root/bin/fleet-account.sh" <<'STUB'
#!/bin/bash
printf '%s\n' "${0##*/} $*" >> "$CFK_SB/children.log"
[ "${1:-}" = model-limited ] && printf '1900000000\n'
exit 0
STUB
  rm -f "$root/bin/fleet-account-truth.sh"
  cat > "$root/bin/fleet-account-truth.sh" <<'STUB'
#!/bin/bash
printf '%s\n' "${0##*/} $*" >> "$CFK_SB/children.log"
[ -f "$CFK_SB/truth.rows" ] && cat "$CFK_SB/truth.rows"
exit 0
STUB
  chmod +x "$root/bin/fleet-account.sh" "$root/bin/fleet-account-truth.sh"
}

# fx_up <windows> — the fixture at $SB: one fleet `cfk` hosting acme/widgets, a home
# window and <windows> session windows (each in a directory of its own, a mix of
# states), fake gh / git, and a tmux recorder for leg D.
fx_up() {
  local n=$1 i d st
  fx_down
  mkdir -p "$SB/home" "$SB/conf/fleets/cfk" "$SB/tmp" "$SB/fake" "$SB/rec" "$SB/wt/main" "$SB/msess"
  : > "$SB/conf/fleets/cfk/conf"
  fx_repo "$SB/conf" cfk acme/widgets FLEET_MAIN="$SB/wt/main"
  cat > "$SB/fake/gh" <<'FAKE'
#!/bin/bash
printf 'gh %s\n' "$*" >> "$CFK_SB/children.log"
case "${1:-}" in issue) printf 'bug\tM\t#1\t·\tT\n' ;; api) printf '2\t1\n' ;; esac
exit 0
FAKE
  cat > "$SB/fake/git" <<'FAKE'
#!/bin/bash
path=''
if [ "${1:-}" = -C ]; then path=$2; shift 2; fi
printf '%s\t%s\n' "$path" "$*" >> "$CFK_SB/git.log"
case "$path" in *"${CFK_GIT_HANG:-__none__}") exec -a "$CFK_HANG" sleep 120 ;; esac
case "$path" in *"${CFK_GIT_SLOW:-__none__}") sleep 1 ;; esac
case "${1:-} ${2:-}" in
  'rev-parse --git-dir') printf '.git\n' ;;
  'rev-parse --abbrev-ref') printf 'b-%s\n' "${path##*/}" ;;
  'rev-list --left-right') printf '1\t2\n' ;;
esac
exit 0
FAKE
  # the recorder: every tmux command line, then the real tmux by its absolute path
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$CFK_SB/tmux.log"\nexec "%s" "$@"\n' "$RT" > "$SB/rec/tmux"
  printf '#!/bin/bash\nprintf "notify %%s\\n" "$(printf "%%s" "$1" | tr "\\n" " ")" >> "$CFK_SB/children.log"\nexit 0\n' > "$SB/fake/notify"
  chmod +x "$SB/fake/"* "$SB/rec/tmux"
  i=0
  until "$RT" -L cfk -f /dev/null new-session -d -s cfk -n home -c "$SB/home" 'exec sleep 36000' 2>/dev/null; do
    i=$((i + 1)); [ "$i" -lt 20 ] || st_fail "fixture: no tmux server"
    sleep 0.25
  done
  "$RT" -L cfk set-window-option -t cfk:home @fleet_role home
  i=1
  while [ "$i" -le "$n" ]; do
    d="$SB/wt/scratch-$i"; mkdir -p "$d"
    st=idle; [ $((i % 5)) = 0 ] && st=working; [ $((i % 7)) = 0 ] && st=needs
    "$RT" -L cfk new-window -d -t cfk: -n "scratch-$i" -c "$d" "printf '%s\\n' '${FX_PANE_TEXT:-ready}'; exec sleep 36000" \; \
      set-window-option -t "cfk:scratch-$i" @fleet_role worker \; \
      set-window-option -t "cfk:scratch-$i" @repo acme/widgets \; \
      set-window-option -t "cfk:scratch-$i" @worktree "$d" \; \
      set-window-option -t "cfk:scratch-$i" @fleet_id "00000000-0000-4000-8000-$(printf '%012d' "$i")" \; \
      set-window-option -t "cfk:scratch-$i" @claude_state "$st" \; \
      set-window-option -t "cfk:scratch-$i" @claude_state_ts 1700000000 \; \
      set-window-option -t "cfk:scratch-$i" @cc_agent claude || st_fail "fixture: window $i"
    i=$((i + 1))
  done
}

# tick <root> [NAME=value…] — one whole collector tick of that tree on the fixture,
# as the node daemon starts it (absolute path, a bare environment), boxed and
# capped. stdout → $SB/out, stderr → $SB/err, status → $SB/rc.
TICK_PATH=''                         # leg D prepends the recorder
tick() {
  local root=$1; shift
  ( ulimit -u "$CAP" 2>/dev/null
    fleet_timebox 150 env -i PATH="$TICK_PATH$SB/fake:$BASE_PATH" HOME="$SB/home" TMPDIR="$SB/tmp" \
      TMUX_TMPDIR="$TMUX_TMPDIR" FLEET_CONF_DIR="$SB/conf" FLEET_SKIP_GLOBAL_CONF=1 \
      FLEET_PS_CACHE_DIR="$SB/ps" FLEET_MACHINE_SESSIONS_DIR="$SB/msess" FLEET_MACHINE_SESSIONS_OWNER_CHECK=0 \
      CFK_SB="$SB" CFK_HANG="$HANG" LANG="${LANG:-C}" "$@" \
      /bin/bash "$root/bin/tmux-dash-collect.sh" > "$SB/out" 2> "$SB/err"
    echo "$?" > "$SB/rc" )
}
hb() { sed -n "s/^$1=//p" "$SB/tmp/.claude-dash/global/collect.heartbeat" 2>/dev/null | head -1; }
row_fresh() {   # the published row: `<n> <epoch>` at most 10 s old, and a held-v1 line
  local f="$SB/msess/home" n ts
  [ -f "$f" ] || return 1
  read -r n ts < "$f" || return 1
  case "$ts" in ''|*[!0-9]*) return 1 ;; esac
  [ $(( $(date +%s) - ts )) -le 10 ] && grep -q '^held-v1 [0-9]' "$f"
}
dump() { local f; for f in "$SB/err" "$SB/tmp/.claude-dash/global/collect.heartbeat"; do
  [ -s "$f" ] && { printf -- '--- %s ---\n' "${f#"$SB"/}"; cat "$f"; } >&2; done; }

NEW="$WORK/new"; mk_tree "${COLLECT_NEW_BIN:-$BIN}" "$NEW"

# --- A / B: the budget ---------------------------------------------------------------
# How far the kernel's pid counter moved across one tick, less the probe's own two
# (selftest-lib.sh's _st_pid — st_proc_count's probe). Whatever else forks on the
# host meanwhile only ever ADDS to that, so the least of a few ticks is an UPPER
# bound on the tick's own count on any host: a reading inside the budget proves
# the budget, however busy the host. (st_proc_count itself also subtracts a second
# interval, which a burst of foreign forks can make larger than the first — on a
# busy host it read 2 for a tick of ninety; it is not used for the verdict.) A
# reading over the budget is a failure only when it repeats on ticks with nobody
# else forking before and after them (over_budget_for_sure); otherwise reported.
QUIET_N=''; QUIET_OK=''
tick_procs() {   # → $PROCS: the least pid delta of 3 warm ticks (empty: the counter wrapped every time)
  local a b d i=0
  PROCS=''
  while [ "$i" -lt 3 ]; do
    i=$((i + 1))
    a=$(_st_pid); tick "$NEW"; b=$(_st_pid)
    d=$((b - a - 2))
    [ "$d" -gt 0 ] || continue
    if [ -z "$PROCS" ] || [ "$d" -lt "$PROCS" ]; then PROCS=$d; fi
  done
  [ -n "$PROCS" ]
}
# over_budget_for_sure <max> — a reading over the budget is the tick's own only when
# nobody else forked across it. Foreign forks come in bursts, so «quiet a moment
# ago» is not that (a 60-window tick read 345 here right after st_proc_quiet said
# yes; its true count was 264): the verdict needs three ticks that each read over
# the budget with st_proc_quiet true BEFORE and AFTER them. One reading inside the
# budget, or no such bracketed tick in eight tries, is not a failure.
over_budget_for_sure() {
  local max=$1 a b d sure=0 i=0
  while [ "$i" -lt 8 ] && [ "$sure" -lt 3 ]; do
    i=$((i + 1))
    st_proc_quiet || continue
    a=$(_st_pid); tick "$NEW"; b=$(_st_pid)
    d=$((b - a - 2))
    [ "$d" -gt 0 ] || continue
    [ "$d" -gt "$max" ] || { PROCS=$d; return 1; }
    st_proc_quiet || continue
    PROCS=$d; sure=$((sure + 1))
  done
  [ "$sure" -ge 3 ]
}
budget() {   # budget <leg> <windows> <max>
  local leg=$1 n=$2 max=$3
  ST_LEG=$leg; BUDGET_OK=''
  fx_up "$n"
  tick "$NEW"; [ "$(cat "$SB/rc")" = 0 ] || { dump; st_fail "the tick exits 0"; }   # warm: the first tick fetches and writes every cache
  tick_procs || st_fail "no reading"
  [ -z "${COLLECT_DEBUG:-}" ] || { cat "$SB/rc"; dump; }
  if [ "$PROCS" -le "$max" ]; then
    BUDGET_OK=1
    st_ok "$leg: one tick at $n session windows ≤ $PROCS processes (budget $max)"
  elif over_budget_for_sure "$max"; then
    st_fail "one tick at $n session windows is $PROCS processes, budget $max"
  else
    printf 'note %s: the host is busy — the least pid delta across one tick at %s session windows was %s, other processes included (budget %s); not asserted\n' "$leg" "$n" "$PROCS" "$max"
  fi
}
case " $LEGS " in *" A "*) budget A 2 "$QUIET_MAX"; QUIET_N=$PROCS; QUIET_OK=$BUDGET_OK ;; esac
case " $LEGS " in *" B "*)
  budget B 60 "$BUSY_MAX"
  # what a window adds: both readings are upper bounds, so their difference is only
  # worth a verdict when both came in under budget on a host that is quiet now
  if [ -n "$QUIET_OK" ] && [ -n "$BUDGET_OK" ] && st_proc_quiet; then
    per=$(( (PROCS - QUIET_N) * 10 / 58 ))
    [ "$per" -le 35 ] || st_fail "a session window adds $((per / 10)).$((per % 10)) processes a tick (3 git a worktree is the phase's work; budget 3.5)"
    st_ok "B: a session window adds $((per / 10)).$((per % 10)) processes a tick (its three git)"
  fi ;;
esac

# --- C: what the boxes guarantee ------------------------------------------------------
case " $LEGS " in *" C "*)
  ST_LEG=C1
  fx_up 3
  rm -f "$SB/msess/home"
  tick "$NEW" FLEET_COLLECT_GIT_BUDGET=6 CFK_GIT_HANG=scratch-2 &
  tpid=$!
  seen=''; i=0
  while [ "$i" -lt 40 ] && kill -0 "$tpid" 2>/dev/null; do
    if pgrep -f "$HANG" >/dev/null 2>&1; then
      [ -n "$seen" ] || { seen=1; sleep 2; }      # two seconds into the hang
      [ "$(hb phase)" = git ] && { seen=named; break; }
    fi
    sleep 0.2; i=$((i + 1))
  done
  wait "$tpid"
  [ "$seen" = named ] || { dump; st_fail "the heartbeat on disk names the hung phase two seconds into it (saw: ${seen:-no hang})"; }
  [ "$(cat "$SB/rc")" = 0 ] || { dump; st_fail "a tick with a hung phase still exits 0"; }
  grep -q 'phase git hit the 6s budget (FLEET_COLLECT_GIT_BUDGET) — killed' "$SB/err" || { dump; st_fail "the hung phase is killed at its budget and said so"; }
  st_eq "over= names it" git "$(hb over)"
  st_eq "the tick ran on to its end" 'done' "$(hb phase)"
  st_has "the phases after it ran" "$(hb phases)" snapshot=
  sleep 0.3
  pgrep -f "$HANG" >/dev/null 2>&1 && st_fail "the hung phase's process tree is gone"
  row_fresh || st_fail "the row the node daemon reads is written by a tick with a hung phase"
  st_ok "C1: a hung phase — named on disk within 2 s, killed at its budget with its tree, the tick ran on"

  ST_LEG=C2
  fx_up 3
  rm -f "$SB/msess/home"
  t0=$(date +%s)
  tick "$NEW" FLEET_COLLECT_GIT_BUDGET=4 FLEET_COLLECT_TICK_BUDGET=8 CFK_GIT_HANG=scratch-2
  t1=$(date +%s)
  grep -q 'tick hit its 8s budget (FLEET_COLLECT_TICK_BUDGET) — deferred to the next tick, resuming at ctx' "$SB/err" \
    || { dump; st_fail "past the tick budget the remaining phases are deferred"; }
  st_eq "the cursor is parked at the first deferred phase" ctx "$(cat "$SB/tmp/.claude-dash/global/collect.phase.cursor" 2>/dev/null)"
  st_has "skipped= lists them" "$(hb skipped)" 'ctx usage scrape'
  [ $((t1 - t0)) -le 20 ] || st_fail "an 8 s tick budget ended the tick in $((t1 - t0)) s"
  row_fresh || st_fail "the row is written by a truncated tick"
  tick "$NEW"
  case "$(hb phases)" in sockets=[0-9]*' ctx='*) ;; *) dump; st_fail "the next tick starts at the parked phase (phases=$(hb phases))" ;; esac
  [ ! -e "$SB/tmp/.claude-dash/global/collect.phase.cursor" ] || st_fail "a full round clears the cursor"
  st_ok "C2: the tick budget — deferred, parked, resumed there (${t0:+$((t1 - t0)) s})"

  ST_LEG=C3
  fx_up 2
  for k in 1 2 3; do
    rm -f "$SB/msess/home"
    tick "$NEW"
    row_fresh || { dump; st_fail "tick $k wrote no fresh row"; }
  done
  st_has "the row counts this login's awake sessions" "$(head -1 "$SB/msess/home")" '2 '
  st_ok "C3: every tick writes the login's row (count, epoch, held-v1)"

  ST_LEG=C4
  (
    export TMPDIR="$WORK"
    fleet_timebox_open || st_fail "no FIFO for the tick's boxes"
    s=$SECONDS; fleet_timebox_fd 1 sleep 30; rc=$?
    [ "$rc" = 124 ] || st_fail "a job past its budget is 124 (got $rc)"
    [ $((SECONDS - s)) -le 3 ] || st_fail "a 1 s budget took $((SECONDS - s)) s"
    printf '1\n999\n\n' >&9                     # lines that are not the next job's: an old job's, a stranger's, an empty one
    job() { sleep 2; return 7; }
    s=$SECONDS; fleet_timebox_fd 10 job; rc=$?
    [ "$rc" = 7 ] || st_fail "the job's own status comes back (got $rc)"
    [ $((SECONDS - s)) -ge 2 ] || st_fail "a stale wake line was believed: the box returned after $((SECONDS - s)) s of a 2 s job"
    [ $((SECONDS - s)) -le 4 ] || st_fail "a job that ended was noticed only after $((SECONDS - s)) s"
    n=0; onwait() { n=$((n + 1)); }
    # shellcheck disable=SC2034  # read by fleet_timebox_fd
    _FLEET_TBX_ONWAIT=onwait
    fleet_timebox_fd 10 sleep 2
    [ "$n" -ge 1 ] || st_fail "the one-second wait hook ran while a job was running"
    ( fleet_timebox_fd 1 sleep 30 ); st_eq "a subshell of the opener falls back to a box of its own" 124 "$?"
  ) || exit 1
  st_ok "C4: the shared-FIFO box — 124 and gone, own status, a stale wake dropped, the wait hook, subshell fallback"
  ;;
esac

# --- the state a tick leaves, masked -----------------------------------------------------
# manifest <file>: everything D compares. Epochs near now, pids, the sandbox path and
# whole-second durations are masked; nothing else.
manifest() {
  sleep 0.4                                   # a `run-shell -b` child the tick started writes its line
  python3 - "$SB" "$1" "$RT" "$HANG" "${2:-}" "${3:-}" <<'PY'
import hashlib, os, re, subprocess, sys, time
sb, out, rt, hang, tree, root = sys.argv[1:7]
now = int(time.time())
def mask(s):
    s = s.replace(sb, '<SB>')
    if root:
        s = s.replace(root, '<ROOT>')
    if tree:                                   # the tree under test: its own path, however spelled
        for t in {tree, os.path.realpath(tree)}:
            s = s.replace(t, '<TREE>')
    # identities the fixture mints at random (the fleet's, the machine's); the windows' are fixed
    s = re.sub(r'\b(?!00000000-)[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b', '<UUID>', s)
    s = re.sub(r'"pid": "[0-9]+"', '"pid": "<P>"', s)
    s = re.sub(r'"cpu": [0-9.]+', '"cpu": <C>', s)
    s = re.sub(r'"(rss_mb|saved_mb)": ?[0-9.]+', r'"\1":<M>', s)      # a pane's memory, sampled
    def ep(m):   # an epoch within a day of now, in s / ms / µs / ns, with or without a fraction
        return '<T>' if abs(int(m.group(1)[:10]) - now) < 86400 else m.group(0)
    s = re.sub(r'(?<![0-9.])([0-9]{10,19})(?:\.[0-9]+)?(?![0-9])', ep, s)
    s = re.sub(r'\bpid=[0-9]+', 'pid=<P>', s)
    s = re.sub(r'^[0-9]+\t<T>$', '<P>\t<T>', s, flags=re.M)        # collect.pid: a holder's pid and start
    s = re.sub(r'\(pid [0-9]+\)', '(pid <P>)', s)
    s = re.sub(r'\btick [0-9]+ ', 'tick <P> ', s)
    # bash's own job-control notice when a restricted host refuses the job's second
    # setpgid (seen under a sandboxed shell, old tree and new alike): not the tick's
    s = re.sub(r'^.*: child setpgid \([0-9]+ to [0-9]+\): .*\n', '', s, flags=re.M)
    s = re.sub(r'[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}(:[0-9]{2})?', '<WHEN>', s)
    s = re.sub(r'dev-[0-9]+', 'dev-<K>', s)
    s = re.sub(r'^(phases=.*)$', lambda m: re.sub(r'=[0-9]+', '=N', m.group(1)), s, flags=re.M)
    s = re.sub(r'^dur=[0-9]+$', 'dur=N', s, flags=re.M)
    s = re.sub(r'\([0-9]+s, deadline', '(Ns, deadline', s)
    s = re.sub(r'deadline \([0-9]+s\)', 'deadline (Ns)', s)
    return s
def tm(*a):
    return subprocess.run([rt, '-L', 'cfk'] + list(a), capture_output=True, text=True).stdout
L = []
for name in ('rc', 'out', 'err'):
    p = os.path.join(sb, name)
    L.append('== %s\n%s' % (name, mask(open(p, errors='replace').read()) if os.path.exists(p) else '<none>\n'))
L.append('== tmux server options\n' + mask(tm('show-options', '-s')))
L.append('== tmux global options\n' + mask(tm('show-options', '-g')))
L.append('== tmux global window options\n' + mask(tm('show-window-options', '-g')))
for row in tm('list-windows', '-a', '-F', '#{session_name} #{window_id} #{window_name}').splitlines():
    sess, wid, nm = row.split(' ', 2)
    L.append('== window %s %s %s\n%s' % (sess, wid, nm, mask(tm('show-window-options', '-t', wid))))
L.append('== sessions\n' + tm('list-sessions', '-F', '#{session_name} #{session_windows}'))
files = []
for top in ('conf', 'tmp', 'msess', 'home'):
    for d, dirs, fs in os.walk(os.path.join(sb, top)):
        dirs[:] = [x for x in dirs if x != '__pycache__']
        for f in fs:
            files.append(os.path.join(d, f))
        for x in dirs:
            if not os.listdir(os.path.join(d, x)):
                files.append(os.path.join(d, x) + '/')
for p in sorted(files):
    rel = mask(p)
    if p.endswith('/'):
        L.append('== dir %s\n' % rel); continue
    if os.path.islink(p):
        L.append('== link %s -> %s\n' % (rel, mask(os.readlink(p)))); continue
    mode = oct(os.stat(p).st_mode & 0o7777)
    b = open(p, 'rb').read()
    if p.endswith('.sqlite3') or p.endswith('.lock') or '/job-locks/' in p:
        L.append('== file %s %s (present)\n' % (rel, mode)); continue
    try:
        t = mask(b.decode('utf-8'))
    except UnicodeDecodeError:
        t = 'sha256 ' + hashlib.sha256(b).hexdigest() + '\n'
    L.append('== file %s %s\n%s%s' % (rel, mode, t, '' if t.endswith('\n') or not t else '\n<no newline>\n'))
def log(name, keep=lambda l: True, sort=False):
    p = os.path.join(sb, name)
    rows = [mask(l) for l in open(p, errors='replace').read().splitlines()] if os.path.exists(p) else []
    rows = [l for l in rows if keep(l)]
    if sort: rows.sort()
    L.append('== %s\n%s\n' % (name, '\n'.join(rows)))
READS = ('list-windows', 'list-sessions', 'list-panes', 'list-clients', 'has-session', 'display-message',
         'capture-pane', 'show-options', 'show-window-options', 'show-environment', 'show')
def writes(l):
    a = l.split()
    if a[:1] in (['-L'], ['-S']): a = a[2:]
    return bool(a) and a[0] not in READS
log('tmux.log', writes)
log('git.log')
log('children.log', sort=True)
alive = subprocess.run(['pgrep', '-f', hang], capture_output=True, text=True).stdout.split()
L.append('== left alive by a kill\n%d\n' % len(alive))
open(out, 'w').write('\n'.join(L))
PY
}

# --- E: the shape, without an old tree -----------------------------------------------------
case " $LEGS " in *" E "*)
  ST_LEG=E
  fx_up 2
  tick "$NEW"; tick "$NEW"
  [ "$(cat "$SB/rc")" = 0 ] || { dump; st_fail "the tick exits 0"; }
  [ ! -s "$SB/out" ] && [ -z "$(grep -v 'child setpgid' "$SB/err")" ] || { dump; st_fail "a healthy tick prints nothing"; }
  st_eq "the completed heartbeat lists every phase, in order, at whole seconds" \
    'sockets=N guide=N sessmap=N issues=N git=N ctx=N usage=N scrape=N banner=N escalate=N agentcfg=N snapshot=N' \
    "$(hb phases | sed 's/=[0-9][0-9]*/=N/g')"
  [ -n "$(hb end)" ] && [ -n "$(hb dur)" ] && [ "$(hb phase)" = 'done' ] || st_fail "end=, dur= and phase=done on a completed tick"
  got=$(cd "$SB" && find tmp -type f | sed 's/dev-[0-9]*/dev-K/; s#git__s.*_s#git_<path>_#' | LC_ALL=C sort | tr '\n' ' ')
  want='tmp/.claude-dash/dev-K/collect.tick tmp/.claude-dash/fleets/acme-widgets/issues tmp/.claude-dash/fleets/acme-widgets/issues.ts tmp/.claude-dash/fleets/acme-widgets/labels tmp/.claude-dash/fleets/acme-widgets/parents tmp/.claude-dash/global/collect.git.cursor tmp/.claude-dash/global/collect.heartbeat tmp/.claude-dash/global/collect.repoqueue tmp/.claude-dash/global/git_<path>_home tmp/.claude-dash/global/git_<path>_scratch-1 tmp/.claude-dash/global/git_<path>_scratch-2 tmp/.claude-dash/global/sessmap tmp/.claude-dash/global/usage tmp/.claude-dash/global/usage.filecache tmp/.claude-dash/global/usage.ts '
  st_eq "two ticks leave exactly the cache files the old tick left (no temp, no pid file)" "$want" "$got"
  st_eq "a branch cache is the branch line, no newline" "b-scratch-1+2-1	" "$(cat "$SB"/tmp/.claude-dash/global/git_*_sscratch-1)"
  row_fresh || st_fail "the login's row"
  st_ok "E: heartbeat shape and the files a quiet tick leaves"
  ;;
esac

# --- D: old tree against new -------------------------------------------------------------
# One case = a fixture, an environment, two ticks; the manifest after each tick must
# be the same for the two trees. `pre` runs after the fixture is up, `mid` between
# the ticks.
d_case() {   # d_case <name> <windows> <pre fn|-> <mid fn|-> [NAME=value…]
  local name=$1 n=$2 pre=$3 mid=$4 tree t; shift 4
  case " ${COLLECT_CASES:-$name} " in *" $name "*) ;; *) return 0 ;; esac
  for tree in old new; do
    fx_up "$n"
    [ "$pre" = - ] || "$pre"
    for t in 1 2; do
      : > "$SB/tmux.log"; : > "$SB/git.log"; : > "$SB/children.log"
      TICK_PATH="$SB/rec:" tick "$WORK/$tree" "$@"
      manifest "$WORK/m.$name.$tree.$t" "$(cd "$(dirname "$(readlink "$WORK/$tree/bin/fleet-lib.sh")")/.." && pwd -P)" "$WORK/$tree"
      [ "$t" = 2 ] || [ "$mid" = - ] || "$mid"
    done
  done
  for t in 1 2; do
    if ! cmp -s "$WORK/m.$name.old.$t" "$WORK/m.$name.new.$t"; then
      diff "$WORK/m.$name.old.$t" "$WORK/m.$name.new.$t" | head -60 >&2
      [ -z "${COLLECT_KEEP:-}" ] || cp "$WORK"/m."$name".* "$COLLECT_KEEP"/ 2>/dev/null
      st_fail "$name, tick $t: the new tick does not leave what the old one left"
    fi
  done
  [ -z "${COLLECT_KEEP:-}" ] || cp "$WORK"/m."$name".* "$COLLECT_KEEP"/ 2>/dev/null
  st_ok "D $name: two ticks, old = new ($(wc -l < "$WORK/m.$name.new.2" | tr -d ' ') manifest lines)"
}
p_hub() { printf 'CCQUOTA_FLEET=1\n' >> "$SB/conf/fleets/cfk/conf"; }
p_banner() {     # two account windows: one whose stamp needs repair, both showing a per-model cap
  mkdir -p "$SB/accounts"; printf 'tok\n' > "$SB/accounts/acctA"
  printf '@1\t%%1\tacctA\t0\n@2\t%%2\tacctA\t1\n@3\t%%3\tacctA\t0\n' > "$SB/truth.rows"
}
p_stale() {      # an expected fingerprint no window carries, and one window with a manifest
  mkdir -p "$SB/conf/global" "$SB/conf/agentcfg"
  printf 'claude aaaa\ncodex bbbb\nver 2\n' > "$SB/conf/global/agent-cfg.expected"
  printf '{"hooks": {}, "tools": [], "mcp": {}}\n' > "$SB/conf/agentcfg/m1.json"
  "$RT" -L cfk set-window-option -t cfk:scratch-1 @agent_cfg zzzz \; \
    set-window-option -t cfk:scratch-1 @agent_cfg_manifest "$SB/conf/agentcfg/m1.json" \; \
    set-window-option -t cfk:scratch-2 @agent_cfg aaaa \; set-window-option -t cfk:scratch-2 @agent_ver 1 \; \
    set-window-option -t cfk:scratch-3 @agent_cfg aaaa \; set-window-option -t cfk:scratch-3 @agent_ver 2
}
p_repos() {      # a second hosted repo, a view session on the fleet, leftovers the tick prunes
  fx_repo "$SB/conf" cfk acme/gadgets FLEET_MAIN="$SB/wt/main"
  "$RT" -L cfk new-session -d -t cfk -s 'cfk@view-a1'
  mkdir -p "$SB/tmp/.claude-dash/global/sumhash"
  printf 'x\n' > "$SB/tmp/.claude-dash/issues"; printf 'x\n' > "$SB/tmp/.claude-dash/labels.ts"
  printf 'x\n' > "$SB/tmp/.claude-dash/global/summary_1"; printf 'x\n' > "$SB/tmp/.claude-dash/global/sumhash/a"
  printf 'stale\n' > "$SB/tmp/.claude-dash/global/git__sgone_spath"
  printf 'left\n' > "$SB/tmp/.claude-dash/global/orphan.99999"
}
p_down() { "$RT" -L cfk kill-server 2>/dev/null; }
p_holder() {     # a live collector-shaped holder past the deadline: superseded
  printf '#!/bin/bash\nexec -a "%s-tmux-dash-collect" sleep 300\n' "$HANG" > "$SB/fake/holder"
  chmod +x "$SB/fake/holder"
  "$SB/fake/holder" >/dev/null 2>&1 </dev/null & disown $! 2>/dev/null
  local i=0 hp=''
  while [ "$i" -lt 50 ]; do      # until it carries its collector-shaped name (a loaded host takes its time)
    hp=$(pgrep -f "$HANG-tmux-dash-collect" | head -1); [ -n "$hp" ] && break
    sleep 0.1; i=$((i + 1))
  done
  [ -n "$hp" ] || st_fail "fixture: the holder never came up"
  mkdir -p "$SB/tmp/.claude-dash/global"
  printf '%s\t%s\n' "$hp" "$(( $(date +%s) - 1000 ))" > "$SB/tmp/.claude-dash/global/collect.pid"
}
p_holder_young() {
  p_holder
  printf '%s\t%s\n' "$(pgrep -f "$HANG-tmux-dash-collect" | head -1)" "$(date +%s)" > "$SB/tmp/.claude-dash/global/collect.pid"
}
m_change() {     # between the ticks: a branch moves, a window closes, a state changes, the TTLs lapse
  "$RT" -L cfk kill-window -t cfk:scratch-2
  "$RT" -L cfk set-window-option -t cfk:scratch-1 @claude_state needs
  mkdir -p "$SB/wt/scratch-9"
  "$RT" -L cfk new-window -d -t cfk: -n scratch-9 -c "$SB/wt/scratch-9" 'exec sleep 36000'
  printf '1\n' > "$SB/tmp/.claude-dash/global/usage.ts"
  printf '1\n' > "$SB/tmp/.claude-dash/fleets/acme-widgets/issues.ts"
}
case " $LEGS " in *" D "*)
  # shellcheck disable=SC2034  # read by st_fail
  ST_LEG=D
  if [ -z "$OLD_BIN" ] || [ ! -f "$OLD_BIN/tmux-dash-collect.sh" ]; then
    printf 'skip D: COLLECT_OLD_BIN=<the tree before this change>/bin runs the old tick beside the new one\n'
  else
    mk_tree "$OLD_BIN" "$WORK/old"
    d_case quiet 2 - -
    FX_PANE_TEXT='77% of your weekly limit · resets soon'
    d_case busy 24 - m_change
    d_case hub 3 p_hub -
    FX_PANE_TEXT='hit your Fable 5 limit · resets Sep 6'
    d_case banner 4 p_banner - FLEET_ACCOUNTS_DIR="$SB/accounts"
    FX_PANE_TEXT=''
    d_case notify 8 - - FLEET_NOTIFY_CMD="$SB/fake/notify"
    d_case stalecfg 3 p_stale -
    d_case repos 3 p_repos m_change FLEET_REPOS='acme/extra https://github.com/acme/widgets.git'
    d_case hung 3 - - FLEET_COLLECT_GIT_BUDGET=3 CFK_GIT_HANG=scratch-2
    d_case truncated 3 - - FLEET_COLLECT_GIT_BUDGET=4 FLEET_COLLECT_TICK_BUDGET=8 CFK_GIT_HANG=scratch-2
    d_case down 2 p_down - FLEET_DAEMON_IDLE_AFTER=0
    d_case gated 2 p_down -
    d_case supersede 2 p_holder -
    d_case overlap 2 p_holder_young -
  fi ;;
esac
printf 'collect-forks-selftest: all green\n'
