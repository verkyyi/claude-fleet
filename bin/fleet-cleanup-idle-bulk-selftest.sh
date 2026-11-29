#!/bin/bash
# selftest-parts: 2
# fleet-cleanup-idle-bulk-selftest.sh — the idle reaper's first look at every window is ONE scan.
#
# bin/fleet-cleanup-idle.sh runs every cleanup tick: one parking pass and one pass
# per hosted repo of bin/fleet-cleanup-idle.py, and each pass used to read every
# window with its own tmux process (snapshot(): one `display-message` a window) —
# 26 windows × 10 passes were 260 a minute on the busy machine (2026-11-29), plus
# one memory probe (a bash that sources fleet-lib.sh) a pass. Now a pass asks tmux
# once (Cleaner.scan: the window ids it always asked for and every window's
# snapshot row, in the same process) and the tick probes memory once. A reaper that
# read a window wrongly would close a live session or keep a finished one for
# good, so this holds the scan to the per-window read itself:
#
#   A. rows   — for a window of every kind (each policy — none · merged ·
#               merged:10m · done:15m · idle:2h · loop-end · at:<time> · keep —
#               in each state — working · done · done long ago · needs · looping ·
#               exited · parked and held · the wrapper gone · a dead pane), plus a
#               no-repo one, an issue one, a pinned one, a probe, two the parker is
#               asked to park, a name with
#               spaces and unicode: the scan's row IS snapshot()'s answer, field
#               for field. A value carrying a TAB or a newline gets NO row (it is
#               read the old way), and a forged line in a value cannot stand in for
#               another window's row.
#   B. same   — two servers built alike (each policy in three states, each state
#               under two policies or more, and the odd ones); a whole tick with the
#               scan and with FLEET_REAP_BULK=0 (a process a window, the way it
#               was): dry — the same lines; for real — the same lines, the same
#               windows closed and left, the same @reap_* / @park* / @claude_*
#               options on every window.
#   C. fresh  — the scan is only the FIRST look and only while the pass has done
#               nothing: once the pass closed a window, or the scan is older than
#               FLEET_REAP_BULK_MAX_AGE, the next window is read fresh; a close
#               still re-reads its window (a window changed after the scan is not
#               closed on the old reading).
#   D. budget — 40 more quiet windows add ≤ 6 commands to a whole tick (the parking
#               pass + a pass per repo), none a window; FLEET_REAP_BULK=0 adds a
#               process a window a pass.
#
# Real tmux on isolated sockets (the -S shim), real git checkouts, no model, no
# GitHub (FLEET_FORGE=none). Two parts (SELFTEST_PART=k/2; neither set = both):
# 1 = A, C, D · 2 = B. Exit 0 = pass.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
. "$BIN/selftest-repo-fixture.sh"
st_need python3 git
st_real_tmux
TICK="$BIN/fleet-cleanup-idle.sh"
PY="$BIN/fleet-cleanup-idle.py"

st_sandbox "${TMPDIR:-/tmp}/reapbulk.XXXXXX" physical
bye() { local t; for t in a b c d; do "$REAL_TMUX" -S "$WORK/$t.s" kill-server 2>/dev/null; done; rm -rf "$WORK"; }
trap bye EXIT
trap 'exit 130' INT TERM HUP
case "${SELFTEST_PART:-}" in 1/2) PARTS=1 ;; 2/2) PARTS=2 ;; '') PARTS='1 2' ;; *) st_fail "SELFTEST_PART=${SELFTEST_PART}: want 1/2 or 2/2" ;; esac
part() { case " $PARTS " in *" $1 "*) return 0 ;; esac; return 1; }
S="rb$$"
unset TMUX TMUX_PANE FLEET_SESSION CCQUOTA_FLEET FLEET_REAP_BULK FLEET_REAP_BULK_MAX_AGE FLEET_PARK_MEM_FREE
export TMPDIR="$WORK" FLEET_SKIP_GLOBAL_CONF=1 HOME="$WORK/home" FLEET_PS_CACHE_DIR="$WORK/ps"   # tick(): one process table a server
export FLEET_ID_PUSH=0 FLEET_GATE_BG_CMD=false FLEET_TASK_CLOSED_CMD="$WORK/closed" GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_AUTHOR_DATE='2026-01-01T00:00:00Z' GIT_COMMITTER_DATE='2026-01-01T00:00:00Z'   # the two fixtures' commits are the same commits
mkdir -p "$WORK/home"
printf '#!/bin/sh\nexit 1\n' > "$WORK/closed"; chmod +x "$WORK/closed"     # every task record reads open
NOW=$(date +%s)
F=cccccccc-0000-4000-8000-00000000

