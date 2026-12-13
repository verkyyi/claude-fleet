#!/bin/bash
# selftest-parts: 3
# fleet-cleanup-idle-quiet-selftest.sh — a tick with nothing to reap costs the same
# few processes whatever the number of windows and of hosted repos without one.
#
# bin/fleet-cleanup-idle.sh runs every cleanup tick: a parking pass and a pass per
# hosted repo of bin/fleet-cleanup-idle.py. After the one scan a pass (issue #5686)
# a window that is NOT due still cost processes of its own, every pass:
#   - a python (`fleet_id.py status`) for each finished window, twice on some roads;
#   - a bash that sources fleet-lib.sh (`fleet_window_bg_busy`, ~30 processes) and
#     twelve tmux (the countdown's confirmation) for each window counting down;
#   - a tmux for each window with a `skip:` line it had already said;
#   - one more tmux a window once any window of the pass had taken two seconds;
# and a pass was started for every hosted repo, a window on it or not, each judging
# every no-repo session again. All of it now asks the same thing once, in the pass's
# own process, or not at all — and every close still re-checks the old way. A reaper
# that got this wrong would close a live session, so this holds each short cut to
# what it replaced:
#
#   A. lint    — what fleet_window_bg_busy READS is pinned here: bg_quiet()
#                (fleet-cleanup-idle.py) was derived from it, and a probe that reads
#                something new reds this leg until bg_quiet() is derived again.
#   B. bg      — windows with no agent, an idle agent, an agent holding a Bash-tool
#                job, a native-probe agent: wherever bg_quiet() says «no job» the
#                REAL fleet_window_bg_busy says so too; the job and the native agent
#                are never answered by it; it answers a window's first ask only,
#                never inside tmux, never with FLEET_REAP_QUIET=0, never when the
#                process table cannot be read.
#   C. same    — two servers built alike, three hosted repos (one with no window),
#                windows on every road; a whole tick the new way and with
#                FLEET_REAP_QUIET=0 — dry, for real, and for real again: the same
#                exit, the same lines (a no-repo session's line, which the old tick
#                printed once per hosted repo, once), the same windows closed and
#                left, the same options on every window, the same files under the
#                fleet's conf dir.
#   D. passes  — which passes a tick starts: the parking pass, the first repo pass
#                that runs, then only repos some window carries, each told to leave
#                the no-repo sessions (--skip-norepo); a repo with its cleanup off
#                is not «the first that ran», nor is a pass that stopped at its
#                --limit with windows still to look at, nor one cut down to
#                parking only (its main checkout no git directory); an @repo the
#                tick cannot compare, or FLEET_REAP_QUIET=0 → every pass, as before.
#   E. budget  — 40 more windows that are not due (working, just done, parked,
#                kept, an issue session inside its two hours, no-repo, a finished
#                one whose ID has no result) add ≤ 2 commands to a tick; a window
#                counting down adds ≤ 3; the old tick added a process a window and
#                more. Counted by st_exec_counter (bin/selftest-lib.sh) — a PATH
#                exec counter, so every measured tick runs under a process cap and
#                a deadline (capped()).
#
# Leg E also PRINTS (never asserts) the TRUE process count of the quiet tick at 60
# windows, by pid delta (a no-op forked before and after; the least of three), the
# new way and with FLEET_REAP_QUIET=0 — the number the PATH counter cannot see
# (`$(…)` and pipeline subshells exec nothing). Every process the machine creates
# meanwhile is in it, so it means something on a quiet machine only (a CI runner).
#
# Real tmux on isolated sockets (the -S shim), real git checkouts, no model, no
# GitHub (FLEET_FORGE=none). Three parts (SELFTEST_PART=k/3; none set = all):
# 1 = A, B, D · 2 = C · 3 = E. Exit 0 = pass.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
. "$BIN/selftest-repo-fixture.sh"
st_need python3 git
st_real_tmux
TICK="$BIN/fleet-cleanup-idle.sh"
PY="$BIN/fleet-cleanup-idle.py"
LIB="$BIN/fleet-lib.sh"

