#!/bin/bash
# selftest-parts: 3
# fleet-cleanup-idle-here-selftest.sh — a window that holds a job, counts down or
# runs a native agent costs a reaper pass no library shell of its own.
#
# After round 5 (fleet-cleanup-idle-quiet-selftest.sh) a window that is NOT due is
# answered in the pass. What was left went to commands, each a fresh shell that
# sources the whole of fleet-lib.sh to run one function:
#   - busy()      `fleet_window_bg_busy <session> <window> 1` for an agent that holds
#                 a Bash-tool shell and for every native-probe (Codex) agent — every
#                 pass, and every ten seconds from a result's watcher (--now);
#   - eligible()  `fleet_rotate_lease_held <worktree>` and `fleet-reap-live.py` (its
#                 own `waiting` shell: fleet_window_bg_busy … 1 1, then
#                 fleet_window_tool_busy) for every window on the idle / task road,
#                 every pass while it counts down;
#   - no_pr()     `fleet_worktree_retire_metadata` + the lease, and fleet-reap-live.py.
# bin/fleet-cleanup-idle.py now takes a window's FIRST look of a pass in its own
# process, from the very functions those commands end in (bg_here · tool_here ·
# wait_here · live_here · lease_free · retire_hold); every re-check at a close is
# the command, as it was. A reaper that got one of these wrong would close a live
# session or keep a finished one, so each is held to what it replaced:
#
#   A. lint    — what the functions asked here READ is pinned: the two busy
#                functions, the lease pair, the retire check, fleet-reap-live.py's
#                waiting() and main(), fleet_worker_life.py's `busy`, and the files a
#                library shell sources again. One that changes reds this leg until
#                the answer in fleet-cleanup-idle.py is derived again.
#   B. answers — live fixtures (no agent · an idle agent · one holding a Bash-tool
#                job · one with a fleet tool call in flight · one whose tool server
#                is idle · a native-probe agent · a parked one whose agent exited): every answer taken here equals the
#                function's / the command's, or is «ask the command»; the lease and
#                retire answers over real worktrees (free, leased, locked, native-
#                owned, a symlinked spelling, a path with a space, no directory);
#                the process walk against the function's own awk on made-up tables;
#                never with FLEET_REAP_HERE=0, inside tmux, on another socket, or
#                when a file the library shell sources names a setting these read;
#                a look that outlives the command's timeout raises its TimeoutExpired.
#   C. same    — two servers built alike with windows on every road, jobs, tool
#                calls, a native agent, a leased and a locked worktree among them: a
#                whole tick with FLEET_REAP_HERE=0 and the new one — dry, for real,
#                and for real again: the same exit, stdout and stderr lines, windows
#                left, options on every window, files under the conf dir.
#   D. budget  — the TRUE process count (pid delta, bin/selftest-lib.sh
#                st_proc_count — subshells and pipeline stages included) of one first
#                look and of a whole tick, before → after, and the commands a tick
#                runs by name: the new tick runs none more often than the old one.
#                Asserted only on a quiet host (st_proc_quiet); printed always.
#
# Real tmux on isolated sockets (the -S shim), real git checkouts and worktrees, no
# model, no GitHub (FLEET_FORGE=none). Every measured or intercepted run goes
# through capped(): its own session, a deadline, and a cap on the processes this
# login may hold. Three parts (SELFTEST_PART=k/3; none = all): 1 = A, B · 2 = C ·
# 3 = D. Exit 0 = pass.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
. "$BIN/selftest-repo-fixture.sh"
st_need python3 git
st_real_tmux
TICK="$BIN/fleet-cleanup-idle.sh"
PY="$BIN/fleet-cleanup-idle.py"
LIB="$BIN/fleet-lib.sh"
LIVE="$BIN/fleet-reap-live.py"

st_sandbox "${TMPDIR:-/tmp}/reaphere.XXXXXX" physical
MARK="reaphere-$$"
bye() {
  local t
  for t in g o n q; do "$REAL_TMUX" -S "$WORK/$t.s" kill-server 2>/dev/null; done
  pkill -f "$MARK" 2>/dev/null
  rm -rf "$WORK"
}
trap bye EXIT
trap 'exit 130' INT TERM HUP
case "${SELFTEST_PART:-}" in 1/3) PARTS=1 ;; 2/3) PARTS=2 ;; 3/3) PARTS=3 ;; '') PARTS='1 2 3' ;; *) st_fail "SELFTEST_PART=${SELFTEST_PART}: want 1/3, 2/3 or 3/3" ;; esac
part() { case " $PARTS " in *" $1 "*) return 0 ;; esac; return 1; }
S="rh$$"
unset TMUX TMUX_PANE FLEET_SESSION CCQUOTA_FLEET FLEET_REAP_BULK FLEET_REAP_BULK_MAX_AGE FLEET_PARK_MEM_FREE FLEET_REAP_QUIET FLEET_REAP_HERE FLEET_TOOL_WAIT
export TMPDIR="$WORK" FLEET_SKIP_GLOBAL_CONF=1 HOME="$WORK/home"
export FLEET_ID_PUSH=0 FLEET_GATE_BG_CMD=false FLEET_TASK_CLOSED_CMD="$WORK/closed" GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_AUTHOR_DATE='2026-01-01T00:00:00Z' GIT_COMMITTER_DATE='2026-01-01T00:00:00Z'   # two fixtures, the same commits
export FLEET_CLAUDE_COMM="fakeclaude-$MARK"
mkdir -p "$WORK/home"
printf '#!/bin/sh\nexit 1\n' > "$WORK/closed"; chmod +x "$WORK/closed"     # every task record reads open
NOW=$(date +%s)
F=dddddddd-0000-4000-8000-00000000

# --- a measured command never runs unbounded -------------------------------------
# capped <secs> <procs> <stats|-> <cmd…>: <cmd> in a session of its own with a
# DEADLINE (the whole group is killed at <secs>, exit 124) and a process CAP (this
# login may hold at most <procs> more processes than it does now). <stats> gets the
# TRUE number of processes created while it ran (pid delta between two forked
# no-ops; -1 when the pid counter wrapped).
cat > "$WORK/capped.py" <<'PYEOF'
import os, resource, signal, subprocess, sys
secs, extra, stats, cmd = float(sys.argv[1]), int(sys.argv[2]), sys.argv[3], sys.argv[4:]
have = len(subprocess.run(["ps", "-U", str(os.getuid()), "-o", "pid="], capture_output=True, text=True).stdout.split())
soft, hard = resource.getrlimit(resource.RLIMIT_NPROC)
cap = have + extra
if hard != resource.RLIM_INFINITY:
    cap = min(cap, hard)
def pre():
    os.setsid()
    try:
        resource.setrlimit(resource.RLIMIT_NPROC, (cap, hard))
    except (ValueError, OSError):
        pass
