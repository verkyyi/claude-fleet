#!/bin/bash
# fleet-state-snapshot-readers-selftest.sh — the first two readers of the state
# service's snapshot answer what tmux answers, or read tmux.
#
# Step 2 of the state service (docs/dev/STATE.md «The readers»): with its switch
# on, `bin/tmux-dashboard-rows.sh --rows` (FLEET_STATE_READ_PANEL, the task list
# behind bin/fleet-panel-server.py) and `bin/fleet-control-read.sh workers`
# (FLEET_STATE_READ_WORKERS, the hub report behind bin/fleet_control.py) take the
# window table from $FLEET_CONF_DIR/state/<fleet>/snapshot instead of asking tmux.
# Both switches are OFF by default. Legs (SRS_LEGS picks some):
#
#   P. panel    — bin/dash-rows-forks-selftest.sh, WHOLE and unedited but for
#                 three hooks, run with the switch on and the service live: every
#                 pin it holds from the script before #5689 — the --rows frame,
#                 six more settings, the window options and files the first
#                 render writes, a second render writing nothing — holds with the
#                 table served from the snapshot, and the counter says every
#                 panel read was served.
#   W. workers  — bin/inventory-forks-selftest.sh the same way: #5691's inventory
#                 pin, its side effects (two window options on the first read,
#                 two files), the one-window form, the repo legs, the login's
#                 cells — with the beat's reads served from the snapshot.
#   O. off      — the switch off (and the switch on with a caller that says
#                 nothing) is the old path: the reader library is never sourced
#                 (a copy of bin/ where it cannot be sourced) and neither the
#                 snapshot nor the counters are opened (FIFOs: an open would hang).
#   X. atoms    — every field the two formats name is one the reader takes from
#                 the snapshot; a window carrying every option the snapshot holds
#                 reads the same both ways.
#   H. hints    — who is answered from the snapshot is decided by the caller's
#                 hint: the controller hands one to the BEAT's read only (never
#                 an operation's, never the one-window form), the panel server
#                 to its worker — the second of the last nudge (+20 ms) or of the
#                 window probe's last change; and a login turns a reader on in
#                 its own $FLEET_CONF_DIR/fleet.conf, through the real callers.
#   R. reasons  — missing · torn · schema · fleet · down · old · writer · clock ·
#                 unchecked · mismatch · behind · slow · field · value · locale ·
#                 learn: each falls back, prints what tmux prints, and the
#                 reader's counter names the reason.
#   L. live     — a window added, closed, renamed, a state changed while the
#                 reader runs: told when the change happened (as its callers
#                 tell it) the reader never prints an older table than a direct
#                 read, and is served again once the service has read past it.
#   M. wrong    — BREAK-IT state-reader-wrong-live: the subscription is taken off
#                 and an option changes — the snapshot is wrong and says live. A
#                 reader told of the change reads tmux; one that is not is
#                 answered from it until the comparator's mismatch, and from then
#                 on reads tmux for FLEET_STATE_READ_MISMATCH_SECS, repaired or not.
#   T. stale    — BREAK-IT state-reader-stale: the writer is stopped (alive,
#                 frozen), then killed — the reader never hangs, reads tmux once
#                 the heartbeat is past its bound (`old`), at once when the
#                 writer is gone (`writer`), and never answers a caller that
#                 named the change from before it.
#   F. forks    — the true process count of one panel render and one workers
#                 read, switch off against on (the pid counter's advance, the
#                 least of several; over budget only when it repeats on a quiet
#                 host): the tmux client is gone from both.
#
# Real tmux on isolated sockets (the -S shim). The service is the real module on
# the real transport (bin/fleet_state_snapshot.py on fleet-render-watch.py's
# Control) in a host that does nothing else — no spinner, nothing that renders,
# sweeps or kills. Every reader run is held by a wall-clock bound that kills its
# process group; nothing here intercepts process creation. Exit 0 = pass.
# shellcheck disable=SC2034  # ST_LEG is read by selftest-lib.sh's st_fail
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
. "$BIN/selftest-repo-fixture.sh"
st_need python3 perl awk git
st_real_tmux
LEGS="${SRS_LEGS:-P W O X H R L M T F}"
ROWS="$BIN/tmux-dashboard-rows.sh"; READ="$BIN/fleet-control-read.sh"

st_sandbox "${TMPDIR:-/tmp}/srs.XXXXXX" physical
ROOT=$WORK
HOSTS="$ROOT/hosts"; : > "$HOSTS"
cleanup() {
  local p
  while IFS= read -r p; do [ -z "$p" ] || { kill -CONT "$p" 2>/dev/null; kill -9 "$p" 2>/dev/null; }; done < "$HOSTS"
  [ ! -S "$ROOT/own/s" ] || "$REAL_TMUX" -S "$ROOT/own/s" kill-server 2>/dev/null
  rm -rf "$ROOT"
}
trap cleanup EXIT INT TERM
unset TMUX TMUX_PANE FLEET_SESSION CCQUOTA_FLEET FLEET_UI_LANG FLEET_VIEW_LANG FLEET_DASH_ORDER FZF_COLUMNS \
      FLEET_SIDEBAR_SOURCE FLEET_SIDEBAR_CURRENT FLEET_ROWS_TEST FLEET_ROWS_UNFOLD FLEET_ROWS_COLS CDPATH \
      FLEET_STATE_READ_PANEL FLEET_STATE_READ_WORKERS FLEET_STATE_READ_NOW FLEET_STATE_READ_AFTER \
      FLEET_STATE_READ_MISMATCH_SECS

# --- the service, hosted alone --------------------------------------------------------
# serve <fleet>: fleet_state_snapshot.Service on a Control of its own, as the
# spinner holds it (tick once a loop, drop on a closed transport) — and nothing
# else. It ends with its tmux server, or at its lifetime cap.
# equal <fleet>: rc 0 when the snapshot is fresh, compared, and equals a direct read.
cat > "$ROOT/host.py" <<'PY'
import importlib.util, os, subprocess, sys, time
BIN = os.environ["SRS_BIN"]
sys.dont_write_bytecode = True
sys.path.insert(0, BIN)
import fleet_state_snapshot as snap
mode, fleet = sys.argv[1], sys.argv[2]
conf = os.environ["FLEET_CONF_DIR"]
if mode == "equal":
    rows, why = snap.load(conf, fleet)
    if rows is None:
        sys.exit(3)
    try:
        book = dict(l.split(" ", 1) for l in open(os.path.join(conf, "state", fleet, "counters")).read().splitlines())
    except OSError:
        sys.exit(4)
    if int(book.get("last_compare", "0")) <= 0:
        sys.exit(5)
    nonce = "feedc0de"
    out = subprocess.run(["tmux", "-L", fleet, "list-windows", "-t", "=" + fleet, "-F", snap.row_format(nonce)],
                         capture_output=True, text=True, timeout=10).stdout
    direct = [dict(zip(snap.FIELDS, r)) for r in snap.parse(out[:-1], nonce)]
    sys.exit(0 if rows == direct else 6)
spec = importlib.util.spec_from_file_location("watch", os.path.join(BIN, "fleet-render-watch.py"))
watch = importlib.util.module_from_spec(spec); spec.loader.exec_module(watch)
class Host:
    def __init__(self):
        self.controls = {fleet: watch.Control(fleet)}
        self.state = snap.Service(conf)
    def drop(self, name):
        c = self.controls.pop(name, None)
        if c:
            c.close()
        self.state.dropped(name)
host = Host()
end = time.time() + float(os.environ.get("SRS_HOST_SECS", "300"))
try:
    while host.controls and time.time() < end:
        for name, c in list(host.controls.items()):
            try:
                c.pump(0.05)
            except OSError:
                host.drop(name)
        host.state.tick(host)
finally:
    host.state.close()
    for c in host.controls.values():
        c.close()
PY
cat > "$ROOT/capped.py" <<'PY'
import os, signal, subprocess, sys
p = subprocess.Popen(sys.argv[2:], start_new_session=True)
try:
    sys.exit(p.wait(timeout=float(sys.argv[1])))
except subprocess.TimeoutExpired:
    try:
        os.killpg(p.pid, signal.SIGKILL)
    except OSError:
        pass
    sys.stderr.write("capped: killed after %ss: %s\n" % (sys.argv[1], " ".join(sys.argv[2:5])))
    sys.exit(124)
PY
capped() { python3 "$ROOT/capped.py" "$@"; }

# What the two derived suites source right after their fixture is up (their $WORK,
# $S, PATH shim): the service's directory kept OUT of the sandbox the suite lists
# files of (a link: `find -type f` neither follows nor lists it), the host
# started, and srs_pre — called before every reader run — which waits until the
# snapshot is what tmux reads now and hands over the hints a real caller gives.
cat > "$ROOT/hook.sh" <<'HOOK'
SRS_STATE=$(mktemp -d "$SRS_ROOT/state.XXXXXX")
mkdir -p "$WORK/conf"; ln -s "$SRS_STATE" "$WORK/conf/state"
( export PATH="$WORK/bin:$PATH" SRS_BIN="$BIN" FLEET_STATE_COMPARE_SECS=2
  exec python3 "$SRS_ROOT/host.py" serve "$S" ) >"$SRS_STATE/host.out" 2>&1 &