st_sandbox "${TMPDIR:-/tmp}/reapquiet.XXXXXX" physical
MARK="reapquiet-$$"
bye() {
  local t
  for t in g o n p q; do "$REAL_TMUX" -S "$WORK/$t.s" kill-server 2>/dev/null; done
  pkill -f "snapshot-$MARK" 2>/dev/null
  rm -rf "$WORK"
}
trap bye EXIT
trap 'exit 130' INT TERM HUP
case "${SELFTEST_PART:-}" in 1/3) PARTS=1 ;; 2/3) PARTS=2 ;; 3/3) PARTS=3 ;; '') PARTS='1 2 3' ;; *) st_fail "SELFTEST_PART=${SELFTEST_PART}: want 1/3, 2/3 or 3/3" ;; esac
part() { case " $PARTS " in *" $1 "*) return 0 ;; esac; return 1; }
S="rq$$"
unset TMUX TMUX_PANE FLEET_SESSION CCQUOTA_FLEET FLEET_REAP_BULK FLEET_REAP_BULK_MAX_AGE FLEET_PARK_MEM_FREE FLEET_REAP_QUIET
export TMPDIR="$WORK" FLEET_SKIP_GLOBAL_CONF=1 HOME="$WORK/home"
export FLEET_ID_PUSH=0 FLEET_GATE_BG_CMD=false FLEET_TASK_CLOSED_CMD="$WORK/closed" GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_AUTHOR_DATE='2026-01-01T00:00:00Z' GIT_COMMITTER_DATE='2026-01-01T00:00:00Z'   # two fixtures, the same commits
export FLEET_CLAUDE_COMM="fakeclaude-$MARK"
mkdir -p "$WORK/home"
printf '#!/bin/sh\nexit 1\n' > "$WORK/closed"; chmod +x "$WORK/closed"     # every task record reads open
NOW=$(date +%s)
F=cccccccc-0000-4000-8000-00000000

# --- a measured command never runs unbounded -------------------------------------
# capped <secs> <procs> <stats|-> <cmd…>: <cmd> in a session of its own with a
# DEADLINE (the whole group is killed at <secs>, exit 124) and a process CAP (this
# login may hold at most <procs> more processes than it does now: a counter shim
# that ever called itself would stop there, not at the machine's limit). <stats>
# gets the TRUE number of processes created while it ran (pid delta between two
# forked no-ops; -1 when the pid counter wrapped).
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
# win <tag> <kind> <repo number>: one more window of <kind> → W (its id), FID
# The kinds that are NOT due (leg E's «quiet»): working · fresh · parked · keep ·
# issue · norepo · nrkeep · merged. Counting down: count. The rest are leg C's roads.
win() {
  local tag="$1" kind="$2" r="$3" d="$WORK/$1" mk cmd='sleep 3000' wt
  WN=$((WN + 1)); W="@$WN"; FID=$(printf '%s%04d' "$F" "$WN"); wt="$d/main$r-scratch-$WN"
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
    issue)   o @issue "$((1000 + WN))" @repo "acme/app$r" @worktree "$d/main$r-issue-$((1000 + WN))" @claude_state_ts "$((NOW - 600))" ;;
    norepo)  o @norepo 1 @park_wrap_ver 1 @reap_policy idle:2h @claude_state_ts "$((NOW - 60))" ;;
    nrkeep)  o @norepo 1 @reap_policy keep @claude_state_ts "$((NOW - 90000))" ;;
    merged)  repo; o @reap_policy merged @claude_state_ts "$((NOW - 90000))" ;;
    count)   o @norepo 1 @prompted 1 @reap_policy idle:2h @claude_state_ts "$((NOW - 600))" ;;
    # leg C only ---------------------------------------------------------------
    nrdue)   o @norepo 1 @prompted 1 @reap_policy idle:2h @claude_state_ts "$((NOW - 90000))" \
               @reap_key idle:norepo @reap_state_ts "$((NOW - 90000))" @reap_due "$((NOW - 30))" @reap_seen "$((NOW - 60))" ;;
    nrtest)  o @norepo 1 @test_identity 1 @reap_policy done:15m @claude_state_ts "$((NOW - 90000))" ;;
    nrempty) o @norepo 1 @prompt_track 1 @reap_policy done:15m @wrap_gone 1 @claude_state_ts "$((NOW - 90000))" ;;
    task)    repo; o @task T77 @task_flow 1 @reap_policy merged @claude_state_ts "$((NOW - 90000))" ;;
    over)    repo; o @reap_policy merged @claude_state_ts "$((NOW - 90000))" ;;      # its ID's result is final
    scratch) repo; o @claude_state_ts "$((NOW - 600))" ;;                            # the historic idle road
    oldiss)  o @issue "$((1000 + WN))" @repo "acme/app$r" @worktree "$d/main$r-issue-$((1000 + WN))" @claude_state_ts "$((NOW - 90000))" ;;
    error)   repo; o @reap_policy merged @claude_state exited @claude_state_ts "$((NOW - 90000))" \
                     @agent_status '{"state":"error","ts":1759000700}' ;;
    deadpark) repo; o @park_wrap_ver 1 @reap_policy idle:2h @claude_state_ts "$((NOW - 5000))" @parked "$((NOW - 4000))" \
                     @agent_status "{\"state\":\"done\",\"ts\":$((NOW - 3000))}" ;;
    probe)   repo; o @reap_origin probe @reap_policy done:1m @claude_state_ts "$((NOW - 90000))" ;;
    looping) repo; o @reap_policy done:15m @claude_state looping @claude_state_ts "$((NOW - 90000))" ;;
    agent)   cmd="exec bash $WORK/$FLEET_CLAUDE_COMM.sh"; o @norepo 1 @claude_state_ts "$((NOW - 600))" ;;
    job)     cmd="exec bash $WORK/$FLEET_CLAUDE_COMM.sh bg"; o @norepo 1 @claude_state_ts "$((NOW - 600))" ;;
    native)  o @norepo 1 @cc_agent codex @claude_state_ts "$((NOW - 600))" ;;
    plain)   o @norepo 1 @claude_state_ts "$((NOW - 600))" ;;
    *) st_fail "fixture: no kind $kind" ;;
  esac
  case "$kind" in over|scratch)   # a real linked checkout, a branch of its own
    ( cd "$d/main$r" && git worktree add -q -b "scratch-$WN" "$wt" && cd "$wt" && git commit -q --allow-empty -m work ) >/dev/null 2>&1 \
      || st_fail "fixture: worktree for $W" ;;
  esac
  "$REAL_TMUX" -S "$WORK/$tag.s" new-window -d -t "$S:" -n "$kind$WN" -c "$d" "$cmd" ';' ${mk[@]+"${mk[@]}"} display-message -p ok >/dev/null \
    || st_fail "fixture: window $W ($kind)"
}
# ledger <tag> <fid> [result state]: the ID's ledger here, opened (and with a result)
ledger() {
  FLEET_CONF_DIR="$WORK/$1/conf" python3 "$BIN/fleet_id.py" open "$2" --title "w" >/dev/null 2>&1 || st_fail "fixture: ledger $2"
  [ -z "${3:-}" ] || FLEET_CONF_DIR="$WORK/$1/conf" python3 "$BIN/fleet_id.py" result "$2" --state "$3" --summary over >/dev/null 2>&1 \
    || st_fail "fixture: result $2"
}
QUIET_KINDS='working fresh parked keep issue norepo nrkeep merged'
# quiet <tag> <n>: n more windows that are not due, of every quiet kind, on repos 1-3
quiet() {
  local tag="$1" n="$2" k i=0
  while [ "$i" -lt "$n" ]; do
    for k in $QUIET_KINDS; do
      [ "$i" -lt "$n" ] || break
      win "$tag" "$k" "$(( (i % 3) + 1 ))"; i=$((i + 1))
      [ "$k" != merged ] || ledger "$tag" "$FID"
    done
  done
}
norm() { sed -e "s|$WORK/$1|BOX|g" | LC_ALL=C sed -E -e 's/1[0-9]{9}/TS/g' -e 's/20[0-9]{2}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z/ISO/g'; }
# tick <tag> [env…] -- [args…] → $WORK/<tag>.out / .err, RC — under the cap
tick() {
  local tag="$1"; shift
  local envs=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ "$#" -eq 0 ] || shift
  capped 150 1500 "$WORK/$tag.pids" env ${envs[@]+"${envs[@]}"} FLEET_CONF_DIR="$WORK/$tag/conf" FLEET_PS_CACHE_DIR="$WORK/$tag/ps" \
    PATH="$WORK/$tag/bin:$PATH" bash "$TICK" "$S" "$@" > "$WORK/$tag.raw" 2> "$WORK/$tag.rawerr"; RC=$?
  norm "$tag" < "$WORK/$tag.raw" > "$WORK/$tag.out"; norm "$tag" < "$WORK/$tag.rawerr" > "$WORK/$tag.err"
}