def mark():
    pid = os.fork()
    if pid == 0:
        os._exit(0)
    os.waitpid(pid, 0)
    return pid
a = mark()
p = subprocess.Popen(cmd, preexec_fn=pre)
try:
    rc = p.wait(timeout=secs)
except subprocess.TimeoutExpired:
    try:
        os.killpg(p.pid, signal.SIGKILL)
    except OSError:
        pass
    p.wait()
    rc = 124
b = mark()
if stats != "-":
    with open(stats, "w") as fh:
        fh.write("%d\n" % (b - a - 1 if b > a else -1))
sys.exit(rc)
PYEOF
capped() { python3 "$WORK/capped.py" "$@"; }

# --- the fixture -------------------------------------------------------------------
# The fake agent (FLEET_CLAUDE_COMM names it): `bg` holds a Bash-tool shell, `tool`
# a fleet-mcp.py server with a call in flight, `server` an idle one.
cat > "$WORK/$FLEET_CLAUDE_COMM.sh" <<SH
#!/bin/bash
case "\${1:-}" in
  bg) sh -c ': /shell-snapshots/snapshot-$MARK; sleep 300; :' & ;;
  tool) python3 "$WORK/mcp-$MARK/fleet-mcp.py" call & ;;
  server) python3 "$WORK/mcp-$MARK/fleet-mcp.py" & ;;
esac
sleep 300 &
wait
SH
mkdir -p "$WORK/mcp-$MARK"
cat > "$WORK/mcp-$MARK/fleet-mcp.py" <<'PYEOF'
import subprocess, sys, time
if sys.argv[1:] == ["call"]:
    subprocess.Popen(["sleep", "300"])
time.sleep(300)
PYEOF
# server <tag> <repos>: a fleet hosting acme/app1..<repos> on a socket of its own
server() {
  local tag="$1" n="$2" d="$WORK/$1" r=1
  mkdir -p "$d/conf/fleets/$S" "$d/conf/global" "$d/bin"
  : > "$d/conf/fleets/$S/conf"
  while [ "$r" -le "$n" ]; do
    mkdir -p "$d/main$r"
    ( cd "$d/main$r" && git init -q -b master . && git commit -q --allow-empty -m base \
        && git remote add origin "https://example.invalid/acme/app$r.git" \
        && git update-ref refs/remotes/origin/master HEAD ) >/dev/null 2>&1 || st_fail "fixture: git init"
    fx_repo "$d/conf" "$S" "acme/app$r" FLEET_MAIN="$d/main$r" FLEET_FORGE=none FLEET_BASE_BRANCH=master
    r=$((r + 1))
  done
  st_tmux_socket "$d/bin" "$WORK/$tag.s" strip
  "$REAL_TMUX" -S "$WORK/$tag.s" -f /dev/null new-session -d -s "$S" -n home -x 120 -y 30 -c "$d" 'sleep 3000' || st_fail "fixture: tmux"
  "$REAL_TMUX" -S "$WORK/$tag.s" set-option -g remain-on-exit on
  "$REAL_TMUX" -S "$WORK/$tag.s" set-option -w -t @0 @fleet_role home
  WN=0
}
# win <tag> <kind>[+<agent mode>] <repo number>: one more window → W (its id), FID,
# WT (its worktree). <agent mode> (idle | bg | tool | server) runs the fake agent in it.
win() {
  local tag="$1" kind="${2%%+*}" mode='' r="$3" d="$WORK/$1" mk cmd='sleep 3000' wt
  case "$2" in *+*) mode=${2#*+} ;; esac
  WN=$((WN + 1)); W="@$WN"; FID=$(printf '%s%04d' "$F" "$WN"); wt="$d/main$r-scratch-$WN"
  [ -z "$mode" ] || cmd="exec bash $WORK/$FLEET_CLAUDE_COMM.sh $mode"
  mk=(set-option -w -t "$W" @fleet_id "$FID" ';' set-option -w -t "$W" @fleet_role worker ';'
      set-option -w -t "$W" @born "$((NOW - 200000))" ';' set-option -w -t "$W" @cc_agent claude ';'
      set-option -w -t "$W" @claude_state 'done' ';')
  repo() { mk+=(set-option -w -t "$W" @repo "acme/app$r" ';' set-option -w -t "$W" @raw 1 ';' set-option -w -t "$W" @worktree "$wt" ';'); }
  o() { while [ "$#" -gt 1 ]; do mk+=(set-option -w -t "$W" "$1" "$2" ';'); shift 2; done; }
  case "$kind" in
    working) repo; o @park_wrap_ver 1 @reap_policy idle:2h @claude_state working @claude_state_ts "$((NOW - 30))" ;;
    fresh)   repo; o @park_wrap_ver 1 @reap_policy idle:2h @claude_state_ts "$((NOW - 60))" ;;
    parked)  repo; o @park_wrap_ver 1 @reap_policy idle:2h @claude_state_ts "$((NOW - 5000))" \
                     @parked "$((NOW - 4000))" @park_held "$((NOW - 4000))" @park_since "$((NOW - 4000))" ;;
    keep)    repo; o @reap_policy keep @claude_state_ts "$((NOW - 90000))" ;;
    norepo)  o @norepo 1 @park_wrap_ver 1 @reap_policy idle:2h @claude_state_ts "$((NOW - 60))" ;;
    merged)  repo; o @reap_policy merged @claude_state_ts "$((NOW - 90000))" ;;
    count)   o @norepo 1 @prompted 1 @reap_policy idle:2h @claude_state_ts "$((NOW - 600))" ;;       # a no-repo session counting down
    native)  o @norepo 1 @prompted 1 @cc_agent codex @reap_policy idle:2h @claude_state_ts "$((NOW - 600))" ;;
    natpark) o @norepo 1 @prompted 1 @cc_agent codex @reap_policy done:15m @claude_state exited @claude_state_ts "$((NOW - 600))" \
               @park_wrap_ver 1 @parked "$((NOW - 500))" @park_held "$((NOW - 500))" @park_since "$((NOW - 500))" ;;   # its agent exited
    nrdue)   o @norepo 1 @prompted 1 @reap_policy idle:2h @claude_state_ts "$((NOW - 90000))" \
               @reap_key idle:norepo @reap_state_ts "$((NOW - 90000))" @reap_due "$((NOW - 30))" @reap_seen "$((NOW - 60))" ;;
    task)    repo; o @task T77 @task_flow 1 @reap_policy merged @claude_state_ts "$((NOW - 90000))" ;;
    over)    repo; o @reap_policy merged @claude_state_ts "$((NOW - 90000))" ;;      # its ID's result is final
    scratch) repo; o @claude_state_ts "$((NOW - 600))" ;;                            # the historic idle road, counting
    olds)    repo; o @claude_state_ts "$((NOW - 90000))" ;;                          # …and past its grace
    pol)     repo; o @reap_policy done:15m @claude_state_ts "$((NOW - 90000))" ;;    # its own policy, past it
    oldiss)  wt="$d/main$r-issue-$((1000 + WN))"
             o @issue "$((1000 + WN))" @repo "acme/app$r" @worktree "$wt" @claude_state_ts "$((NOW - 90000))" ;;
    plain)   o @norepo 1 @claude_state_ts "$((NOW - 600))" ;;
    *) st_fail "fixture: no kind $kind" ;;
  esac
  WT=$wt
  case "$kind" in over|scratch|olds|pol|task)   # a real linked checkout, a branch of its own
    ( cd "$d/main$r" && git worktree add -q -b "scratch-$WN" "$wt" && cd "$wt" && git commit -q --allow-empty -m work ) >/dev/null 2>&1 \
      || st_fail "fixture: worktree for $W" ;;
  oldiss)
    ( cd "$d/main$r" && git worktree add -q -b "issue-$((1000 + WN))" "$wt" ) >/dev/null 2>&1 || st_fail "fixture: worktree for $W" ;;
  esac
  "$REAL_TMUX" -S "$WORK/$tag.s" new-window -d -t "$S:" -n "$kind$WN" -c "$d" "$cmd" ';' ${mk[@]+"${mk[@]}"} display-message -p ok >/dev/null \
    || st_fail "fixture: window $W ($kind)"
}
ledger() {
  FLEET_CONF_DIR="$WORK/$1/conf" python3 "$BIN/fleet_id.py" open "$2" --title "w" >/dev/null 2>&1 || st_fail "fixture: ledger $2"
  [ -z "${3:-}" ] || FLEET_CONF_DIR="$WORK/$1/conf" python3 "$BIN/fleet_id.py" result "$2" --state "$3" --summary over >/dev/null 2>&1 \
    || st_fail "fixture: result $2"
}
# lease <tag> <worktree>: a rotation lease on it, taken the way a mover takes one
lease() {
  FLEET_CONF_DIR="$WORK/$1/conf" bash -c '. "$1"; fleet_rotate_lease_take "$2" selftest 900' lease "$LIB" "$2" || st_fail "fixture: lease on $2"
}
# agents <n>: wait until <n> fake agents' helpers (a marked shell, a tool server) run
agents() {
  local i=0
  while [ "$i" -lt 100 ]; do
    [ "$(pgrep -f "snapshot-$MARK|mcp-$MARK" | grep -c .)" -ge "$1" ] && return 0
    sleep 0.1; i=$((i + 1))
  done
  st_fail "fixture: the fake agents' helpers never started ($(pgrep -f "snapshot-$MARK|mcp-$MARK" | grep -c .) of $1)"
}
norm() { sed -e "s|$WORK/$1|BOX|g" | LC_ALL=C sed -E -e 's/1[0-9]{9}/TS/g' -e 's/20[0-9]{2}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z/ISO/g' -e 's/[0-9]+s selftestheld/Ns selftestheld/g'; }
# tick <tag> [env…] -- [args…] → $WORK/<tag>.out / .err, RC — under the cap
tick() {
  local tag="$1"; shift
  local envs=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ "$#" -eq 0 ] || shift
  # REAP_HERE_OLD_BIN=<dir> (by hand): the old side (tag o) runs THAT bin's tick — another commit's scripts
  local t="$TICK"
  [ "$tag" != o ] || [ -z "${REAP_HERE_OLD_BIN:-}" ] || t="$REAP_HERE_OLD_BIN/fleet-cleanup-idle.sh"
  capped 200 1500 "$WORK/$tag.pids" env ${envs[@]+"${envs[@]}"} FLEET_CONF_DIR="$WORK/$tag/conf" FLEET_PS_CACHE_DIR="$WORK/$tag/ps" \
    PATH="$WORK/$tag/bin:$PATH" bash "$t" "$S" "$@" > "$WORK/$tag.raw" 2> "$WORK/$tag.rawerr"; RC=$?
  norm "$tag" < "$WORK/$tag.raw" > "$WORK/$tag.out"
  norm "$tag" < "$WORK/$tag.rawerr" | sed -e "s|${REAP_HERE_OLD_BIN:-$BIN}/|$BIN/|g" > "$WORK/$tag.err"   # an error line names its script
}

