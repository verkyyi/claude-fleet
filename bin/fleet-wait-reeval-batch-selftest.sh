#!/bin/bash
# selftest-parts: 5
# fleet-wait-reeval-batch-selftest.sh — one process answers the re-ask tick's probes
# for every asked window, and nothing the tick DOES changes.
#
# bin/fleet-wait-reeval.sh hands every idle window its pre-filter cannot prove
# quiet to fleet_window_reeval (bin/fleet-lib.sh): four probes, 45–55 processes a
# window. FLEET_WAIT_REEVAL_BATCH=1 asks bin/fleet-wait-reeval-batch.py instead —
# one tmux read and one process table for the whole fleet, the probes' own
# functions — and keeps fleet_window_reeval for every write; `report` runs both and
# records where they differ; 0 (the default) is the tick as it was. A window the
# batch answers wrongly stays `done` while it waits, or waits for nothing — so
# this holds the batch to the probes and the whole tick to the old one:
#
#   A. lint    — what the batch's answers were derived from is pinned: the five
#                probes and fleet_window_reeval, fleet_pane_claude_pid(s),
#                fleet_worker_life.py's Worker and busy, fleet_loop_mark.py's
#                window(), fleet_pending_tool.py --pids, and the four functions the
#                parked-native proof reads. A change reds this leg until the answer
#                is derived again.
#   B. walks   — the two programs ported here (fleet_window_human's awk, the quick
#                check's) against the functions' own awk on made-up tables, and the
#                stamp arithmetic bash would do.
#   C. answers — a fleet with every window class in every condition (below): the
#                batch's answer for each window against the REAL fleet_window_wait
#                and a dry fleet_window_reeval.
#   D. ticks   — two servers built alike: a whole tick with the setting at 0 and at
#                1 — dry, for real, and again — leaves the same exit status, output,
#                log, every option of every window, every file under the conf dir,
#                the same tmux writes in the same order and the same notifier
#                started; with the pre-filter off too; with a window closed
#                mid-tick; and when the batch cannot start, dies or answers junk.
#                `report` decides as 0 does and counts; unset / 0 starts no batch
#                and writes no counter.
#   E. honest  — a batch that mis-answers ONE probe (a copy with the tool walk
#                turned off): `report` logs the window, by id and names only, and
#                still leaves what the old path leaves; at 1 the same copy fails D's
#                comparison. The counters add up across ticks and a release change.
#   F. budget  — the true process count (st_proc_budget) of a tick over 0, 10 and
#                30 asked windows among 60: a small constant at 1, where 0 pays per
#                window; and the wall time of both.
#
# The fixture's windows (issue workers on an isolated socket, real child processes):
# quiet · idle agent · a Bash-tool job running / ended / never there · a tool call
# in flight · an idle tool server · a server probing · a browser (held, switched
# off, lapsed) · a Loop pending / lapsed / appeared / beside a job · a person's
# report live / lapsed (under `looping` and under `done`) · a native agent idle /
# busy / with no launcher / with a dead launcher / never bound · a pane whose
# process is gone · a stale reason · working · needs · reasonless looping · no agent.
#
# Five parts (SELFTEST_PART=k/5; none = all): 1 = A, B, C · 2 = D's ticks · 3 = D's
# broken batches · 4 = report and E · 5 = F.
# Real tmux on isolated sockets (the -S shim), a sandbox HOME and conf dir; every
# measured tick runs under a deadline and a process cap. Exit 0 = pass.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
TICK="$BIN/fleet-wait-reeval.sh"
LIB="$BIN/fleet-lib.sh"
BATCH="$BIN/fleet-wait-reeval-batch.py"
case "${SELFTEST_PART:-}" in 1/5) PARTS=1 ;; 2/5) PARTS=2 ;; 3/5) PARTS=3 ;; 4/5) PARTS=4 ;; 5/5) PARTS=5 ;; '') PARTS='1 2 3 4 5' ;; *) st_fail "SELFTEST_PART=${SELFTEST_PART}: want 1/5 … 5/5" ;; esac
part() { case " $PARTS " in *" $1 "*) return 0 ;; esac; return 1; }
st_need python3

# --- A. lint ------------------------------------------------------------------------
if part 1; then
body() {   # <shell function> [file] — its text, comment lines dropped
  awk -v f="$1" '$0 ~ "^" f "\\(\\) \\{" { on = 1 } on { print } on && /^}/ { exit }' "${2:-$LIB}" \
    | grep -v '^[[:space:]]*#'
}
pydef() {  # <file> <first line (regex)> <line that ends it (regex)>
  awk -v a="$2" -v b="$3" '$0 ~ a { on = 1 } on && $0 ~ b && !($0 ~ a) { exit } on { print }' "$1"
}
sum() { LC_ALL=C cksum | cut -d' ' -f1,2 | tr ' ' ':'; }
pin() {    # <what> <pinned> <now>
  st_eq "A: $1 changed — the batch in fleet-wait-reeval-batch.py answers by it: derive its answer again (the script's header), run this test's C and D, then update this pin" "$2" "$3"
}
pin "fleet_window_wait" 412420548:916 "$(body fleet_window_wait | sum)"
pin "fleet_window_loop" 4050381727:513 "$(body fleet_window_loop | sum)"
pin "fleet_window_bg_busy" 3658554955:1891 "$(body fleet_window_bg_busy | sum)"
pin "fleet_window_tool_busy" 2789776465:1833 "$(body fleet_window_tool_busy | sum)"
pin "fleet_window_human" 1959305708:1466 "$(body fleet_window_human | sum)"
pin "fleet_window_reeval" 3165404850:1863 "$(body fleet_window_reeval | sum)"
pin "fleet_pane_claude_pid" 2415653418:406 "$(body fleet_pane_claude_pid | sum)"
pin "fleet_pane_claude_pids" 3528815565:137 "$(body fleet_pane_claude_pids | sum)"
pin "fleet_pending_tool.py --pids" 839889:390 \
  "$(awk "/args\[:1\] == \['--pids'\]/ { on = 1 } on && /socket = ''/ { exit } on { print }" "$BIN/fleet_pending_tool.py" | sum)"
pin "fleet_loop_mark.py window()" 343442043:393 "$(pydef "$BIN/fleet_loop_mark.py" '^def window[(]' '^def ' | sum)"
pin "fleet_worker_life.py Worker (the reads the batch serves)" 3797677971:2224 \
  "$(pydef "$BIN/fleet_worker_life.py" '^class Worker:' '^    def inspect' | sum)"
pin "fleet_worker_life.py Worker.inspect (the parked-native proof)" 92300398:1356 \
  "$(pydef "$BIN/fleet_worker_life.py" '^    def inspect' '^    def deliver' | sum)"
pin "fleet_worker_life.py child_busy" 3528597740:3007 \
  "$(pydef "$BIN/fleet_worker_life.py" '^def child_busy' '^ACTIONS=' | sum)"
pin "fleet_worker_life.py busy" 3360746858:456 \
  "$(awk "/if a.action=='busy':/ { on = 1 } on && /compat-1v/ { exit } on { print }" "$BIN/fleet_worker_life.py" | sum)"
pin ".fleet-transfer.py thread_source (the parked-native proof)" 2163933857:1442 \
  "$(pydef "$BIN/.fleet-transfer.py" '^def thread_source' '^SOURCES = ' | sum)"
pin "fleet-codex-session.py saved_identity / identity (the parked-native proof)" 4175492826:736 \
  "$(pydef "$BIN/fleet-codex-session.py" '^def saved_identity' '^def meta' | sum)"
# the tick still hands every write to the function, and the batch writes nothing
st_has "A: a changed window is written by fleet_window_reeval itself" "$(grep -c 'fleet_window_reeval "$1" "$2" "$DRY"' "$TICK")" 3
grep -nE 'set-option|if-shell|send-keys|kill-|respawn|run-shell|\.dirty|hub-nudge' "$BATCH" \
  && st_fail "A: fleet-wait-reeval-batch.py names a tmux write or a marker: it only asks"