echo $! >> "$SRS_ROOT/hosts"; disown $! 2>/dev/null
srs_equal() { PATH="$WORK/bin:$PATH" SRS_BIN="$BIN" python3 "$SRS_ROOT/host.py" equal "$S" >/dev/null 2>&1; }
srs_pre() {
  local i=0
  until srs_equal; do
    i=$((i + 1)); [ "$i" -lt 150 ] || st_fail "the snapshot never equalled a direct read" "$(cat "$SRS_STATE/host.out" 2>/dev/null | tail -3)"
    sleep 0.1
  done
  SRS_ENV=("$SRS_SWITCH=1" FLEET_STATE_READ_NOW="$(date +%s)" FLEET_STATE_READ_AFTER=0)
}
srs_pre
[ -z "${SRS_AFTER_FIXTURE:-}" ] || eval "$SRS_AFTER_FIXTURE"
HOOK

# derive <suite> <out> <python edits> — the suite's own text with the hooks in;
# an anchor that is gone is a failure here, never a suite that quietly runs plain.
derive() {
  SRC="$BIN/$1" OUT="$2" python3 - "$3" <<'PY' || st_fail "cannot derive $1: an anchor moved"
import os, sys
s = open(os.environ["SRC"], encoding="utf-8").read()
def rep(a, b):
    global s
    if s.count(a) != 1:
        sys.stderr.write("anchor %r found %d times\n" % (a, s.count(a))); sys.exit(1)
    s = s.replace(a, b)
rep('BIN="$(cd "$(dirname "$0")" && pwd)"', 'BIN="$SRS_BIN"')
exec(sys.argv[1])
open(os.environ["OUT"], "w", encoding="utf-8").write(s)
PY
}
counter() { cat "$1" 2>/dev/null; }
cval() { awk -v k="$2" '$1 == k { print $2; f = 1 } END { if (!f) print 0 }' "$1" 2>/dev/null || echo 0; }

# --- P: #5689's suite, the panel's table served from the snapshot ---------------------
case " $LEGS " in *" P "*)
  ST_LEG=P
  derive dash-rows-forks-selftest.sh "$ROOT/p.sh" '
rep("# --- how a frame is taken, and what it leaves", ". \"$SRS_HOOK\"\n# --- how a frame is taken, and what it leaves")
rep("  capped 60 env PATH=\"$WORK/clock:$WORK/bin:$PATH\" ${e[@]+\"${e[@]}\"} bash \"$ROWS\" ${@+\"$@\"} > \"$out\" 2> \"$out.err\"",
    "  srs_pre; capped 60 env ${SRS_ENV[@]+\"${SRS_ENV[@]}\"} PATH=\"$WORK/clock:$WORK/bin:$PATH\" ${e[@]+\"${e[@]}\"} bash \"$ROWS\" ${@+\"$@\"} > \"$out\" 2> \"$out.err\"")
rep("trap \x27\"$REAL_TMUX\" -S \"$WORK/s\" kill-server 2>/dev/null; rm -rf \"$WORK\"\x27 EXIT INT TERM",
    "trap \x27cp \"$WORK\"/conf/state/*/read-panel \"$SRS_ROOT/p.counter\" 2>/dev/null; \"$REAL_TMUX\" -S \"$WORK/s\" kill-server 2>/dev/null; rm -rf \"$WORK\"\x27 EXIT INT TERM")
'
  SRS_BIN="$BIN" SRS_ROOT="$ROOT" SRS_HOOK="$ROOT/hook.sh" SRS_SWITCH=FLEET_STATE_READ_PANEL \
    bash "$ROOT/p.sh" > "$ROOT/p.out" 2>&1 || st_fail "dash-rows-forks-selftest.sh does not hold with the panel's table served from the snapshot" "$(tail -15 "$ROOT/p.out")"
  grep -q '^ok   A: .* rows of every kind' "$ROOT/p.out" || st_fail "the derived suite did not run its golden leg" "$(tail -5 "$ROOT/p.out")"
  served=$(cval "$ROOT/p.counter" served); fell=$(cval "$ROOT/p.counter" fallback)
  # leg A: two renders of the pinned frame + six settings; every one from the snapshot
  [ "$served" -ge 8 ] || st_fail "the panel's pinned frames were not served from the snapshot" "$(counter "$ROOT/p.counter")"
  st_eq "no panel read of the suite fell back" 0 "$fell" "$(counter "$ROOT/p.counter")"
  st_ok "P: dash-rows-forks-selftest.sh holds whole with FLEET_STATE_READ_PANEL=1 — the --rows frame, six more settings, the options and files the first render writes, a second render writing nothing: byte for byte the pins from before #5689, $served reads served from the snapshot, 0 fallbacks"
  ;;
esac

# --- W: #5691's suite, the inventory's lists served from the snapshot -----------------
case " $LEGS " in *" W "*)
  ST_LEG=W
  # the suite's cwd-keyed scratch (@4: @raw, no @worktree) is exactly the window
  # this reader never answers for from the snapshot (leg R, `slow`): here it gets
  # the stamp a spawn gives it — the same row, the same key — so the rest is served.
  # The US byte's spelling on this server is what a first direct read would learn.
  derive inventory-forks-selftest.sh "$ROOT/w.sh" '
rep("# mask: the sandbox path", ". \"$SRS_HOOK\"\n# mask: the sandbox path")
rep("inv() { bash \"$READ\" workers \"$S\" \"$@\"; }",
    "inv() { srs_pre; env ${SRS_ENV[@]+\"${SRS_ENV[@]}\"} bash \"$READ\" workers \"$S\" \"$@\"; }")
rep("trap \x27\"$REAL_TMUX\" -S \"$WORK/s\" kill-server 2>/dev/null; rm -rf \"$WORK\"\x27 EXIT INT TERM",
    "trap \x27cp \"$WORK\"/conf/state/*/read-workers \"$SRS_ROOT/w.counter\" 2>/dev/null; \"$REAL_TMUX\" -S \"$WORK/s\" kill-server 2>/dev/null; rm -rf \"$WORK\"\x27 EXIT INT TERM")
'
  # shellcheck disable=SC2016  # expanded by the hook, in the suite's shell
  SRS_BIN="$BIN" SRS_ROOT="$ROOT" SRS_HOOK="$ROOT/hook.sh" SRS_SWITCH=FLEET_STATE_READ_WORKERS \
    SRS_AFTER_FIXTURE='tm set-option -w -t @4 @worktree "$WORK/wt/app-scratch-4"
      case "$(tm -u display-message -p -t "$S:" $(printf "a\037b") 2>/dev/null)" in *$(printf "\037")*) _sty=raw ;; *) _sty=esc ;; esac
      srs_pre; printf "%s %s\n" "$(awk "\$1 == \"connects\" { print \$2 }" "$SRS_STATE/$S/counters")" "$_sty" > "$SRS_STATE/$S/read-workers.tmux"' \
    bash "$ROOT/w.sh" > "$ROOT/w.out" 2>&1 || st_fail "inventory-forks-selftest.sh does not hold with the inventory served from the snapshot" "$(tail -15 "$ROOT/w.out")"
  grep -q '^ok   F: side effects' "$ROOT/w.out" || st_fail "the derived suite did not run its side-effect leg" "$(tail -5 "$ROOT/w.out")"
  served=$(cval "$ROOT/w.counter" served); fell=$(cval "$ROOT/w.counter" fallback)
  # legs A, C, I: the golden read, the second read, two repo reads, the cells' read
  [ "$served" -ge 5 ] || st_fail "the inventory's pinned reads were not served from the snapshot" "$(counter "$ROOT/w.counter")"
  st_eq "no whole-list read of the suite fell back" 0 "$fell" "$(counter "$ROOT/w.counter")"
  st_ok "W: inventory-forks-selftest.sh holds whole with FLEET_STATE_READ_WORKERS=1 — the 16-window inventory, the two window options and two files of the first read, nothing on the second, the repo legs, the login's cells: byte for byte the pins from before #5691, $served whole-list reads served from the snapshot, 0 fallbacks (the one-window form is always tmux's)"
  ;;
esac

# --- the legs' own fixture ---------------------------------------------------------------
case " $LEGS " in *" O "*|*" X "*|*" H "*|*" R "*|*" L "*|*" M "*|*" T "*|*" F "*) ;; *) printf 'fleet-state-snapshot-readers-selftest: all green\n'; exit 0 ;; esac
WORK="$ROOT/own"; S=srs
export TMPDIR="$WORK" FLEET_SKIP_GLOBAL_CONF=1 FLEET_CONF_DIR="$WORK/conf" HOME="$WORK/home" \
       LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 FLEET_PS_CACHE_DIR="$WORK/ps" SRS_BIN="$BIN"