if part 1; then
# --- A. what the functions asked here read --------------------------------------------
body() {   # <function> [file]: its text, comments dropped
  awk -v f="$1" '$0 ~ "^" f "\\(\\) \\{" { on = 1 } on { print } on && /^}/ { exit }' "${2:-$LIB}" \
    | grep -v '^[[:space:]]*#'
}
sum() { LC_ALL=C cksum | cut -d' ' -f1,2 | tr ' ' ':'; }
pin() {   # <what> <want> <got>
  st_eq "A: $1 changed — the answer fleet-cleanup-idle.py takes in its own process was derived from the old text: derive it again (the «first look» comment there), hold it with leg B, then update this pin" "$2" "$3"
}
pin "fleet_window_bg_busy (bg_here)" 3658554955:1891 "$(body fleet_window_bg_busy | sum)"
pin "fleet_pane_claude_pid (bg_here)" 2415653418:406 "$(body fleet_pane_claude_pid | sum)"
pin "fleet_pane_claude_pids (bg_here)" 3528815565:137 "$(body fleet_pane_claude_pids | sum)"
pin "fleet_window_tool_busy (tool_here, tool_walk)" 2789776465:1833 "$(body fleet_window_tool_busy | sum)"
pin "fleet_rotate_lease_file (lease_free)" 3251156700:388 "$(body fleet_rotate_lease_file | sum)"
pin "fleet_rotate_lease_held (lease_free)" 2141254062:546 "$(body fleet_rotate_lease_held | sum)"
pin "fleet_worktree_retire_metadata (retire_hold)" 2374548187:549 "$(body fleet_worktree_retire_metadata | sum)"
pin "fleet-reap-live.py waiting() (wait_here)" 919789353:976 \
  "$(awk '/^def waiting\(/ { on = 1 } on && /^def read\(/ { exit } on { print }' "$LIVE" | sum)"
pin "fleet-reap-live.py main() (live_here)" 801898575:2814 \
  "$(awk '/^def main\(/ { on = 1 } on && /^def worktree_reason\(/ { exit } on { print }' "$LIVE" | sum)"
pin "fleet_worker_life.py's busy action (bg_here)" 3360746858:456 \
  "$(awk "/if a.action=='busy':/ { on = 1 } on && /compat-1v/ { exit } on { print }" "$BIN/fleet_worker_life.py" | sum)"
pin "fleet_pending_tool.py --pids (bg_here)" 839889:390 \
  "$(awk "/args\[:1\] == \['--pids'\]/ { on = 1 } on && /socket = ''/ { exit } on { print }" "$BIN/fleet_pending_tool.py" | sum)"