# --- one fixture, built the same on a server of its own ----------------------------
# build <tag>: $WORK/<tag>.s (socket), $WORK/<tag>/conf, $WORK/<tag>/main{1,2}, windows @0..
POLICIES='- merged merged:10m done:15m idle:2h loop-end at keep'
STATES='working done old needs looping exited parked gone dead'
# server <tag>: a fleet of two hosted repos on a socket of its own, its home window
server() {
  local tag="$1" d="$WORK/$1" r
  mkdir -p "$d/conf/fleets/$S" "$d/conf/global" "$d/bin"
  : > "$d/conf/fleets/$S/conf"
  for r in 1 2; do
    mkdir -p "$d/main$r"
    ( cd "$d/main$r" && git init -q -b master . && git commit -q --allow-empty -m base \
        && git remote add origin "https://example.invalid/acme/app$r.git" \
        && git update-ref refs/remotes/origin/master HEAD ) >/dev/null 2>&1 || st_fail "fixture: git init"
    fx_repo "$d/conf" "$S" "acme/app$r" FLEET_MAIN="$d/main$r" FLEET_FORGE=none FLEET_BASE_BRANCH=master
  done
  st_tmux_socket "$d/bin" "$WORK/$tag.s" strip
  "$REAL_TMUX" -S "$WORK/$tag.s" -f /dev/null new-session -d -s "$S" -n home -x 120 -y 30 -c "$d" 'sleep 3000' || st_fail "fixture: tmux"
  "$REAL_TMUX" -S "$WORK/$tag.s" set-option -g remain-on-exit on
  "$REAL_TMUX" -S "$WORK/$tag.s" set-option -w -t @0 @fleet_role home
}
# build <tag> full|sample — full: every policy in every state; sample: policy p in
# states p, p+3, p+6 (mod 9) — each policy three times, each state twice or more
build() {
  local tag="$1" mode="$2" d="$WORK/$1" i=0 w pol st r fid wt mk p=0 q
  server "$tag"
  tmx() { "$REAL_TMUX" -S "$WORK/$tag.s" "$@"; }
  for pol in $POLICIES; do
    q=0
    for st in $STATES; do
      q=$((q + 1))
      [ "$mode" = full ] || [ $(( (q - 1 - p + 9) % 3 )) = 0 ] || continue
      i=$((i + 1)); w="@$i"; r=$(( (i % 2) + 1 )); fid=$(printf '%s%04d' "$F" "$i"); wt="$d/main$r-scratch-$i"
      case "$st" in
        dead) tmx new-window -d -t "$S:" -n "w$i" -c "$d" 'true' ;;
        *)    tmx new-window -d -t "$S:" -n "w$i" -c "$d" 'sleep 3000' ;;
      esac
      # every third window has a real linked checkout (a branch of its own, one commit)
      if [ $((i % 3)) = 0 ]; then
        ( cd "$d/main$r" && git worktree add -q -b "scratch-$i" "$wt" && cd "$wt" && git commit -q --allow-empty -m work ) >/dev/null 2>&1
      fi
      mk=(set-option -w -t "$w" @fleet_id "$fid" ';' set-option -w -t "$w" @fleet_role worker ';'
          set-option -w -t "$w" @repo "acme/app$r" ';' set-option -w -t "$w" @raw 1 ';'
          set-option -w -t "$w" @worktree "$wt" ';' set-option -w -t "$w" @born "$((NOW - 200000))" ';'
          set-option -w -t "$w" @cc_agent claude ';')
      case "$pol" in
        -)  ;;
        at) mk+=(set-option -w -t "$w" @reap_policy "at:$((NOW - 3600))" ';') ;;
        *)  mk+=(set-option -w -t "$w" @reap_policy "$pol" ';') ;;
      esac
      case "$st" in
        working) mk+=(set-option -w -t "$w" @claude_state working ';' set-option -w -t "$w" @claude_state_ts "$((NOW - 50))") ;;
        done)    mk+=(set-option -w -t "$w" @claude_state 'done' ';' set-option -w -t "$w" @claude_state_ts "$((NOW - 120))") ;;
        old)     mk+=(set-option -w -t "$w" @claude_state 'done' ';' set-option -w -t "$w" @claude_state_ts "$((NOW - 90000))") ;;
        needs)   mk+=(set-option -w -t "$w" @claude_state needs ';' set-option -w -t "$w" @claude_needs ask ';'
                      set-option -w -t "$w" @claude_state_ts "$((NOW - 90000))") ;;
        looping) mk+=(set-option -w -t "$w" @claude_state looping ';' set-option -w -t "$w" @claude_state_ts "$((NOW - 90000))") ;;
        exited)  mk+=(set-option -w -t "$w" @claude_state exited ';' set-option -w -t "$w" @claude_state_ts "$((NOW - 90000))") ;;
        parked)  mk+=(set-option -w -t "$w" @claude_state 'done' ';' set-option -w -t "$w" @claude_state_ts "$((NOW - 90000))" ';'
                      set-option -w -t "$w" @park_wrap_ver 1 ';'
                      set-option -w -t "$w" @parked "$((NOW - 80000))" ';' set-option -w -t "$w" @park_held "$((NOW - 80000))" ';'
                      set-option -w -t "$w" @park_since "$((NOW - 80000))") ;;
        gone)    mk+=(set-option -w -t "$w" @claude_state 'done' ';' set-option -w -t "$w" @claude_state_ts "$((NOW - 90000))" ';'
                      set-option -w -t "$w" @wrap_gone 1) ;;
        dead)    mk+=(set-option -w -t "$w" @claude_state working ';' set-option -w -t "$w" @claude_state_ts "$((NOW - 90000))") ;;
      esac
      tmx ${mk[@]+"${mk[@]}"} >/dev/null || st_fail "fixture: window $w ($pol/$st)"
    done
    p=$((p + 1))
  done
  # the odd ones: no repo (typed into / never typed into / a test identity), an issue
  # session, a pinned one, a probe with no result, a web hand-off, a task session,
  # a name with spaces and unicode
  odd() { i=$((i + 1)); w="@$i"; tmx new-window -d -t "$S:" -n "$1" -c "$d" 'sleep 3000'; shift
          tmx set-option -w -t "$w" @fleet_id "$(printf '%s%04d' "$F" "$i")" \; set-option -w -t "$w" @fleet_role worker \; \
              set-option -w -t "$w" @born "$((NOW - 200000))" \; set-option -w -t "$w" @claude_state 'done' \; \
              set-option -w -t "$w" @claude_state_ts "$((NOW - 90000))" \; set-option -w -t "$w" @cc_agent claude >/dev/null
          while [ $# -gt 1 ]; do tmx set-option -w -t "$w" "$1" "$2"; shift 2; done; }
  odd norepo-typed @norepo 1 @prompt_track 1 @prompted 1 @reap_policy done:15m
  odd norepo-empty @norepo 1 @prompt_track 1 @reap_policy done:15m @wrap_gone 1
  odd norepo-test  @norepo 1 @test_identity 1 @reap_policy done:15m
  odd issue-77     @issue 77 @repo acme/app1 @worktree "$d/main1-issue-77" @reap_policy merged
  odd pinned       @raw 1 @repo acme/app1 @worktree "$d/main1-scratch-900" @pin 1 @reap_policy done:15m
  odd park-me      @raw 1 @repo acme/app2 @worktree "$d/main2-scratch-905" @park_wrap_ver 1 @reap_policy merged
  odd park-idle    @raw 1 @repo acme/app1 @worktree "$d/main1-scratch-906" @park_wrap_ver 1 @reap_policy idle:2h
  odd probe        @raw 1 @repo acme/app2 @worktree "$d/main2-scratch-901" @reap_origin probe @reap_policy done:1m
  odd handoff      @raw 1 @repo acme/app1 @worktree "$d/main1-scratch-902" @handoff_web 1 @reap_policy done:15m
  odd task         @raw 1 @repo acme/app2 @worktree "$d/main2-scratch-903" @task T77 @reap_policy merged
  odd 'a name 名字 x' @raw 1 @repo acme/app1 @worktree "$d/main1-scratch-904" @reap_policy idle:2h \
      @agent_status '{"state":"done","ts":1759000700}'
  NWIN=$i
}

# everything a tick may write on a window, and what is left of the windows
dump() {   # <tag>
  "$REAL_TMUX" -S "$WORK/$1.s" list-windows -t "$S" -F \
    '#{window_id} dead=#{pane_dead} st=#{@claude_state} pol=#{@reap_policy} why=#{@reap_why} skip=#{@reap_skip} key=#{@reap_key} due=#{@reap_due} seen=#{@reap_seen} sts=#{@reap_state_ts} hold=#{@reap_hold} parked=#{@parked} held=#{@park_held} wake=#{@park_wake} waiting=#{@park_waiting} refusal=#{@park_refusal} unrep=#{@reap_unreported} repo=#{@repo}' \
    | norm "$1"
}
# the two sandboxes differ in their path only; a tick's own clock in the seconds it ran
norm() { sed -e "s|$WORK/$1|BOX|g" | LC_ALL=C sed -E -e 's/1[0-9]{9}/TS/g'; }
tick() {   # <tag> [env…] -- [args…] → $WORK/<tag>.out / .err
  local tag="$1"; shift
  local envs=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ "$#" -eq 0 ] || shift
  env ${envs[@]+"${envs[@]}"} FLEET_CONF_DIR="$WORK/$tag/conf" FLEET_PS_CACHE_DIR="$WORK/$tag/ps" PATH="$WORK/$tag/bin:$PATH" \
    bash "$TICK" "$S" "$@" > "$WORK/$tag.raw" 2> "$WORK/$tag.rawerr"; RC=$?
  norm "$tag" < "$WORK/$tag.raw" > "$WORK/$tag.out"; norm "$tag" < "$WORK/$tag.rawerr" > "$WORK/$tag.err"
}
same() {   # <what> <file a> <file b>
  CHECKS=$((${CHECKS:-0} + 1))
  cmp -s "$2" "$3" || st_fail "$1 — the scan and the per-window read differ" "$(diff "$2" "$3" | head -12)"
}