if part 1; then
# --- A. what fleet_window_bg_busy reads ------------------------------------------------
body() {
  awk -v f="$1" '$0 ~ "^" f "\\(\\) \\{" { on = 1 } on { print } on && /^}/ { exit }' "$LIB" \
    | grep -v '^[[:space:]]*#'
}
reads() {
  body "$1" | grep -oE '#\{[@a-z_]+\}|index\([^,]+, "[^"]+"\)|FLEET_[A-Z_]+|_?fleet_[a-z_]+|[a-z_]+\.py' \
    | sed -E 's/index\([^,]+, //; s/\)$//' | LC_ALL=C sort -u | tr '\n' ' '
}
st_eq "A: fleet_window_bg_busy reads something bg_quiet() in fleet-cleanup-idle.py was not derived from — derive it again (its comment there), then update this pin" \
  '"/shell-snapshots/snapshot-" #{@cc_agent} #{@park_held} #{@park_start} #{@park_wake} #{@parked} FLEET_PS_TABLE _fleet_probe_blind _fleet_ps_probe _fleet_tmux fleet_agent_get fleet_agent_or_default fleet_current_session fleet_pane_claude_pid fleet_socket fleet_window_bg_busy fleet_worker_life.py ' \
  "$(reads fleet_window_bg_busy)"
st_eq "A: fleet_pane_claude_pid finds the agent under the pane pid (bg_quiet walks the pane's descendants)" \
  '#{pane_pid} fleet_pane_claude_pid fleet_pane_claude_pids ' "$(reads fleet_pane_claude_pid)"
body fleet_window_bg_busy | grep -qF "\$1 == p && index(\$0, \"/shell-snapshots/snapshot-\")" \
  || st_fail "A: the quick check is no longer «a marked shell whose PARENT is the agent's pid» — bg_quiet()'s proof no longer holds"