# the files a library shell sources again at its start (conf_silent reads the same)
st_eq "A: the setting files fleet-lib.sh sources at its start changed — conf_silent() in fleet-cleanup-idle.py must read the same ones" \
  '$FLEET_CONF_DIR/fleet.conf $FLEET_CONF_DIR/fleet.settings $FLEET_CONF_DIR/hub-defaults.conf $FLEET_CONF_DIR/hub-pool.env $_flib_dir/../fleet.conf ' \
  "$(awk '/_FLEET_GLOBAL_CONF_SOURCED=1/ { on = 1 } on && /eval "export \$_FLEET_GLOBAL_ONLY"/ { exit } on { print }' "$LIB" \
     | grep -v '^[[:space:]]*#' | grep -oE '\. "[^"]+"' | sed -E 's/^\. "//; s/"$//' | LC_ALL=C sort -u | tr '\n' ' ')"
grep -qF "$(python3 - "$PY" <<'PYEOF'
import importlib.util, os, sys
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(sys.argv[1]))
spec = importlib.util.spec_from_file_location("idle", sys.argv[1])
idle = importlib.util.module_from_spec(spec); spec.loader.exec_module(idle)
print(idle.Cleaner.HERE_INCLUDE)
PYEOF
)" "$BIN/fleet-conf.sh" || st_fail "A: fleet-conf.sh no longer writes the secrets.env include conf_silent() takes for the standard one"
st_ok "A: the functions asked in the pass read what their answers there were derived from"

# --- B. every answer against its function ------------------------------------------------
server g 1
win g plain 1;        G_PLAIN=$W
win g plain+idle 1;   G_AGENT=$W
win g plain+bg 1;     G_JOB=$W
win g plain+tool 1;   G_TOOL=$W
win g plain+server 1; G_SERVER=$W
win g native 1;       G_NATIVE=$W
win g natpark 1;      G_NATPARK=$W
win g scratch 1;      G_WT=$WT
win g scratch 1;      G_LEASED=$WT; lease g "$G_LEASED"
win g scratch 1;      G_LOCKED=$WT; git -C "$WORK/g/main1" worktree lock "$G_LOCKED" || st_fail "fixture: lock"
win g scratch 1;      G_NATIVEWT=$WT; : > "$(git -C "$G_NATIVEWT" rev-parse --absolute-git-dir)/CLAUDE_BASE"
ln -s "$G_WT" "$WORK/g/link"; mkdir -p "$WORK/g/a dir" "$WORK/g/plain"
agents 3
cat > "$WORK/b.py" <<'PYEOF'
import argparse, importlib.util, os, shutil, subprocess, sys, time
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(sys.argv[1]))
spec = importlib.util.spec_from_file_location("idle", sys.argv[1])
idle = importlib.util.module_from_spec(spec); spec.loader.exec_module(idle)
sess, box = sys.argv[2], sys.argv[3]
names = ("plain", "agent", "job", "tool", "server", "native", "natpark")
wins = dict(zip(names, sys.argv[4:11]))
wt, leased, locked, nativewt = sys.argv[11:15]
args = argparse.Namespace(session=sess, socket_name=sess, main="", repo="", base="", limit=4, park_only=False,
                          skip_park=False, skip_norepo=False, forge="none", window_repo=False, only="", grace=None,
                          plan_room=False, fold=False, dry_run=True)
LIBSH = str(idle.BIN / "fleet-lib.sh")
def sh(script, *a):
    return subprocess.run(["bash", "-c", '. "$1"; ' + script, "here", LIBSH, *a], capture_output=True, text=True, timeout=60)
def cold():    # a process table read now, not one cached before the fixture's processes started
    shutil.rmtree(os.environ["FLEET_PS_CACHE_DIR"], ignore_errors=True)
def word(v):
    return "?" if v is None else str(int(v)) if isinstance(v, bool) else repr(v)
bad = []
def same(what, mine, real):
    if mine is not None and mine != real:
        bad.append("%s: here %r, the function %r" % (what, mine, real))
live = idle.beside_file("fleet-reap-live.py", "fleet_reap_live_here")
os.environ["FLEET_REAP_MIN_AGE"] = "0"
cold()
c = idle.Cleaner(args)
if not c.here():
    bad.append("here() is off on a plain fixture")
row = {k: [] for k in ("bg", "bgreap", "tool", "wait", "live")}
for n in names:
    w = wins[n]
    mine = c.bg_here(w); real = sh('fleet_window_bg_busy "$2" "$3" 1', sess, w).returncode == 0
    same("bg " + n, mine, real); row["bg"].append(word(mine) + word(real))
    mine = c.bg_here(w, reap=True); real = sh('fleet_window_bg_busy "$2" "$3" 1 1', sess, w).returncode == 0
    same("bg reap " + n, mine, real); row["bgreap"].append(word(mine) + word(real))
    mine = c.tool_here(w); real = sh('fleet_window_tool_busy "$2" "$3"', sess, w).returncode == 0
    same("tool " + n, mine, real); row["tool"].append(word(mine) + word(real))
    mine = c.wait_here(w, sess); real = live.waiting(w, sess)
    same("wait " + n, mine, real); row["wait"].append((mine if mine is not None else "?") + "/" + real)
    mine = c.live_here(w)
    p = subprocess.run(list(c.live_cmd(w)), capture_output=True, text=True, timeout=60)
    same("live " + n, mine, (p.returncode, p.stdout)); row["live"].append("%d:%s" % (p.returncode, p.stdout.strip()))
for k in ("bg", "bgreap", "tool", "wait", "live"):
    print(k, *row[k])
# the young-agent gate: the same word (the age is the agent's, a second apart)
del os.environ["FLEET_REAP_MIN_AGE"]
import re
mine = c.live_here(wins["agent"])
p = subprocess.run(list(c.live_cmd(wins["agent"])), capture_output=True, text=True, timeout=60)
age = lambda s: re.sub(r":\d+s<", ":Ns<", s)
if mine is None or (mine[0], age(mine[1])) != (p.returncode, age(p.stdout)):
    bad.append("live young: here %r, the command %r" % (mine, (p.returncode, p.stdout)))
print("young", p.returncode, age(p.stdout.strip()))
os.environ["FLEET_REAP_MIN_AGE"] = "0"
# live(): a window's first look of a pass here, the next one the command; the errors eligible() raises
c = idle.Cleaner(args)
seen = []
real_here = c.live_here
c.live_here = lambda w: (seen.append(w), real_here(w))[1]
a = c.live(wins["job"]); b = c.live(wins["job"])
print("live-first", len(seen), a == b, a[0], a[1].strip())
# the lease: free only for want of a file, on a path spelled the function's way
def held(p):
    return sh('if fleet_rotate_lease_held "$2"; then echo held; fi', p).stdout.strip()
def lease_file(p):
    return sh('fleet_rotate_lease_file "$2"', p).stdout.strip()