if part 1; then
# --- A. the scan's row is snapshot()'s answer -----------------------------------------
build a full; NA=$NWIN
st_eq "A: the fixture is every policy in every state, and the odd ones" "$((8 * 9 + 11))" "$NA"
# two hostile windows for this leg
"$REAL_TMUX" -S "$WORK/a.s" new-window -d -t "$S:" -n hostile-tab -c "$WORK" 'sleep 3000'
HT="@$((NA + 1))"
"$REAL_TMUX" -S "$WORK/a.s" set-option -w -t "$HT" @task_flow "$(printf 'a\tb')"
"$REAL_TMUX" -S "$WORK/a.s" new-window -d -t "$S:" -n hostile-nl -c "$WORK" 'sleep 3000'
HN="@$((NA + 2))"
A_OUT=$(FLEET_CONF_DIR="$WORK/a/conf" PATH="$WORK/a/bin:$PATH" python3 - "$PY" "$S" "$HT" "$HN" <<'PYEOF'
import argparse, importlib.util, os, subprocess, sys
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(sys.argv[1]))
spec = importlib.util.spec_from_file_location("idle", sys.argv[1])
idle = importlib.util.module_from_spec(spec); spec.loader.exec_module(idle)
sess, tab, nl = sys.argv[2:5]
args = argparse.Namespace(session=sess, socket_name=sess, main="", repo="", base="", limit=4, park_only=False,
                          skip_park=False, forge="none", window_repo=False, only="", grace=None,
                          plan_room=False, fold=False, dry_run=True)