mkdir -p "$WORK/conf/fleets/$S" "$WORK/conf/global" "$WORK/home" "$WORK/bin" "$WORK/main" "$WORK/out" \
  "$WORK/.claude-dash/global" "$WORK/clock"
printf 'CCQUOTA_FLEET=1\n' > "$WORK/conf/fleets/$S/conf"
fx_repo "$WORK/conf" "$S" acme/app FLEET_MAIN="$WORK/main"
st_tmux_socket "$WORK/bin" "$WORK/s" strip
export PATH="$WORK/bin:$PATH"
tm() { tmux "$@"; }
REAL_PERL=$(command -v perl)
# the frame's clock, pinned (a render is then a function of the table alone); the
# reader's own clock is the caller's (FLEET_STATE_READ_NOW), the real one
PIN=1759100000
printf '#!/bin/sh\ncase "$*" in *Time::HiRes=time*) echo "%s -28800"; exit 0 ;; esac\nexec "%s" "$@"\n' "$((PIN * 4 + 1))" "$REAL_PERL" > "$WORK/clock/perl"
chmod +x "$WORK/clock/perl"
STATE="$WORK/conf/state/$S"
F=aaaaaaaa-0000-0000-0000-00000000000

fixture_up() {
  tm -f /dev/null new-session -d -s "$S" -n home -x 120 -y 30 -c "$WORK" 'sleep 3000'
  local n
  for n in issue-12 scratch-3 'my name' codex-9 'café 名字' probe solo; do tm new-window -d -t "$S:" -n "$n" -c "$WORK" 'sleep 3000'; done
  so() { local w=$1 a=(); shift; while [ $# -gt 1 ]; do a+=(set-option -w -t "$w" "$1" "$2" ';'); shift 2; done
         tm ${a[@]+"${a[@]}"} display-message -p ok >/dev/null || st_fail "fixture: options of $w"; }
  so @0 @fleet_role home @born 1759000000
  so @1 @issue 12 @repo acme/app @worktree "$WORK/main-issue-12" @claude_state working @cc_agent claude @wid w1 \
        @fleet_id "${F}1" @born 1759000001 @ctx_pct 30 @ctx_band ok @ctx_ts 1759000500 @model 'Opus 5 (1M)' @effort high \
        @reap_policy idle:2h @title_info 'stale words'
  so @2 @raw 1 @repo acme/app @worktree "$WORK/main-scratch-3" @claude_state 'done' @fleet_id "${F}2" @born 1759000002 \
        @task_line 'the first sentence' @loop "next=$((PIN + 3600)) ttl=600" @wid w2 @origin acme-app:issue-12
  so @3 @norepo 1 @claude_state needs @claude_needs ask @claude_needs_detail 'which one, a or b?' @fleet_id "${F}3" \
        @born 1759000003 @pin 1 @name_manual 'my name' @session_origin web @mod_accept idle.v2 @cc_agent claude @wid w3
  so @4 @raw 1 @repo acme/app @worktree "$WORK/main-scratch-9" @claude_state 'done' @fleet_id "${F}4" @born 1759000004 \
        @cc_agent codex @cc_launcher_pid 77 @codex_session_id s1 @codex_identity '{}' @cc_model gpt-5 @ctx_est 1 \
        @parked 1 @park_held 1 @park_since 1759000900 @park_wrap_ver 1 @claude_wait bg @reap_why bg:1759000900 @wid w4
  # one window carrying EVERY option the snapshot holds, each its own value —
  # a field one reader spells wrong, or leaves out, shows here (leg X)
  local o a=()
  for o in $(python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import fleet_state_snapshot as s; print(" ".join(s.OPTIONS))' "$BIN"); do
    case "$o" in
      @solo_shell|@test_identity|@raw|@parked|@park_held) continue ;;
      @ctx_pct) a+=(set-option -w -t @5 "$o" 37 ';') ;;
      @ctx_left|@born) continue ;;
      @fleet_id) a+=(set-option -w -t @5 "$o" "${F}5" ';') ;;
      @worktree) a+=(set-option -w -t @5 "$o" "$WORK/main-scratch-5" ';') ;;
      @repo) a+=(set-option -w -t @5 "$o" acme/app ';') ;;
      @repo_fold|@norepo|@issue|@epic) continue ;;
      *) a+=(set-option -w -t @5 "$o" "q${o#@} é,}#{x}\\z" ';') ;;
    esac
    [ "${#a[@]}" -lt 40 ] || { tm ${a[@]+"${a[@]}"} display-message -p ok >/dev/null || st_fail "fixture: @5"; a=(); }
  done
  tm ${a[@]+"${a[@]}"} display-message -p ok >/dev/null || st_fail "fixture: @5"
  so @5 @claude_state needs
  so @6 @raw 1 @repo acme/app @worktree "$WORK/main-scratch-6" @claude_state working @fleet_id "${F}6" @test_identity 1 \
        @reap_origin probe @backfill failed @born 1759000006
  so @7 @solo_shell 1 @born 1759000007
  printf 'claude cfg1\ncodex cfg1\nver v2\n' > "$WORK/conf/global/agent-cfg.expected"
}
host_up() {   # host_up [VAR=value…]
  mkdir -p "$WORK/conf/state"
  ( exec env FLEET_STATE_COMPARE_SECS=2 "$@" python3 "$ROOT/host.py" serve "$S" ) > "$WORK/out/host.out" 2>&1 &
  HOST=$!; echo "$HOST" >> "$HOSTS"; disown "$HOST" 2>/dev/null
}
host_down() {
  local i=0
  kill -CONT "$HOST" 2>/dev/null; kill -9 "$HOST" 2>/dev/null
  while kill -0 "$HOST" 2>/dev/null && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  HOST=''
}
equal() { python3 "$ROOT/host.py" equal "$S" >/dev/null 2>&1; }
settle() {   # the snapshot is fresh, compared, and what tmux reads now
  local i=0
  until equal; do i=$((i + 1)); [ "$i" -lt 200 ] || st_fail "the snapshot never equalled a direct read" "$(tail -3 "$WORK/out/host.out")"; sleep 0.1; done
}
now() { date +%s; }
# the two readers, each one run under the bound. panel <out> [VAR=…]; workers <out> [VAR=…]
panel() {
  local out=$1; shift
  capped 30 env PATH="$WORK/clock:$PATH" FLEET_SESSION="$S" FLEET_ROWS_UNFOLD=1 FLEET_ROWS_COLS=1 FLEET_UI_LANG=zh "$@" \
    bash "${ROWS_BIN:-$ROWS}" --rows > "$out" 2> "$out.err" || st_fail "a render exited $?" "$(head -5 "$out.err")"
}
workers() {
  local out=$1; shift
  capped 30 env "$@" bash "${READ_BIN:-$READ}" workers "$S" 2> "$out.err" | LC_ALL=C sed -E $'s/\tpark=\\{[^\t]*\\}/\tpark={}/' > "$out"
  [ ! -s "$out.err" ] || st_fail "a workers read wrote to stderr" "$(head -5 "$out.err")"
}
ON_P=(FLEET_STATE_READ_PANEL=1); ON_W=(FLEET_STATE_READ_WORKERS=1)
hint() { HINT=(FLEET_STATE_READ_NOW="$(now)" FLEET_STATE_READ_AFTER="${1:-0}"); }
last() { awk '$1 == "last_fallback" { print $3 }' "$STATE/read-$1" 2>/dev/null; }
same() { cmp -s "$2" "$3" || st_fail "$1" "$(diff "$2" "$3" | cat -v | head -8)"; }
# the first reads of a fixture do the readers' one-time stamps (@title_info, @wid,
# @fleet_id, the US byte's spelling); every leg below starts after them
prime() {
  hint; panel "$WORK/out/prime.p"; workers "$WORK/out/prime.w" ${ON_W[@]+"${ON_W[@]}"} ${HINT[@]+"${HINT[@]}"}
  settle
}
# a host started again is a new transport: the inventory learns the server's US
# byte once more (leg R, `learn`) — done here, so the legs count only their own
up() { host_up "$@"; settle; hint; workers "$WORK/out/learn" ${ON_W[@]+"${ON_W[@]}"} ${HINT[@]+"${HINT[@]}"}; }
fixture_up; host_up; settle; prime