lease = []
for name, p in (("free", wt), ("slash", wt + "/"), ("leased", leased), ("link", box + "/link"), ("space", box + "/a dir"),
                ("gone", box + "/nowhere"), ("upper", wt.upper()), ("empty", "")):
    mine = c.lease_free(p); real = held(p)
    if name == "free" and (mine is not True or c.lease_free(p) is not None):
        bad.append("lease: a worktree's first look %r, its second %r — want True then «ask»" % (mine, c.lease_free(p)))
    if mine and real:
        bad.append("lease %s: here says free, the function %r" % (name, real))
    lease.append("%s=%s%s" % (name, word(mine), "h" if real else "-"))
print("lease", *lease)
# …and where it answers, the state file it looked for is the function's own
for p in (wt, wt + "/", box + "/link"):
    mine = c.conf_home() + "/rotating/" + os.path.realpath(p.rstrip("/")).replace("/", "_")
    if mine != lease_file(p):
        bad.append("lease path of %r: here %r, the function %r" % (p, mine, lease_file(p)))
RETIRE = ('metadata=$(fleet_worktree_retire_metadata "$2") || { printf "%s" "$metadata"; exit 0; }; '
          'if fleet_rotate_lease_held "$2"; then echo held; fi')
retire = []
for name, p in (("free", wt), ("leased", leased), ("locked", locked), ("native", nativewt), ("nogit", box + "/plain"),
                ("space", box + "/a dir")):
    mine = idle.Cleaner(args).retire_hold(p); real = sh(RETIRE, p).stdout.strip()   # a pass's first look at it
    same("retire " + name, mine, real); retire.append("%s=%s|%s" % (name, "?" if mine is None else mine, real))
print("retire", *retire)
# the process walk against the function's own awk, on tables no fixture reaches
AWK = subprocess.run(["bash", "-c", '. "$1"; declare -f fleet_window_tool_busy', "x", LIBSH], capture_output=True, text=True).stdout
prog = AWK[AWK.index("awk -v root=\"$pp\" '") + len("awk -v root=\"$pp\" '"):AWK.rindex("'")]
def awk(table, root):
    return subprocess.run(["awk", "-v", "root=" + root, prog], input=table.rstrip("\n") + "\n", text=True).returncode == 0
M = "/x/bin/fleet-mcp.py"
chain = "".join("%d %d S sh\n" % (i + 1, i) for i in range(10, 90))
tables = {
    "call":        "10 1 S agent\n20 10 S python3 %s\n30 20 S sleep 9\n" % M,
    "idle":        "10 1 S agent\n20 10 S python3 %s\n" % M,
    "direct":      "10 1 S agent\n20 10 S %s --call x\n30 20 S sleep 9\n" % M,
    "probe-child": "10 1 S agent\n20 10 S python3 %s\n30 20 S python3 %s --probe\n" % (M, M),
    "probe-self":  "10 1 S agent\n20 10 S python3 %s --probe\n30 20 S sleep 9\n" % M,
    "cred":        "10 1 S agent\n20 10 S python3 %s --cred mint\n30 20 S sleep 9\n" % M,
    "zombie-kid":  "10 1 S agent\n20 10 S python3 %s\n30 20 Z sleep 9\n" % M,
    "zombie-srv":  "10 1 S agent\n20 10 Z python3 %s\n30 20 S sleep 9\n" % M,
    "elsewhere":   "10 1 S agent\n20 1 S python3 %s\n30 20 S sleep 9\n" % M,
    "mention":     "10 1 S agent\n20 10 S bash -c grep fleet-mcp.py\n30 20 S sleep 9\n",
    "python3.11":  "10 1 S agent\n20 10 S /opt/x/python3.11 %s\n30 20 S sleep 9\n" % M,
    "not-python":  "10 1 S agent\n20 10 S node %s\n30 20 S sleep 9\n" % M,
    "tabs":        "10\t1\tS\tagent\n20  10  S  python3\t%s\n30 20 S sleep 9\n" % M,
    "deep":        "10 1 S agent\n" + chain + "200 90 S python3 %s\n201 200 S sleep 9\n" % M,
    "shallow":     "10 1 S agent\n" + "".join("%d %d S sh\n" % (i + 1, i) for i in range(10, 40)) + "200 40 S python3 %s\n201 200 S sleep 9\n" % M,
    "cycle":       "10 11 S a\n11 10 S b\n20 11 S python3 %s\n30 20 S sleep 9\n" % M,
    "loop":        "10 1 S agent\n12 13 S a\n13 12 S b\n20 13 S python3 %s\n30 20 S sleep 9\n" % M,
    "root-is-srv": "10 1 S python3 %s\n30 10 S sleep 9\n" % M,
    "short":       "10 1\n20 10 S python3 %s\n30 20 S sleep 9\n\n" % M,
    "empty":       "",
}
walk = []
for name, table in tables.items():
    mine, real = idle.Cleaner.tool_walk(table, "10"), awk(table, "10")
    if mine != real:
        bad.append("walk %s: here %r, awk %r" % (name, mine, real))
    walk.append("%s=%d" % (name, real))
print("walk", *walk)
# never switched off, inside tmux, on another socket, or when a sourced file names a setting
def off(**env):
    old = {k: os.environ.get(k) for k in env}
    os.environ.update(env)
    try:
        return int(idle.Cleaner(args).here())
    finally:
        for k, v in old.items():
            os.environ.pop(k, None) if v is None else os.environ.__setitem__(k, v)
other = argparse.Namespace(**dict(vars(args), socket_name=sess + "-x"))
print("off", off(FLEET_REAP_HERE="0"), off(FLEET_REAP_QUIET="0"), off(TMUX="/nowhere,1,0"), int(idle.Cleaner(other).here()))
conf = idle.Cleaner.conf_home()
def silent(text, name="fleet.conf"):
    old = os.environ.pop("FLEET_SKIP_GLOBAL_CONF")
    try:
        with open(os.path.join(conf, name), "w") as fh:
            fh.write(text)
        return int(idle.Cleaner(args).here())
    finally:
        os.remove(os.path.join(conf, name)); os.environ["FLEET_SKIP_GLOBAL_CONF"] = old
print("conf", silent("# off a bare PATH; TMUX and HOME are read\nFLEET_HOST=1\nFLEET_MAIN=\"$HOME/x\"\n" + idle.Cleaner.HERE_INCLUDE + "\n"),
      silent("FLEET_BG_STALE_SECS=60\n"), silent("export FLEET_TOOL_WAIT=0\n", "fleet.settings"),
      silent("x=1; . \"$HOME/more.conf\"\n"), silent("PATH=/x:$PATH\n", "hub-defaults.conf"),
      silent("FLEET_CLAUDE_COMM_EXTRA=1\n"), silent("FLEET_TOKEN=x\n", "secrets.env"), silent("TMUX=\n", "secrets.env"))