c = idle.Cleaner(args)
# a value that carries a newline and then a line shaped like another window's row
names = c.SNAP_NAMES
forged = "x\n" + "\t".join(["0" * 24, "@1"] + ["FORGED"] * len(names) + ["0" * 24])
subprocess.run(["tmux", "set-option", "-w", "-t", nl, "@task_flow", forged], check=True)
subprocess.run(["tmux", "set-option", "-w", "-t", "@3", "@reap_key", "idle:abc"], check=True)
subprocess.run(["tmux", "set-option", "-w", "-t", "@4", "@reap_key", "task:T9"], check=True)
windows, rows = c.scan()
plain = c.tm("list-windows", "-t", sess, "-F", "#{window_id}").split()
bad = []
for w in rows:
    if c._side.get(w) != idle.option(c.tm, w, "@reap_key"):
        bad.append("%s: kept @reap_key %r != %r" % (w, c._side.get(w), idle.option(c.tm, w, "@reap_key")))
if sorted(c._side) != sorted(rows) or (c._side.get("@3"), c._side.get("@4")) != ("idle:abc", "task:T9"):
    bad.append("the kept keys are not the rows': %r" % sorted(set(c._side) ^ set(rows))[:5])
for w in ("@3", "@4"):
    subprocess.run(["tmux", "set-option", "-wu", "-t", w, "@reap_key"], check=True)