st_has "A: the tool walk is the reaper's, imported" "$(cat "$BATCH")" "reaper().Cleaner.tool_walk("
grep -q 'def tool_walk' "$BATCH" && st_fail "A: fleet-wait-reeval-batch.py carries its own copy of tool_walk"
st_ok "A: the probes, the job walk and the native source are the ones the batch was derived from"
fi

# --- the sandbox --------------------------------------------------------------------
st_real_tmux
WORK="$(mktemp -d "${TMPDIR:-/tmp}/fleetwb.XXXXXX")" || exit 2
WORK="$(cd "$WORK" && pwd -P)"
MARK="fleetwb-$$"
SESS="wb$$"
SERVERS=''
# down <tag>…: a server and every process tree under ITS panes — nothing else
down() {
  local t pids
  for t in "$@"; do
    pids=$("$REAL_TMUX" -S "$WORK/$t.s" list-panes -a -F '#{pane_pid}' 2>/dev/null | tr '\n' ' ')
    "$REAL_TMUX" -S "$WORK/$t.s" kill-server 2>/dev/null
    # shellcheck disable=SC2086
    [ -z "$pids" ] || python3 - $pids <<'PYEOF' 2>/dev/null
import os, signal, subprocess, sys
kids = {}
for line in subprocess.run(["ps", "-axo", "pid=,ppid="], capture_output=True, text=True).stdout.splitlines():
    f = line.split()
    if len(f) == 2: kids.setdefault(f[1], []).append(f[0])
todo, seen = list(sys.argv[1:]), set()
while todo:
    p = todo.pop()
    if p in seen: continue
    seen.add(p); todo.extend(kids.get(p, ()))
for p in seen:
    try: os.kill(int(p), signal.SIGKILL)
    except OSError: pass
PYEOF
    rm -rf "${WORK:?}/$t" "$WORK/$t.s" "$WORK/$t.s.dirty"
  done
}
cleanup() {
  local t
  # shellcheck disable=SC2086
  down $SERVERS
  pkill -f "snapshot-$MARK" 2>/dev/null; pkill -f "$MARK/ms-playwright" 2>/dev/null; pkill -f "native-$MARK" 2>/dev/null
  for t in $(pgrep -f "$WORK/fbin/fleet-mcp.py" 2>/dev/null); do kill "$t" 2>/dev/null; done
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
mkdir -p "$WORK/fbin" "$WORK/home" "$WORK/proj" "$WORK/sessions"
REAL_PY=$(command -v python3)
unset TMUX TMUX_PANE FLEET_MOD FLEET_SESSION CCQUOTA_FLEET FLEET_WAIT_REEVAL FLEET_WAIT_REEVAL_PREFILTER \
  FLEET_WAIT_REEVAL_BATCH FLEET_TOOL_WAIT FLEET_HUMAN_WAIT FLEET_HUMAN_WAIT_SECS FLEET_BG_STALE_SECS FLEET_TASK_NOTIFY
export HOME="$WORK/home" FLEET_SKIP_GLOBAL_CONF=1
export FLEET_PS_CACHE_DIR="$WORK/ps-cache"
export CLAUDE_PROJECTS_DIR="$WORK/proj" FLEET_CC_SESSIONS_DIR="$WORK/sessions"
export FLEET_CLAUDE_COMM="fakeclaude-$MARK"
NOW=$(date +%s)

# capped <secs> <procs> <cmd…>: <cmd> in a session of its own with a DEADLINE (the
# whole group is killed at <secs>, exit 124) and a process CAP (this login may hold
# at most <procs> more processes than it does now).
cat > "$WORK/capped.py" <<'PYEOF'
import os, resource, signal, subprocess, sys
secs, extra, cmd = float(sys.argv[1]), int(sys.argv[2]), sys.argv[3:]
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
sys.exit(rc)
PYEOF
capped() { "$REAL_PY" "$WORK/capped.py" "$@"; }
# The cap counts every process of this login, a neighbour's too: on a runner that
# hosts several jobs under one account a tight one starves the tick of forks (a
# shared CI node did exactly that at 600). 3000 still stops a runaway.
CAP=3000

# A fleet MCP server as fleet_window_tool_busy finds it (python + …/fleet-mcp.py):
# `call` runs one call as its child, `idle` has none, `probe`'s child is --probe.
cat > "$WORK/fbin/fleet-mcp.py" <<'PY'
import signal, subprocess, sys, time
mode = sys.argv[1] if len(sys.argv) > 1 else 'idle'
child = None
def bye(*_):
    if child is not None and child.poll() is None: child.kill()
    sys.exit(0)
signal.signal(signal.SIGTERM, bye); signal.signal(signal.SIGHUP, bye)
if mode == '--probe': time.sleep(600); sys.exit(0)
if mode == 'call': child = subprocess.Popen(['sleep', '600'])
elif mode == 'probe': child = subprocess.Popen([sys.executable, __file__, '--probe'])
time.sleep(600)
bye()
PY
# The fake agent: bg = a Bash-tool shell as its child; tool <mode> = an MCP server;
# browser = the Chrome a Playwright MCP server opened.
FAKE="$WORK/$FLEET_CLAUDE_COMM.sh"
cat > "$FAKE" <<SH
#!/bin/bash
case "\${1:-}" in
  bg)      sh -c ': /shell-snapshots/snapshot-$MARK; sleep 600; :' & ;;
  tool)    "$REAL_PY" "$WORK/fbin/fleet-mcp.py" "\${2:-idle}" & ;;
  browser) "$REAL_PY" -c 'import time; time.sleep(600)' --remote-debugging-pipe --user-data-dir=/tmp/$MARK/ms-playwright-mcp/mcp-chrome & ;;
esac
sleep 600 &
wait
SH
chmod +x "$FAKE"

# server <tag>: an isolated tmux server, a conf dir, and two logging shims in front
# of its PATH — tmux (every command that is not a read, in order; WB_KILL=<window>
# closes that window right after the tick's scan) and python3 (which script, which verb).
server() {
  local t="$1" d="$WORK/$1"
  SERVERS="$SERVERS $t"
  mkdir -p "$d/path" "$d/log" "$d/conf" "$d/wt"
  st_tmux_socket "$d/path" "$WORK/$t.s" strip
  cat > "$d/log/tmux" <<SH
#!/bin/sh
v=''; skip=''
for a in "\$@"; do
  if [ -n "\$skip" ]; then skip=''; continue; fi
  case "\$a" in -L|-S|-f) skip=1 ;; -*) ;; *) v=\$a; break ;; esac
done
case "\$v" in
  display-message|list-windows|list-panes|show-options|list-clients|has-session|list-sessions) ;;
  *) printf '%s\n' "\$*" | sed 's/^-L [^ ]* //' >> "$d/tmux.log" ;;
esac
"$d/path/tmux" "\$@"; rc=\$?
if [ "\$v" = list-windows ] && [ -n "\${WB_KILL:-}" ] && [ ! -e "$d/killed" ]; then
  : > "$d/killed"; "$REAL_TMUX" -S "$WORK/$t.s" kill-window -t "\$WB_KILL" 2>/dev/null
fi
exit \$rc
SH
  cat > "$d/log/python3" <<SH
#!/bin/sh
case "\${1:-}" in */*.py) printf '%s %s\n' "\${1##*/}" "\${2:-}" >> "$d/py.log" ;; esac
exec "$REAL_PY" "\$@"
SH
  chmod +x "$d/log/tmux" "$d/log/python3"
  "$REAL_TMUX" -S "$WORK/$t.s" -f /dev/null new-session -d -s "$SESS" -n home -x 120 -y 30 "exec sleep 900" || st_fail "fixture: cannot start isolated tmux"
  "$REAL_TMUX" -S "$WORK/$t.s" set-option -g remain-on-exit on
}
tf() { local t="$1"; shift; "$REAL_TMUX" -S "$WORK/$t.s" "$@"; }
census() { "$REAL_PY" "$BIN/fleet_ps.py" --publish >/dev/null || st_fail "fixture census unavailable"; }