# --- O: off is the old path ----------------------------------------------------------------
case " $LEGS " in *" O "*)
  ST_LEG=O
  hint
  panel "$WORK/out/o.p0"; workers "$WORK/out/o.w0"
  # a bin/ where the reader library cannot be sourced, and a snapshot and a
  # counters book that are FIFOs — to open either is to hang until the bound
  mkdir -p "$WORK/nolib"
  for f in "$BIN"/*; do ln -s "$f" "$WORK/nolib/${f##*/}"; done
  rm -f "$WORK/nolib/fleet-state-snapshot.sh"
  printf 'echo "the reader library was sourced with its switch off" >&2\nexit 97\n' > "$WORK/nolib/fleet-state-snapshot.sh"
  host_down
  mv "$STATE" "$STATE.kept"; mkdir -p "$STATE"; mkfifo "$STATE/snapshot" "$STATE/counters"
  ROWS_BIN="$WORK/nolib/tmux-dashboard-rows.sh" panel "$WORK/out/o.p1" ${HINT[@]+"${HINT[@]}"}
  READ_BIN="$WORK/nolib/fleet-control-read.sh" workers "$WORK/out/o.w1" ${HINT[@]+"${HINT[@]}"}
  same "the panel's frame with the switch off" "$WORK/out/o.p0" "$WORK/out/o.p1"
  same "the inventory with the switch off" "$WORK/out/o.w0" "$WORK/out/o.w1"
  # the switch on and a caller that says nothing (a person's `fleet ls`, an
  # operation's read): the same — only the panel's worker and the beat are served
  panel "$WORK/out/o.p2" ${ON_P[@]+"${ON_P[@]}"}; workers "$WORK/out/o.w2" ${ON_W[@]+"${ON_W[@]}"}
  same "the panel's frame, switch on, no hint" "$WORK/out/o.p0" "$WORK/out/o.p2"
  same "the inventory, switch on, no hint" "$WORK/out/o.w0" "$WORK/out/o.w2"
  # …and the one-window form, hinted or not
  capped 30 env ${ON_W[@]+"${ON_W[@]}"} ${HINT[@]+"${HINT[@]}"} bash "$READ" workers "$S" @1 > "$WORK/out/o.one" 2>/dev/null &
  onepid=$!
  i=0; while kill -0 "$onepid" 2>/dev/null && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  kill -0 "$onepid" 2>/dev/null && st_fail "a one-window read opened the snapshot (it hangs on the FIFO)"
  st_eq "a one-window read is tmux's own answer" "@1" "$(cut -f1 "$WORK/out/o.one")"
  [ ! -e "$STATE/read-panel" ] && [ ! -e "$STATE/read-workers" ] || st_fail "an unserved reader counted itself" "$(ls "$STATE")"
  rm -rf "$STATE"; mv "$STATE.kept" "$STATE"
  up
  st_ok "O: switch off — the reader library is never sourced and neither the snapshot nor the counters are opened (FIFOs in their place); the same for a caller that gives no hint and for the one-window read with the switch on"
  ;;
esac

# --- X: every field, both ways ---------------------------------------------------------------
case " $LEGS " in *" X "*)
  ST_LEG=X
  python3 - "$ROWS" "$READ" "$BIN" <<'PY' || st_fail "a format names a field its reader does not take from the snapshot"
import re, sys
sys.path.insert(0, sys.argv[3]); sys.dont_write_bytecode = True
import fleet_state_snapshot as snap
bad = 0
for path, pat, fn in ((sys.argv[1], r'^WFMT="(.*)"$', "rows_snap_v"), (sys.argv[2], r"^    (?:fmt|xfmt|cfmt|tfmt|pfmt)=\$'(.*)'$", "workers_snap_v"),
                      (sys.argv[2], r"^WORKERS_BUSY_FMT=\$'(.*)'$", "workers_snap_v")):
    text = open(path, encoding="utf-8").read()
    fmts = re.findall(pat, text, re.M)
    if not fmts:
        print("no format found in", path); bad = 1; continue
    names = set()
    for fmt in fmts:
        names |= set(re.findall(r"#\{(@?[a-z_]+)\}", fmt)) | set(re.findall(r"#\{\?(@[a-z_]+),", fmt))
    if path == sys.argv[2]:
        names.add("@repo")
    body = text[text.index(fn + "() {"):]
    cols = re.search(r"fleet_state_read_cols ((?:[^|]|\\\n)*?)\|\|", body).group(1).replace("\\\n", " ").split()
    for n in sorted(names):
        if n not in snap.FIELDS:
            print("%s: %s is not in the snapshot" % (fn, n)); bad = 1
        elif n not in cols:
            print("%s: %s is in the format and not in the reader's columns" % (fn, n)); bad = 1
sys.exit(bad)
PY
  settle; hint
  panel "$WORK/out/x.p0"; panel "$WORK/out/x.p1" ${ON_P[@]+"${ON_P[@]}"} ${HINT[@]+"${HINT[@]}"}
  same "the panel's frame, a window carrying every option" "$WORK/out/x.p0" "$WORK/out/x.p1"
  workers "$WORK/out/x.w0"; workers "$WORK/out/x.w1" ${ON_W[@]+"${ON_W[@]}"} ${HINT[@]+"${HINT[@]}"}
  same "the inventory, a window carrying every option" "$WORK/out/x.w0" "$WORK/out/x.w1"
  [ "$(cval "$STATE/read-panel" served)" -ge 1 ] || st_fail "the panel's read was not served" "$(counter "$STATE/read-panel")"
  [ "$(cval "$STATE/read-workers" served)" -ge 1 ] || st_fail "the inventory's read was not served" "$(counter "$STATE/read-workers")"
  # test rows listed (FLEET_ROWS_TEST=1, `fleet ls`): the other spelling of the name field
  panel "$WORK/out/x.t0" FLEET_ROWS_TEST=1; panel "$WORK/out/x.t1" FLEET_ROWS_TEST=1 ${ON_P[@]+"${ON_P[@]}"} ${HINT[@]+"${HINT[@]}"}
  same "the panel's frame with test rows listed" "$WORK/out/x.t0" "$WORK/out/x.t1"
  st_ok "X: every field the two formats name is in the snapshot and in its reader's columns; a window carrying all $(python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import fleet_state_snapshot as s; print(len(s.OPTIONS))' "$BIN") options (non-ASCII, a comma, a brace, a backslash) reads byte for byte the same from the snapshot and from tmux, both readers"
  ;;
esac

# --- H: the callers' hints, and the login's conf ------------------------------------------------
case " $LEGS " in *" H "*)
  ST_LEG=H
  settle
  # the login's own file is where a reader is turned on; the controller's adapter
  # runs with a scrubbed environment, so nothing but that file can reach it
  printf 'FLEET_STATE_READ_WORKERS=1\nFLEET_STATE_READ_PANEL=1\n' > "$WORK/conf/fleet.conf"
  b2=$(cval "$STATE/read-workers" served); b1=$(cval "$STATE/read-panel" served)
  python3 - "$BIN" "$WORK/conf" "$S" "$STATE" <<'PY' || st_fail "the callers' hints"
import importlib.util, os, sys, time
BIN, CONF, S, STATE = sys.argv[1:5]
sys.dont_write_bytecode = True
sys.path.insert(0, BIN)
import fleet_control
def check(what, ok):
    if not ok:
        print("FAIL: H: " + what); sys.exit(1)
def served():
    for line in open(os.path.join(STATE, "read-workers")):
        if line.startswith("served "):
            return int(line.split()[1])
    return 0
ctl = fleet_control.Control(conf_dir=CONF)
fleet = {"name": S, "fleet_id": "11111111-2222-3333-4444-555555555555", "agent": "claude", "repo": "acme/app", "repos": ["acme/app"]}
nudge = os.path.join(CONF, "global", "hub-nudge")
# no nudge file: nothing nudges this login — the snapshot's own rules alone
check("no nudge ⇒ AFTER 0", ctl.state_hints()["FLEET_STATE_READ_AFTER"] == "0")
open(nudge, "w").close()
base = int(time.time()) - 100
os.utime(nudge, ns=(base * 10**9 + 500_000_000,) * 2)
check("a nudge at .5 ⇒ its own second", ctl.state_hints()["FLEET_STATE_READ_AFTER"] == str(base))
os.utime(nudge, ns=(base * 10**9 + 985_000_000,) * 2)
check("a nudge 15 ms before the second ⇒ the next one (an mtime can trail the clock)", ctl.state_hints()["FLEET_STATE_READ_AFTER"] == str(base + 1))
check("the caller's clock rides along", abs(int(ctl.state_hints()["FLEET_STATE_READ_NOW"]) - time.time()) <= 2)
# who gets the hint: the beat's whole-list read, nobody else
real, seen = ctl.adapter, []
def spy(mode, *args, **kw):
    seen.append((args, kw.get("hints")))
    return real(mode, *args, **kw)