# the acknowledged-park reads (@parked · @park_held · @park_wake · @park_start) answer
# only the reap form for a native probe — busy() asks without <reap> and bg_quiet()
# never answers a native agent, so bg_quiet() needs nothing of them
body fleet_window_bg_busy | grep -qF 'if [ "$reap" = 1 ] && [ "$probe" = native ]; then' \
  && [ "$(body fleet_window_bg_busy | grep -c '@parked')" = 1 ] \
  && body fleet_window_bg_busy | grep -B1 '@parked' | grep -qF 'case "$(_fleet_tmux' \
  || st_fail "A: the acknowledged-park rule is no longer the reap form's for a native probe alone — bg_quiet() must be derived again"
grep -qF 'BG_MARK = "/shell-snapshots/snapshot-"' "$PY" || st_fail "A: bg_quiet() keys on another marker than fleet_window_bg_busy"
grep -qxF 'fleet_socket() { printf '\''%s'\'' "$1"; }' "$BIN/fleet-client-core.sh" \
  || st_fail "A: a fleet's socket label is no longer its session name — bg_quiet() asks the fleet's server by --socket-name"
st_ok "A: fleet_window_bg_busy reads what bg_quiet() was derived from"

# --- B. bg_quiet() against the function itself ------------------------------------------
cat > "$WORK/$FLEET_CLAUDE_COMM.sh" <<SH
#!/bin/bash
case "\${1:-}" in
  bg) sh -c ': /shell-snapshots/snapshot-$MARK; sleep 120; :' & ;;
esac
sleep 120 &
wait
SH
server g 1
win g plain 1; G_PLAIN=$W
win g agent 1; G_AGENT=$W
win g job 1;   G_JOB=$W
win g native 1; G_NATIVE=$W
for _ in $(seq 1 60); do
  [ "$(pgrep -f "snapshot-$MARK" | grep -c .)" -ge 1 ] && break
  sleep 0.1
done
[ "$(pgrep -f "snapshot-$MARK" | grep -c .)" -ge 1 ] || st_fail "B: fixture — the fake agent's Bash-tool shell never started"
B_OUT=$(FLEET_CONF_DIR="$WORK/g/conf" FLEET_PS_CACHE_DIR="$WORK/g/ps" PATH="$WORK/g/bin:$PATH" \
  capped 120 800 - python3 - "$PY" "$S" "$G_PLAIN" "$G_AGENT" "$G_JOB" "$G_NATIVE" <<'PYEOF'
import argparse, importlib.util, os, shutil, subprocess, sys
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(sys.argv[1]))
spec = importlib.util.spec_from_file_location("idle", sys.argv[1])
idle = importlib.util.module_from_spec(spec); spec.loader.exec_module(idle)
sess, plain, agent, job, native = sys.argv[2:7]
args = argparse.Namespace(session=sess, socket_name=sess, main="", repo="", base="", limit=4, park_only=False,
                          skip_park=False, skip_norepo=False, forge="none", window_repo=False, only="", grace=None,
                          plan_room=False, fold=False, dry_run=True)
def real(w):   # the call busy() makes, byte for byte
    out = subprocess.run(["bash", "-c", '. "$1/fleet-lib.sh"; if fleet_window_bg_busy "$2" "$3" 1; then echo bg; fi',
                          "idle-reap", str(idle.BIN), sess, w], capture_output=True, text=True, timeout=60).stdout.strip()
    return bool(out)
def cold():    # a process table read now, not one cached before the fixture's processes started
    shutil.rmtree(os.environ["FLEET_PS_CACHE_DIR"], ignore_errors=True)
bad = []
cold()
c = idle.Cleaner(args)
got = {w: c.bg_quiet(w) for w in (plain, agent, job, native)}
truth = {w: real(w) for w in (plain, agent, job)}
for w, q in got.items():
    if q and truth.get(w):
        bad.append("%s: bg_quiet says «no job», fleet_window_bg_busy says busy" % w)
print("quiet", *(int(got[w]) for w in (plain, agent, job, native)))
print("busy", *(int(truth[w]) for w in (plain, agent, job)))
# the whole of busy(): the same answer with the short cut and without
snap = {"@loop": "", "@handoff_manifest": ""}
for w in (plain, agent, job):
    fast = idle.Cleaner(args).busy(w, snap)
    os.environ["FLEET_REAP_QUIET"] = "0"
    slow = idle.Cleaner(args).busy(w, snap)
    del os.environ["FLEET_REAP_QUIET"]
    if fast != slow or fast != truth[w]:
        bad.append("%s: busy() %r with the short cut, %r without, the function %r" % (w, fast, slow, truth[w]))