# The windows: <name>:<what runs in the pane>. Window ids are @1, @2, … in this order
# on every server (@0 is home).
KINDS='quiet:sleep agent:fake job:fake_bg jobkept:fake_bg jobended:fake jobnever:sleep
tool:fake_tool_call toolidle:fake_tool_idle toolprobe:fake_tool_probe
browser:fake_browser browseroff:fake_browser browserlapsed:fake_browser
looplive:sleep looplapsed:sleep loopnew:sleep loopjob:fake_bg
reportlive:sleep reportlapsed:sleep reportold:sleep
natidle:native_idle natbusy:native_busy natgone:sleep natdead:sleep natunbound:sleep natneeds:sleep
gone:true stale:sleep working:fake_bg needs:sleep bare:sleep noagent:sleep parked:sleep task:sleep'
wid() {   # <name> → its window id
  local k i=0
  for k in $KINDS; do i=$((i + 1)); [ "${k%%:*}" = "$1" ] && { printf '@%s' "$i"; return 0; }; done
  st_fail "fixture: no window $1"
}
NWIN=0; for _k in $KINDS; do NWIN=$((NWIN + 1)); done
SID=aaaaaaaa-0000-4000-8000-000000000001
# build <tag>: every window of KINDS, then its stamps
build() {
  local t="$1" d="$WORK/$1" k name what cmd i=0 mk=()
  for k in $KINDS; do
    name=${k%%:*}; what=${k#*:}; i=$((i + 1))
    case "$what" in
      sleep)        cmd='exec sleep 900' ;;
      true)         cmd='true' ;;
      fake)         cmd="exec bash $FAKE idle" ;;
      fake_bg)      cmd="exec bash $FAKE bg" ;;
      fake_browser) cmd="exec bash $FAKE browser" ;;
      fake_tool_*)  cmd="exec bash $FAKE tool ${what#fake_tool_}" ;;
      native_idle)  cmd="exec $REAL_PY -c 'import time; time.sleep(900)' native-$MARK" ;;
      native_busy)  cmd="sleep 900 & wait; : native-$MARK" ;;
      *) st_fail "fixture: no pane kind $what" ;;
    esac
    mk+=(new-window -d -t "$SESS:" -n "$name" -c "$d/wt" "$cmd" ';')
    if [ $((i % 8)) = 0 ]; then tf "$t" ${mk[@]+"${mk[@]}"} display-message -p ok >/dev/null || st_fail "fixture: windows"; mk=(); fi
  done
  [ "${#mk[@]}" = 0 ] || tf "$t" ${mk[@]+"${mk[@]}"} display-message -p ok >/dev/null || st_fail "fixture: windows"
  st_eq "fixture $t: the windows are @1..@$NWIN in order" "$(wid task) task" \
    "$(tf "$t" list-windows -t "$SESS" -F '#{window_id} #{window_name}' | tail -1)"
  printf '{"type":"session_meta","payload":{"id":"%s"}}\n' "$SID" > "$d/rollout.jsonl"
  mkdir -p "$d/codex-home"
  stamp "$t"
}
# stamp <tag>: the options as a Stop left them — every tick starts from here
stamp() {
  local t="$1" d="$WORK/$1" k name w i=0 mk=() pp
  o() { local x="$1"; shift; while [ "$#" -gt 1 ]; do mk+=(set-option -w -t "$x" "$1" "$2" ';'); shift 2; done; }
  for k in $KINDS; do
    name=${k%%:*}; i=$((i + 1)); w="@$i"
    mk+=(set-option -wu -t "$w" @claude_wait ';' set-option -wu -t "$w" @bg_stale ';' set-option -wu -t "$w" @human_wait ';' set-option -wu -t "$w" @loop ';')
    o "$w" @issue "$((100 + i))" @claude_state 'done' @claude_state_ts "$NOW" @worktree "$d/wt"
    case "$name" in
      jobkept)       o "$w" @claude_state looping @claude_wait bg ;;
      jobended|jobnever|gone) o "$w" @claude_state looping @claude_wait bg ;;
      browseroff)    o "$w" @human_wait off ;;
      browserlapsed) o "$w" @claude_state_ts "$((NOW - 4000))" ;;
      looplive)      o "$w" @claude_state looping @claude_wait loop @loop "kind=wakeup next=$((NOW + 900)) ttl=900" ;;
      looplapsed)    o "$w" @claude_state looping @claude_wait loop @loop 'kind=wakeup next=1 ttl=0' ;;
      loopnew)       o "$w" @loop "kind=wakeup next=$((NOW + 900)) ttl=900" ;;
      loopjob)       o "$w" @claude_state looping @claude_wait loop @loop "kind=wakeup next=$((NOW + 900)) ttl=900" ;;
      reportlive)    o "$w" @human_wait "$NOW" ;;
      reportlapsed)  o "$w" @claude_state looping @claude_wait human @human_wait "$((NOW - 4000))" ;;
      reportold)     o "$w" @human_wait "$((NOW - 90000))" ;;
      natidle|natbusy)
        pp=$(tf "$t" display-message -p -t "$w" '#{pane_pid}')
        o "$w" @cc_agent codex @cc_launcher_pid "$pp" \
          @codex_identity "{\"owner\":\"$pp\",\"session_id\":\"$SID\",\"home\":\"$d/codex-home\",\"cwd\":\"$d/wt\",\"transcript\":\"$d/rollout.jsonl\",\"remote\":\"\"}" ;;
      natgone)       o "$w" @cc_agent codex @parked "$NOW" ;;                       # parked: no launcher stamp left
      natdead)       o "$w" @cc_agent codex @parked "$NOW" @cc_launcher_pid 999999 \
                       @codex_identity "{\"owner\":\"999999\",\"session_id\":\"$SID\",\"home\":\"$d/codex-home\",\"cwd\":\"$d/wt\"}" ;;
      natunbound)    pp=$(tf "$t" display-message -p -t "$w" '#{pane_pid}')        # a live process, no identity record
                     o "$w" @cc_agent codex @cc_launcher_pid "$pp" ;;
      natneeds)      o "$w" @cc_agent codex @claude_state needs @parked "$NOW" ;;
      stale)         o "$w" @claude_state looping @claude_wait children ;;
      working)       o "$w" @claude_state working @claude_wait bg,human ;;
      needs)         o "$w" @claude_state needs ;;
      bare)          o "$w" @claude_state looping ;;
      noagent)       mk+=(set-option -wu -t "$w" @claude_state ';') ;;
      parked)        o "$w" @parked "$NOW" @park_held "$NOW" ;;
      task)          o "$w" @claude_state looping @claude_wait bg @task T77 @fleet_id 11111111-2222-4333-8444-555555555555 ;;
    esac
    if [ $((i % 4)) = 0 ]; then tf "$t" ${mk[@]+"${mk[@]}"} display-message -p ok >/dev/null || st_fail "fixture: stamps"; mk=(); fi
  done
  mk+=(set-option -wu -t @0 @claude_wait ';')
  tf "$t" ${mk[@]+"${mk[@]}"} display-message -p ok >/dev/null || st_fail "fixture: stamps"
  rm -rf "$d/conf" "$d/tmux.log" "$d/py.log" "$d/killed"; mkdir -p "$d/conf"
}
settle() {  # the fixture's processes are all up
  local _
  for _ in $(seq 1 80); do
    [ "$(pgrep -f "snapshot-$MARK" | grep -c .)" -ge $((4 * $1)) ] && [ "$(pgrep -f "$MARK/ms-playwright" | grep -c .)" -ge $((3 * $1)) ] \
      && [ "$(pgrep -f "$WORK/fbin/fleet-mcp.py" | grep -c .)" -ge $((4 * $1)) ] && return 0
    sleep 0.1
  done
  st_fail "fixture: the fake agents' children did not come up"
}
# tick <tag> [VAR=value…] [-- tick args…] → $WORK/<tag>/out, err, rc — one whole
# tick against that server, under the deadline and the cap
tick() {
  local t="$1" d="$WORK/$1" ev=()
  shift
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do ev+=("$1"); shift; done
  [ "$#" = 0 ] || shift
  census
  env ${ev[@]+"${ev[@]}"} PATH="$d/log:$d/path:$PATH" FLEET_CONF_DIR="$d/conf" \
    "$REAL_PY" "$WORK/capped.py" 120 "$CAP" bash "$TICK" "$@" -- "$SESS" > "$d/out" 2> "$d/err"
  printf '%s\n' "$?" > "$d/rc"
}
# what a tick left, in a form two servers can be compared by
opts() {    # every option of every window (pids by name)
  local t="$1" w pp
  for w in $(tf "$t" list-windows -t "$SESS" -F '#{window_id}'); do
    pp=$(tf "$t" display-message -p -t "$w" '#{pane_pid}')
    printf '== %s\n' "$w"; tf "$t" show-options -w -t "$w" | LC_ALL=C sort | sed -e "s/\\([^0-9]\\)$pp\\([^0-9]\\)/\\1PANEPID\\2/g" -e "s/ $pp\$/ PANEPID/" -e "s|$WORK/$t/|<fixture>/|g"
  done
}
files() {   # every file under the conf dir, with its content; the counters and the report log apart
  local t="$1" f
  ( cd "$WORK/$t/conf" && find . -type f | LC_ALL=C sort ) | while IFS= read -r f; do
    case "$f" in ./global/wait-reeval.held-report|./logs/held-report.log) continue ;; esac
    printf '== %s\n' "$f"
    case "$f" in ./logs/reconcile.log) cut -c9- "$WORK/$t/conf/$f" ;; *) cat "$WORK/$t/conf/$f" ;; esac
  done
}
writes() { cat "$WORK/$1/tmux.log" 2>/dev/null; }
notifies() {   # the detached notifier(s) a wake starts — wait for the last to be logged
  local t="$1" want="$2" _
  for _ in $(seq 1 50); do
    [ "$(grep -c '^fleet_task_notify.py ' "$WORK/$t/py.log" 2>/dev/null)" -ge "$want" ] && break
    sleep 0.1
  done
  grep '^fleet_task_notify.py ' "$WORK/$t/py.log" 2>/dev/null
}
batches() { grep -c '^fleet-wait-reeval-batch.py ' "$WORK/$1/py.log" 2>/dev/null; }
# same <what> <old tag> <new tag> [drop from the writes (regex)] — everything a tick left, old against new
same() {
  local what="$1" a="$2" b="$3" drop="${4:-}" n
  st_eq "$what: exit status" "$(cat "$WORK/$a/rc")" "$(cat "$WORK/$b/rc")"
  st_eq "$what: what the tick printed" "$(cat "$WORK/$a/out")" "$(cat "$WORK/$b/out")"
  st_eq "$what: stderr" "$(cat "$WORK/$a/err")" "$(cat "$WORK/$b/err")"
  st_eq "$what: every option of every window" "$(opts "$a")" "$(opts "$b")"
  st_eq "$what: every file under the conf dir" "$(files "$a")" "$(files "$b")"
  if [ -n "$drop" ]; then st_eq "$what: the tmux writes, in order" "$(writes "$a" | grep -Ev "$drop")" "$(writes "$b" | grep -Ev "$drop")"
  else st_eq "$what: the tmux writes, in order" "$(writes "$a")" "$(writes "$b")"; fi
  n=$(grep -c ' -> done' "$WORK/$a/conf/logs/reconcile.log" 2>/dev/null)
  st_eq "$what: the notifier started for each window that turned done" "$(notifies "$a" "${n:-0}")" "$(notifies "$b" "${n:-0}")"
}