ctl.adapter = spy
n = served()
ctl.workers(fleet)                       # an operation's read (find_workers, target, a start's check)
ctl.workers(fleet, window="@1")          # the one-window form
check("an operation's read carries no hint", seen[0][1] is None and seen[1][1] is None)
check("an operation's read is not answered from the snapshot", served() == n)
out = ctl.workers(fleet, borrow=True)    # the beat's read, as cached() makes it
value = out.value if isinstance(out, fleet_control.Borrowed) else out
check("the beat's read carries the hint", len(seen) == 3 and seen[2][1] and "FLEET_STATE_READ_AFTER" in seen[2][1])
check("the beat's read was answered from the snapshot (the login's fleet.conf turned it on)", served() == n + 1)
live = ctl.workers(fleet)
strip = lambda ws: sorted((w.get("window_id"), w.get("key"), w.get("state"), w.get("identity"), w.get("name")) for w in ws["workers"])
check("…and lists the same workers as an operation's read", strip(value) == strip(live) and len(strip(live)) >= 5)
# a nudge this second: the beat's read is tmux's (behind)
os.utime(nudge, None)
ctl.workers(fleet, borrow=True)
check("a beat right after a nudge reads tmux", served() == n + 1)
os.unlink(nudge)
# the panel server: what it tells its worker
spec = importlib.util.spec_from_file_location("ps", os.path.join(BIN, "fleet-panel-server.py"))
ps = importlib.util.module_from_spec(spec); spec.loader.exec_module(ps)
class FV:
    def view_fleet(self, vid): return S
srv = ps.Server("v1", None, FV())
srv.sig_seen = None
check("no signals (no nudge file) ⇒ the producer is told nothing", srv.state_after() is None)
srv.sig_seen = (base * 10**9 + 985_000_000, "", False)
check("the nudge's second, +20 ms", srv.state_after() == base + 1)
class P:
    class stdout:
        @staticmethod
        def close(): pass
    @staticmethod
    def wait(timeout=None): return 0
    @staticmethod
    def kill(): pass
srv.probe = (P, bytearray(b"one"), 0.0, False); srv.probe_end(base + 50.4, True)
check("the probe answering something new moves it", srv.state_after() == base + 50)
srv.probe = (P, bytearray(b"one"), 0.0, False); srv.probe_end(base + 60.0, True)
check("the probe answering the same does not", srv.state_after() == base + 50)
srv.probe = (P, bytearray(b"two"), 0.0, False); srv.probe_end(base + 70.9, True)
check("a window changing does", srv.state_after() == base + 70)
# …handed to the producer's own process only: the worker's environment stays as it was
import fleet_view
class FV2(FV):
    ROWS_HINTS = {}
    def entries(self, *a, **k): return []
    def ui_lang(self): return "zh"
    def caches_export(self): return {}
srv2 = ps.Server("v1", None, FV2()); srv2.session = ""; srv2.after = base + 70
before = dict(os.environ); srv2.read_list()
check("the worker's environment carries no hint", dict(os.environ) == before)
check("the producer is handed both", sorted(srv2.fv.ROWS_HINTS) == ["FLEET_STATE_READ_AFTER", "FLEET_STATE_READ_NOW"] and srv2.fv.ROWS_HINTS["FLEET_STATE_READ_AFTER"] == str(base + 70))
check("fleet_view.produce passes its hints to the producer", "env.update(ROWS_HINTS)" in open(fleet_view.__file__).read())
PY
  # the panel's producer, the switch from the login's file alone (no variable)
  hint
  capped 30 env -u FLEET_SKIP_GLOBAL_CONF PATH="$WORK/clock:$PATH" FLEET_SESSION="$S" FLEET_ROWS_UNFOLD=1 FLEET_ROWS_COLS=1 FLEET_UI_LANG=zh \
    ${HINT[@]+"${HINT[@]}"} bash "$ROWS" --rows > "$WORK/out/h.p" 2>/dev/null || st_fail "a render exited $?"
  st_eq "the login's fleet.conf turns the panel's reader on" $((b1 + 1)) "$(cval "$STATE/read-panel" served)"
  panel "$WORK/out/h.p0"; same "…the same frame" "$WORK/out/h.p0" "$WORK/out/h.p"
  rm -f "$WORK/conf/fleet.conf"
  st_ok "H: the controller hints the beat's read only (an operation's read and the one-window form are tmux's), the panel server its worker — the nudge's second +20 ms, the probe's last change; FLEET_STATE_READ_PANEL=1 / FLEET_STATE_READ_WORKERS=1 in the login's \$FLEET_CONF_DIR/fleet.conf turn each reader on through its real caller"
  ;;
esac

# --- R: every reason to fall back --------------------------------------------------------------
case " $LEGS " in *" R "*)
  ST_LEG=R
  settle; hint
  panel "$WORK/out/r.p0"; workers "$WORK/out/r.w0"
  host_down                                  # nobody rewrites the file from here: each case is forged
  cp "$STATE/snapshot" "$WORK/out/snap.good"; cp "$STATE/counters" "$WORK/out/counters.good"
  cp "$STATE/read-workers.tmux" "$WORK/out/tmux.good"
  # forge <python edit of `s` (the snapshot's text) and `c` (the counters')> — a
  # snapshot that is whole, live and fresh NOW (this shell its writer), then the edit
  forge() {
    GOOD="$WORK/out/snap.good" CGOOD="$WORK/out/counters.good" OUT="$STATE" NOWS=$(now) PID=$$ python3 - "$1" <<'PY' || st_fail "forge"
import os, re, sys
s = open(os.environ["GOOD"], encoding="utf-8").read(); c = open(os.environ["CGOOD"]).read()
now = os.environ["NOWS"]
for key, val in (("heartbeat", now), ("read", now), ("writer", os.environ["PID"])):
    s = re.sub(r"(?m)^%s \d+$" % key, "%s %s" % (key, val), s)
c = re.sub(r"(?m)^last_compare \d+$", "last_compare " + now, c)
c = re.sub(r"(?m)^last_mismatch \d+$", "last_mismatch 0", c)
keep = True
exec(sys.argv[1])
out = os.environ["OUT"]
if s is None:
    try: os.unlink(out + "/snapshot")
    except OSError: pass
else:
    open(out + "/snapshot", "w", encoding="utf-8").write(s)
if c is None:
    try: os.unlink(out + "/counters")
    except OSError: pass
else:
    open(out + "/counters", "w").write(c)
PY
    cp "$WORK/out/tmux.good" "$STATE/read-workers.tmux"
  }
  # reason <name> <readers: pw|p|w> <forge edit> [VAR=value…] — forged, read by each
  # reader with its switch on: the old output, and the counter names the reason
  reason() {
    local name=$1 who=$2 edit=$3; shift 3
    forge "$edit"; hint
    [ -z "${REASON_PRE:-}" ] || eval "$REASON_PRE"
    case "$who" in *p*)
      panel "$WORK/out/r.p.$name" ${ON_P[@]+"${ON_P[@]}"} ${HINT[@]+"${HINT[@]}"} "$@"
      [ "$name" = locale ] || same "$name: the panel fell back to tmux's own answer" "$WORK/out/r.p0" "$WORK/out/r.p.$name"
      st_eq "$name: the panel's counter names the reason" "$name" "$(last panel)" ;;
    esac
    case "$who" in *w*)
      workers "$WORK/out/r.w.$name" ${ON_W[@]+"${ON_W[@]}"} ${HINT[@]+"${HINT[@]}"} "$@"
      same "$name: the inventory fell back to tmux's own answer" "$WORK/out/r.w0" "$WORK/out/r.w.$name"
      st_eq "$name: the inventory's counter names the reason" "$name" "$(last workers)" ;;
    esac
  }
  # the control: forged as it is, both are served — so each case below is its edit alone
  forge 'pass'; hint
  b1=$(cval "$STATE/read-panel" served); b2=$(cval "$STATE/read-workers" served)
  panel "$WORK/out/r.p.ok" ${ON_P[@]+"${ON_P[@]}"} ${HINT[@]+"${HINT[@]}"}
  workers "$WORK/out/r.w.ok" ${ON_W[@]+"${ON_W[@]}"} ${HINT[@]+"${HINT[@]}"}
  same "the forged snapshot serves the panel" "$WORK/out/r.p0" "$WORK/out/r.p.ok"
  same "the forged snapshot serves the inventory" "$WORK/out/r.w0" "$WORK/out/r.w.ok"
  st_eq "the forged snapshot was served (panel)" $((b1 + 1)) "$(cval "$STATE/read-panel" served)"
  st_eq "the forged snapshot was served (inventory)" $((b2 + 1)) "$(cval "$STATE/read-workers" served)"
  reason missing pw 's = None'
  reason torn pw 's = s[:s.rindex("end ")]'
  # …and a row one value short (the trailer and the count are right): refused, never an unbound index
  reason torn pw 'h, b = s.split("\nrows\n"); rows = b.split("\n"); rows[1] = rows[1][:rows[1].rindex("\x1f")]; s = h + "\nrows\n" + "\n".join(rows)'
  reason schema pw 's = s.replace("fleet-state 1", "fleet-state 2", 1)'
  reason fleet pw 's = re.sub(r"(?m)^fleet .*$", "fleet another", s, 1)'
  reason down pw 's = s.replace("status live", "status down", 1)'
  reason old pw 's = re.sub(r"(?m)^heartbeat \d+$", "heartbeat %d" % (int(now) - 16), s)'
  # a pid nothing holds: a child that already exited
  DEAD=$(sh -c 'echo $$'); export DEAD
  reason writer pw 's = re.sub(r"(?m)^writer \d+$", "writer " + os.environ["DEAD"], s)'
  # bash 3.2 has no clock: a caller that hands the adapter none is not answered
  # (the panel reads its own, off the perl it already runs)
  REASON_PRE='HINT=(FLEET_STATE_READ_NOW=soon FLEET_STATE_READ_AFTER=0)' reason clock w 'pass'
  reason unchecked pw 'c = None'
  reason unchecked pw 'c = re.sub(r"(?m)^last_compare \d+$", "last_compare %d" % (int(now) - 901), c)'
  reason mismatch pw 'c = re.sub(r"(?m)^last_mismatch \d+$", "last_mismatch %d" % (int(now) - 599), c)'
  # …and past the window (FLEET_STATE_READ_MISMATCH_SECS, 600) it is believed again
  forge 'c = re.sub(r"(?m)^last_mismatch \d+$", "last_mismatch %d" % (int(now) - 601), c)'; hint
  b1=$(cval "$STATE/read-panel" served)
  panel "$WORK/out/r.p.mm" ${ON_P[@]+"${ON_P[@]}"} ${HINT[@]+"${HINT[@]}"}
  st_eq "a mismatch older than the window no longer holds the reader off" $((b1 + 1)) "$(cval "$STATE/read-panel" served)"
  forge 'c = re.sub(r"(?m)^last_mismatch \d+$", "last_mismatch %d" % (int(now) - 30), c)'; hint
  panel "$WORK/out/r.p.mm2" ${ON_P[@]+"${ON_P[@]}"} ${HINT[@]+"${HINT[@]}"} FLEET_STATE_READ_MISMATCH_SECS=20
  st_eq "the window is the login's to set" $((b1 + 2)) "$(cval "$STATE/read-panel" served)"
  # the caller heard a change this second: a snapshot read in it may be from before
  REASON_PRE='HINT=(FLEET_STATE_READ_NOW="$(now)" FLEET_STATE_READ_AFTER="$(now)")' reason behind pw 'pass'
  reason slow pw 's = re.sub(r"(?m)^read \d+$", "read %d" % (int(now) - 91), s)'
  # a field its reader needs is not a column (an older service's file)
  reason field pw 'h, b = s.split("\nrows\n"); i = h.split("\nfields ")[1].split(" ").index("@claude_needs")