if windows != plain:
    bad.append("ids: %r != %r" % (windows[:5], plain[:5]))
for w in windows:
    snap = c.snapshot(w)
    for k in ("work_token", "work_at"):
        snap.pop(k)
    if w in (tab, nl):
        if w in rows:
            bad.append("%s: a row for a value carrying a TAB / newline" % w)
        continue
    if w not in rows:
        bad.append("%s: no row" % w)
    elif rows[w] != snap:
        bad.append("%s: %r" % (w, {k: (rows[w].get(k), snap[k]) for k in snap if rows[w].get(k) != snap[k]}))
if "FORGED" in repr(rows.get("@1")):
    bad.append("@1: a forged line stood in for its row")
print("windows=%d rows=%d" % (len(windows), len(rows)))
for b in bad[:8]:
    print("BAD " + b)
PYEOF
)
st_eq "A: every window's row is its snapshot (the TAB and newline ones have none)" "windows=$((NA + 3)) rows=$((NA + 1))" "$A_OUT"
"$REAL_TMUX" -S "$WORK/a.s" kill-window -t "$HT"; "$REAL_TMUX" -S "$WORK/a.s" kill-window -t "$HN"
fi
part 1 && st_ok "A: the scan's row is snapshot()'s answer for $((NA + 1)) windows; a TAB / newline value is read the old way"

if part 2; then
# --- B. a whole tick: the same lines, the same windows, the same options --------------
build b sample; NB=$NWIN
build c sample
st_eq "B: both servers carry the same windows" "$NB" "$NWIN"
dump b > "$WORK/b.before"; dump c > "$WORK/c.before"
same "B: the two fixtures start alike" "$WORK/b.before" "$WORK/c.before"
# the old pass on server b, the new on server c — side by side (they share nothing)
pair() {   # [args…] → b.out/.err/.rc (FLEET_REAP_BULK=0) and c.out/.err/.rc
  ( tick b FLEET_REAP_BULK=0 -- "$@"; echo "$RC" > "$WORK/b.rc" ) &
  ( tick c -- "$@"; echo "$RC" > "$WORK/c.rc" ) &
  wait
}
pair --dry-run --limit 50
st_eq "B: dry, the same exit" "$(cat "$WORK/b.rc")" "$(cat "$WORK/c.rc")"
same "B: dry, the lines" "$WORK/b.out" "$WORK/c.out"
same "B: dry, the stderr lines" "$WORK/b.err" "$WORK/c.err"
[ -s "$WORK/c.out" ] || st_fail "B: a dry tick over this fixture printed nothing — the fixture exercises no road"
DRY=$(grep -c . "$WORK/c.out")
dump b > "$WORK/b.afterdry"; dump c > "$WORK/c.afterdry"
same "B: a dry tick wrote nothing (the old pass)" "$WORK/b.before" "$WORK/b.afterdry"
same "B: a dry tick wrote nothing (the scan)" "$WORK/c.before" "$WORK/c.afterdry"
pair --limit 50
st_eq "B: for real, the same exit" "$(cat "$WORK/b.rc")" "$(cat "$WORK/c.rc")"
same "B: for real, the lines" "$WORK/b.out" "$WORK/c.out"
same "B: for real, the stderr lines" "$WORK/b.err" "$WORK/c.err"
dump b > "$WORK/b.after"; dump c > "$WORK/c.after"
same "B: for real, the windows left and every option on them" "$WORK/b.after" "$WORK/c.after"
cmp -s "$WORK/c.before" "$WORK/c.after" && st_fail "B: the real tick changed nothing — the fixture exercises no road"
LINES=$(grep -c . "$WORK/c.out"); LEFT=$(grep -c . "$WORK/c.after")
grep -q '^reaped-' "$WORK/c.out" || st_fail "B: the real tick closed no window — the close road is not exercised" "$(head -5 "$WORK/c.out")"
st_ok "B: with the scan and without — the same $DRY dry lines, the same $LINES lines for real, the same $LEFT windows left of $((NB + 1)), the same options on each"
fi