# --- B. the ported walks ------------------------------------------------------------
if part 1; then
cat > "$WORK/walks.py" <<'PYEOF'
import importlib.util, subprocess, sys
sys.dont_write_bytecode = True
bin_, lib = sys.argv[1], sys.argv[2]
sys.path.insert(0, bin_)
spec = importlib.util.spec_from_file_location("wb", bin_ + "/fleet-wait-reeval-batch.py")
wb = importlib.util.module_from_spec(spec); spec.loader.exec_module(wb)
src = open(lib).read()
def fn(name):
    a = src.index("\n" + name + "() {"); return src[a:src.index("\n}\n", a)]
H = fn("fleet_window_human")
hprog = H[H.index("awk -v root=\"$pp\" '") + len("awk -v root=\"$pp\" '"):H.rindex("' || return 1")]
B = fn("fleet_window_bg_busy")
qprog = B[B.index("awk -v p=\"$pid\" '") + len("awk -v p=\"$pid\" '"):B.index("' \\\n      || return 1")]
def awk(prog, var, val, table):
    return subprocess.run(["awk", "-v", var + "=" + val, prog], input=table.rstrip("\n") + "\n", text=True).returncode == 0
C = "/opt/pw/chrome --remote-debugging-pipe --user-data-dir=/tmp/x/ms-playwright-mcp/chrome"
human = {
    "browser":   "10 1 bash\n20 10 node mcp\n30 20 %s\n" % C,
    "helper":    "10 1 bash\n30 10 %s --type=renderer\n" % C,
    "elsewhere": "10 1 bash\n11 1 zsh\n30 11 %s\n" % C,
    "no-pw":     "10 1 bash\n30 10 chrome --remote-debugging-pipe --user-data-dir=/tmp/x\n",
    "no-pipe":   "10 1 bash\n30 10 chrome --user-data-dir=/tmp/ms-playwright\n",
    "is-root":   "10 1 %s\n" % C,
    "deep":      "10 1 bash\n" + "".join("%d %d sh\n" % (i + 1, i) for i in range(10, 80)) + "200 80 %s\n" % C,
    "shallow":   "10 1 bash\n" + "".join("%d %d sh\n" % (i + 1, i) for i in range(10, 40)) + "200 40 %s\n" % C,
    "cycle":     "10 11 bash\n11 10 sh\n30 11 %s\n" % C,
    "loop":      "20 21 sh\n21 20 sh\n30 21 %s\n" % C,
    "tabs":      "10 1 bash\n30\t10\t%s\n" % C.replace(" ", "\t"),
    "short":     "10\n30 10 %s\n" % C,
    "twice":     "30 11 %s\n30 10 %s\n10 1 bash\n" % (C, C),
    "empty":     "",
}
bad = []
for name, table in human.items():
    mine, real = wb.human_walk(table, "10"), awk(hprog, "root", "10", table)
    if mine != real: bad.append("human %s: here %r, awk %r" % (name, mine, real))
S = "sh -c source /h/.claude/shell-snapshots/snapshot-zsh-1.sh && sleep 9"
quick = {
    "job":      "10 %s\n" % S,
    "other":    "11 %s\n10 sleep 9\n" % S,
    "grand":    "12 %s\n12 x\n" % S,
    "mention":  "10 grep /shell-snapshots/snapshot- file\n",
    "tabs":     "10\t%s\n" % S,
    "prefix":   "100 %s\n" % S,
    "empty":    "",
}
for name, table in quick.items():
    mine, real = wb.job_quick(table, 10), awk(qprog, "p", "10", table)
    if mine != real: bad.append("quick %s: here %r, awk %r" % (name, mine, real))
# a stamp bash reads another way is never answered here
for text, want in (("0", 0), ("1700000000", 1700000000), ("08", None), ("017", None), ("1" * 19, None)):
    try: got = wb.shell_int(text)
    except wb.Ask: got = None
    if got != want: bad.append("shell_int %s: %r, want %r" % (text, got, want))