# a look that outlives the command's timeout: the command's own error
cmd = ("python3", "x.py", "@1")
try:
    with idle.bounded(0.3, cmd):
        time.sleep(5)
    print("bound none")
except subprocess.TimeoutExpired as exc:
    print("bound", int(str(exc) == str(subprocess.TimeoutExpired(cmd, 0.3))), int(idle.bounded.usable()))
for b in bad[:12]:
    print("BAD " + b)
PYEOF
B_OUT=$(FLEET_CONF_DIR="$WORK/g/conf" FLEET_PS_CACHE_DIR="$WORK/g/ps" PATH="$WORK/g/bin:$PATH" \
  capped 300 1500 - python3 "$WORK/b.py" "$PY" "$S" "$WORK/g" "$G_PLAIN" "$G_AGENT" "$G_JOB" "$G_TOOL" "$G_SERVER" "$G_NATIVE" "$G_NATPARK" \
    "$G_WT" "$G_LEASED" "$G_LOCKED" "$G_NATIVEWT" 2>"$WORK/b.err")
B_RC=$?
[ "$B_RC" = 0 ] || st_fail "B: the comparison did not run (exit $B_RC)" "$(tail -8 "$WORK/b.err")"
printf '%s\n' "$B_OUT" > "$WORK/b.out"
if grep -q '^BAD ' "$WORK/b.out"; then st_fail "B: an answer taken in the pass differs from its function" "$(grep '^BAD ' "$WORK/b.out")"; fi
b() { sed -n "s/^$1 //p" "$WORK/b.out"; }
# <here><function> per window: plain · idle agent · job · tool call · idle server · native · a parked native (its agent exited)   (? = the command is asked)
st_eq "B: fleet_window_bg_busy … 1 — busy only for the job, the native agent answered here too" "00 00 11 00 00 00 00" "$(b bg)"
st_eq "B: fleet_window_bg_busy … 1 1 (reap) — a native agent's reap proof is never taken here; an acknowledged park with no agent is idle, here and in the function" "00 00 11 00 00 ?1 00" "$(b bgreap)"
st_eq "B: fleet_window_tool_busy — busy only for the tool call in flight" "00 00 00 11 00 00 00" "$(b tool)"
st_eq "B: fleet-reap-live.py's waiting()" "/ / bg/bg tool/tool / ?/bg /" "$(b wait)"
st_eq "B: fleet-reap-live.py <window> — the same exit and line" \
  "0: 0: 1:retained:bg 1:retained:tool 0: 1:retained:bg 0:" "$(b live)"
st_eq "B: with the default young-agent age the look answers as the command does" "0" "$(b young | tr -d ' ')"
st_eq "B: live() takes a window's first look here and the next from the command, the same answer" "1 True 1 retained:bg" "$(b live-first)"
st_eq "B: the lease is «free» here only for want of a file on a plainly spelled directory (1 = free here · ? = the function is asked · h = held)" \
  "free=1- slash=1- leased=?h link=1- space=?- gone=?- empty=?-" "$(b lease | sed -E 's/ upper=[^ ]*//')"
printf 'info B: a worktree spelled in another case (a case-insensitive volume only): %s\n' "$(b lease | grep -oE 'upper=[^ ]*')"
case "$(b lease)" in *' upper=1h'*) st_fail "B: a directory spelled in another case reads free here and held by the function" ;; esac
st_eq "B: the retire check (a leased worktree is the shell's to word)" "free=| leased=?|Ns selftestheld locked=error:locked|error:locked native=error:native-owned|error:native-owned nogit=error:not-a-worktree|error:not-a-worktree space=?|error:not-a-worktree" "$(b retire | sed -E 's/[0-9]+s selftest/Ns selftest/')"
st_eq "B: the process walk is the function's awk on every made-up table" \
  "call=1 idle=0 direct=1 probe-child=0 probe-self=0 cred=0 zombie-kid=0 zombie-srv=0 elsewhere=0 mention=0 python3.11=1 not-python=0 tabs=1 deep=0 shallow=1 cycle=1 loop=0 root-is-srv=0 short=1 empty=0" "$(b walk)"
st_eq "B: never with FLEET_REAP_HERE=0, FLEET_REAP_QUIET=0, inside tmux or on another socket" "0 0 0 0" "$(b off)"
st_eq "B: only while no file a library shell sources names a setting these functions read (plain conf, a comment naming them, the secrets include · FLEET_BG_STALE_SECS · FLEET_TOOL_WAIT · another include · PATH · a longer name · a token · TMUX)" \
  "1 0 0 0 0 1 1 0" "$(b conf)"
st_eq "B: a look past the command's timeout raises that command's TimeoutExpired" "1 1" "$(b bound)"
"$REAL_TMUX" -S "$WORK/g.s" kill-server 2>/dev/null; pkill -f "$MARK" 2>/dev/null
st_ok "B: every answer taken in the pass is its function's, on live agents, real worktrees and made-up process tables"
fi

# roads <tag>: windows on every road that asks a job, liveness or lease question
roads() {
  local tag="$1" k
  server "$tag" 3
  for k in working fresh parked keep norepo merged; do
    win "$tag" "$k" 1; [ "$k" != merged ] || ledger "$tag" "$FID"
  done
  win "$tag" count 1; win "$tag" count+idle 1; win "$tag" count+bg 2; win "$tag" count+tool 1
  win "$tag" native 1; win "$tag" native+idle 2
  win "$tag" nrdue 1; win "$tag" nrdue+bg 2
  win "$tag" task 1; ledger "$tag" "$FID"
  win "$tag" over 2; ledger "$tag" "$FID" succeeded
  win "$tag" over+bg 1; ledger "$tag" "$FID" failed
  win "$tag" over+idle 1; ledger "$tag" "$FID" succeeded
  win "$tag" scratch 1; win "$tag" scratch+idle 2; win "$tag" scratch+bg 1; win "$tag" scratch+tool 2
  win "$tag" scratch 1; lease "$tag" "$WT"
  win "$tag" olds 1; win "$tag" olds+bg 2; win "$tag" olds+tool 1
  win "$tag" pol 1; win "$tag" pol+bg 2; win "$tag" pol+idle 1
  win "$tag" pol 2; lease "$tag" "$WT"
  win "$tag" oldiss 1; win "$tag" oldiss+bg 2; win "$tag" oldiss+tool 1
  win "$tag" oldiss 2; git -C "$WORK/$tag/main2" worktree lock "$WT" || st_fail "fixture: lock"
  win "$tag" oldiss 1; lease "$tag" "$WT"
}