if part 1; then
# --- C. only the first look, only while the pass has done nothing ----------------------
C_OUT=$(FLEET_CONF_DIR="$WORK/a/conf" PATH="$WORK/a/bin:$PATH" python3 - "$PY" "$S" <<'PYEOF'
import argparse, importlib.util, os, sys, time
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(sys.argv[1]))
spec = importlib.util.spec_from_file_location("idle", sys.argv[1])
idle = importlib.util.module_from_spec(spec); spec.loader.exec_module(idle)
sess = sys.argv[2]
args = argparse.Namespace(session=sess, socket_name=sess, main="", repo="", base="", limit=4, park_only=False,
                          skip_park=False, forge="none", window_repo=False, only="", grace=None,
                          plan_room=False, fold=False, dry_run=True)
def cleaner():
    c = idle.Cleaner(args)
    reads = []
    real = c.tm
    def tm(*a):
        if a[:1] == ("display-message",) and len(a) == 5 and "#{@raw}" in a[4]:
            reads.append(a[3])
        return real(*a)
    c.tm = tm
    return c, reads
# 1. a pass that does nothing reads no window by itself
c, reads = cleaner()
windows, c._bulk = c.scan()
a, b, d = windows[1], windows[2], windows[3]
c.first_snapshot(a); c.first_snapshot(b)
print("quiet", len(reads))
# 2. …once it acted, the next window is read fresh (candidate() clears the scan on a close)
c.road = lambda window, snap: True
c.candidate(d)
before = len(reads)
c.first_snapshot(windows[4])
print("after-act", len(reads) - before, len(c._bulk))
# 3. a scan past its age is not used
c, reads = cleaner()
windows, c._bulk = c.scan()
c._bulk_at -= 3
c.first_snapshot(windows[1])
print("aged", len(reads))
# 4. a window that changed after the scan: the close's own re-read says so
c, reads = cleaner()
windows, c._bulk = c.scan()
snap = c.first_snapshot(windows[1])
c.tm("set-option", "-w", "-t", windows[1], "@claude_state", "needs")
print("moved", c.moved(windows[1], snap))
c.tm("set-option", "-w", "-t", windows[1], "@claude_state", snap["@claude_state"])
print("unmoved", c.moved(windows[1], snap))
# 5. the kept @reap_key answers once, and never after this pass wrote anything
def keyreads(c):
    n = []
    real = c.tm
    def tm(*a):
        if a[:1] == ("display-message",) and a[-1] == "#{@reap_key}":
            n.append(a[3])
        return real(*a)
    c.tm = tm
    return n
c = idle.Cleaner(args); n = keyreads(c)
windows, c._bulk = c.scan()
c.reap_key(windows[1]); c.reap_key(windows[2])
first = len(n)
c.reap_key(windows[1])                       # asked again: a read
again = len(n) - first
c.tm("set-option", "-w", "-t", windows[5], "@reap_skip", "skip:x")     # the pass wrote something
c.tm("set-option", "-wu", "-t", windows[5], "@reap_skip")
before = len(n)
c.reap_key(windows[3])
print("key", first, again, len(n) - before)
# 6. a Cleaner nobody initialised (a drill's, a test's own): it reads every window by itself
c = idle.Cleaner.__new__(idle.Cleaner)
c.args, c.tm, c.why = args, idle.tmux(sess), ""
c.road = lambda window, snap: False
c.stamp_why = lambda window, snap: None
print("bare", c.candidate(windows[1]), c.reap_key(windows[1]) == idle.option(c.tm, windows[1], "@reap_key"))
PYEOF
)
st_eq "C: the scan is the first look only — fresh after the pass acted, past its age, and at every close; a kept key answers once and never after a write" \
  "quiet 0 after-act 1 0 aged 1 moved True unmoved False key 0 1 1 bare False True" "$(printf '%s' "$C_OUT" | tr '\n' ' ' | sed 's/ $//')"