print(" ".join("%s=%d" % (k, wb.human_walk(v, "10")) for k, v in human.items()))
print(" ".join("%s=%d" % (k, wb.job_quick(v, 10)) for k, v in quick.items()))
for b in bad: print("BAD " + b)
PYEOF
got=$("$REAL_PY" "$WORK/walks.py" "$BIN" "$LIB")
st_hasnt "B: a ported walk answers as the function's own awk does" "$got" "BAD "
st_eq "B: the browser walk on every made-up table" \
  "browser=1 helper=0 elsewhere=0 no-pw=0 no-pipe=0 is-root=1 deep=0 shallow=1 cycle=1 loop=0 tabs=1 short=1 twice=1 empty=0" "$(printf '%s\n' "$got" | sed -n 1p)"
st_eq "B: the quick check on every made-up table" "job=1 other=0 grand=0 mention=1 tabs=1 prefix=0 empty=0" "$(printf '%s\n' "$got" | sed -n 2p)"
st_ok "B: the two walks ported into the batch are the functions' own, table for table"
fi

# --- C. every window's answer against the real probes -------------------------------
if part 1; then
server c; build c; settle 1
once() {   # → the batch's answers for every window of server c
  census
  # shellcheck disable=SC2046
  PATH="$WORK/c/path:$PATH" FLEET_CONF_DIR="$WORK/c/conf" capped 120 "$CAP" "$REAL_PY" "$BATCH" once --session "$SESS" -- $(tf c list-windows -t "$SESS" -F '#{window_id}' | grep -v '^@0$')
}
ANS=$(once)
st_has "C: the batch answered to the end" "$(printf '%s\n' "$ANS" | tail -1)" ok
st_eq "C: one answer a window, after its hello" "$((NWIN + 2))" "$(printf '%s\n' "$ANS" | grep -c .)"
ans() { printf '%s\n' "$ANS" | awk -F'|' -v w="$(wid "$1")" '$1 == "V" && $2 == w { print $3 "|" $4 "|" $6 }'; }
# the real probes, a window at a time — in a script of its own, under the deadline and the cap
cat > "$WORK/real.sh" <<'SH'
#!/bin/bash
# <lib> <fleet_ps.py> <session> <name=window>…
LIB=$1; PS=$2; SESS=$3; shift 3
# shellcheck source=/dev/null
. "$LIB"
set +e
for k in "$@"; do
  name=${k%%=*}; w=${k#*=}
  python3 "$PS" --publish >/dev/null
  real=$(fleet_window_wait "$SESS" "$w" 2>/dev/null) || real=''
  said=$(fleet_window_reeval "$SESS" "$w" 1 2>/dev/null); rc=$?
  printf '%s %s|%s|%s\n' "$name" "$rc" "$real" "$said"
done
SH
pairs=(); for k in $KINDS; do pairs+=("${k%%:*}=$(wid "${k%%:*}")"); done
PATH="$WORK/c/path:$PATH" FLEET_CONF_DIR="$WORK/c/conf" capped 300 "$CAP" bash "$WORK/real.sh" "$LIB" "$BIN/fleet_ps.py" "$SESS" ${pairs[@]+"${pairs[@]}"} > "$WORK/c/real" \
  || st_fail "C: the real probes did not finish inside their deadline"
for k in $KINDS; do
  name=${k%%:*}
  r=$(sed -n "s/^$name //p" "$WORK/c/real"); rrc=${r%%|*}; r=${r#*|}; rnw=${r%%|*}; rsaid=${r#*|}
  a=$(ans "$name"); akind=${a%%|*}; a=${a#*|}; anw=${a%%|*}; asaid=${a#*|}
  st=$(tf c display-message -p -t "$(wid "$name")" '#{@claude_state}|#{@claude_wait}')
  case "$st" in 'done|'*|looping\|?*) cand=1 ;; *) cand='' ;; esac
  case "$akind" in
    same)   st_eq "C: $name — the batch says nothing changes, and a dry fleet_window_reeval agrees" 1 "$rrc"
            [ -z "$cand" ] || st_eq "C: $name — the reasons are fleet_window_wait's" "$rnw" "${anw#-}" ;;
    change) st_eq "C: $name — the batch's change is fleet_window_reeval's own line" "0|$rsaid" "$rrc|$asaid"
            st_eq "C: $name — the reasons are fleet_window_wait's" "$rnw" "${anw#-}" ;;
    reap)   st_eq "C: $name — only the busy native agent is left to the function's reap proof" natbusy "$name"
            st_eq "C: $name — the reasons handed to it are fleet_window_wait's" "$rnw" "${anw#-}" ;;
    *)      st_fail "C: $name — the batch gave no answer of its own ($akind): every fixture window is answerable" ;;
  esac
done
# the fixture's native agents are what they are called, by the job walk's own command
life() { PATH="$WORK/c/path:$PATH" FLEET_CONF_DIR="$WORK/c/conf" "$REAL_PY" "$BIN/fleet_worker_life.py" busy --session "$SESS" "$(wid "$1")" >/dev/null 2>&1; printf '%s' "$?"; }
st_eq "C: fixture — native idle is exit 1 (proved idle), busy 0, no launcher / a dead one / never bound 2 (cannot tell)" \
  "1 0 2 2 2" "$(life natidle) $(life natbusy) $(life natgone) $(life natdead) $(life natunbound)"
exp() { st_eq "C: $1" "$2" "$(ans "$1")"; }
exp quiet 'same|-|';                     exp agent 'same|-|'
exp job 'change|bg|done -> looping (bg)'; exp jobkept 'same|bg|'
exp jobended 'change|-|looping (bg) -> done'; exp jobnever 'change|-|looping (bg) -> done'
exp tool 'change|tool|done -> looping (tool)'; exp toolidle 'same|-|'; exp toolprobe 'same|-|'
exp browser 'change|human|done -> looping (human)'; exp browseroff 'same|-|'; exp browserlapsed 'same|-|'
exp looplive 'same|loop|';               exp looplapsed 'change|-|looping (loop) -> done'
exp loopnew 'change|loop|done -> looping (loop)'; exp loopjob 'change|loop,bg|looping (loop) -> looping (loop,bg)'
exp reportlive 'change|human|done -> looping (human)'; exp reportlapsed 'change|-|looping (human) -> done'
exp reportold 'same|-|'
exp natidle 'same|-|';                   exp natbusy 'reap|bg|'
exp natgone 'same|-|';                   exp natdead 'same|-|';   exp natunbound 'same|-|'
exp gone 'change|-|looping (bg) -> done'; exp stale 'change|-|looping (children) -> done'
exp working 'same|-|';                   exp needs 'same|-|';     exp bare 'same|-|';   exp noagent 'same|-|'
# the parked-native proof spends no process: the function's own tmux read is never made
: > "$WORK/c/tmux.log"; : > "$WORK/c/reads"
cat > "$WORK/c/log/tmux" <<SH
#!/bin/sh
printf '%s\n' "\$*" >> "$WORK/c/reads"
exec "$WORK/c/path/tmux" "\$@"
SH
census
# shellcheck disable=SC2046
PATH="$WORK/c/log:$WORK/c/path:$PATH" FLEET_CONF_DIR="$WORK/c/conf" "$REAL_PY" "$BATCH" once --session "$SESS" -- \
  "$(wid natgone)" "$(wid natdead)" "$(wid reportold)" "$(wid quiet)" "$(wid stale)" > "$WORK/c/few"