h = h.replace(" @claude_needs ", " ", 1)
rows = b.split("\n"); n = [j for j, l in enumerate(rows) if l.startswith("end ")][0]
rows[:n] = ["\x1f".join(v for k, v in enumerate(l.split("\x1f")) if k != i) for l in rows[:n]]
s = h + "\nrows\n" + "\n".join(rows)'
  # a value tmux would do arithmetic on, and not a plain whole number
  reason value pw 'h, b = s.split("\nrows\n"); i = h.split("\nfields ")[1].split(" ").index("@ctx_pct")
rows = b.split("\n")
for j, l in enumerate(rows):
    v = l.split("\x1f")
    if len(v) > i and v[i] == "30":
        v[i] = "030"; rows[j] = "\x1f".join(v)
s = h + "\nrows\n" + "\n".join(rows)'
  # a raw scratch with no @worktree: its key is cut from the pane's directory
  reason slow w 'h, b = s.split("\nrows\n"); f = h.split("\nfields ")[1].split(" "); i = f.index("@worktree"); k = f.index("@fleet_id")
rows = b.split("\n")
for j, l in enumerate(rows):
    v = l.split("\x1f")
    if len(v) > k and v[k].endswith("0002"):
        v[i] = ""; rows[j] = "\x1f".join(v)
s = h + "\nrows\n" + "\n".join(rows)'
  # how this server spells the US byte is not known for this transport yet
  forge 'pass'; hint; rm -f "$STATE/read-workers.tmux"
  workers "$WORK/out/r.w.learn" ${ON_W[@]+"${ON_W[@]}"} ${HINT[@]+"${HINT[@]}"}
  same "learn: the inventory fell back to tmux's own answer" "$WORK/out/r.w0" "$WORK/out/r.w.learn"
  st_eq "learn: the inventory's counter names the reason" learn "$(last workers)"
  [ -s "$STATE/read-workers.tmux" ] || st_fail "learn: the direct read did not learn the server's US byte"
  b2=$(cval "$STATE/read-workers" served)
  workers "$WORK/out/r.w.learnt" ${ON_W[@]+"${ON_W[@]}"} ${HINT[@]+"${HINT[@]}"}
  st_eq "learn: the next read is served" $((b2 + 1)) "$(cval "$STATE/read-workers" served)"
  same "learn: and is the same inventory" "$WORK/out/r.w0" "$WORK/out/r.w.learnt"
  cp "$STATE/read-workers.tmux" "$WORK/out/tmux.good"
  forge 'c = re.sub(r"(?m)^connects \d+$", "connects 99", c)'; hint
  workers "$WORK/out/r.w.learn2" ${ON_W[@]+"${ON_W[@]}"} ${HINT[@]+"${HINT[@]}"}
  st_eq "learn: a new transport (a tmux server restart) is learned again" learn "$(last workers)"
  # the panel in a locale that is not UTF-8: tmux prints `_` for a byte the snapshot holds
  forge 'pass'; hint
  capped 30 env PATH="$WORK/clock:$PATH" FLEET_SESSION="$S" FLEET_ROWS_UNFOLD=1 FLEET_ROWS_COLS=1 LANG=C LC_ALL=C \
    bash "$ROWS" --rows > "$WORK/out/r.p.c0" 2>/dev/null
  capped 30 env PATH="$WORK/clock:$PATH" FLEET_SESSION="$S" FLEET_ROWS_UNFOLD=1 FLEET_ROWS_COLS=1 LANG=C LC_ALL=C \
    ${ON_P[@]+"${ON_P[@]}"} ${HINT[@]+"${HINT[@]}"} bash "$ROWS" --rows > "$WORK/out/r.p.c1" 2>/dev/null
  same "locale: the panel fell back to tmux's own answer" "$WORK/out/r.p.c0" "$WORK/out/r.p.c1"
  st_eq "locale: the panel's counter names the reason" locale "$(last panel)"
  for r in missing torn schema fleet down old writer unchecked mismatch behind slow field value; do
    [ "$(cval "$STATE/read-panel" "why.$r")" -ge 1 ] || st_fail "the panel's counter holds no why.$r" "$(counter "$STATE/read-panel")"
    [ "$(cval "$STATE/read-workers" "why.$r")" -ge 1 ] || st_fail "the inventory's counter holds no why.$r" "$(counter "$STATE/read-workers")"
  done
  rm -f "$STATE/snapshot"
  up
  st_ok "R: missing · torn · schema · fleet · down · old · writer · clock · unchecked · mismatch · behind · slow · field · value · locale · learn — each reads tmux in the same call, prints what tmux prints, and state/<fleet>/read-<reader> names the reason (why.<reason>, last_fallback)"
  ;;
esac