if part 2; then
# --- C. a whole tick: the same decisions, the same side effects ------------------------
dump() {   # <tag>: what is left of the windows, and everything a tick may write on one
  "$REAL_TMUX" -S "$WORK/$1.s" list-windows -t "$S" -F \
    '#{window_id} #{window_name} dead=#{pane_dead} st=#{@claude_state} needs=#{@claude_needs} pol=#{@reap_policy} why=#{@reap_why} skip=#{@reap_skip} key=#{@reap_key} due=#{@reap_due} seen=#{@reap_seen} sts=#{@reap_state_ts} hold=#{@reap_hold} parked=#{@parked} held=#{@park_held} since=#{@park_since} wake=#{@park_wake} waiting=#{@park_waiting} watched=#{@park_watched_at} refusal=#{@park_refusal} unrep=#{@reap_unreported} bgstale=#{@bg_stale} repo=#{@repo}' \
    | norm "$1"
}
files() {   # <tag>: every file under the fleet's conf dir and what it says
  ( cd "$WORK/$1/conf" && find . ! -type d | LC_ALL=C sort | while IFS= read -r f; do
      printf '== %s\n' "$f"; [ ! -f "$f" ] || cat "$f"; printf '\n'
    done ) | norm "$1" | sed -e "s|$(printf '%s' "$WORK/$1" | LC_ALL=C tr -c 'A-Za-z0-9._-' '_')|BOX|g" \
      | LC_ALL=C sed -E 's/^[0-9]+ TS 900 selftest$/PID TS 900 selftest/'   # the fixture's leases: their path and their taker
}
dirs() { ( cd "$WORK/$1/conf" && find . -type d | LC_ALL=C sort ) | norm "$1"; }
trees() {   # <tag>: the worktrees git still lists, and the leases and locks beside them
  local r
  for r in 1 2 3; do git -C "$WORK/$1/main$r" worktree list --porcelain; done | norm "$1"
}
same() {   # <what> <old> <new>
  CHECKS=$((${CHECKS:-0} + 1))
  cmp -s "$2" "$3" || st_fail "$1 — FLEET_REAP_HERE=0 (old, <) and the new tick (>) differ" "$(diff "$2" "$3" | head -14)"
}
roads o; NO=$WN
roads n
st_eq "C: both servers carry the same windows" "$NO" "$WN"
agents 22
dump o > "$WORK/o.before"; dump n > "$WORK/n.before"
same "C: the two fixtures start alike" "$WORK/o.before" "$WORK/n.before"
pair() {   # [args…] → o.* with FLEET_REAP_HERE=0, n.* the new tick — side by side, sharing nothing
  ( tick o FLEET_REAP_HERE=0 FLEET_REAP_MIN_AGE=1 -- "$@"; echo "$RC" > "$WORK/o.rc" ) &
  ( tick n FLEET_REAP_MIN_AGE=1 -- "$@"; echo "$RC" > "$WORK/n.rc" ) &
  wait
}
round() {   # <what> [args…]
  local what="$1"; shift
  pair "$@"
  st_eq "C: $what, the same exit" "$(cat "$WORK/o.rc")" "$(cat "$WORK/n.rc")"
  [ "$(cat "$WORK/n.rc")" != 124 ] || st_fail "C: $what — the tick ran into its deadline"
  same "C: $what, the lines" "$WORK/o.out" "$WORK/n.out"
  same "C: $what, the stderr lines" "$WORK/o.err" "$WORK/n.err"
  dump o > "$WORK/o.dump"; dump n > "$WORK/n.dump"
  same "C: $what, the windows left and every option on them" "$WORK/o.dump" "$WORK/n.dump"
  files o > "$WORK/o.files"; files n > "$WORK/n.files"
  same "C: $what, the files under the conf dir" "$WORK/o.files" "$WORK/n.files"
  dirs o > "$WORK/o.dirs"; dirs n > "$WORK/n.dirs"
  same "C: $what, the directories under the conf dir" "$WORK/o.dirs" "$WORK/n.dirs"
  trees o > "$WORK/o.trees"; trees n > "$WORK/n.trees"
  same "C: $what, the worktrees git lists" "$WORK/o.trees" "$WORK/n.trees"
}
files o > "$WORK/o.files0"
round dry --dry-run --limit 50
[ -s "$WORK/n.out" ] || st_fail "C: a dry tick over this fixture printed nothing — the fixture exercises no road"
DRY=$(grep -c . "$WORK/n.out")
same "C: a dry tick wrote nothing on a window" "$WORK/n.before" "$WORK/n.dump"
round 'for real' --limit 50
cmp -s "$WORK/n.before" "$WORK/n.dump" && st_fail "C: the real tick changed nothing — the fixture exercises no road"
grep -q '^reaped-' "$WORK/n.out" || st_fail "C: the real tick closed no window — the close road is not exercised" "$(head -8 "$WORK/n.out")"
grep -q 'retained:bg' "$WORK/n.out" "$WORK/n.err" && : # a close refused at its last look says so on the old road too
grep -q "returned non-zero exit status 1" "$WORK/n.err" \
  || st_fail "C: no window was deferred by its liveness look — eligible()'s error line is not exercised" "$(head -8 "$WORK/n.err")"
for t in 'skip:bg-job' 'skip:busy' 'skip:live'; do
  grep -q "^$t " "$WORK/n.out" || st_fail "C: no \`$t\` line — that road is not exercised" "$(cat "$WORK/n.out")"
done
grep -q 's selftestheld$' "$WORK/n.out" || st_fail "C: no window was kept by its rotation lease (no_pr)" "$(cat "$WORK/n.out")"
grep -q 'error:locked$' "$WORK/n.out" || st_fail "C: no window was kept by its locked worktree (no_pr)" "$(cat "$WORK/n.out")"
grep -q 'why=moving' "$WORK/n.dump" || st_fail "C: no window was kept by its rotation lease (eligible)" "$(cat "$WORK/n.dump")"
REAL=$(grep -c . "$WORK/n.out"); LEFT=$(grep -c . "$WORK/n.dump"); ERRS=$(grep -c . "$WORK/n.err")
cmp -s "$WORK/o.files0" "$WORK/n.files" && st_fail "C: the real tick wrote no file — the file comparison proves nothing"
sleep 1
round 'for real, the next tick' --limit 50
st_ok "C: FLEET_REAP_HERE=0 and the new tick — the same $DRY dry lines, the same $REAL lines and $ERRS stderr lines for real, the same $LEFT windows left of $((NO + 1)) with the same options, files, directories and worktrees, and again on the next tick"
fi

if part 3; then
# --- D. the fork budget ----------------------------------------------------------------
# one first look, old → new, by pid delta (the python that asks is in both)
server g 1
win g count+bg 1; D_JOB=$W
win g scratch+bg 1; D_SCR=$W
win g native 1; D_NATIVE=$W
agents 2
cat > "$WORK/d.py" <<'PYEOF'
import argparse, importlib.util, os, sys
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(sys.argv[1]))
spec = importlib.util.spec_from_file_location("idle", sys.argv[1])
idle = importlib.util.module_from_spec(spec); spec.loader.exec_module(idle)
sess, what, w = sys.argv[2:5]
args = argparse.Namespace(session=sess, socket_name=sess, main="", repo="", base="", limit=4, park_only=False,
                          skip_park=False, skip_norepo=False, forge="none", window_repo=False, only="", grace=None,
                          plan_room=False, fold=False, dry_run=True)