# a first ask only; never inside tmux; never switched off; never on an unreadable table
c = idle.Cleaner(args)
print("again", int(c.bg_quiet(plain)), int(c.bg_quiet(plain)))
os.environ["TMUX"] = "/nowhere,1,0"
print("in-tmux", int(idle.Cleaner(args).bg_quiet(plain)))
del os.environ["TMUX"]
os.environ["FLEET_REAP_QUIET"] = "0"
print("off", int(idle.Cleaner(args).bg_quiet(plain)))
del os.environ["FLEET_REAP_QUIET"]
cold()
os.environ["FLEET_PS_COMMAND"] = "false"
print("no-table", int(idle.Cleaner(args).bg_quiet(plain)))
del os.environ["FLEET_PS_COMMAND"]
other = argparse.Namespace(**dict(vars(args), socket_name=sess + "-x"))
print("other-socket", int(idle.Cleaner(other).bg_quiet(plain)))
for b in bad[:8]:
    print("BAD " + b)
PYEOF
)
st_eq "B: bg_quiet() says «no job» only where fleet_window_bg_busy does — never for the job or the native agent, a first ask only, never in tmux / switched off / without a table" \
  "quiet 1 1 0 0 busy 0 0 1 again 1 0 in-tmux 0 off 0 no-table 0 other-socket 0" "$(printf '%s' "$B_OUT" | tr '\n' ' ' | sed 's/ $//')"
"$REAL_TMUX" -S "$WORK/g.s" kill-server 2>/dev/null; pkill -f "snapshot-$MARK" 2>/dev/null
st_ok "B: a window with no Bash-tool shell under its pane is answered in the pass; a job, a native agent and every doubt go to fleet_window_bg_busy"
fi

