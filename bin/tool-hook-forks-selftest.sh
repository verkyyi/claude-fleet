#!/bin/bash
# shellcheck disable=SC1010  # `done` here is a hook verb / a state word, not the keyword
# tool-hook-forks-selftest.sh — a tool call that changes nothing costs the hook's own
# shell and one tmux read; a state change is written and signalled as it always was.
#
# Every tool call of every session runs bin/set-claude-state.sh twice (PreToolUse
# `busy`, PostToolUse `working`), each through bin/fleet-tool-yield.sh. Measured on a
# managed Mac with ~20 running sessions (2026-11-29, a kernel trace of every process
# creation): 20-25 a second from these two scripts alone, most of them `$(…)`
# subshells that exec nothing. The hook now asks the window ONE question (`_snap` in
# set-claude-state.sh) and writes only a difference. This test holds both halves:
#
#   A. same   — a fixture window for every edge the hooks drive (finished → working
#               by a prompt, by a tool call's two hooks · working → working · a new
#               @agent_cwd · a long payload · working → needs by a question, by a
#               permission notice · working → done · a blocked window's tool call and
#               its clearing prompt · the agent's own report holding the hooks off ·
#               the mod's and the agent's own writes · a headless helper · an unknown
#               window · no tmux server · no tmux at all): the per-tool road against
#               the road it replaced (FLEET_STATE_FAST=0, or the script named by
#               TOOL_HOOK_REF — a copy of the previous release's) leave the same
#               stdout, stderr and exit code, EVERY window option at the same value,
#               the same files touched (`<socket>.dirty`, global/hub-nudge, the idle
#               mark, one byte per edge on the window's counter), the same number of
#               `fleet-state-changed` signals — and at the moment of the signal the
#               window already says the new state and the files are already touched.
#   B. quiet  — the one edge the two roads differ on, pinned from both sides: a
#               `working` window's tool call in the second its state was stamped
#               writes no option and sends no signal (every option is byte for byte
#               what the old road rewrites it to; the idle mark, the counter and
#               `.dirty` are still touched); one second later, or with anything to
#               change (another writer's source label, an option the write clears —
#               set to the empty string too —, a turn mark, @prompted, @agent_cwd),
#               it is the full write and the signal.
#   C. budget — commands a hook runs (the shared counter, st_exec_counter in
#               bin/selftest-lib.sh): a quiet tool call 1 (the read), a write 3 (read,
#               write, signal) — one more each where `sh` is not bash and `cat` reads
#               the payload; the old road's count is printed beside it.
#   D. true   — processes, subshells included, by pid delta (a no-op forked before and
#               after; other processes on the box only add, so one run at the budget
#               proves it): the whole hook as Claude Code runs it,
#               `fleet-tool-yield.sh '<sh …/set-claude-state.sh busy>'` — quiet 2 (the
#               hook's shell, the read), a write 4; a payload over 8192 characters
#               one more (`cat`), and one more again where `sh` is not bash. The old
#               road's numbers (the least of 10 runs) are printed beside them. On a box
#               where under half the idle probes are clean the count is printed, not held.
#   E. yield  — bin/fleet-tool-yield.sh finds its install root without a process for
#               the path the door exports, and with the old `cd … && pwd` for any
#               other spelling: the same hooks stay un-yielded either way.
#
# TOOL_HOOK_LATENCY=<n> (off by default) also prints the median time from the hook's
# start to the signal over n runs of each road — the number a PR states — and
# TOOL_HOOK_PID_RUNS=<n> counts the old road over n runs instead of 10.
#
# Nothing here can fork without bound: every hook run is a child of one python
# driver with a 60 s timeout that kills its process group, the pid count runs under
# a process limit (RLIMIT_NPROC, the login's count + 256), and the counter's shim
# only ever execs. Real tmux on an isolated socket. Exit 0 = pass.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_need python3 tmux
REAL_TMUX=$(command -v tmux)
HOOK="$BIN/set-claude-state.sh"
# the session's shell in D: one that execs a lone `-c` command, as a login's bash or
# zsh does (dash forks for it — a process that is the test's own, not the hook's)
BASH_BIN=$(command -v bash)
YIELD="$BIN/fleet-tool-yield.sh"
REF="${TOOL_HOOK_REF:-}"          # a previous release's set-claude-state.sh, else the knob
REF_YIELD="${TOOL_HOOK_REF_YIELD:-}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/toolhook-selftest.XXXXXX")" || exit 2
WORK="$(cd "$WORK" && pwd -P)"
S="thf$$"
trap '"$REAL_TMUX" -L "$S" kill-server 2>/dev/null; rm -rf "$WORK"' EXIT INT TERM
unset TMUX TMUX_PANE CCQUOTA_FLEET CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_SHELL TOOL_HOOK_REF TOOL_HOOK_REF_YIELD
export TMPDIR="$WORK"
mkdir -p "$WORK/home" "$WORK/conf/global" "$WORK/conf/idle-cost/activity" "$WORK/sessions" "$WORK/shim" "$WORK/empty"
LOGIN=home                         # fleet_idle_activity names the mark after $HOME's last word
: > "$WORK/sessions/.idle-$LOGIN"
NUDGE="$WORK/conf/global/hub-nudge"

"$REAL_TMUX" -L "$S" -f /dev/null new-session -d -s main -x 100 -y 30 'sleep 900' || st_fail "could not start tmux"
T() { "$REAL_TMUX" -L "$S" "$@"; }
SOCK=$(T display-message -p '#{socket_path}'); SPID=$(T display-message -p '#{pid}')
TMUXV="$SOCK,$SPID,0"
DIRTY="$SOCK.dirty"

# the driver: one hook run, timed out and killed as a group; and the pid counter
cat > "$WORK/drive.py" <<'PY'
import os, resource, signal, subprocess, sys, threading, time