# --- L: a change while the reader runs --------------------------------------------------------
case " $LEGS " in *" L "*)
  ST_LEG=L
  # change <what> <tmux words…>: the change, then — told the second it happened, as
  # the panel's worker and the beat are — both readers every 0.2 s for 1.6 s: each
  # answer is tmux's answer of that moment (a direct read before it and after it
  # agree, and the reader's equals them), whatever the snapshot has caught up with.
  # Then, the service having read past the change: served again, and still equal.
  change() {
    local what=$1 t i=0 ok=0; shift
    settle
    "$@" || st_fail "$what: the change itself failed"
    t=$(now)
    while [ "$i" -lt 8 ]; do
      i=$((i + 1))
      HINT=(FLEET_STATE_READ_NOW="$(now)" FLEET_STATE_READ_AFTER="$t")
      panel "$WORK/out/l.a"; workers "$WORK/out/l.wa"
      panel "$WORK/out/l.p" ${ON_P[@]+"${ON_P[@]}"} ${HINT[@]+"${HINT[@]}"}
      workers "$WORK/out/l.w" ${ON_W[@]+"${ON_W[@]}"} ${HINT[@]+"${HINT[@]}"}
      panel "$WORK/out/l.b"; workers "$WORK/out/l.wb"
      if cmp -s "$WORK/out/l.a" "$WORK/out/l.b" && cmp -s "$WORK/out/l.wa" "$WORK/out/l.wb"; then
        ok=$((ok + 1))
        same "$what: the panel printed an older table than a direct read (poll $i)" "$WORK/out/l.a" "$WORK/out/l.p"
        same "$what: the inventory printed an older table than a direct read (poll $i)" "$WORK/out/l.wa" "$WORK/out/l.w"
      fi
      sleep 0.2
    done
    [ "$ok" -ge 4 ] || st_fail "$what: the table never stood still between two direct reads"
    # served again once the service's own read is in a later second than the change
    i=0
    while :; do
      settle; hint "$t"
      b1=$(cval "$STATE/read-panel" served); b2=$(cval "$STATE/read-workers" served)
      panel "$WORK/out/l.p" ${ON_P[@]+"${ON_P[@]}"} ${HINT[@]+"${HINT[@]}"}
      workers "$WORK/out/l.w" ${ON_W[@]+"${ON_W[@]}"} ${HINT[@]+"${HINT[@]}"}
      [ "$(cval "$STATE/read-panel" served)" -gt "$b1" ] && [ "$(cval "$STATE/read-workers" served)" -gt "$b2" ] && break
      i=$((i + 1)); [ "$i" -lt 40 ] || st_fail "$what: never served again after the change" "$(counter "$STATE/read-panel"; counter "$STATE/read-workers")"
      sleep 0.3
    done
    panel "$WORK/out/l.a"; workers "$WORK/out/l.wa"
    same "$what: served again, the panel's frame" "$WORK/out/l.a" "$WORK/out/l.p"
    same "$what: served again, the inventory" "$WORK/out/l.wa" "$WORK/out/l.w"
  }
  bh=$(cval "$STATE/read-panel" why.behind)
  change "a state changed" tm set-option -w -t @1 @claude_state needs
  change "a window added" tm new-window -d -t "$S:" -n scratch-40 -c "$WORK" 'sleep 3000'
  NEW=$(tm list-windows -t "=$S" -F '#{window_id} #{window_name}' | awk '$2 == "scratch-40" { print $1 }')
  change "the new window stamped" tm set-option -w -t "$NEW" @raw 1 ';' set-option -w -t "$NEW" @worktree "$WORK/main-scratch-40" ';' \
    set-option -w -t "$NEW" @repo acme/app ';' set-option -w -t "$NEW" @claude_state working ';' set-option -w -t "$NEW" @fleet_id "${F}9"
  change "a window renamed" tm rename-window -t "$NEW" 'renamed 改名'
  change "a window closed" tm kill-window -t "$NEW"
  [ "$(cval "$STATE/read-panel" why.behind)" -gt "$bh" ] || st_fail "no read fell back as behind: the polls never met a snapshot from before the change" "$(counter "$STATE/read-panel")"
  st_ok "L: a state changed, a window added, stamped, renamed, closed — told the second of the change, neither reader ever printed an older table than a direct read of that moment (behind → tmux), and both were served again once the service had read past it"
  ;;
esac

# --- M: wrong but live -------------------------------------------------------------------------
case " $LEGS " in *" M "*)
  ST_LEG=M
  host_down; rm -f "$STATE/snapshot"
  up FLEET_STATE_COMPARE_SECS=7                  # one comparison stands; the next is 7 s away
  hint; panel "$WORK/out/m.before"; workers "$WORK/out/m.wbefore"
  sleep 1.5                                       # past the subscription's first push
  client=$(tm list-clients -F '#{client_name} #{client_control_mode}' | awk '$2 == 1 { print $1; exit }')
  [ -n "$client" ] || st_fail "no control client on the fixture server"
  tm refresh-client -t "$client" -B fleet-snap     # the subscription is gone: its events are dropped
  tm set-option -w -t @2 @task_line 'a change nobody was told about'
  t=$(now)
  panel "$WORK/out/m.after"; workers "$WORK/out/m.wafter"
  cmp -s "$WORK/out/m.before" "$WORK/out/m.after" && st_fail "fixture: the change does not show in the panel's frame"
  # told of the change (a state change nudges): never the wrong table
  HINT=(FLEET_STATE_READ_NOW="$(now)" FLEET_STATE_READ_AFTER="$t")
  panel "$WORK/out/m.p" ${ON_P[@]+"${ON_P[@]}"} ${HINT[@]+"${HINT[@]}"}
  workers "$WORK/out/m.w" ${ON_W[@]+"${ON_W[@]}"} ${HINT[@]+"${HINT[@]}"}
  same "M: a reader told of the change read tmux (panel)" "$WORK/out/m.after" "$WORK/out/m.p"
  same "M: a reader told of the change read tmux (inventory)" "$WORK/out/m.wafter" "$WORK/out/m.w"
  seen=''
  # not told (a change nothing signals): answered from the snapshot — the drop is
  # real, the file says live, and until the comparator looks nothing can know
  sleep 1.2; hint
  if [ "$(cval "$STATE/counters" mismatches)" = 0 ]; then
    panel "$WORK/out/m.p" ${ON_P[@]+"${ON_P[@]}"} ${HINT[@]+"${HINT[@]}"}
    if [ "$(cval "$STATE/counters" mismatches)" = 0 ] && [ "$(last panel)" != mismatch ]; then
      same "M: the drop is real — an untold reader is answered from the wrong snapshot until the comparison" "$WORK/out/m.before" "$WORK/out/m.p"
      seen=' (seen here: an untold reader was answered from the wrong snapshot until the comparison)'
    fi
  fi
  # the comparator's next look: a mismatch — and from then on the reader reads tmux
  i=0; until [ "$(cval "$STATE/counters" mismatches)" -ge 1 ]; do
    i=$((i + 1)); [ "$i" -lt 150 ] || st_fail "M: the comparator never recorded the mismatch" "$(cat "$STATE/counters")"; sleep 0.1
  done
  hint
  panel "$WORK/out/m.p" ${ON_P[@]+"${ON_P[@]}"} ${HINT[@]+"${HINT[@]}"}
  workers "$WORK/out/m.w" ${ON_W[@]+"${ON_W[@]}"} ${HINT[@]+"${HINT[@]}"}
  same "M: after the mismatch the panel reads tmux" "$WORK/out/m.after" "$WORK/out/m.p"
  same "M: after the mismatch the inventory reads tmux" "$WORK/out/m.wafter" "$WORK/out/m.w"
  st_eq "M: the panel's counter says mismatch" mismatch "$(last panel)"
  st_eq "M: the inventory's counter says mismatch" mismatch "$(last workers)"
  # repaired (the snapshot equals tmux again) and still not believed, for the window
  settle; hint
  b1=$(cval "$STATE/read-panel" served)
  panel "$WORK/out/m.p" ${ON_P[@]+"${ON_P[@]}"} ${HINT[@]+"${HINT[@]}"}
  st_eq "M: a repaired snapshot is not believed inside the window" "$b1 mismatch" "$(cval "$STATE/read-panel" served) $(last panel)"
  sleep 2; settle; hint
  panel "$WORK/out/m.p" ${ON_P[@]+"${ON_P[@]}"} ${HINT[@]+"${HINT[@]}"} FLEET_STATE_READ_MISMATCH_SECS=1
  st_eq "M: past the window it is served again" $((b1 + 1)) "$(cval "$STATE/read-panel" served)"
  same "M: …the right table" "$WORK/out/m.after" "$WORK/out/m.p"
  host_down; rm -f "$STATE/snapshot"
  # the book starts clean for the legs after this one (a mismatch holds readers off for 10 minutes)
  python3 - "$STATE/counters" <<'PY'
import re, sys
p = sys.argv[1]; c = open(p).read()
open(p, "w").write(re.sub(r"(?m)^last_mismatch \d+$", "last_mismatch 0", c))
PY
  up
  st_ok "M: wrong but live (subscription dropped, an option changed) — a reader told of the change reads tmux; the comparator's mismatch turns every reader to tmux at once, and a repaired snapshot is not believed again until FLEET_STATE_READ_MISMATCH_SECS has passed$seen"
  ;;
esac

# --- T: stale ------------------------------------------------------------------------------------
case " $LEGS " in *" T "*)
  ST_LEG=T
  settle
  kill -STOP "$HOST"                              # alive, frozen: the heartbeat stops, the pid answers
  tm set-option -w -t @1 @claude_state 'done'
  t=$(now)
  panel "$WORK/out/t.after"; workers "$WORK/out/t.wafter"
  timed() { local a; a=$(now); "$@"; [ $(( $(now) - a )) -le 6 ] || st_fail "T: a reader took $(( $(now) - a )) s on a stale snapshot"; }
  # told of the change: tmux's answer, at once
  HINT=(FLEET_STATE_READ_NOW="$(now)" FLEET_STATE_READ_AFTER="$t")
  timed panel "$WORK/out/t.p" ${ON_P[@]+"${ON_P[@]}"} ${HINT[@]+"${HINT[@]}"}
  timed workers "$WORK/out/t.w" ${ON_W[@]+"${ON_W[@]}"} ${HINT[@]+"${HINT[@]}"}
  same "T: a reader told of the change never answers from before it (panel)" "$WORK/out/t.after" "$WORK/out/t.p"
  same "T: a reader told of the change never answers from before it (inventory)" "$WORK/out/t.wafter" "$WORK/out/t.w"
  # not told: past the heartbeat's bound (15 s) the snapshot is `old`, whoever asks
  beat=$(awk '$1 == "heartbeat" { print $2 }' "$STATE/snapshot")
  while [ $(( $(now) - beat )) -le 16 ]; do sleep 0.5; done
  hint
  timed panel "$WORK/out/t.p" ${ON_P[@]+"${ON_P[@]}"} ${HINT[@]+"${HINT[@]}"}
  timed workers "$WORK/out/t.w" ${ON_W[@]+"${ON_W[@]}"} ${HINT[@]+"${HINT[@]}"}
  same "T: a frozen writer's snapshot is not served past the bound (panel)" "$WORK/out/t.after" "$WORK/out/t.p"
  same "T: a frozen writer's snapshot is not served past the bound (inventory)" "$WORK/out/t.wafter" "$WORK/out/t.w"
  st_eq "T: the panel's counter says old" old "$(last panel)"
  st_eq "T: the inventory's counter says old" old "$(last workers)"
  # killed: the writer's pid is gone — stale at once, a heartbeat forged fresh or not
  host_down
  python3 - "$STATE/snapshot" "$(now)" <<'PY'