c = idle.Cleaner(args)
if what == "busy":
    print(int(c.busy(w, {"@loop": "", "@handoff_manifest": ""})))
elif what == "live":
    print(c.live(w))
elif what == "lease":
    print(c.lease_free(w) or idle.run("bash", "-c", '. "$1/fleet-lib.sh"; if fleet_rotate_lease_held "$2"; then echo held; fi',
                                      "idle-reap", str(idle.BIN), w))
PYEOF
# A reading is an upper bound (others' forks only add to it), and «fewer than the
# old look» is a difference: the old look's number must be its OWN count — three
# equal readings between quiet windows (st_proc_exact) — before «one less» is a
# budget; then a new reading over it is red only when it repeats between quiet
# windows (st_proc_budget). On a host that is forking the counts are reported.
looked() {   # <what> <window|path> [env…]: one first look, capped
  local what="$1" w="$2"; shift 2
  capped 120 800 - env "$@" FLEET_CONF_DIR="$WORK/g/conf" FLEET_PS_CACHE_DIR="$WORK/g/ps" PATH="$WORK/g/bin:$PATH" \
    python3 "$WORK/d.py" "$PY" "$S" "$what" "$w"
}
look() {   # <what> <window|path> [env…] → ST_PROCS: the least pid delta of three
  st_proc_count 3 looked "$@" || ST_PROCS='?'
}
QUIET=0; st_proc_quiet && QUIET=1
[ "$QUIET" = 1 ] || printf 'info D: this host is creating processes of its own — the counts below are upper bounds and are not asserted\n'
for q in "busy $D_JOB a job held" "busy $D_NATIVE a native agent" "live $D_SCR the liveness look" "lease $WORK/g/main1 the rotation lease"; do
  # shellcheck disable=SC2086
  set -- $q; what=$1; w=$2; shift 2
  look "$what" "$w" FLEET_REAP_HERE=0; old=$ST_PROCS
  look "$what" "$w" X=1; new=$ST_PROCS
  printf 'info D: TRUE processes of one first look (%s): at most %s → at most %s\n' "$*" "$old" "$new"
  if [ "$QUIET" = 1 ] && st_proc_exact looked "$what" "$w" FLEET_REAP_HERE=0; then
    old=$ST_PROCS
    st_proc_budget "$((old - 1))" 3 looked "$what" "$w" X=1
    case $? in
      0) ;;
      1) st_fail "D: $* — the first look costs $ST_PROCS processes in the pass, $old as a command: nothing was saved" ;;
      *) printf 'info D: %s — not asserted: the host went busy (at most %s against %s)\n' "$*" "${ST_PROCS:-?}" "$old" ;;
    esac
  fi
done
"$REAL_TMUX" -S "$WORK/g.s" kill-server 2>/dev/null; pkill -f "$MARK" 2>/dev/null

# a whole tick over the roads of leg C: the commands it runs by name, and its true count
roads q
agents 11
CNT="$WORK/cnt"; st_exec_counter "$CNT"
execs() {   # <log> [env…] → the commands one whole tick on server q ran (PATH execs); TRUE = its pid delta
  local log="$1"; shift
  : > "$log"
  capped 200 1500 "$WORK/q.pids" env "$@" CNT_LOG="$log" CNT_DIR="$CNT" FLEET_CONF_DIR="$WORK/q/conf" FLEET_REAP_MIN_AGE=1 \
    FLEET_PS_CACHE_DIR="$WORK/q/ps" PATH="$CNT:$WORK/q/bin:$PATH" bash "$TICK" "$S" --dry-run --limit 50 > /dev/null 2>&1
  [ "$?" != 124 ] || st_fail "D: a counted tick ran into its deadline"
  TRUE=$(cat "$WORK/q.pids" 2>/dev/null)
}
least() {   # <log> [env…] → the least pid delta of two ticks
  local i=0 m='' log="$1"; shift
  while [ "$i" -lt 2 ]; do
    execs "$log" "$@"
    case "$TRUE" in ''|-1) ;; *) { [ -z "$m" ] || [ "$TRUE" -lt "$m" ]; } && m=$TRUE ;; esac
    i=$((i + 1))
  done
  printf '%s' "${m:-?}"
}
# both ticks are upper bounds: their difference is worth a verdict only when a quiet
# window (st_proc_quiet) stood before, between and after them
QUIET=0; st_proc_quiet && QUIET=1
T_OLD=$(least "$WORK/cnt.old" FLEET_REAP_HERE=0); st_proc_quiet || QUIET=0
T_NEW=$(least "$WORK/cnt.new" X=1); st_proc_quiet || QUIET=0
C_OLD=$(grep -c . "$WORK/cnt.old"); C_NEW=$(grep -c . "$WORK/cnt.new")
MORE=$(sort "$WORK/cnt.old" | uniq -c | awk '{ o[$2] = $1 } END { while ((getline l < f) > 0) { split(l, a, " "); n[a[2]] = a[1] }
  for (k in n) if (n[k] > o[k] + 0) printf "%s %d→%d  ", k, o[k], n[k] }' f=<(sort "$WORK/cnt.new" | uniq -c))
[ -z "$MORE" ] || st_fail "D: the new tick runs a command more often than the old one: $MORE"
B_OLD=$(grep -c '^bash$' "$WORK/cnt.old"); B_NEW=$(grep -c '^bash$' "$WORK/cnt.new")
[ "$((B_OLD - B_NEW))" -ge 20 ] || st_fail "D: the new tick started $B_NEW bash, the old one $B_OLD — a library shell a window is back" \
  "$(sort "$WORK/cnt.new" | uniq -c | sort -rn | head -8)"
printf 'info D: a dry tick over %s windows on every road (commands by PATH: %s → %s; bash %s → %s; TRUE processes, least of 2, the counter shims included: %s → %s)\n' \
  "$WN" "$C_OLD" "$C_NEW" "$B_OLD" "$B_NEW" "$T_OLD" "$T_NEW"
if [ "$QUIET" = 1 ] && [ "$T_OLD" != '?' ] && [ "$T_NEW" != '?' ]; then
  [ "$T_NEW" -lt "$T_OLD" ] || st_fail "D: the tick's true process count did not drop ($T_OLD → $T_NEW)"
fi
st_ok "D: fork budget — a tick over $WN windows on every road: $C_OLD → $C_NEW commands, $B_OLD → $B_NEW shells, no command run more often"
fi

printf 'fleet-cleanup-idle-here-selftest: all green\n'