st_eq "C: five windows with nothing running under them are answered off ONE tmux read" 1 "$(grep -c . "$WORK/c/reads")"
st_has "C: …which is the one list-panes of the fleet" "$(cat "$WORK/c/reads")" "list-panes -s -t $SESS"
# the switches the probes read are the batch's too
ANS=$(census; PATH="$WORK/c/path:$PATH" FLEET_CONF_DIR="$WORK/c/conf" "$REAL_PY" "$BATCH" once --session "$SESS" --tool-wait 0 --human-wait 0 -- "$(wid tool)" "$(wid browser)" "$(wid reportlive)")
st_eq "C: FLEET_TOOL_WAIT=0 / FLEET_HUMAN_WAIT=0 switch the two reasons off here as in the probes" \
  "same same same" "$(printf '%s\n' "$ANS" | awk -F'|' '$1 == "V" { printf "%s%s", s, $3; s = " " }')"
ANS=$(census; PATH="$WORK/c/path:$PATH" FLEET_CONF_DIR="$WORK/c/conf" "$REAL_PY" "$BATCH" once --session "$SESS" --human-secs 100000 -- "$(wid reportold)" "$(wid browserlapsed)")
st_eq "C: FLEET_HUMAN_WAIT_SECS widens both holds" "change change" "$(printf '%s\n' "$ANS" | awk -F'|' '$1 == "V" { printf "%s%s", s, $3; s = " " }')"
# what it cannot read is the old path's: no fleet, a window that is not there, a stamp bash reads as octal
ANS=$(census; PATH="$WORK/c/path:$PATH" "$REAL_PY" "$BATCH" once --session "nosuch$$" -- @1 @2)
st_eq "C: a fleet it cannot read ⇒ every window is the old path's" "old old" "$(printf '%s\n' "$ANS" | awk -F'|' '$1 == "V" { printf "%s%s", s, $3; s = " " }')"
tf c set-option -w -t "$(wid reportold)" @human_wait 0800
ANS=$(census; PATH="$WORK/c/path:$PATH" "$REAL_PY" "$BATCH" once --session "$SESS" -- @999 "$(wid reportold)")
st_eq "C: a closed window, a stamp with a leading zero ⇒ the old path's" "old old" "$(printf '%s\n' "$ANS" | awk -F'|' '$1 == "V" { printf "%s%s", s, $3; s = " " }')"
tf c set-option -w -t "$(wid quiet)" @sleep_evidence "a	b"
ANS=$(census; PATH="$WORK/c/path:$PATH" "$REAL_PY" "$BATCH" once --session "$SESS" -- "$(wid agent)" "$(wid job)")
st_eq "C: a value with a tab in ANY row ⇒ nothing is answered off that read" "old old" "$(printf '%s\n' "$ANS" | awk -F'|' '$1 == "V" { printf "%s%s", s, $3; s = " " }')"
st_ok "C: every window's answer is the probes' own — $NWIN windows, every class and condition"
down c; SERVERS=''
fi

# --- D. a whole tick, the setting at 0 and at 1 --------------------------------------
if part 2; then
server o; build o; server n; build n; settle 2
B1=FLEET_WAIT_REEVAL_BATCH=1
tick o -- --dry-run;          tick n $B1 -- --dry-run
same "D: a dry tick" o n
st_has "D: the dry tick names the fixture's changes" "$(cat "$WORK/n/out")" "reeval: $SESS:$(wid tool) done -> looping (tool)"
st_eq "D: …fourteen of them" "changed=14 windows=28 fleets=1" "$(tail -1 "$WORK/n/out")"
st_eq "D: a dry tick writes no state" 0 "$(writes n | grep -c '@claude_state')"
st_eq "D: the batch ran once at 1" 1 "$(batches n)"
st_eq "D: …and not at all at 0" 0 "$(batches o)"
stamp o; stamp n
tick o;                       tick n $B1
same "D: a real tick" o n
st_eq "D: the real tick made the same fourteen changes" "changed=14 windows=28 fleets=1" "$(tail -1 "$WORK/n/out")"
st_eq "D: fourteen windows were written, each by ONE if-shell of fleet_window_reeval" 14 "$(writes n | grep -c '^if-shell -F -t @[0-9]* #{==:#{@claude_state},')"
st_eq "D: the job's own stamp (@bg_stale, fleet_worker_life.py) lands before its window's write, window by window" \
  "$(writes o | grep -n . | grep -E '@bg_stale|if-shell' | sed 's/^[0-9]*://')" "$(writes n | grep -n . | grep -E '@bg_stale|if-shell' | sed 's/^[0-9]*://')"
st_has "D: a wake touched the spinner's marker" "$(ls "$WORK")" "n.s.dirty"
st_eq "D: each of the seven windows that turned done started its notifier" 7 "$(notifies n 7 | grep -c "turn")"
st_eq "D: at 1 the only process-table and Loop reads left are the pre-filter's two, once a tick" \
  "fleet_loop_mark.py windows|fleet_ps.py pid=,ppid=,command=|" "$(grep -E '^(fleet_loop_mark.py|fleet_pending_tool.py|fleet_ps.py) ' "$WORK/n/py.log" | LC_ALL=C sort | tr '\n' '|')"
st_eq "D: …and the only job walk run as a command is the busy native agent's reap proof" 1 "$(grep -c '^fleet_worker_life.py busy' "$WORK/n/py.log")"
[ "$(grep -c '^fleet_worker_life.py busy' "$WORK/o/py.log")" -ge 8 ] || st_fail "D: the fixture's old tick ran fewer than 8 job walks: $(grep -c '^fleet_worker_life.py busy' "$WORK/o/py.log")"
# a word it does not know is the old tick (the fleet stamped again, against the same old tick)
stamp n; tick n FLEET_WAIT_REEVAL_BATCH=yes
same "D: a setting that is neither 1 nor report" o n
st_eq "D: …starts no batch" 0 "$(batches n)"
stamp n; tick n $B1
# again: the fleet as the first tick left it
: > "$WORK/o/tmux.log"; : > "$WORK/n/tmux.log"; : > "$WORK/o/py.log"; : > "$WORK/n/py.log"
tick o;                       tick n $B1
same "D: the next tick" o n
st_eq "D: nothing is left to change" "changed=0 windows=28 fleets=1" "$(tail -1 "$WORK/n/out")"
# the pre-filter off: every idle window goes to the batch
stamp o; stamp n
tick o FLEET_WAIT_REEVAL_PREFILTER=0;   tick n FLEET_WAIT_REEVAL_PREFILTER=0 $B1
same "D: a tick with the pre-filter off" o n
# the counters at 1: answered by the batch / gone the old way
cf="$WORK/n/conf/global/wait-reeval.held-report"
st_eq "D: at 1 the counter file says what was answered here and what went the old way" \
  "would_skip 27 did_work 0 skipped 27 ran 1" "$(sed -n '1,4p' "$cf" | tr '\n' ' ' | sed 's/ $//')"
st_eq "D: …its other lines are first / last / release" "first last release" "$(sed -n '5,$p' "$cf" | cut -d' ' -f1 | tr '\n' ' ' | sed 's/ $//')"
[ ! -e "$WORK/o/conf/global/wait-reeval.held-report" ] || st_fail "D: at 0 a counter file was written"
[ ! -e "$WORK/n/conf/logs/held-report.log" ] || st_fail "D: at 1 something was logged as a disagreement"
# a window closed between the scan and its turn
stamp o; stamp n
tick o WB_KILL="$(wid jobended)";   tick n WB_KILL="$(wid jobended)" $B1
[ -e "$WORK/o/killed" ] && [ -e "$WORK/n/killed" ] || st_fail "D: the fixture did not close the window mid-tick"
same "D: a window closed mid-tick" o n
st_eq "D: …the other thirteen changes were made" "changed=13 windows=28 fleets=1" "$(tail -1 "$WORK/n/out")"
down o n; SERVERS=''
st_ok "D: the setting at 1 leaves what 0 leaves — dry, real, again, pre-filter off, an unknown setting, a window closed mid-tick"
fi