import re, sys
p = sys.argv[1]; s = open(p, encoding="utf-8").read()
open(p, "w", encoding="utf-8").write(re.sub(r"(?m)^(heartbeat|read) \d+$", lambda m: "%s %s" % (m.group(1), sys.argv[2]), s))
PY
  hint
  timed panel "$WORK/out/t.p" ${ON_P[@]+"${ON_P[@]}"} ${HINT[@]+"${HINT[@]}"}
  timed workers "$WORK/out/t.w" ${ON_W[@]+"${ON_W[@]}"} ${HINT[@]+"${HINT[@]}"}
  same "T: a killed writer's snapshot is not served (panel)" "$WORK/out/t.after" "$WORK/out/t.p"
  st_eq "T: the panel's counter says writer" writer "$(last panel)"
  st_eq "T: the inventory's counter says writer" writer "$(last workers)"
  rm -f "$STATE/snapshot"; up
  st_ok "T: stale — a frozen writer: a reader told of the change reads tmux at once, any reader past the heartbeat's 15 s bound (old); a killed writer: at once (writer); no read took more than 6 s"
  ;;
esac

# --- F: the true process count -------------------------------------------------------------------
case " $LEGS " in *" F "*)
  ST_LEG=F
  settle; hint; panel "$WORK/out/f.o"; workers "$WORK/out/f.o"     # whatever the legs before left to stamp
  # one run, its pid delta (b − a − 2: the two probes' own), the least of N; a
  # reading over the budget is the run's own only when it repeats with the host
  # quiet before and after (collect-forks-selftest.sh's rule) — else it is reported
  one() {   # one panel|workers on|off
    hint
    case "$1:$2" in
      panel:on) panel "$WORK/out/f.o" ${ON_P[@]+"${ON_P[@]}"} ${HINT[@]+"${HINT[@]}"} ;;
      panel:off) panel "$WORK/out/f.o" ${HINT[@]+"${HINT[@]}"} ;;
      workers:on) capped 30 env ${ON_W[@]+"${ON_W[@]}"} ${HINT[@]+"${HINT[@]}"} bash "$READ" workers "$S" > "$WORK/out/f.o" 2>/dev/null ;;
      workers:off) capped 30 env ${HINT[@]+"${HINT[@]}"} bash "$READ" workers "$S" > "$WORK/out/f.o" 2>/dev/null ;;
    esac
  }
  # the harness around a run (capped.py, env, hint's date) is the same on and off:
  # measured once with nothing inside, and taken off every reading
  least() {   # least <tries> <cmd…> → $PROCS
    local n=$1 a b d i=0; shift; PROCS=''
    while [ "$i" -lt "$n" ]; do
      # (a render that just wrote a row's @title_info writes it again until the
      # snapshot holds it — a tmux each: every counted run starts from a settled one)
      i=$((i + 1)); settle; a=$(_st_pid); "$@"; b=$(_st_pid); d=$((b - a - 2))
      [ "$d" -gt 0 ] || continue
      if [ -z "$PROCS" ] || [ "$d" -lt "$PROCS" ]; then PROCS=$d; fi
    done
    [ -n "$PROCS" ]
  }
  nothing() { hint; capped 30 env true > "$WORK/out/f.n" 2>/dev/null; }
  # (4 here: hint's `$(date)` is two, python, and env exec'ing its command. A
  # busy host can only read it high, which would read a run LOW — so it is the
  # least of 15, and never more than that 4.)
  least 15 nothing || st_fail "F: no reading"; base=$PROCS
  [ "$base" -le 4 ] || base=4
  sure_over() {   # sure_over <max> <cmd…>: three bracketed readings over the budget
    local max=$1 a b d sure=0 i=0; shift
    while [ "$i" -lt 8 ] && [ "$sure" -lt 3 ]; do
      i=$((i + 1)); settle; st_proc_quiet || continue
      a=$(_st_pid); "$@"; b=$(_st_pid); d=$((b - a - 2 - base))
      [ "$d" -gt 0 ] || continue
      [ "$d" -gt "$max" ] || { PROCS=$((d + base)); return 1; }
      st_proc_quiet || continue
      sure=$((sure + 1))
    done
    [ "$sure" -ge 3 ]
  }
  note=''
  budget() {   # budget <reader> <on|off> <max> → $GOT
    least 7 one "$1" "$2" || st_fail "F: no reading"
    GOT=$((PROCS - base))
    [ "$GOT" -ge 1 ] || st_fail "F: one $1 read with the switch $2 read as $GOT processes: the harness's own count ($base) is wrong"
    if [ "$GOT" -le "$3" ]; then return 0; fi
    if sure_over "$3" one "$1" "$2"; then st_fail "F: one $1 read with the switch $2 is $GOT processes on a quiet host, budget $3"; fi
    GOT=$((PROCS - base))
    [ "$GOT" -le "$3" ] || note=" (the host is busy: the $1/$2 reading is an upper bound, not asserted)"
  }
  # this fixture (8 windows, one repo, nothing a frame pays extra for), /bin/bash
  # 3.2: a render is 5 processes (the shell, perl, tmux, the frame's words, sort)
  # and 4 served; a workers read 6 (the shell, the capture's subshell and its
  # tmux, the join's python and its list-clients, …) and 4 served — the capture
  # with a redirect is two processes on bash 3.2, and both go
  # — budgets one above each (another platform's bash and ps differ by one); that
  # the tmux client is GONE is held exactly, by the tripwire below
  P_OFF="${SRS_PANEL_OFF:-6}"; P_ON="${SRS_PANEL_ON:-5}"; W_OFF="${SRS_WORKERS_OFF:-7}"; W_ON="${SRS_WORKERS_ON:-5}"
  b1=$(cval "$STATE/read-panel" served); b2=$(cval "$STATE/read-workers" served)
  budget panel off "$P_OFF"; p_off=$GOT
  budget panel on "$P_ON"; p_on=$GOT
  budget workers off "$W_OFF"; w_off=$GOT
  budget workers on "$W_ON"; w_on=$GOT
  [ "$(cval "$STATE/read-panel" served)" -ge $((b1 + 7)) ] || st_fail "F: the counted panel renders were not served" "$(counter "$STATE/read-panel")"
  [ "$(cval "$STATE/read-workers" served)" -ge $((b2 + 7)) ] || st_fail "F: the counted workers reads were not served" "$(counter "$STATE/read-workers")"
  # no tmux client under a served read: a PATH where tmux is a tripwire
  mkdir -p "$WORK/trip"; printf '#!/bin/sh\necho "$*" >> "%s/trip.log"\nexec "%s/bin/tmux" "$@"\n' "$WORK" "$WORK" > "$WORK/trip/tmux"; chmod +x "$WORK/trip/tmux"
  settle; hint; : > "$WORK/trip.log"
  capped 30 env PATH="$WORK/trip:$WORK/clock:$PATH" FLEET_SESSION="$S" FLEET_ROWS_UNFOLD=1 FLEET_ROWS_COLS=1 FLEET_UI_LANG=zh \
    ${ON_P[@]+"${ON_P[@]}"} ${HINT[@]+"${HINT[@]}"} bash "$ROWS" --rows > "$WORK/out/f.p" 2>/dev/null
  st_eq "F: a served panel render starts no tmux" '' "$(cat "$WORK/trip.log")"
  : > "$WORK/trip.log"
  capped 30 env PATH="$WORK/trip:$PATH" ${ON_W[@]+"${ON_W[@]}"} ${HINT[@]+"${HINT[@]}"} bash "$READ" workers "$S" > "$WORK/out/f.w" 2>/dev/null
  st_eq "F: a served workers read starts one tmux — the park census' list-clients (who is watching: not a window's fact, not in the snapshot)" \
    1 "$(grep -c . "$WORK/trip.log")" "$(cat "$WORK/trip.log")"
  st_has "F: …and it is list-clients" "$(cat "$WORK/trip.log")" list-clients
  st_ok "F: true process count, switch off → on — one panel render $p_off → $p_on (budget $P_OFF → $P_ON), one workers read $w_off → $w_on (budget $W_OFF → $W_ON)$note; a served render starts no tmux, a served workers read one (the census' list-clients)"
  ;;
esac

printf 'fleet-state-snapshot-readers-selftest: all green\n'