def run(argv, stdin_path, out, err, env=None, cap=None):
    def pre():
        os.setsid()
        if cap:
            try: resource.setrlimit(resource.RLIMIT_NPROC, (cap, cap))
            except (ValueError, OSError): pass
    with open(stdin_path, 'rb') as i, open(out, 'wb') as o, open(err, 'wb') as e:
        p = subprocess.Popen(argv, stdin=i, stdout=o, stderr=e, env=env, preexec_fn=pre)
        try:
            return p.pid, p.wait(timeout=60)
        except subprocess.TimeoutExpired:
            try: os.killpg(p.pid, signal.SIGKILL)
            except OSError: pass
            p.wait()
            return p.pid, 124

def noop():
    p = subprocess.Popen(['/bin/sh', '-c', ':'])
    p.wait()
    return p.pid

mode = sys.argv[1]
if mode == 'run':          # run <stdin> <out> <err> -- argv…  → exit code
    sys.exit(run(sys.argv[6:], sys.argv[2], sys.argv[3], sys.argv[4])[1])
if mode == 'pids':         # pids <max runs> <budget> <stdin> <prep-cmd> -- argv… → "<least pid delta> <% of idle probes that were clean>"
    runs, budget, stdin_path, prep = int(sys.argv[2]), int(sys.argv[3]), sys.argv[4], sys.argv[5]
    argv = sys.argv[7:]
    mine = len(subprocess.run(['ps', '-u', str(os.getuid()), '-o', 'pid='], capture_output=True, text=True).stdout.split())
    best, clean, n = None, 0, 0
    for _ in range(runs):
        subprocess.run(['/bin/sh', '-c', prep], check=False)
        a = noop(); b = noop()
        n += 1; clean += (b - a == 1)      # nobody else was handed a pid between two no-ops
        run(argv, stdin_path, os.devnull, os.devnull, cap=mine + 256)
        c = noop()
        d = c - b - 1                      # every pid handed out between the two no-ops
        if d > 0 and (best is None or d < best): best = d
        # other people's processes only ever ADD to a delta: one run at the budget proves it
        if best is not None and best <= budget: break
    print(best if best is not None else 'none', clean * 100 // max(n, 1))
if mode == 'latency':      # latency <runs> <stdin> <prep-cmd> <tmux> <socket> -- argv A… -- argv B… → "<median ms A> <median ms B>"
    runs, stdin_path, prep, tmux, sock = int(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6]
    rest = sys.argv[8:]
    cut = rest.index('--')
    roads = (rest[:cut], rest[cut + 1:])
    got = ([], [])
    for n in range(runs * 2):          # the two roads turn about: the box's load falls on both
        k = n % 2
        subprocess.run(['/bin/sh', '-c', prep], check=False)
        # a signal nobody waited for leaves the channel woken: the first waiter
        # returns at once and takes it, the next one really waits
        for _ in range(5):
            w = subprocess.Popen([tmux, '-S', sock, 'wait-for', 'fleet-state-changed'])
            try: w.wait(timeout=0.1)
            except subprocess.TimeoutExpired: break
        else:
            continue
        # a blocking wait (wait(timeout=…) polls, in steps of up to 50 ms), under a guard
        guard = threading.Timer(20, w.kill); guard.start()
        t0 = time.perf_counter()
        h = subprocess.Popen(roads[k], stdin=open(stdin_path, 'rb'), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        rc = w.wait(); t1 = time.perf_counter()
        guard.cancel()
        if rc == 0: got[k].append((t1 - t0) * 1000)
        try: h.wait(timeout=60)
        except subprocess.TimeoutExpired: h.kill(); h.wait()
    print(' '.join('%.1f' % sorted(g)[len(g) // 2] if g else 'none' for g in got))
PY

# the tmux the hook finds on PATH in A and B: logs every call, and at each state
# write and each signal what a waiter woken there would read
cat > "$WORK/shim/tmux" <<'SHIM'
#!/bin/sh
printf 'CALL %s\n' "$*" >> "$SHIM_LOG"
case " $* " in
  *' wait-for -S '*)
    printf 'AT-SIGNAL %s dirty=%s nudge=%s\n' \
      "$("$REAL_TMUX" -S "$SHIM_SOCK" display-message -p -t "$SHIM_PANE" '#{@claude_state}/#{@claude_needs}/#{@claude_state_src}' 2>/dev/null)" \
      "$([ -e "$SHIM_DIRTY" ] && echo 1 || echo 0)" "$([ -e "$SHIM_NUDGE" ] && echo 1 || echo 0)" >> "$SHIM_LOG" ;;
esac
exec "$REAL_TMUX" "$@"
SHIM
chmod +x "$WORK/shim/tmux"

# payloads, in the order Claude Code writes the fields
pl() { printf '%s' "$2" > "$WORK/pl.$1"; }
HEAD='{"session_id":"11111111-2222-4333-8444-555555555555","transcript_path":"/nonexistent/t.jsonl","cwd":"/srv/work/app","permission_mode":"default",'
pl pre_read   "$HEAD"'"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"/srv/work/app/a.txt"},"tool_use_id":"toolu_01"}'
pl post_read  "$HEAD"'"hook_event_name":"PostToolUse","tool_name":"Read","tool_input":{"file_path":"/srv/work/app/a.txt"},"tool_response":{"type":"text","file":{"content":"你好 | hello"}},"tool_use_id":"toolu_01"}'
pl post_bash  "$HEAD"'"hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"ls"},"tool_response":{"stdout":"a.txt","stderr":""},"tool_use_id":"toolu_02"}'
pl post_bash2 '{"session_id":"11111111-2222-4333-8444-555555555555","cwd" :	"/srv/work/app/sub dir","hook_event_name":"PostToolUse","tool_name": "Bash","tool_input":{"command":"cd sub\\ dir"},"tool_response":{"stdout":""}}'
pl post_bash3 '{"session_id":"x","cwd":"/srv/wörk/a\\"b","hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"true"}}'
pl pre_ask    "$HEAD"'"hook_event_name":"PreToolUse","tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Which one?","options":[{"label":"a"},{"label":"b"}]}]},"tool_use_id":"toolu_03"}'
pl prompt     "$HEAD"'"hook_event_name":"UserPromptSubmit","prompt":"fix the flaky test"}'
pl notify     "$HEAD"'"hook_event_name":"Notification","message":"Claude needs your permission to use Bash","notification_type":"permission_prompt"}'
pl idle       "$HEAD"'"hook_event_name":"Notification","message":"Claude is waiting for your input","notification_type":"idle_prompt"}'
pl stop       "$HEAD"'"hook_event_name":"Stop","stop_hook_active":false}'
pl mention    "$HEAD"'"hook_event_name":"PostToolUse","tool_name":"Read","tool_input":{"file_path":"/x"},"tool_response":{"text":"the UserPromptSubmit hook and \"tool_name\":\"AskUserQuestion\" in a file"}}'
pl multiline  '{
  "session_id": "x",
  "cwd": "/srv/work/app/pretty",
  "hook_event_name": "PostToolUse",
  "tool_name": "Bash",
  "tool_input": {"command": "true"}
}
'
python3 - "$WORK" "$HEAD" <<'PY'
import sys
work, head = sys.argv[1], sys.argv[2]
body = '汉字 and text | ' * 2000          # > 8192 characters, multibyte across the first read's edge
open(work + '/pl.post_long', 'w').write(head + '"hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"cat big"},"tool_response":{"stdout":"' + body + '"},"tool_use_id":"toolu_09"}')
open(work + '/pl.post_long_read', 'w').write(head + '"hook_event_name":"PostToolUse","tool_name":"Read","tool_input":{"file_path":"/big"},"tool_response":{"text":"' + body + '"},"tool_use_id":"toolu_10"}')
open(work + '/pl.late', 'w').write('{"pad":"' + 'x' * 1500 + '","cwd":"/srv/late","hook_event_name":"PostToolUse","tool_name":"Bash"}')
open(work + '/pl.edge', 'w').write('{"cwd":"/srv/edge","hook_event_name":"PostToolUse","tool_name":"Bash","pad":"' + 'x' * (8192 - 78) + '"}')
PY
: > "$WORK/pl.none"
touch -t 200101010000 "$WORK/y2001"   # the idle mark is put back to 2000 before each run

# ---- one run ---------------------------------------------------------------------
# win <name> [@option value]… → a fresh window's pane id
win() {
  local name=$1 p; shift
  p=$(T new-window -d -P -F '#{pane_id}' -n "$name" 'sleep 900') || st_fail "new-window $name"
  while [ $# -ge 2 ]; do T set-option -w -t "$p" "$1" "$2"; shift 2; done
  printf '%s\n' "$p"
}
now() { date +%s; }
bytes() { if [ -f "$1" ]; then wc -c < "$1" | tr -d ' '; else echo 0; fi; }
# hook_env <road> <pane> — the environment one hook run gets (env -i: nothing of ours)
hook_env() {
  HENV=(env -i "PATH=$WORK/shim:$PATH" "HOME=$WORK/home" "TMPDIR=$WORK" "TMUX=${H_TMUX-$TMUXV}" "TMUX_PANE=$2"
        "FLEET_CONF_DIR=$WORK/conf" "FLEET_MACHINE_SESSIONS_DIR=$WORK/sessions" "CCQUOTA_FLEET=1"
        "FLEET_TOOL_WAIT=0" "FLEET_PS_CACHE_DIR=$WORK/ps"
        "REAL_TMUX=$REAL_TMUX" "SHIM_LOG=$WORK/shim.log" "SHIM_SOCK=$SOCK" "SHIM_PANE=$2"
        "SHIM_DIRTY=$DIRTY" "SHIM_NUDGE=$NUDGE")
  [ -z "${H_PATH:-}" ] || HENV[2]="PATH=$H_PATH"
  [ -z "${H_EXTRA:-}" ] || HENV+=("$H_EXTRA")
  HSCRIPT=$HOOK
  if [ "$1" = ref ]; then
    if [ -n "$REF" ]; then HSCRIPT=$REF; else HENV+=("FLEET_STATE_FAST=0"); fi
  fi
}
# observe <road> <pane> <payload> <hook args…> → $WORK/obs.<road>: everything the run left
observe() {
  local road=$1 pane=$2 payload=$3 t0 t1 rc o ctr before after secs i; shift 3
  o="$WORK/obs.$road"
  ctr="$WORK/conf/idle-cost/activity$SOCK/$SPID/$(T display-message -p -t "$pane" '#{window_id}' 2>/dev/null)"
  rm -f "$DIRTY" "$NUDGE" "$WORK/shim.log"; : > "$WORK/shim.log"
  touch -t 200001010000 "$WORK/sessions/.idle-$LOGIN"
  before=$(bytes "$ctr")
  hook_env "$road" "$pane"
  t0=$(now)
  python3 "$WORK/drive.py" run "$WORK/pl.$payload" "$WORK/out" "$WORK/err" -- "${HENV[@]}" sh "$HSCRIPT" "$@"; rc=$?
  sleep "${SETTLE:-0}"
  t1=$(now)
  after=$(bytes "$ctr"); secs=$t0; i=$t0
  while [ "$i" -lt "$t1" ] && [ "$i" -lt $((t0 + 60)) ]; do i=$((i + 1)); secs="$secs|$i"; done
  {
    # (the shell names its script and line in an error of its own: the bell with no tty)
    printf 'rc=%s\nstdout=[%s]\nstderr=[%s]\n' "$rc" "$(cat "$WORK/out")" \
      "$(sed -E 's#^[^ ]*set-claude-state\.sh: line [0-9]+: ##' "$WORK/err")"
    printf 'dirty=%s nudge=%s idle-mark=%s counter=+%s\n' \
      "$([ -e "$DIRTY" ] && echo touched || echo -)" "$([ -e "$NUDGE" ] && echo touched || echo -)" \
      "$([ "$WORK/sessions/.idle-$LOGIN" -nt "$WORK/y2001" ] && echo touched || echo -)" "$((after - before))"
    printf 'signals=%s\n' "$(grep -c '^CALL wait-for -S fleet-state-changed' "$WORK/shim.log")"
    grep '^AT-SIGNAL' "$WORK/shim.log"
    # the writes, in order (a read is the road's own business; @prompted / @agent_cwd
    # rewritten to the value they hold are the two the per-tool road leaves out, and
    # the options below still say what they are)
    grep -E '^CALL .*(set-option|set-window-option)' "$WORK/shim.log" \
      | grep -vE '^CALL set-option -wq -t %[0-9]+ @prompted 1$|^CALL set-window-option -t %[0-9]+ @agent_cwd ' \
      | sed -E "s/(@claude_state_ts|@turn_activity_at) ($secs)/\\1 NOW/g"
    printf -- '-- options\n'
    T show-options -w -t "$pane" 2>/dev/null | LC_ALL=C sort | sed -E "s/^(@claude_state_ts|@turn_activity_at) ($secs)\$/\\1 NOW/"
  } > "$o"
  OBS_T0=$t0; OBS_T1=$t1
}
# both <leg> <relation> <payload> <hook args…> -- <window options…>: the same fresh
# window on each road. relation: same = everything equal · quiet = B's edge (below)
CASES=0
both() {
  local leg=$1 rel=$2 payload=$3 args=() p; shift 3
  while [ $# -gt 0 ] && [ "$1" != -- ]; do args+=("$1"); shift; done
  [ $# -eq 0 ] || shift
  for road in ref fast; do
    p=${H_PANE:-$(win "c$CASES$road" "$@")}
    observe "$road" "$p" "$payload" ${args[@]+"${args[@]}"}
    [ -n "${H_PANE:-}" ] || T kill-window -t "$p" 2>/dev/null
  done
  # the two windows differ in id and name only
  sed -E 's/%[0-9]+/%P/g; s/@[0-9]+/@W/g' "$WORK/obs.ref" > "$WORK/obs.ref.n"
  sed -E 's/%[0-9]+/%P/g; s/@[0-9]+/@W/g' "$WORK/obs.fast" > "$WORK/obs.fast.n"
  if [ "$rel" = same ] && ! cmp -s "$WORK/obs.ref.n" "$WORK/obs.fast.n"; then
    diff "$WORK/obs.ref.n" "$WORK/obs.fast.n" >&2
    st_fail "A: $leg — the per-tool road left something else than the road it replaced (above: old < > new)"
  fi
  CASES=$((CASES + 1))
}
sect() { sed -n "/^$1/p" "$WORK/obs.${2:-fast}"; }
opts() { sed -n '/^-- options/,$p' "$WORK/obs.$1"; }

# ---- A. same -----------------------------------------------------------------------
WK=(@claude_state working @claude_needs '' @claude_state_src hook @claude_state_ts 1700000000 @turn_activity_state working @prompted 1 @task_line 'a task' @agent_cwd /srv/work/app)
DN=(@claude_state done @claude_needs '' @claude_state_src hook @claude_state_ts 1700000000 @turn_activity_state done @turn_activity_at 1700000000 @prompted 1 @task_line 'a task' @agent_cwd /srv/work/app)
both 'finished → working, PreToolUse'            same pre_read  busy    -- "${DN[@]}"
st_has "A: a real change is signalled" "$(sect signals)" 'signals=1'
st_has "A: …and the signal comes after the state and the files" "$(sect AT-SIGNAL)" 'AT-SIGNAL working//hook dirty=1 nudge=1'
both 'finished → working, PostToolUse'           same post_read working -- "${DN[@]}"
both 'finished → working, a prompt'              same prompt    working -- "${DN[@]}"
SETTLE=1 both 'a new session first prompt'      same prompt    working -- @claude_state '' @norepo 1
both 'no state yet → working, PreToolUse'        same pre_read  busy
both 'working → working, PreToolUse (an old stamp)'  same pre_read  busy    -- "${WK[@]}"
st_has "A: a tool call a second or more after the stamp is written and signalled" "$(sect signals)" 'signals=1'
both 'working → working, PostToolUse (an old stamp)' same post_read working -- "${WK[@]}"
both 'working → working, Bash in the same directory' same post_bash working -- "${WK[@]}"
both 'working → working, Bash moved (spaced JSON, a space in the path)' same post_bash2 working -- "${WK[@]}"
st_has "A: the new directory is stamped" "$(opts fast)" '@agent_cwd "/srv/work/app/sub dir"'
both 'working → working, Bash with a path awk must read' same post_bash3 working -- "${WK[@]}"
both 'working → working, a pretty-printed payload'   same multiline working -- "${WK[@]}"
st_has "A: …its directory too" "$(opts fast)" '@agent_cwd /srv/work/app/pretty'
both 'working → working, a payload longer than the first read' same post_long working -- "${WK[@]}"
both 'working → working, a payload ending at the first read edge' same edge working -- "${WK[@]}" @agent_cwd /elsewhere
st_has "A: …and its directory is read" "$(opts fast)" '@agent_cwd /srv/edge'
both 'working → working, a directory past the shell reach (awk reads it)' same late working -- "${WK[@]}"
st_has "A: …and it is stamped" "$(opts fast)" '@agent_cwd /srv/late'
both 'working → working, a tool result that mentions the hook words' same mention working -- "${WK[@]}"
both 'working → working, no payload at all'      same none      working -- "${WK[@]}"
both 'working → working, no @prompted yet'       same post_read working -- "${WK[@]}" @prompted ''
both 'working → working, a name and a line with | in them' same post_read working -- "${WK[@]}" @task_line 'a | b' @fleet_role 'odd|role'
both 'working → working, a value that breaks the snapshot (| in the state)' same pre_read busy -- "${WK[@]}" @claude_needs 'x|y'
both 'working (classifier) → working (hook)' same pre_read  busy    -- "${WK[@]}" @claude_state_src classifier
both 'working → needs/ask, a question'           same pre_ask   busy    -- "${WK[@]}"
st_has "A: a question is red at once" "$(sect AT-SIGNAL)" 'AT-SIGNAL needs/ask/hook dirty=1 nudge=1'
both 'needs/ask → working, the answer'           same post_read working -- "${WK[@]}" @claude_state needs @claude_needs ask @claude_needs_detail 'Which one?'
st_hasnt "A: …and the question's words go with it" "$(opts fast)" '@claude_needs_detail'
both 'working → needs/perm, a permission notice' same notify    needs bell -- "${WK[@]}"
both 'done, the idle notice (nothing written)'   same idle      needs bell -- "${DN[@]}"
st_has "A: the idle notice signals nothing" "$(sect signals)" 'signals=0'
SETTLE=1 both 'working → done, Stop'              same stop      done    -- "${WK[@]}"
st_has "A: a finished turn is signalled" "$(sect AT-SIGNAL)" 'AT-SIGNAL done//hook dirty=1 nudge=1'
both 'blocked: a tool call leaves it red (Pre)'  same pre_read  busy    -- "${WK[@]}" @claude_state needs @claude_needs blocked
st_has "A: blocked stays blocked" "$(opts fast)" '@claude_needs blocked'
both 'blocked: a tool call leaves it red (Post)' same post_read working -- "${WK[@]}" @claude_state needs @claude_needs blocked
both 'blocked: a new prompt clears it'           same prompt    working -- "${WK[@]}" @claude_state needs @claude_needs blocked
st_has "A: …to working" "$(opts fast)" '@claude_state working'
both 'the worker own blocked'                  same none      blocked -- "${WK[@]}"
both 'the agent own report holds a hook off'   same pre_read  busy    -- "${WK[@]}" @claude_state needs @claude_needs perm @claude_state_src 7501 @agent_status_ts "$(now)" @agent_status '{"state":"blocked","kind":"permission"}'
st_has "A: held: the agent's needs stays" "$(opts fast)" '@claude_state needs'
st_has "A: …and nothing is signalled" "$(sect signals)" 'signals=0'
both 'an old report holds nothing'               same pre_read  busy    -- "${WK[@]}" @claude_state needs @claude_needs perm @claude_state_src 7501 @agent_status_ts 1700000000 @agent_status '{"state":"blocked"}'
both 'a report that said exited holds nothing'   same pre_read  busy    -- "${WK[@]}" @claude_state done @claude_state_src 7501 @agent_status_ts "$(now)" @agent_status '{"state":"exited"}'
both 'the agent label stays on its own working' same pre_read busy    -- "${WK[@]}" @claude_state_src 7501 @agent_status_ts 1700000000
st_has "A: …7501 stays the source" "$(opts fast)" '@claude_state_src 7501'
both 'the mod working'                         same none --via mod working -- "${DN[@]}"
both 'the agent own done'                      same none --via 7501 done    -- "${WK[@]}"
both 'a classifier working'                    same none --source classifier working -- "${DN[@]}"
H_EXTRA=CLAUDE_CODE_ENTRYPOINT=sdk-cli both 'a headless helper writes nothing' same pre_read busy -- "${DN[@]}"
st_eq "A: a headless helper runs no tmux at all" "" "$(grep '^CALL' "$WORK/shim.log")"
printf '4242\n' > "$WORK/pending"   # a filler that is gone: the wait ends at once
H_EXTRA="FLEET_WT_PENDING=$WORK/pending" both 'the tree still being checked out' same pre_read busy -- "${DN[@]}"
H_PANE=%987654 both 'an unknown window, PreToolUse'  same pre_read  busy
H_PANE=%987654 both 'an unknown window, PostToolUse' same post_bash working
H_TMUX="$WORK/no-such-socket,1,0" H_PANE=%1 both 'no tmux server, PreToolUse'  same pre_read  busy
H_TMUX="$WORK/no-such-socket,1,0" H_PANE=%1 both 'no tmux server, PostToolUse' same post_bash working
st_has "A: with no server the files are still touched, as before" "$(sect dirty)" 'idle-mark=touched'
NOTMUX="$WORK/empty:/usr/bin:/bin"
case ":$NOTMUX:" in *":${REAL_TMUX%/*}:"*) printf 'note: tmux lives in a system directory here — the «no tmux at all» pair runs against a missing server only\n' ;; *)
  H_PATH=$NOTMUX H_PANE=%1 both 'no tmux at all, PreToolUse'  same pre_read  busy
  H_PATH=$NOTMUX H_PANE=%1 both 'no tmux at all, PostToolUse' same post_bash working ;;
esac
st_ok "A: $CASES edges — stdout, stderr, exit code, every window option, the files, the signal and what a waiter reads at it are the same on both roads"

# ---- B. quiet ----------------------------------------------------------------------
# quiet_pair <payload> <verb> <window options…>: the window stamped THIS second, one
# run per road inside that second (tried again when the clock ticks under it)
quiet_pair() {
  local payload=$1 verb=$2 try p road ok at; shift 2
  for try in 1 2 3 4 5 6; do
    ok=1; : "$try"
    for road in ref fast; do
      p=$(win "q$road" "${WK[@]}" "$@")
      at=$(now); T set-option -w -t "$p" @claude_state_ts "$at"
      observe "$road" "$p" "$payload" "$verb"
      [ "$at" = "$OBS_T0" ] && [ "$OBS_T0" = "$OBS_T1" ] || ok=0
      T kill-window -t "$p" 2>/dev/null
    done
    [ "$ok" = 1 ] && return 0
  done
  st_fail "B: could not run a hook inside one second in 6 tries"
}
for pv in 'pre_read busy' 'post_read working' 'post_bash working' 'post_long_read working' 'none working'; do
  # shellcheck disable=SC2086  # two words: the payload and the verb
  quiet_pair $pv
  st_eq "B: $pv — every option is what the old road rewrites it to" "$(opts ref | sed -E 's/%[0-9]+/%P/g')" "$(opts fast | sed -E 's/%[0-9]+/%P/g')"
  st_has "B: $pv — the old road rewrote and signalled" "$(sect signals ref)" 'signals=1'
  st_has "B: $pv — the per-tool road sends no signal for no change" "$(sect signals)" 'signals=0'
  st_eq "B: $pv — …and writes no option" "" "$(grep -E '^CALL .*set-(window-)?option' "$WORK/shim.log")"
  st_eq "B: $pv — the idle mark, the counter and .dirty are touched as before" "$(sect dirty ref)" "$(sect dirty)"
  st_has "B: $pv — …touched" "$(sect dirty)" 'dirty=touched nudge=- idle-mark=touched counter=+2'
  st_eq "B: $pv — one tmux call, the read" "1" "$(grep -c '^CALL' "$WORK/shim.log")"
done
# …and anything to change is the full write and the signal
must_write() {   # <what> <payload> <verb> <window options…>
  local what=$1; shift
  quiet_pair "$@"
  st_eq "B: $what — every option as the old road leaves it" "$(opts ref | sed -E 's/%[0-9]+/%P/g')" "$(opts fast | sed -E 's/%[0-9]+/%P/g')"
  st_has "B: $what — is written and signalled" "$(sect signals)" 'signals=1'
  st_has "B: $what — the state write is sent" "$(grep '^CALL' "$WORK/shim.log")" '@claude_state working'
}
must_write 'another writer source label'      pre_read  busy    @claude_state_src classifier
must_write '@sleep_evidence set, to nothing'    pre_read  busy    @sleep_evidence ''
must_write '@agent_transfer_ready set'          post_read working @agent_transfer_ready req-1
must_write 'a question words left behind'     pre_read  busy    @claude_needs_detail 'old words'
must_write 'a turn mark that says done'         pre_read  busy    @turn_activity_state done
must_write 'no @prompted yet'                   post_read working @prompted ''
must_write 'a new directory'                    post_bash working @agent_cwd /somewhere/else
must_write 'a finished window'                  pre_read  busy    @claude_state done
p=$(win old "${WK[@]}"); T set-option -w -t "$p" @claude_state_ts "$(( $(now) - 1 ))"
observe fast "$p" pre_read busy
st_has "B: one second after the stamp it is written and signalled" "$(sect signals)" 'signals=1'
st_has "B: …with this second" "$(opts fast)" '@claude_state_ts NOW'
T kill-window -t "$p"
st_ok "B: no change → no write, no signal, the files still touched; any change → the full write and the signal"

# ---- C. budget ---------------------------------------------------------------------
st_exec_counter "$WORK/cnt" || st_fail "C: could not build the exec counter"
count() {   # <road> <payload> <verb> <stamp: now|old> <window options…> → commands one hook ran
  local road=$1 payload=$2 verb=$3 stamp=$4 p n; shift 4
  p=$(win cnt "${WK[@]}" "$@")
  [ "$stamp" = old ] || T set-option -w -t "$p" @claude_state_ts "$(now)"
  hook_env "$road" "$p"; HENV[2]="PATH=$WORK/cnt:$PATH"; HENV+=("CNT_LOG=$WORK/cnt.log" "CNT_DIR=$WORK/cnt")
  : > "$WORK/cnt.log"
  python3 "$WORK/drive.py" run "$WORK/pl.$payload" /dev/null /dev/null -- "${HENV[@]}" sh "$HSCRIPT" "$verb"
  n=$(grep -vc '^sh$' "$WORK/cnt.log")
  T kill-window -t "$p" 2>/dev/null
  printf '%s\n' "$n"
}
least() {   # the smallest of 4 counts: a clock tick between stamp and hook is a write
  local best='' n i
  for i in 1 2 3 4; do n=$(count "$@"); [ -n "$best" ] && [ "$best" -le "$n" ] || best=$n; done
  printf '%s\n' "$best"
}
c_qpre=$(least fast pre_read busy now);       c_qpre0=$(least ref pre_read busy now)
# (where `sh` is not bash a Bash call's directory is still awk's: count a Read there)
PB=post_bash; sh -c '[ -n "${BASH_VERSION:-}" ]' 2>/dev/null || PB=post_read
c_qpost=$(least fast "$PB" working now);  c_qpost0=$(least ref "$PB" working now)
c_wpre=$(least fast pre_read busy old);       c_wpre0=$(least ref pre_read busy old)
c_wpost=$(least fast "$PB" working old);  c_wpost0=$(least ref "$PB" working old)
c_chg=$(least fast pre_read busy old @claude_state done); c_chg0=$(least ref pre_read busy old @claude_state done)
printf 'budget (commands): quiet PreToolUse %s (was %s) · quiet PostToolUse %s (was %s) · a write, Pre %s (was %s) · Post %s (was %s) · done → working %s (was %s)\n' \
  "$c_qpre" "$c_qpre0" "$c_qpost" "$c_qpost0" "$c_wpre" "$c_wpre0" "$c_wpost" "$c_wpost0" "$c_chg" "$c_chg0"
# a shell with no bounded read (dash, a Linux `sh`) has `cat` read every payload: one more
CQ=1; CW=3; sh -c '[ -n "${BASH_VERSION:-}" ]' 2>/dev/null || { CQ=2; CW=4; }
[ "$c_qpre" -le "$CQ" ] || st_fail "C: a quiet PreToolUse ran $c_qpre commands (budget $CQ, the read): $(LC_ALL=C sort "$WORK/cnt.log" | uniq -c | tr '\n' ' ')"
[ "$c_qpost" -le "$CQ" ] || st_fail "C: a quiet PostToolUse ran $c_qpost commands (budget $CQ, the read)"
[ "$c_wpre" -le "$CW" ] || st_fail "C: a PreToolUse that writes ran $c_wpre commands (budget $CW: read, write, signal)"
[ "$c_wpost" -le "$CW" ] || st_fail "C: a PostToolUse that writes ran $c_wpost commands (budget $CW: read, write, signal)"
[ "$c_chg" -le "$CW" ] || st_fail "C: done → working ran $c_chg commands (budget $CW: read, write, signal)"
[ -n "$REF" ] || [ "$c_wpre0" -gt "$c_wpre" ] || st_fail "C: FLEET_STATE_FAST=0 ran no more than the per-tool road ($c_wpre0 against $c_wpre) — is it still the old road?"
# …and no subshell beside the read: under bash a traced quiet call shows every
# command substitution as a `++` line — there is exactly one, the snapshot
if sh -c '[ -n "${BASH_VERSION:-}" ]' 2>/dev/null; then
  for pv in 'pre_read busy' 'post_bash working'; do
    subs=''
    for i in 1 2 3 4; do   # (a clock tick between stamp and hook is a write: try again)
      : "$i"; p=$(win trc "${WK[@]}"); T set-option -w -t "$p" @claude_state_ts "$(now)"
      hook_env fast "$p"; HENV[2]="PATH=$PATH"
      python3 "$WORK/drive.py" run "$WORK/pl.${pv% *}" /dev/null "$WORK/trace" -- "${HENV[@]}" sh -x "$HOOK" "${pv#* }"
      T kill-window -t "$p" 2>/dev/null
      grep -q 'wait-for -S' "$WORK/trace" && continue
      # (an `eval` traces one level deeper too: its assignment is no process)
      subs=$(grep '^++' "$WORK/trace" | grep -vc '^++ _ch='); break
    done
    st_eq "C: $pv — a quiet call's only command substitution is the read" "1" "$subs" "$(grep '^++' "$WORK/trace" | grep -v '^++ _ch=' | cut -c1-80)"
    st_has "C: $pv — …and it execs tmux" "$(grep '^++' "$WORK/trace")" '++ exec tmux display-message'
  done
fi
st_ok "C: a quiet tool call runs $CQ command(s), a write $CW"

# ---- D. true -----------------------------------------------------------------------
# the whole hook the way Claude Code composes it: the prefix, then one quoted word.
# Other processes on the box only ever add to a pid delta, so the per-tool road is
# run until one run meets its budget (at most 60); the old road is the least of 10.
true_count() {   # <road> <budget> <payload> <verb> <stamp: now|old|reset> <window options…> → "<processes> <clean %>"
  local road=$1 budget=$2 payload=$3 verb=$4 stamp=$5 p prep y runs=60; shift 5
  p=$(win pid "${WK[@]}" "$@")
  case "$stamp" in
    now)   prep="'$REAL_TMUX' -L '$S' set-option -w -t '$p' @claude_state_ts \"\$(date +%s)\"" ;;
    old)   prep="'$REAL_TMUX' -L '$S' set-option -w -t '$p' @claude_state_ts 1700000000" ;;
    *)     prep="'$REAL_TMUX' -L '$S' set-option -w -t '$p' @claude_state done" ;;
  esac
  hook_env "$road" "$p"; HENV[2]="PATH=$PATH"; HENV+=("SHELL=$BASH_BIN")
  y=$YIELD; [ "$road" != ref ] || [ -z "$REF_YIELD" ] || y=$REF_YIELD
  [ "$road" != ref ] && [ "$budget" != 0 ] || { runs=${TOOL_HOOK_PID_RUNS:-10}; budget=0; }
  python3 "$WORK/drive.py" pids "$runs" "$budget" "$WORK/pl.$payload" "$prep" -- "${HENV[@]}" "$y" "sh $HSCRIPT $verb"
  T kill-window -t "$p" 2>/dev/null
}
BQ=$((CQ + 1)); BW=$((CW + 1))   # + the hook's own shell
QUIETEST=100
tc() {   # <name> <budget> <payload> <verb> <stamp> [options…] → sets t_<name>, t_<name>0
  local name=$1 budget=$2 got; shift 2
  got=$(true_count fast "$budget" "$@"); eval "t_$name=\${got%% *}"; [ "${got##* }" -ge "$QUIETEST" ] || QUIETEST=${got##* }
  got=$(true_count ref 0 "$@"); eval "t_${name}0=\${got%% *}"
}
tc qpre  "$BQ" pre_read busy now
tc qpost "$BQ" "$PB" working now
tc qlong 3     post_long_read working now
tc wpre  "$BW" pre_read busy old
tc wpost "$BW" "$PB" working old
tc chg   "$BW" pre_read busy reset
# shellcheck disable=SC2154  # t_* are set by tc's eval
printf 'true (processes, subshells included, by pid delta): quiet PreToolUse %s (was %s) · quiet PostToolUse %s (was %s) · quiet, long payload %s (was %s) · a write, Pre %s (was %s) · Post %s (was %s) · done → working %s (was %s)\n' \
  "$t_qpre" "$t_qpre0" "$t_qpost" "$t_qpost0" "$t_qlong" "$t_qlong0" "$t_wpre" "$t_wpre0" "$t_wpost" "$t_wpost0" "$t_chg" "$t_chg0"
# shellcheck disable=SC2154
case "$t_qpre$t_qpost$t_qlong$t_wpre$t_wpost$t_chg" in *none*) st_fail "D: no pid delta could be read (pids not handed out in order?)" ;; esac
over=''
[ "$t_qpre" -le "$BQ" ] || over="a quiet PreToolUse is $t_qpre processes (budget $BQ: the hook's shell, the read)"
[ "$t_qpost" -le "$BQ" ] || over="a quiet PostToolUse is $t_qpost processes (budget $BQ: the hook's shell, the read)"
[ "$t_qlong" -le 3 ] || over="a quiet PostToolUse with a long payload is $t_qlong processes (budget 3: shell, read, cat)"
[ "$t_wpre" -le "$BW" ] || over="a PreToolUse that writes is $t_wpre processes (budget $BW: shell, read, write, signal)"
[ "$t_wpost" -le "$BW" ] || over="a PostToolUse that writes is $t_wpost processes (budget $BW: shell, read, write, signal)"
[ "$t_chg" -le "$BW" ] || over="done → working is $t_chg processes (budget $BW: shell, read, write, signal)"
if [ -z "$over" ]; then
  st_ok "D: the whole hook, subshells included — quiet $BQ, a write $BW (a long payload one more: cat)"
elif [ "$QUIETEST" -lt 50 ]; then
  # a delta over budget on a box where other processes start all the time proves nothing
  printf 'note: this box is too busy to count processes by pid (only %s%% of idle probes saw no other process start) — not held: %s; C holds the commands\n' "$QUIETEST" "$over"
else
  st_fail "D: $over"
fi

# ---- E. yield ----------------------------------------------------------------------
mkdir -p "$WORK/inst/bin"
cp "$YIELD" "$WORK/inst/bin/fleet-tool-yield.sh"
# the class a command ran at: a Mac's priority band, elsewhere its nice
printf '#!/bin/sh\nps -o pri=,nice= -p $$\n' > "$WORK/inst/bin/probe.sh"; chmod +x "$WORK/inst/bin/probe.sh" "$WORK/inst/bin/fleet-tool-yield.sh"
yrun() {   # <spelling of the prefix> <command> [VAR=value] → the class it ran at; cnt.log holds what it ran
  : > "$WORK/cnt.log"
  ( cd "$WORK/inst" && env -i "PATH=$WORK/cnt:$PATH" "HOME=$WORK/home" SHELL=/bin/sh "CNT_LOG=$WORK/cnt.log" "CNT_DIR=$WORK/cnt" ${3:+"$3"} \
      python3 "$WORK/drive.py" run "$WORK/pl.none" "$WORK/out" "$WORK/err" -- "$1" "$2" )
  case "${OSTYPE:-}" in darwin*) awk '{print $1}' "$WORK/out" ;; *) awk '{print $2}' "$WORK/out" ;; esac
}
ran() { LC_ALL=C sort "$WORK/cnt.log" | uniq -c | tr -s ' \n' ' '; }
asis=$(yrun "$WORK/inst/bin/fleet-tool-yield.sh" 'ps -o pri=,nice= -p $$' FLEET_TOOL_YIELD=0)
low=$(yrun "$WORK/inst/bin/fleet-tool-yield.sh" 'ps -o pri=,nice= -p $$')
if sh -c '[ -n "${BASH_VERSION:-}" ]' 2>/dev/null; then
  st_hasnt "E: under bash, asking which system costs no uname" "$(ran)" uname