if part 3; then
server o; build o; server n; build n; settle 2
B1=FLEET_WAIT_REEVAL_BATCH=1
cf="$WORK/n/conf/global/wait-reeval.held-report"
# The batch cannot start · dies after its hello · answers junk · answers for another window:
# every window is the old path's, and the tick is the old tick.
cp "$WORK/n/log/python3" "$WORK/n/python3.keep"
tick o
for how in nostart dies junk wrongwin; do
  case "$how" in
    nostart)  body='exit 1' ;;
    dies)     body='echo "H|$$|1|x|."; exit 0' ;;
    junk)     body='echo "H|$$|1|x|."; while :; do echo "V|@1|maybe|-|x||."; sleep 1; done' ;;
    wrongwin) body='echo "H|$$|1|x|."; echo "V|@999|same|-|done||."; sleep 30' ;;
  esac
  cat > "$WORK/n/log/python3" <<SH
#!/bin/sh
case "\${1:-}" in */fleet-wait-reeval-batch.py) echo started >> "$WORK/n/broken.$how"; $body ;; esac
case "\${1:-}" in */*.py) printf '%s %s\n' "\${1##*/}" "\${2:-}" >> "$WORK/n/py.log" ;; esac
exec "$REAL_PY" "\$@"
SH
  stamp n
  tick n $B1
  [ -s "$WORK/n/broken.$how" ] || st_fail "D: the broken batch ($how) was never started"
  same "D: a batch that $how" o n
  st_eq "D: …the fourteen changes were made by the old path" "changed=14 windows=28 fleets=1" "$(tail -1 "$WORK/n/out")"
done
cp "$WORK/n/python3.keep" "$WORK/n/log/python3"
st_ok "D: a batch that cannot start, dies, answers junk or answers for another window ⇒ the old tick, to the letter"
down o n; SERVERS=''
fi

if part 4; then
server o; build o; server n; build n; settle 2
B1=FLEET_WAIT_REEVAL_BATCH=1
cf="$WORK/n/conf/global/wait-reeval.held-report"
tick o

# --- report: both, the old path decides -----------------------------------------------
stamp n
tick n FLEET_WAIT_REEVAL_BATCH=report
# the batch asks first, so a job's @bg_stale stamp is written twice (by the batch, then by the old path)
same "D: a tick in report mode" o n '@bg_stale'
[ "$(writes n | grep -c '@bg_stale')" -gt "$(writes o | grep -c '@bg_stale')" ] || st_fail "D: report mode did not run the batch's own job walk beside the old path's"
st_eq "D: report mode ran the old path for every asked window" "$(grep -c 'fleet_worker_life.py busy' "$WORK/o/py.log")" "$(grep -c 'fleet_worker_life.py busy' "$WORK/n/py.log")"
st_eq "D: report counts the windows the batch answered, none of them a disagreement" \
  "would_skip 21 did_work 0 skipped 0 ran 22" "$(sed -n '1,4p' "$cf" | tr '\n' ' ' | sed 's/ $//')"
[ ! -e "$WORK/n/conf/logs/held-report.log" ] || st_fail "D: report mode logged a disagreement on a correct batch: $(cat "$WORK/n/conf/logs/held-report.log")"
st_ok "D: report decides as 0 does, counts 21 batch answers and no disagreement"

# --- E. report mode is honest -------------------------------------------------------
# A copy of bin/ whose batch never sees a tool call in flight.
mkdir -p "$WORK/mut"
for f in "$BIN"/* "$BIN"/.[!.]*; do [ -e "$f" ] && ln -s "$f" "$WORK/mut/${f##*/}"; done
rm -f "$WORK/mut/fleet-wait-reeval-batch.py" "$WORK/mut/fleet-wait-reeval.sh"
sed 's/^        return reaper().Cleaner.tool_walk(self.reads.ps(), row\[.pane_pid.\])$/        return False/' "$BATCH" > "$WORK/mut/fleet-wait-reeval-batch.py"
cmp -s "$BATCH" "$WORK/mut/fleet-wait-reeval-batch.py" && st_fail "E: the mutation did not apply (the tool probe's last line moved)"
cp "$TICK" "$WORK/mut/fleet-wait-reeval.sh"
MT="$WORK/mut/fleet-wait-reeval.sh"
mtick() {  # tick, with the mutated bin/
  local keep="$TICK"; TICK="$MT"; tick "$@"; TICK="$keep"
}
stamp n
mtick n FLEET_WAIT_REEVAL_BATCH=report
same "E: report mode with a wrong batch still leaves what the old path leaves" o n '@bg_stale'
lg="$WORK/n/conf/logs/held-report.log"
[ -s "$lg" ] || st_fail "E: a batch that mis-answers the tool probe was not recorded in report mode"
st_eq "E: the one window it mis-answers is logged, once" 1 "$(grep -c . "$lg")"
st_eq "E: …by id and names only" "tick=wait-reeval window=$(wid tool) what=state,wait" "$(cut -d' ' -f2- "$lg")"
case "$(cut -d' ' -f1 "$lg")" in ''|*[!0-9]*) st_fail "E: the log line does not start with an epoch" ;; esac
st_eq "E: the counters name it" "did_work 1" "$(sed -n 2p "$cf")"
st_eq "E: …and when, and where" "last_did_work $(wid tool)" "$(grep '^last_did_work ' "$cf" | cut -d' ' -f1,3)"
# next tick: the old path already holds the window as `looping (tool)`; the wrong batch would clear it
mtick n FLEET_WAIT_REEVAL_BATCH=report
st_eq "E: the standing disagreement is logged every tick it stands" 2 "$(grep -c "window=$(wid tool) what=changed\|window=$(wid tool) what=state,wait" "$lg")"
st_eq "E: …and the window is still held by the old path" "looping|tool" "$(tf n display-message -p -t "$(wid tool)" '#{@claude_state}|#{@claude_wait}')"
st_eq "E: the counters add up across ticks" "would_skip 35 did_work 2" "$(sed -n '1,2p' "$cf" | tr '\n' ' ' | sed 's/ $//')"
first=$(grep '^first ' "$cf")
# at 1 the same wrong batch is what D exists to catch
stamp n
mtick n $B1
st_eq "E: at 1 the wrong batch leaves the tool call's window unheld — D's comparison reds on it" \
  "done|" "$(tf n display-message -p -t "$(wid tool)" '#{@claude_state}|#{@claude_wait}')"
[ "$(opts o)" != "$(opts n)" ] || st_fail "E: a wrong batch at 1 left the same options as the old tick: D cannot see a mis-answered probe"
# a release rollover: the counters go on, the release line follows
mkdir -p "$WORK/rel2"; mv "$WORK/mut" "$WORK/rel2/bin"; MT="$WORK/rel2/bin/fleet-wait-reeval.sh"
cp "$BATCH" "$WORK/rel2/bin/fleet-wait-reeval-batch.py"
st_eq "E: the counters name the install they ran from" "release $(basename "$WORK")" "$(grep '^release ' "$cf")"
stamp n; mkdir -p "$WORK/n/conf/global" "$WORK/n/conf/logs"
printf 'would_skip 34\ndid_work 2\nskipped 0\nran 36\n%s\nlast 5\nlast_did_work 7 @7\nrelease old-install\n' "$first" > "$cf"
mtick n FLEET_WAIT_REEVAL_BATCH=report
st_eq "E: after a release change the totals go on and the release line is the new install's" \
  "would_skip 55 did_work 2 skipped 0 ran 58 $first last_did_work 7 @7 release rel2" \
  "$(grep -v '^last ' "$cf" | tr '\n' ' ' | sed 's/ $//')"
# the log stays bounded
"$REAL_PY" - "$lg" <<'PYEOF'
import sys
with open(sys.argv[1], "w") as f:
    for i in range(6000): f.write("1700000000 tick=wait-reeval window=@%d what=changed\n" % i)