if part 2; then
# --- C. a whole tick: the same decisions, the same side effects ------------------------
# every road on both servers; repo 3 is hosted and has no window
roads() {   # <tag>
  local tag="$1" k
  server "$tag" 3
  quiet "$tag" 16
  for k in count nrdue nrtest nrempty; do win "$tag" "$k" 1; done; NR_FROM=$((WN - 3)); NR_TO=$WN
  win "$tag" task 1; ledger "$tag" "$FID"
  win "$tag" over 2; ledger "$tag" "$FID" succeeded
  win "$tag" over 1; ledger "$tag" "$FID" failed
  win "$tag" scratch 1; win "$tag" scratch 2
  win "$tag" oldiss 1; win "$tag" oldiss 2
  win "$tag" error 2; win "$tag" deadpark 1; win "$tag" probe 2; win "$tag" looping 1
  win "$tag" count 2; win "$tag" nrdue 2
}
dump() {   # <tag>: what is left of the windows, and everything a tick may write on one
  "$REAL_TMUX" -S "$WORK/$1.s" list-windows -t "$S" -F \
    '#{window_id} #{window_name} dead=#{pane_dead} st=#{@claude_state} needs=#{@claude_needs} pol=#{@reap_policy} why=#{@reap_why} skip=#{@reap_skip} key=#{@reap_key} due=#{@reap_due} seen=#{@reap_seen} sts=#{@reap_state_ts} hold=#{@reap_hold} parked=#{@parked} held=#{@park_held} since=#{@park_since} wake=#{@park_wake} waiting=#{@park_waiting} watched=#{@park_watched_at} refusal=#{@park_refusal} unrep=#{@reap_unreported} bgstale=#{@bg_stale} repo=#{@repo}' \
    | norm "$1"
}
files() {   # <tag>: every file under the fleet's conf dir and what it says — but the
  # tick's own hand-off file (reap-why.<fleet>: the one file the quiet tick adds,
  # held to «empty once the tick is over» in round())
  ( cd "$WORK/$1/conf" && find . -type f ! -name "reap-why.$S" | LC_ALL=C sort | while IFS= read -r f; do
      printf '== %s\n' "$f"; cat "$f"; printf '\n'
    done ) | norm "$1"
}
same() {   # <what> <old> <new>
  CHECKS=$((${CHECKS:-0} + 1))
  cmp -s "$2" "$3" || st_fail "$1 — FLEET_REAP_QUIET=0 (old, <) and the quiet tick (new, >) differ" "$(diff "$2" "$3" | head -14)"
}
# once <file> <from> <to>: a line kept the first time only when it is one every
# per-repo pass printed again, whatever its repo — the old tick ran a pass per
# hosted repo, the quiet one per repo with a window: a line naming a no-repo
# window (@<from>..@<to>), and an error stop's `skip:` line (said once for real —
# @reap_skip — but by every pass of a dry tick).
once() {
  awk -v a="$2" -v b="$3" '{
    nr = ($0 ~ /^skip:error-stop /)
    if (!nr && match($0, /@[0-9]+/)) { id = substr($0, RSTART + 1, RLENGTH - 1) + 0; nr = (id >= a && id <= b) }
    if (nr && seen[$0]++) next
    print }' "$1"
}
roads o; NO=$WN; O_NR="$NR_FROM $NR_TO"; O_NR2=$((WN - 1))
roads n
st_eq "C: both servers carry the same windows" "$NO" "$WN"
dump o > "$WORK/o.before"; dump n > "$WORK/n.before"
same "C: the two fixtures start alike" "$WORK/o.before" "$WORK/n.before"
pair() {   # [args…] → o.* with FLEET_REAP_QUIET=0, n.* the quiet tick — side by side, sharing nothing
  ( tick o FLEET_REAP_QUIET=0 -- "$@"; echo "$RC" > "$WORK/o.rc" ) &
  ( tick n -- "$@"; echo "$RC" > "$WORK/n.rc" ) &
  wait
}
# the old tick's lines with a no-repo window's repeats dropped
lines() {   # <tag> <out|err>
  # shellcheck disable=SC2086
  once "$WORK/$1.$2" $O_NR > "$WORK/$1.$2.a"; once "$WORK/$1.$2.a" "$O_NR2" "$NO" > "$WORK/$1.$2.once"
}
round() {   # <what> [args…]
  local what="$1"; shift
  pair "$@"
  st_eq "C: $what, the same exit" "$(cat "$WORK/o.rc")" "$(cat "$WORK/n.rc")"
  [ "$(cat "$WORK/n.rc")" != 124 ] || st_fail "C: $what — the tick ran into its deadline"
  lines o out; lines o err; lines n out; lines n err
  same "C: $what, the lines" "$WORK/o.out.once" "$WORK/n.out.once"
  same "C: $what, the stderr lines" "$WORK/o.err.once" "$WORK/n.err.once"
  grep -v '^skip:error-stop ' "$WORK/n.out" > "$WORK/n.out.b"; grep -v '^skip:error-stop ' "$WORK/n.out.once" > "$WORK/n.out.c"
  cmp -s "$WORK/n.out.b" "$WORK/n.out.c" || st_fail "C: $what — the quiet tick printed a no-repo session's line twice" "$(diff "$WORK/n.out.b" "$WORK/n.out.c" | head -6)"
  dump o > "$WORK/o.dump"; dump n > "$WORK/n.dump"
  same "C: $what, the windows left and every option on them" "$WORK/o.dump" "$WORK/n.dump"
  files o > "$WORK/o.files"; files n > "$WORK/n.files"
  same "C: $what, the files under the conf dir" "$WORK/o.files" "$WORK/n.files"
  [ ! -s "$WORK/n/conf/reap-why.$S" ] || st_fail "C: $what — the tick left notes in its hand-off file" "$(head -5 "$WORK/n/conf/reap-why.$S")"
  [ ! -e "$WORK/o/conf/reap-why.$S" ] || st_fail "C: $what — FLEET_REAP_QUIET=0 made the hand-off file"
}
files o > "$WORK/o.files0"
round dry --dry-run --limit 50
[ -s "$WORK/n.out" ] || st_fail "C: a dry tick over this fixture printed nothing — the fixture exercises no road"
DRY=$(grep -c . "$WORK/n.out")
same "C: a dry tick wrote nothing on a window" "$WORK/n.before" "$WORK/n.dump"
round 'for real' --limit 50
cmp -s "$WORK/n.before" "$WORK/n.dump" && st_fail "C: the real tick changed nothing — the fixture exercises no road"
grep -q '^reaped-' "$WORK/n.out" || st_fail "C: the real tick closed no window — the close road is not exercised" "$(head -8 "$WORK/n.out")"
REAL=$(grep -c . "$WORK/n.out"); LEFT=$(grep -c . "$WORK/n.dump")
grep -q 'key=idle:norepo' "$WORK/n.dump" || st_fail "C: no countdown was started — the countdown's batched confirmation is not exercised"
cmp -s "$WORK/o.files0" "$WORK/n.files" && st_fail "C: the real tick wrote no file — the file comparison proves nothing"
# …and the next tick CONFIRMS each countdown (its @reap_seen moves) without
# starting it again (its @reap_due stays) — the confirmation is the batched one now
seen() { "$REAL_TMUX" -S "$WORK/$1.s" list-windows -t "$S" -F '#{@reap_key} #{@reap_seen}' | grep -c "^idle:norepo $2\$"; }
dues() { "$REAL_TMUX" -S "$WORK/$1.s" list-windows -t "$S" -F '#{window_id} #{@reap_key} #{@reap_due}' | grep ' [a-z-]*:' | LC_ALL=C sort; }
N_SEEN=$("$REAL_TMUX" -S "$WORK/n.s" list-windows -t "$S" -F '#{@reap_key} #{@reap_seen}' | sed -n 's/^idle:norepo //p' | head -n 1)
[ -n "$N_SEEN" ] || st_fail "C: no countdown carries @reap_seen after the real tick"
dues n > "$WORK/n.dues1"; dues o > "$WORK/o.dues1"
sleep 1
round 'for real, the next tick' --limit 50
st_eq "C: the next tick confirmed the countdowns (no @reap_seen left at the first tick's second)" 0 "$(seen n "$N_SEEN")"
dues n > "$WORK/n.dues2"; dues o > "$WORK/o.dues2"
cmp -s "$WORK/n.dues1" "$WORK/n.dues2" || st_fail "C: the next tick restarted a countdown" "$(diff "$WORK/n.dues1" "$WORK/n.dues2" | head -6)"
cmp -s "$WORK/o.dues1" "$WORK/o.dues2" || st_fail "C: fixture — the old tick restarted a countdown" "$(diff "$WORK/o.dues1" "$WORK/o.dues2" | head -6)"
[ "$(grep -c . "$WORK/n.dues2")" -ge 5 ] || st_fail "C: fewer than five countdowns are running — the confirmation is barely exercised" "$(cat "$WORK/n.dues2")"
st_ok "C: FLEET_REAP_QUIET=0 and the quiet tick — the same $DRY dry lines, the same $REAL lines for real, the same $LEFT windows left of $((NO + 1)) with the same options, the same files, and again on the next tick"
fi