fi
if [ -z "$asis" ] || [ "$asis" = "$low" ]; then
  printf 'note: this box runs a yielded command at the same class (%s) — E holds the processes only\n' "$asis"
fi
st_eq "E: a hook under the install root runs at the agent's class" "$asis" "$(yrun "$WORK/inst/bin/fleet-tool-yield.sh" "sh $WORK/inst/bin/probe.sh")"
st_hasnt "E: …and finding the root cost no dirname" "$(ran)" dirname
for spell in "$WORK/inst/bin/../bin/fleet-tool-yield.sh" "$WORK/inst//bin/fleet-tool-yield.sh" "$WORK/inst/./bin/fleet-tool-yield.sh" "bin/fleet-tool-yield.sh" "./bin/fleet-tool-yield.sh"; do
  st_eq "E: $spell — the same hook, the same class" "$asis" "$(yrun "$spell" "sh $WORK/inst/bin/probe.sh")"
  st_has "E: $spell — resolved the old way" "$(ran)" dirname
done
cp "$WORK/inst/bin/probe.sh" "$WORK/probe.sh"
st_eq "E: a script that is not under the install still yields" "$low" "$(yrun "$WORK/inst/bin/fleet-tool-yield.sh" "sh $WORK/probe.sh")"
st_ok "E: the install root without a process for the exported path, the old way for any other spelling"