st_ok "C: no per-window read while the pass is quiet; read fresh once it acted or the scan aged; a close re-reads"

# --- D. the fork budget ----------------------------------------------------------------
# a server of quiet working sessions of both repos — what most of a busy login's
# windows are, and what a tick looks at and leaves, every minute
quiet() {   # <from> <to>: windows q<from>..q<to-1> on server d
  local i="$1" mk=() w
  while [ "$i" -lt "$2" ]; do
    mk+=(new-window -d -t "$S:" -n "q$i" -c "$WORK" 'sleep 3000' ';'); i=$((i + 1))
    [ $((i % 10)) = 0 ] || [ "$i" = "$2" ] || continue
    "$REAL_TMUX" -S "$WORK/d.s" ${mk[@]+"${mk[@]}"} display-message -p ok >/dev/null || st_fail "D: fixture"; mk=()
  done
  i="$1"; mk=()
  while [ "$i" -lt "$2" ]; do
    w="@$((i + 1))"
    mk+=(set-option -w -t "$w" @fleet_id "$(printf 'dddddddd-0000-4000-8000-%012d' "$i")" ';' set-option -w -t "$w" @fleet_role worker ';'
         set-option -w -t "$w" @repo "acme/app$(( (i % 2) + 1 ))" ';' set-option -w -t "$w" @raw 1 ';'
         set-option -w -t "$w" @worktree "$WORK/d/main1-scratch-$((2000 + i))" ';' set-option -w -t "$w" @claude_state working ';'
         set-option -w -t "$w" @claude_state_ts "$((NOW - 30))" ';' set-option -w -t "$w" @reap_policy merged ';'
         set-option -w -t "$w" @park_wrap_ver 1 ';' set-option -w -t "$w" @born "$((NOW - 4000))" ';')
    i=$((i + 1))
    [ $((i % 5)) = 0 ] || [ "$i" = "$2" ] || continue
    "$REAL_TMUX" -S "$WORK/d.s" ${mk[@]+"${mk[@]}"} display-message -p ok >/dev/null || st_fail "D: fixture options"; mk=()
  done
}
server d
CNT="$WORK/cnt"; st_exec_counter "$CNT"
execs() {   # [env…] → the commands one whole tick on server d ran
  : > "$WORK/cnt.log"
  env "$@" CNT_LOG="$WORK/cnt.log" CNT_DIR="$CNT" FLEET_CONF_DIR="$WORK/d/conf" FLEET_PS_CACHE_DIR="$WORK/d/ps" PATH="$CNT:$WORK/d/bin:$PATH" \
    bash "$TICK" "$S" > /dev/null 2>&1
  grep -c . "$WORK/cnt.log"
}
quiet 0 5
small=$(execs X=1); small_old=$(execs FLEET_REAP_BULK=0)
quiet 5 45
big=$(execs X=1); cp "$WORK/cnt.log" "$WORK/cnt.big"; big_old=$(execs FLEET_REAP_BULK=0)
st_eq "D: the big tick looked at every window" 46 "$("$REAL_TMUX" -S "$WORK/d.s" list-windows -t "$S" -F x | grep -c x)"
[ "$((big - small))" -le 6 ] || st_fail "D: fork budget — 40 more quiet windows cost a tick $((big - small)) more commands ($small → $big), want ≤ 6: a process per window is back" \
  "$(sort "$WORK/cnt.big" | uniq -c | sort -rn | head -8)"
[ "$((big_old - small_old))" -ge 100 ] || st_fail "D: the old pass was expected to cost a process a window a pass ($small_old → $big_old for 40 windows) — the budget above proves nothing"
st_ok "D: fork budget — 40 more quiet windows: +$((big - small)) commands a tick ($small → $big at 46 windows, 3 passes); the per-window read: +$((big_old - small_old)) ($small_old → $big_old)"
fi

printf 'fleet-cleanup-idle-bulk-selftest: all green\n'