if part 1; then
# --- D. which passes a tick starts ----------------------------------------------------
server p 4
win p nrempty 1; win p working 1; win p fresh 3; win p norepo 1; win p nrkeep 1
P_ODD=$W
REALPY=$(command -v python3)
mkdir -p "$WORK/pylog"
{ printf '#!/bin/sh\n'
  printf 'case " $* " in *fleet-cleanup-idle.py*) printf '\''%%s\\n'\'' "$*" >> "$PYLOG" ;; esac\n'
  printf 'exec '; printf "'%s'" "$REALPY"; printf ' "$@"\n'
} > "$WORK/pylog/python3"
chmod +x "$WORK/pylog/python3"
PLAN_ARGS=--dry-run
plan() {   # [env…] → the passes one tick ($PLAN_ARGS) started: `park` or `<repo>[+skip-norepo]`, in order
  : > "$WORK/py.log"
  # shellcheck disable=SC2086  # the tick's arguments split on purpose
  capped 120 1500 - env "$@" PYLOG="$WORK/py.log" FLEET_CONF_DIR="$WORK/p/conf" FLEET_PS_CACHE_DIR="$WORK/p/ps" \
    PATH="$WORK/pylog:$WORK/p/bin:$PATH" bash "$TICK" "$S" $PLAN_ARGS >/dev/null 2>&1
  awk '{ r = "park"; skip = ""
         for (i = 1; i <= NF; i++) { if ($i == "--repo") r = $(i + 1); if ($i == "--skip-norepo") skip = "+skip-norepo" }
         printf "%s%s ", r, skip }' "$WORK/py.log" | sed 's/ $//'
}
st_eq "D: the parking pass, the first repo, then only a repo some window carries — told to leave the no-repo sessions" \
  "park acme/app1 acme/app3+skip-norepo" "$(plan X=1)"
st_eq "D: FLEET_REAP_QUIET=0 — a pass for every hosted repo, as before" \
  "park acme/app1 acme/app2 acme/app3 acme/app4" "$(plan FLEET_REAP_QUIET=0)"
# for real, one close allowed: the first repo pass closes the never-typed-into
# session (a close the tick's own count does not see) and stops there, windows
# still to look at — so it is not «a pass that ran»: the next repo's pass is
# started although no window carries it, and judges the no-repo sessions
PLAN_ARGS='--limit 1'
st_eq "D: a pass that stopped at its --limit is not «the first pass that ran» — the next one runs, window or not, and is not told to skip" \
  "park acme/app1 acme/app2 acme/app3+skip-norepo" "$(plan X=1)"
st_eq "D: …and that tick did close the session its first pass reached" 5 "$("$REAL_TMUX" -S "$WORK/p.s" list-windows -t "$S" -F x | grep -c x)"
PLAN_ARGS=--dry-run
# the first repo's main checkout is not a git directory: its pass only parks, so it
# judged no no-repo session — the next pass is started the way it always was
mv "$WORK/p/main1/.git" "$WORK/p/main1/.git-away"
st_eq "D: a pass cut down to parking only is not «the first pass that ran» — the next one runs, window or not, and judges the no-repo sessions" \
  "park acme/app1 acme/app2 acme/app3+skip-norepo" "$(plan X=1)"
mv "$WORK/p/main1/.git-away" "$WORK/p/main1/.git"
printf 'FLEET_CLEANUP="0"\n' >> "$WORK/p/conf/fleets/$S/repos/acme-app1.conf"
st_eq "D: a repo with its cleanup off is not «the first pass that ran» — the next one is, window or not, and judges the no-repo sessions" \
  "park acme/app2 acme/app3+skip-norepo" "$(plan X=1)"
"$REAL_TMUX" -S "$WORK/p.s" set-option -w -t "$P_ODD" @repo 'acme/app 9'
st_eq "D: an @repo the tick cannot compare byte for byte — every pass, none told to skip" \
  "park acme/app2 acme/app3 acme/app4" "$(plan X=1)"