PYEOF
before=$(wc -c < "$lg")
rm -f "$WORK/rel2/bin/fleet-wait-reeval-batch.py"
sed 's/^        return reaper().Cleaner.tool_walk(self.reads.ps(), row\[.pane_pid.\])$/        return False/' "$BATCH" > "$WORK/rel2/bin/fleet-wait-reeval-batch.py"
stamp n; mkdir -p "$WORK/n/conf/logs"; "$REAL_PY" - "$lg" <<'PYEOF'
import sys
with open(sys.argv[1], "w") as f:
    for i in range(6000): f.write("1700000000 tick=wait-reeval window=@%d what=changed\n" % i)
PYEOF
mtick n FLEET_WAIT_REEVAL_BATCH=report
after=$(wc -c < "$lg")
[ "$before" -gt 262144 ] && [ "$after" -le 140000 ] || st_fail "E: the report log is not bounded ($before bytes before a logged line, $after after)"
st_has "E: …and keeps its newest line, whole" "$(tail -1 "$lg")" "window=$(wid tool) what="
st_hasnt "E: no line of the log carries a window name, a path or a value" "$(grep -v '^[0-9]* tick=wait-reeval window=@[0-9]* what=[a-z,]*$' "$lg")" "tick"
st_ok "E: a batch that mis-answers one probe is recorded by report mode — window id and names only — and is what D reds on at 1"
down o n; SERVERS=''
fi

# --- F. the budget ------------------------------------------------------------------
if part 5; then
# 60 idle windows; <asked> of them are asked every tick and never change: a lapsed
# report stamp (asked for as long as it is there), and a parked native agent.
big() {   # <tag> <asked>
  local t="$1" want="$2" i=0 mk=() w
  server "$t"
  while [ "$i" -lt 60 ]; do
    mk+=(new-window -d -t "$SESS:" -n "q$i" 'exec sleep 900' ';'); i=$((i + 1))
    [ $((i % 10)) = 0 ] && { tf "$t" ${mk[@]+"${mk[@]}"} display-message -p ok >/dev/null || st_fail "F: fixture"; mk=(); }
  done
  i=0
  for w in $(tf "$t" list-windows -t "$SESS" -F '#{window_id}' | grep -v '^@0$'); do
    mk+=(set-option -w -t "$w" @claude_state 'done' ';' set-option -w -t "$w" @claude_state_ts "$NOW" ';' set-option -w -t "$w" @issue "$((100 + i))" ';')
    if [ "$i" -lt "$want" ]; then
      if [ $((i % 2)) = 0 ]; then mk+=(set-option -w -t "$w" @human_wait "$((NOW - 90000))" ';')
      else mk+=(set-option -w -t "$w" @cc_agent codex ';' set-option -w -t "$w" @parked "$NOW" ';'); fi
    fi
    i=$((i + 1))
    [ $((i % 10)) = 0 ] && { tf "$t" ${mk[@]+"${mk[@]}"} display-message -p ok >/dev/null || st_fail "F: fixture stamps"; mk=(); }
  done
}
one_tick() {   # <tag> <0|1> — a whole quiet tick, bounded
  census
  env FLEET_WAIT_REEVAL_BATCH="$2" PATH="$WORK/$1/path:$PATH" FLEET_CONF_DIR="$WORK/$1/conf" \
    "$REAL_PY" "$WORK/capped.py" 120 "$CAP" bash "$TICK" --quiet -- "$SESS"
}
ms() { "$REAL_PY" -c 'import time; print(int(time.time() * 1000))'; }
wall() {       # <tag> <0|1> → the lesser wall time of two ticks, ms
  local best='' a b i=0
  while [ "$i" -lt 2 ]; do
    a=$(ms); one_tick "$1" "$2" >/dev/null 2>&1; b=$(ms)
    if [ -z "$best" ] || [ $((b - a)) -lt "$best" ]; then best=$((b - a)); fi
    i=$((i + 1))
  done
  printf '%s' "$best"
}
# The runner itself (python + its `ps` + the setsid'd bash) is in every reading: ~4.
# CI (ubuntu-24.04) reads 19 with nothing asked and 26 with 10 or 30; the old path 381 and 1102.
NEW_MAX=35
for asked in 0 10 30; do
  t="f$asked"; big "$t" "$asked"
  st_eq "F: the tick over $asked asked windows changes none of the 60" "changed=0 windows=60 fleets=1" "$(one_tick "$t" 1 2>/dev/null | tail -1)"
  if [ "$asked" -gt 0 ]; then
    st_eq "F: at 1 the $asked asked windows were all answered by the batch" "skipped $asked" "$(sed -n 3p "$WORK/$t/conf/global/wait-reeval.held-report")"
  fi
  st_proc_count 1 one_tick "$t" 0; old=${ST_PROCS:-?}
  st_proc_budget "$NEW_MAX" 3 one_tick "$t" 1; brc=$?
  case "$brc" in
    0) printf 'ok: F: %s asked windows — a tick is at most %s processes at 1 (budget %s); at 0 at most %s\n' "$asked" "$ST_PROCS" "$NEW_MAX" "$old" ;;
    1) st_fail "F: fork budget — a tick over $asked asked windows created $ST_PROCS processes at 1, want ≤ $NEW_MAX: a process per asked window is back" ;;
    *) printf 'note F: %s asked windows — the host is busy: at most %s processes at 1 (budget %s, not asserted), at most %s at 0\n' "$asked" "${ST_PROCS:-?}" "$NEW_MAX" "$old" ;;
  esac
  printf 'note F: %s asked windows — wall time of one tick: %s ms at 0, %s ms at 1\n' "$asked" "$(wall "$t" 0)" "$(wall "$t" 1)"
  # the counter's own proof that the old path pays per window, whatever the host does
  if [ "$asked" = 30 ]; then
    CNT="$WORK/cnt"; st_exec_counter "$CNT"
    execs() { census; : > "$WORK/cnt.log"; env FLEET_WAIT_REEVAL_BATCH="$1" CNT_LOG="$WORK/cnt.log" CNT_DIR="$CNT" PATH="$CNT:$WORK/$t/path:$PATH" FLEET_CONF_DIR="$WORK/$t/conf" \
      "$REAL_PY" "$WORK/capped.py" 120 "$CAP" bash "$TICK" --quiet -- "$SESS" >/dev/null 2>&1; grep -c . "$WORK/cnt.log"; }
    e0=$(execs 0); e1=$(execs 1)
    [ "$e0" -ge $((30 * 8)) ] || st_fail "F: the counter no longer sees the old path's probes ($e0 commands for 30 asked windows)"
    [ "$e1" -le 20 ] || st_fail "F: at 1 a tick over 30 asked windows ran $e1 commands, want ≤ 20" "$(sort "$WORK/cnt.log" | uniq -c | sort -rn | head -8)"
    printf 'ok: F: 30 asked windows — commands run through PATH: %s at 0, %s at 1\n' "$e0" "$e1"
  fi
  down "$t"; SERVERS=''
done
# What ONE asked window costs the old path, by class: a whole tick asked about that
# window alone (--window: the library sourced, one fleet_window_reeval, dry), beside
# the same call on a window that is no candidate (the call's own floor). Readings are
# upper bounds (st_proc_count); printed, never asserted.
server c; build c; settle 1
one_win() { census; env PATH="$WORK/c/path:$PATH" FLEET_CONF_DIR="$WORK/c/conf" "$REAL_PY" "$WORK/capped.py" 60 "$CAP" bash "$TICK" --dry-run --window "$1" "$SESS"; }
st_proc_count 2 one_win "$(wid working)"; floor=${ST_PROCS:-?}
printf 'note F: one --window call on a window that is no candidate: at most %s processes (the floor of the readings below)\n' "$floor"
for name in quiet job tool browser looplapsed reportold natgone natidle; do
  st_proc_count 2 one_win "$(wid "$name")"
  printf 'note F: old path, one asked window — %-12s at most %s processes (floor %s)\n' "$name" "${ST_PROCS:-?}" "$floor"
done
down c; SERVERS=''
st_ok "F: the cost of a tick no longer grows with the windows it asks"
fi
st_ok "fleet-wait-reeval-batch: parts $PARTS"