# ---- latency (opt-in) --------------------------------------------------------------
if [ -n "${TOOL_HOOK_LATENCY:-}" ]; then
  lat() {   # <payload> <state before> <hook args…> → "<new> <old>": median ms from the hook's start to the signal
    local payload=$1 before=$2 p y a b more=''; shift 2
    p=$(win lat "${WK[@]}")
    # fresh: a session's first prompt — no @task_line, no @prompted — before every run
    [ "$before" != fresh ] || { before=done; more=" \\; set-option -wu -t '$p' @task_line \\; set-option -wu -t '$p' @prompted"; }
    hook_env fast "$p"; HENV[2]="PATH=$PATH"; HENV+=("SHELL=$BASH_BIN"); a=("${HENV[@]}" "$YIELD" "sh $HSCRIPT $*")
    hook_env ref "$p"; HENV[2]="PATH=$PATH"; HENV+=("SHELL=$BASH_BIN")
    y=$YIELD; [ -z "$REF_YIELD" ] || y=$REF_YIELD
    b=("${HENV[@]}" "$y" "sh $HSCRIPT $*")
    python3 "$WORK/drive.py" latency "$TOOL_HOOK_LATENCY" "$WORK/pl.$payload" \
      "'$REAL_TMUX' -L '$S' set-option -w -t '$p' @claude_state $before$more" "$REAL_TMUX" "$SOCK" -- "${a[@]}" -- "${b[@]}"
    T kill-window -t "$p" 2>/dev/null
  }
  printf 'latency (median ms, hook start → signal, %s runs each, the two roads turn about) and commands run:\n' "$TOOL_HOOK_LATENCY"
  while read -r name payload before args; do
    # shellcheck disable=SC2086  # args: the hook's words
    got=$(lat "$payload" "$before" $args)
    # shellcheck disable=SC2086
    printf '  %-36s %7s ms (was %7s) · %2s commands (was %2s)\n' "$name" "${got%% *}" "${got##* }" \
      "$(least fast "$payload" "${args%% *}" old @claude_state "$before")" "$(least ref "$payload" "${args%% *}" old @claude_state "$before")"
  done <<'CASES'
done→working,PreToolUse            pre_read  done    busy
done→working,PostToolUse(Bash)     post_bash done    working
done→working,PostToolUse(long)     post_long done    working
done→working,UserPromptSubmit      prompt    done    working
working→needs/ask,PreToolUse       pre_ask   working busy
working→needs/perm,Notification    notify    working needs bell
working→done,Stop                  stop      working done
CASES
  # the first prompt of a session (no @task_line, no @prompted)
  got=$(lat prompt fresh working)
  printf '  %-36s %7s ms (was %7s) · %2s commands (was %2s)\n' 'the first prompt of a session' "${got%% *}" "${got##* }" \
    "$(least fast prompt working old @task_line '' @prompted '' @claude_state '' @norepo 1)" \
    "$(least ref prompt working old @task_line '' @prompted '' @claude_state '' @norepo 1)"
fi

printf 'PASS %s\n' "${0##*/}"