"$REAL_TMUX" -S "$WORK/p.s" kill-server 2>/dev/null
# fleet_repos reads a conf .order named once (it used to read it again off the glob):
# the order and the answer are what they were
printf 'acme-app3\nacme-app1\nacme-app3\nno-such\n' > "$WORK/p/conf/fleets/$S/repos/.order"
st_eq "D: fleet_repos — .order first, then the other confs, each repo once" "acme/app3 acme/app1 acme/app2 acme/app4" \
  "$(FLEET_CONF_DIR="$WORK/p/conf" bash -c '. "$1/fleet-lib.sh"; fleet_repos "$2"' _ "$BIN" "$S" | tr '\n' ' ' | sed 's/ $//')"
st_ok "D: a hosted repo no window carries starts no pass; the first pass that ran judges the no-repo sessions, once a tick"
fi

if part 3; then
# --- E. the fork budget ----------------------------------------------------------------
server q 9
CNT="$WORK/cnt"; st_exec_counter "$CNT"
execs() {   # [env…] → the commands one whole tick on server q ran (PATH execs); TRUE = its pid delta
  : > "$WORK/cnt.log"
  capped 150 1500 "$WORK/q.pids" env "$@" CNT_LOG="$WORK/cnt.log" CNT_DIR="$CNT" FLEET_CONF_DIR="$WORK/q/conf" \
    FLEET_PS_CACHE_DIR="$WORK/q/ps" PATH="$CNT:$WORK/q/bin:$PATH" bash "$TICK" "$S" > /dev/null 2>&1
  [ "$?" != 124 ] || st_fail "E: a counted tick ran into its deadline"
  TRUE=$(cat "$WORK/q.pids" 2>/dev/null)
  grep -c . "$WORK/cnt.log"
}
quiet q 19                                     # 20 windows with home
execs X=1 >/dev/null                           # the first tick says each window's `skip:` line; the next is the quiet one
small=$(execs X=1); small_old=$(execs FLEET_REAP_QUIET=0)
quiet q 40                                     # 60 windows
execs X=1 >/dev/null
big=$(execs X=1); cp "$WORK/cnt.log" "$WORK/cnt.big"; big_old=$(execs FLEET_REAP_QUIET=0)
st_eq "E: the big tick looked at 60 windows" 60 "$("$REAL_TMUX" -S "$WORK/q.s" list-windows -t "$S" -F x | grep -c x)"
[ "$((big - small))" -le 2 ] || st_fail "E: fork budget — 40 more windows that are not due cost a tick $((big - small)) more commands ($small → $big), want ≤ 2: a process per window is back" \
  "$(sort "$WORK/cnt.big" | uniq -c | sort -rn | head -8)"
[ "$big" -le 60 ] || st_fail "E: fork budget — a quiet tick at 60 windows and 9 hosted repos (3 with a window) ran $big commands, want ≤ 60" \
  "$(sort "$WORK/cnt.big" | uniq -c | sort -rn | head -8)"
[ "$((big_old - small_old))" -ge 20 ] || st_fail "E: the old tick was expected to cost processes a window ($small_old → $big_old for 40 windows) — the budget above proves nothing"
if :; then
  least() {   # [env…] → the least pid delta of three quiet ticks
    local i=0 m=''
    while [ "$i" -lt 3 ]; do
      execs "$@" >/dev/null
      case "$TRUE" in ''|-1) ;; *) { [ -z "$m" ] || [ "$TRUE" -lt "$m" ]; } && m=$TRUE ;; esac
      i=$((i + 1))
    done
    printf '%s' "${m:-?}"
  }
  printf 'info E: TRUE processes of a quiet tick at 60 windows (pid delta, least of 3, the counter shims included): %s the quiet tick · %s with FLEET_REAP_QUIET=0\n' \
    "$(least X=1)" "$(least FLEET_REAP_QUIET=0)"
fi
# …and a window counting down: its confirmation is two tmux, its job question none
i=0; while [ "$i" -lt 10 ]; do win q count 1; i=$((i + 1)); done
execs X=1 >/dev/null
cnt=$(execs X=1); cnt_old=$(execs FLEET_REAP_QUIET=0)
[ "$((cnt - big))" -le 30 ] || st_fail "E: fork budget — 10 windows counting down cost a tick $((cnt - big)) more commands ($big → $cnt), want ≤ 30 (3 a window)" \
  "$(sort "$WORK/cnt.log" | uniq -c | sort -rn | head -8)"
[ "$((cnt_old - big_old))" -ge 200 ] || st_fail "E: the old tick was expected to cost a counting window a library shell and twelve tmux a pass ($big_old → $cnt_old for 10)"
st_ok "E: fork budget — 40 more windows that are not due: +$((big - small)) commands a tick ($small → $big at 60 windows, 9 hosted repos); the old tick: +$((big_old - small_old)) ($small_old → $big_old). 10 counting down: +$((cnt - big)); the old tick: +$((cnt_old - big_old))"
fi

printf 'fleet-cleanup-idle-quiet-selftest: all green\n'
