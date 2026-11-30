#!/bin/bash
# shellcheck disable=SC1010  # `done` here is a state word handed to mk(), not the keyword
# cfg-restart-reaped-selftest.sh — the hold on a session whose work is over
# (FLEET_CFG_RESTART_REAPED in bin/fleet-cfg-restart.sh, bin/fleet-held-lib.sh).
#
# A finished session whose ID has a final result on this machine, or whose task
# record is closed, is the reaper's: fleet_cfg_restart_why (bin/fleet-lib.sh)
# answers `reap` through fleet_cfg_work_over — bin/fleet_reap_policy.py
# completion-ready, bin/fleet_id.py status, and for a record
# bin/fleet_task_control.py closed → bin/fleet-task-record.sh get → the hub — and
# bin/fleet-cfg-restart.sh does nothing with that word. Nothing stamps the window,
# so it is judged every minute for as long as it stays open. The hold skips the
# judgement while everything that made the judge say `reap` is what it was. This
# test holds that it only ever skips a judgement that would have said `reap`
# again and written nothing:
#
#   D. differential — three identical fixtures (real tmux, one private socket
#      each): the old road (the setting 0; HELD_OLD_BIN=<another tree>/bin runs
#      that tree's script) · the hold on (1) · report. After EVERY tick the three
#      must agree on the tick's output and exit status, every option of every
#      window, the content of every file under the conf dir (but the holds' own),
#      every tmux command that is not a read, what was handed to fleet-migrate.sh
#      and every gh read. (The record read is what a held tick does not make: it
#      is counted apart.) The ticks: 1 seed · 2 nothing changed (the ID-result
#      windows, the closed-record windows and a Codex one are all skipped; a
#      record whose code is not written down yet and an open record are judged) ·
#      3 ONE input changed on each of six windows (a new turn · new words handed
#      over, work.json · a report pending, report.json · the ID's ledger written
#      to · another @task · an @issue appearing): none skipped, each left as the
#      old road leaves it · 4 nothing changed · 5 the release changing · 6 hold
#      files damaged · 7 the cap elapsing.
#   Z. off — with the setting 0 the tick leaves no hold file, no counter, no log.
#   C. conf — the setting is the login's own: read from $FLEET_CONF_DIR/fleet.conf;
#      and a login whose record directories are set but not exported is not held.
#   B. both — with FLEET_CFG_RESTART_JUDGED on as well, each hold keeps its own
#      files and counts, and a window both could speak for is skipped once.
#   M. mutations — report must be able to catch a WRONG hold, on a TASK window:
#      two copies of the tick, each with one input dropped from the proof (the
#      age of work.json · the @task), each on a fixture where that input moved:
#      report counts did_work and names it; the same copy at 1 really loses the
#      write; the true tick is not fooled.
#   U. un-keyed — a record the hub re-opens with nothing local to say so: the
#      hold cannot see it; report counts it (`verdict`), and the cap ends it.
#   P. budget — a held tick over N such windows costs a small constant.
#
# Real tmux on private sockets, fleet-migrate.sh / gh / the task record faked.
# Every tick runs under a kernel alarm; the tmux shim refuses past a call cap.
# Exit 0 = pass.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
. "$BIN/selftest-repo-fixture.sh"
st_need python3 tmux perl
st_real_tmux
OLD_BIN="${HELD_OLD_BIN:-$BIN}"
[ -f "$OLD_BIN/fleet-cfg-restart.sh" ] || st_fail "HELD_OLD_BIN=$OLD_BIN holds no fleet-cfg-restart.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/cfgreaped-selftest.XXXXXX")" || exit 2
WORK="$(cd "$WORK" && pwd -P)"
S=hjfleet
SOCKS=''
# shellcheck disable=SC2329  # the EXIT trap's
cleanup() { local s; for s in $SOCKS; do "$REAL_TMUX" -S "$s" kill-server 2>/dev/null; done; [ -n "${HELD_KEEP:-}" ] || rm -rf "$WORK"; }
trap cleanup EXIT INT TERM
unset TMUX TMUX_PANE CLAUDE_PROJECTS_DIR
export FLEET_SKIP_GLOBAL_CONF=1
ORIG_PATH=$PATH
NOW=$(date +%s); OLD=$((NOW - 3600))
TICK_SECS=150       # the kernel alarm on every tick
SHIM_CAP=6000       # tmux calls one fixture may make in its life

# a transcript with nothing in it, and one whose last call is a pending ScheduleWakeup
printf '{"timestamp":"2026-01-01T00:00:00.000Z","message":{"content":[{"type":"text","text":"hello"}]}}\n' > "$WORK/quiet.jsonl"
python3 - "$WORK/pending.jsonl" <<'PY'
import datetime, json, sys, time
t = datetime.datetime.fromtimestamp(time.time() - 30, datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%S.000Z')
with open(sys.argv[1], 'w') as f:
    f.write(json.dumps({'timestamp': t, 'message': {'content': [{'type': 'tool_use', 'id': 'u0', 'name': 'ScheduleWakeup',
            'input': {'delaySeconds': 3000, 'prompt': '/loop check CI'}}]}}) + '\n')
    f.write(json.dumps({'timestamp': t, 'toolUseResult': 'ok', 'message': {'content': [{'type': 'tool_result', 'tool_use_id': 'u0'}]}}) + '\n')
PY

# a second install directory holding the same files: a release rollover, and the
# place the mutated copies of the tick run from
farm() {   # <dir> → <dir>/bin, every file of $BIN linked
  mkdir -p "$1/bin" && ln -s "$BIN"/* "$1/bin/" || st_fail "could not link a second install at $1"
}
farm "$WORK/rel2"

# --- fixtures -----------------------------------------------------------------------
fid() { printf 'f1ee7000-0000-4000-8000-%012d' "$1"; }
sid() { printf '5e551000-0000-4000-8000-%012d' "$1"; }
D() { printf '%s/%s' "$WORK" "$1"; }
T() { local t=$1; shift; "$REAL_TMUX" -S "$(D "$t")/sock" "$@"; }
wid() { cat "$(D "$1")/wid.$2"; }
# inx <tag> <command…> — run inside the fixture's world and nowhere else
inx() {
  local t=$1 d; shift; d=$(D "$t")
  TMPDIR="$d/tmp" TMUX_TMPDIR="$d/tmp" HOME="$d/home" FLEET_CONF_DIR="$d/conf" FLEET_PS_CACHE_DIR="$d/ps" \
    FLEET_CC_PROJECTS_DIR="$d/projects" FLEET_CFG_RESTART_MIGRATE="$d/fake-migrate.sh" \
    FLEET_TASK_CLOSED_CMD="$d/path/task-closed" FLEET_ID_PUSH=0 SHIM_DIR="$d" PATH="$d/path:$ORIG_PATH" "$@"
}
# mk <tag> <name> <n> [<option> <value>]… — a finished session on an old
# configuration, NOT reopened today, no @loop, its own quiet transcript
mk() {
  local t=$1 nm=$2 n=$3 id d; shift 3; d=$(D "$t")
  id=$(T "$t" new-window -d -t "$S:" -n "$nm" -P -F '#{window_id}' 'sleep 900')
  printf '%s' "$id" > "$d/wid.$nm"
  T "$t" set-option -w -t "$id" @claude_state done \; set-option -w -t "$id" @claude_state_ts "$OLD" \; \
    set-option -w -t "$id" @agent_cfg bbbbbbbbbbbb \; set-option -w -t "$id" @agent_ver v1 \; \
    set-option -w -t "$id" @fleet_id "$(fid "$n")" \; set-option -w -t "$id" @cc_session_id "$(sid "$n")"
  while [ $# -ge 2 ]; do T "$t" set-option -w -t "$id" "$1" "$2"; shift 2; done
  cp "$WORK/quiet.jsonl" "$d/projects/p/$(sid "$n").jsonl"; touch -t 202601010000 "$d/projects/p/$(sid "$n").jsonl"
}
# over <tag> <n> — the session's ID has a final result on this machine
over() {
  local d; d=$(D "$1"); mkdir -p "$d/conf/ids"
  printf '{"ev":"opened","title":"t","id":"%s","seq":1,"ts":1}\n{"ev":"result","state":"succeeded","summary":"","id":"%s","seq":2,"ts":2}\n' \
    "$(fid "$2")" "$(fid "$2")" > "$d/conf/ids/$(fid "$2").ndjson"
  touch -t 202601010000 "$d/conf/ids/$(fid "$2").ndjson"
}
# closed <tag> <T> [nocode] — the hub's record of <T> is closed; its code is written down
closed() {
  local d; d=$(D "$1"); mkdir -p "$d/conf/ids"; : > "$d/closed.$2"
  [ -n "${3:-}" ] || printf '%s\tK%s\t\n' "$2" "${2#T}" >> "$d/conf/ids/task-codes.tsv"
}
# words <tag> <n> — new words were handed to the session: its gate's work.json
words() {
  local d; d="$(D "$1")/conf/session-gate/$(fid "$2")"; mkdir -p "$d"
  printf '{"token": "11111111-2222-4333-8444-555555555555", "task": "", "at": 1, "after_seq": 999, "attempt": 1}\n' > "$d/work.json"
}
# fx <tag> <window names…> — one fixture: its own server, conf, home, projects, fakes
fx() {
  local t=$1 d n=0 nm; shift; d=$(D "$t")
  mkdir -p "$d/conf/global" "$d/conf/logs" "$d/home" "$d/projects/p" "$d/path" "$d/tmp"
  fx_repo "$d/conf" "$S" acme/app FLEET_MAIN="$d/main"
  printf 'claude aaaaaaaaaaaa fleet=1\ncodex cccccccccccc fleet=1\nver v2\n' > "$d/conf/global/agent-cfg.expected"
  : > "$d/conf/global/cfg-restart.ledger"; : > "$d/migrate.log"; : > "$d/gh.log"; : > "$d/closed.log"; : > "$d/tmux.calls"
  printf '0\n' > "$d/tmux.n"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\n' "$d/migrate.log" > "$d/fake-migrate.sh"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\n[ ! -f "%s" ] || sleep 20\nexit 1\n' "$d/gh.log" "$d/gh.slow" > "$d/path/gh"
  # the record read: closed for a task with a file <fixture>/closed.<T>, open otherwise
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\nif [ -f "%s/closed.$1" ]; then printf "SUCCEEDED\\n"; exit 0; fi\nprintf "WAITING\\n"\nexit 1\n' "$d/closed.log" "$d" > "$d/path/task-closed"
  # the fixture's tmux: whatever socket the caller names, this fixture's; every
  # call logged; refused past the cap
  cat > "$d/path/tmux" <<EOF
#!/bin/bash
case "\${1:-}" in -L|-S) shift 2 ;; esac
n=0; read -r n < "$d/tmux.n" 2>/dev/null; n=\$(( \${n:-0} + 1 )); printf '%s\n' "\$n" > "$d/tmux.n"
[ "\$n" -le $SHIM_CAP ] || { printf 'tmux shim: more than $SHIM_CAP calls — refused\n' >&2; exit 99; }
printf '%s\n' "\$*" >> "$d/tmux.calls"
exec "$REAL_TMUX" -S "$d/sock" "\$@"
EOF
  chmod +x "$d/fake-migrate.sh" "$d/path/gh" "$d/path/task-closed" "$d/path/tmux"
  SOCKS="$SOCKS $d/sock"
  T "$t" -f /dev/null new-session -d -s "$S" -n home -x 200 -y 50 2>/dev/null || st_fail "could not start a private tmux server for fixture $t"
  for nm in "$@"; do
    n=$((n + 1))
    case "$nm" in
      codexw) mk "$t" "$nm" "$n" @cc_agent codex @task T31 ;;
      r1) mk "$t" "$nm" "$n" @task T21 ;;
      r2) mk "$t" "$nm" "$n" @task T22 ;;
      nocode) mk "$t" "$nm" "$n" @task T23 ;;
      wide) mk "$t" "$nm" "$n" @task T24 ;;
      open) mk "$t" "$nm" "$n" @task T29 ;;
      m1) mk "$t" "$nm" "$n" @task T41 ;;
      m2) mk "$t" "$nm" "$n" @task T42 ;;
      q*) mk "$t" "$nm" "$n" @task "T$((100 + n))" ;;
      *) mk "$t" "$nm" "$n" ;;
    esac
  done
}
# tick <tag> <bin> <setting> [VAR=value…] — one whole tick, under an alarm
tick() {
  local t=$1 bin=$2 mode=$3 d; shift 3; d=$(D "$t")
  : > "$d/tmux.calls"
  inx "$t" env FLEET_CFG_RESTART_MAX=9 ${mode:+FLEET_CFG_RESTART_REAPED=$mode} "$@" \
    perl -e 'alarm shift; exec @ARGV' "$TICK_SECS" bash "$bin/fleet-cfg-restart.sh" -- "$S" > "$d/out" 2>&1
  printf '%s\n' "$?" > "$d/rc"
}
# judged <tag> → the windows the judge was asked about in the last tick, by its own
# first read (the one line that names @reap_due), sorted
judged() {
  sed -n 's/^display-message -p -t \(@[0-9][0-9]*\) .*#{@reap_due}|#{@reap_seen}.*$/\1/p' "$(D "$1")/tmux.calls" | LC_ALL=C sort -u | tr '\n' ' '
}
was_judged() { case " $(judged "$1") " in *" $(wid "$1" "$2") "*) return 0 ;; esac; return 1; }
counter() { sed -n "s/^$2 //p" "$(D "$1")/conf/global/cfg-restart-reaped.held-report" 2>/dev/null; }
# capture <tag> → everything a tick left behind, epochs and the fixture's own path masked
capture() {
  local t=$1 d w f; d=$(D "$t")
  { printf '== rc %s\n== out\n' "$(cat "$d/rc")"; cat "$d/out"
    printf '== options\n'
    for w in $(T "$t" list-windows -t "=$S" -F '#{window_id}'); do
      printf -- '-- %s\n' "$w"; T "$t" show-options -w -t "$w" | LC_ALL=C sort
    done
    printf '== files\n'
    find "$d/conf" -type f | LC_ALL=C sort | while IFS= read -r f; do
      case "$f" in */global/cfg-restart*.held*|*/logs/held-report.log) continue ;; esac
      printf -- '-- %s\n' "$f"; cat "$f"
    done
    printf '== tmux writes\n'
    grep -Ev '^(list-windows|display-message|show-options|has-session|list-panes|list-clients|list-sessions|show-environment) ' "$d/tmux.calls"
    printf '== migrate\n'; LC_ALL=C sort "$d/migrate.log"
    printf '== gh\n'; cat "$d/gh.log"
  } 2>&1 | sed -E "s#$d#ROOT#g; s/[0-9]{9,}/N/g; s/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z/ISO/g"
}
settle() { sleep 0.6; }   # a reopen's fake migrate runs detached (tmux run-shell -b)
# same <what> <tag>… — the fixtures agree on everything a tick left
same() {
  local what=$1 a=$2 t; shift 2
  capture "$a" > "$WORK/cap.$a"
  for t in "$@"; do
    capture "$t" > "$WORK/cap.$t"
    if ! cmp -s "$WORK/cap.$a" "$WORK/cap.$t"; then
      diff "$WORK/cap.$a" "$WORK/cap.$t" | head -60 >&2
      st_fail "D: $what — fixture $t left something else than fixture $a (above: $a < > $t)"
    fi
  done
}

# every leg but the budget's (HELD_BUDGET_ONLY=1 runs that one alone, for a reading)
legs() {
WINS='i1 i2 i3 i4 r1 r2 nocode wide open codexw'
for t in O N R; do
  fx "$t" $WINS
  over "$t" 1; over "$t" 2; over "$t" 3; over "$t" 4
  closed "$t" T21; closed "$t" T22; closed "$t" T23 nocode; closed "$t" T24; closed "$t" T31; closed "$t" T25
  # `wide`: an ID with a ledger that says nothing yet, and a closed record
  printf '{"ev":"opened","title":"t","id":"%s","seq":1,"ts":1}\n' "$(fid 8)" > "$(D "$t")/conf/ids/$(fid 8).ndjson"
  touch -t 202601010000 "$(D "$t")/conf/ids/$(fid 8).ndjson"
done
REL1=${BIN%/*}; REL1=${REL1##*/}
NBIN=$BIN
reads() { wc -l < "$(D "$1")/closed.log" | tr -d ' '; }
round() {   # <what> [VAR=value…] — the same tick on all three, at once
  local what=$1 t; shift
  for t in O N R; do : > "$(D "$t")/closed.log"; done
  tick O "$OLD_BIN" '' "$@" & tick N "$NBIN" 1 "$@" & tick R "$NBIN" report "$@" & wait
  settle
  st_eq "D: $what — the old road's tick ended 0" 0 "$(cat "$(D O)/rc")"
  same "$what" O N R
  SK_N=$(counter N skipped); RAN_N=$(counter N ran); WS_R=$(counter R would_skip); RAN_R=$(counter R ran)
  ALL_O=$((ALL_O + $(judged O | wc -w)))
  st_eq "D: $what — report judged exactly the windows the old road judged" "$(judged O)" "$(judged R)"
  st_eq "D: $what — report would have skipped exactly what the hold has skipped so far" "${SK_N:-0}" "${WS_R:-0}"
  st_eq "D: $what — report counts every judgement the old road ran" "$ALL_O" "${RAN_R:-0}"
  st_eq "D: $what — judged + skipped is every judgement the old road ran" "$ALL_O" "$(( ${RAN_N:-0} + ${SK_N:-0} ))"
  st_eq "D: $what — report: no would-skip did work" 0 "$(counter R did_work)"
}
ALL_O=0
need_judged() { local what=$1 w; shift; for w in "$@"; do was_judged N "$w" || st_fail "D: $what — the hold skipped «${w}», whose input changed (judged: $(judged N))"; done; }
need_held() { local what=$1 w; shift; for w in "$@"; do ! was_judged N "$w" || st_fail "D: $what — «${w}» was judged again though nothing it rests on moved"; done; }

round "tick 1 (seed)"
st_eq "D: tick 1 — every finished window is judged, by both" "$(judged O)" "$(judged N)"
st_eq "D: tick 1 — ten of them" 10 "$(judged O | wc -w | tr -d ' ')"
st_has "D: tick 1 — the open record's session is reopened; the nine others are the reaper's" "$(cat "$WORK/cap.N")" "--cfg-stale --session $S --alert $(wid N open)"
round "tick 2 (nothing changed)"
need_held "tick 2" i1 i2 i3 i4 r1 r2 wide codexw
need_judged "tick 2" nocode
st_eq "D: tick 2 — eight skips counted" 8 "$(counter N skipped)"
st_eq "D: tick 2 — the old road read the hub for five closed records (and the open one), the hold for one" "6 2" "$(reads O) $(reads N)"
st_has "D: tick 2 — the record the hold still reads is the one whose code is not written down" "$(cat "$(D N)/closed.log")" "T23"
# 3. one input changes on each of six windows
for t in O N R; do
  d=$(D "$t")
  T "$t" set-option -w -t "$(wid "$t" i1)" @claude_state_ts "$((OLD + 60))"
  cat "$WORK/pending.jsonl" >> "$d/projects/p/$(sid 2).jsonl"; words "$t" 2
  mkdir -p "$d/conf/session-gate/$(fid 3)"
  printf '{"phase": "pending", "token": "11111111-2222-4333-8444-555555555555", "task": "", "at": 1}\n' > "$d/conf/session-gate/$(fid 3)/report.json"
  printf '{"ev":"reopened","attempt":2,"id":"%s","seq":3,"ts":3}\n' "$(fid 4)" >> "$d/conf/ids/$(fid 4).ndjson"
  T "$t" set-option -w -t "$(wid "$t" r1)" @task T25
  T "$t" set-option -w -t "$(wid "$t" r2)" @issue 77
done
round "tick 3 (one input changed on each of six windows)"
need_judged "tick 3" i1 i2 i3 i4 r1 r2
need_held "tick 3" wide codexw
c=$(cat "$WORK/cap.N")
optsof() { printf '%s\n' "$c" | awk -v w="-- $(wid N "$1")" '$0 == w { on = 1; next } /^(--|==) / { on = 0 } on'; }
st_has "D: tick 3 — new words handed over: its result no longer counts, the judge goes on and marks the Loop its transcript holds" "$(optsof i2)" "@loop \"kind=wakeup"
st_has "D: tick 3 — a report pending: not over any more — reopened, as the old road reopens it" "$c" "--cfg-stale --session $S --alert $(wid N i3)"
st_has "D: tick 3 — a new attempt on the ID's ledger: reopened" "$c" "--cfg-stale --session $S --alert $(wid N i4)"
st_has "D: tick 3 — the @issue's ticket is read first" "$c" "issue view 77"
st_has "D: tick 3 — the other @task's record is read" "$(cat "$(D N)/closed.log")" "T25"
st_ok "D: tick 3 — six windows, one changed input each: none skipped, each left as the old road leaves it"
round "tick 4 (nothing changed)"
need_held "tick 4" i1 r1 wide codexw
need_judged "tick 4" r2 nocode
NBIN="$WORK/rel2/bin"
skip_before=$(counter N skipped)
round "tick 5 (the release changed)"
need_judged "tick 5" i1 r1 wide codexw
st_eq "D: tick 5 — a new release's first tick skips nothing" "$skip_before" "$(counter N skipped)"
st_eq "D: tick 5 — the counter file names the new release" rel2 "$(counter N release)"
[ ! -d "$(D N)/conf/global/cfg-restart-reaped.held.$REL1" ] || st_fail "D: tick 5 — the old release's hold files were left behind"
round "tick 5b (nothing changed, the new release)"
need_held "tick 5b" i1 r1 wide codexw
for t in N R; do
  h="$(D "$t")/conf/global/cfg-restart-reaped.held.rel2"
  printf 'garbage\n' > "$h/$S.$(fid 1).key"                                   # not a key
  printf 'reap\n' > "$h/$S.$(fid 5).note"                                     # not the judge's word
  printf 'reap record\nextra\n' > "$h/$S.$(fid 8).note"                       # more than the judge wrote
  sed "s/^at .*/at $((NOW + 99999))/" "$h/$S.$(fid 10).key" > "$h/x" && mv "$h/x" "$h/$S.$(fid 10).key"     # judged in the future
done
round "tick 6 (four hold files damaged)"
need_judged "tick 6" i1 r1 wide codexw
sleep 2
round "tick 7 (the cap elapsed)" FLEET_CFG_RESTART_REAPED_SECS=1
need_judged "tick 7" i1 r1 wide codexw
[ ! -e "$(D R)/conf/logs/held-report.log" ] || st_fail "D: report wrote a did-work line: $(cat "$(D R)/conf/logs/held-report.log")"
printf 'differential: 8 ticks, old road %s judgements; the hold ran %s and skipped %s; report: would_skip %s, did_work %s\n' \
  "$ALL_O" "$(counter N ran)" "$(counter N skipped)" "$(counter R would_skip)" "$(counter R did_work)"
st_ok "D: old road · hold on · report — every tick's output, window options, files, tmux writes, reopens and gh reads agree"

# --- Z. off ---------------------------------------------------------------------------
if [ "$OLD_BIN" = "$BIN" ]; then
  [ -z "$(find "$(D O)/conf" -name '*held*' | head -1)" ] || st_fail "Z: with the setting 0 the tick left $(find "$(D O)/conf" -name '*held*' | head -3)"
  st_hasnt "Z: with the setting 0 the one scan reads no more columns" "$(grep '^list-windows' "$(D O)/tmux.calls")" "@cc_session_id"
  st_ok "Z: off — no hold file, no counter, no log, the scan it always made"
else
  printf 'note Z: HELD_OLD_BIN is another tree — leg Z is this tree'"'"'s and is not run\n'
fi

# --- C. conf --------------------------------------------------------------------------
fx Cc r1 r2; closed Cc T21; closed Cc T22
printf 'FLEET_CFG_RESTART_REAPED=1\n' > "$(D Cc)/conf/fleet.conf"
ctick() { : > "$(D Cc)/tmux.calls"; inx Cc env -u FLEET_SKIP_GLOBAL_CONF perl -e 'alarm shift; exec @ARGV' "$TICK_SECS" bash "$WORK/rel2/bin/fleet-cfg-restart.sh" -- "$S" >/dev/null 2>&1; }
ctick; st_eq "C: the first tick judges both" 2 "$(judged Cc | wc -w | tr -d ' ')"
ctick; st_eq "C: …the second, with the setting only in the login's fleet.conf, judges none" "" "$(judged Cc)"
st_eq "C: …and counts two skips" 2 "$(counter Cc skipped)"
# the record directories: a value this shell has and the judge's python would not
printf 'FLEET_CFG_RESTART_REAPED=1\nFLEET_ID_DIR=%s/conf/ids\n' "$(D Cc)" > "$(D Cc)/conf/fleet.conf"
ctick; st_eq "C: FLEET_ID_DIR set in a conf file but not exported: the shell and python may differ — judged, not held" 2 "$(judged Cc | wc -w | tr -d ' ')"
printf 'FLEET_CFG_RESTART_REAPED=0\n' > "$(D Cc)/conf/fleet.conf"
ctick; st_eq "C: 0 in the same file is the kill switch" 2 "$(judged Cc | wc -w | tr -d ' ')"
st_ok "C: the setting is the login's own fleet.conf; record directories the judge would not see are never trusted"

# --- B. both holds at once -------------------------------------------------------------------
# One judgement, one note: a window both holds could speak for (reopened today, its
# ID's work over) is the reaper's, and the two holds keep their counts apart.
fx Bb b1 b2 r1; over Bb 2; closed Bb T21
printf '%s %s\n%s %s\n' "$NOW" "$(fid 1)" "$NOW" "$(fid 2)" > "$(D Bb)/conf/global/cfg-restart.ledger"
tick Bb "$WORK/rel2/bin" 1 FLEET_CFG_RESTART_JUDGED=1
st_eq "B: the first tick judges all three" 3 "$(judged Bb | wc -w | tr -d ' ')"
tick Bb "$WORK/rel2/bin" 1 FLEET_CFG_RESTART_JUDGED=1
st_eq "B: the second judges none" "" "$(judged Bb)"
st_eq "B: the day-ledger hold counts its one window" 1 "$(sed -n 's/^skipped //p' "$(D Bb)/conf/global/cfg-restart.held-report")"
st_eq "B: the work-is-over hold counts its two — the one both could speak for among them" 2 "$(counter Bb skipped)"
st_eq "B: each counter file names its own tick's judgements" "3 3" "$(sed -n 's/^ran //p' "$(D Bb)/conf/global/cfg-restart.held-report") $(counter Bb ran)"
st_ok "B: both holds on — one note a judgement, two sets of counts"

# --- M. mutations: report must catch a wrong hold on a task window ------------------------
mutant() {
  local nm=$1; shift
  farm "$WORK/mut-$nm"; rm -f "$WORK/mut-$nm/bin/fleet-cfg-restart.sh"
  sed "$@" "$BIN/fleet-cfg-restart.sh" > "$WORK/mut-$nm/bin/fleet-cfg-restart.sh"
  ! cmp -s "$BIN/fleet-cfg-restart.sh" "$WORK/mut-$nm/bin/fleet-cfg-restart.sh" \
    || st_fail "M: the mutation «${nm}» no longer applies to fleet-cfg-restart.sh — rewrite it against the new text"
  bash -n "$WORK/mut-$nm/bin/fleet-cfg-restart.sh" || st_fail "M: the mutation «${nm}» is not a script any more"
}
# shellcheck disable=SC2016  # sed patterns over the script's own text
mutant words 's/^  for f in "\$RL" "\$RR" "\$RW"; do$/  for f in "$RL" "$RR"; do/'
# shellcheck disable=SC2016
mutant task 's/|\$iss|\$tsk|\${s_hub\[i\]}|\$IDLE|\$fl|/|$iss|${s_hub[i]}|$IDLE|$fl|/'
move() {
  local t=$1 d; d=$(D "$1")
  cat "$WORK/pending.jsonl" >> "$d/projects/p/$(sid 1).jsonl"
  case "$2" in
    words) words "$t" 1 ;;
    task) T "$t" set-option -w -t "$(wid "$t" m1)" @task T42 ;;      # another record, an OPEN one, already known here
  esac
}
wrote() { T "$1" display-message -p -t "$(wid "$1" m1)" '#{?#{@loop},@loop ,}'; }
for m in words task; do
  for run in "report mut-$m" "1 mut-$m" "report true" "1 true"; do
    mode=${run% *}; tree=${run#* }; t="M$m${mode%eport}${tree%%-*}"
    case "$tree" in true) mbin="$WORK/rel2/bin" ;; *) mbin="$WORK/$tree/bin" ;; esac
    fx "$t" m1 m2; closed "$t" T41; closed "$t" T42; rm -f "$(D "$t")/closed.T42"
    T "$t" set-option -w -t "$(wid "$t" m2)" @task T41
    if [ "$m" = words ]; then
      # task sessions whose ID has its result here, and words that came before it
      over "$t" 1; over "$t" 2; words "$t" 1
      sed 's/"after_seq": 999/"after_seq": 1/' "$(D "$t")/conf/session-gate/$(fid 1)/work.json" > "$(D "$t")/w" \
        && mv "$(D "$t")/w" "$(D "$t")/conf/session-gate/$(fid 1)/work.json"
      touch -t 202601010000 "$(D "$t")/conf/session-gate/$(fid 1)/work.json"
    fi
    printf '%s %s\n%s %s\n' "$NOW" "$(fid 1)" "$NOW" "$(fid 2)" > "$(D "$t")/conf/global/cfg-restart.ledger"   # both held by the day ledger: no reopen in the way
    tick "$t" "$mbin" "$mode"; move "$t" "$m"; tick "$t" "$mbin" "$mode"
    case "$run" in
      "report mut-"*)
        st_eq "M: «${m}» dropped from the proof, report: the wrong would-skip is counted" 1 "$(counter "$t" did_work)"
        st_eq "M: «${m}» …and the log names what the judge did: it wrote @loop, and it no longer said reap" \
          "tick=cfg-restart-reaped window=$(wid "$t" m1) what=@loop,verdict" "$(sed -E 's/^[0-9]+ //' "$(D "$t")/conf/logs/held-report.log")"
        st_eq "M: «${m}» …and report still let the judge write it" "@loop " "$(wrote "$t")" ;;
      "1 mut-"*)
        st_eq "M: «${m}» dropped from the proof, at 1: the write is really lost (the mutation is a real wrong hold)" "" "$(wrote "$t")" ;;
      "report true")
        st_eq "M: «${m}» moved, the true tick, report: nothing it would have skipped did work" 0 "$(counter "$t" did_work)"
        st_eq "M: «${m}» …the unchanged task window beside it is the only would-skip" 1 "$(counter "$t" would_skip)"
        st_eq "M: «${m}» …and the judge wrote" "@loop " "$(wrote "$t")" ;;
      "1 true")
        st_eq "M: «${m}» moved, the true tick at 1: the judge still wrote" "@loop " "$(wrote "$t")"
        st_eq "M: «${m}» …and only the unchanged window was skipped" 1 "$(counter "$t" skipped)" ;;
    esac
    "$REAL_TMUX" -S "$(D "$t")/sock" kill-server 2>/dev/null
  done
done
st_ok "M: two wrong holds on a task window (new words · another @task): report counts each and names it; the true tick never skips them"

# --- U. what nothing local says ---------------------------------------------------------------
# The hub re-opens a record (its work goes on elsewhere) and nothing on this
# machine moves: the judge would now go on past `reap`. The hold cannot see that.
for mode in report 1; do
  t="U$mode"; fx "$t" m1; closed "$t" T41
  printf '%s %s\n' "$NOW" "$(fid 1)" > "$(D "$t")/conf/global/cfg-restart.ledger"
  cp "$WORK/pending.jsonl" "$(D "$t")/projects/p/$(sid 1).jsonl"; touch -t 202601010000 "$(D "$t")/projects/p/$(sid 1).jsonl"
  tick "$t" "$WORK/rel2/bin" "$mode"
  rm -f "$(D "$t")/closed.T41"
  tick "$t" "$WORK/rel2/bin" "$mode"
  if [ "$mode" = report ]; then
    st_eq "U: a record re-opened with no local trace, report: counted" 1 "$(counter "$t" did_work)"
    st_has "U: …named: the judge no longer said reap" "$(cat "$(D "$t")/conf/logs/held-report.log")" "verdict"
  else
    st_eq "U: …at 1 it is held — the hold cannot see it" 1 "$(counter "$t" skipped)"
    sleep 2; tick "$t" "$WORK/rel2/bin" 1 FLEET_CFG_RESTART_REAPED_SECS=1
    st_eq "U: …until the cap: judged, and the Loop its transcript holds is marked" "@loop " "$(wrote "$t")"
  fi
  "$REAL_TMUX" -S "$(D "$t")/sock" kill-server 2>/dev/null
done
st_ok "U: a record re-opened elsewhere is the one thing not keyed — report counts it, the cap bounds it"
}
[ -n "${HELD_BUDGET_ONLY:-}" ] || legs

# --- P. budget --------------------------------------------------------------------------
names() { local i=0 o=''; while [ "$i" -lt "$1" ]; do o="$o q$i"; i=$((i + 1)); done; printf '%s' "$o"; }
# shellcheck disable=SC2046
fx P $(names 10)
i=1; while [ "$i" -le 25 ]; do closed P "T$((100 + i))"; i=$((i + 1)); done
ptick() { inx P env ${1:+FLEET_CFG_RESTART_REAPED=$1} perl -e 'alarm shift; exec @ARGV' "$TICK_SECS" bash "$BIN/fleet-cfg-restart.sh" --quiet -- "$S"; }
st_proc_count "${HELD_TRIES:-2}" ptick ''; before10=${ST_PROCS:-?}
ptick 1 >/dev/null 2>&1    # seed the holds
st_proc_budget 30 "${HELD_TRIES:-5}" ptick 1; v10=$?; held10=${ST_PROCS:-?}
i=10; while [ "$i" -lt 25 ]; do mk P "q$i" "$((i + 1))" @task "T$((101 + i))"; i=$((i + 1)); done
ptick 1 >/dev/null 2>&1
st_proc_budget 30 "${HELD_TRIES:-5}" ptick 1; v25=$?; held25=${ST_PROCS:-?}
s0=$(counter P skipped); ptick 1 >/dev/null 2>&1
st_eq "P: at 25 one tick skips every one of them" 25 "$(( $(counter P skipped) - s0 ))"
printf 'budget: one tick over 10 finished task windows whose record is closed — the old road at most %s processes, held at most %s; held over 25: at most %s (budget 30 whatever the number, subshells included)\n' \
  "$before10" "$held10" "$held25"
for v in "$v10:$held10:10" "$v25:$held25:25"; do
  case "${v%%:*}" in
    0) ;;
    1) v=${v#*:}; st_fail "P: a held tick over ${v#*:} such windows is ${v%%:*} processes on a quiet host (budget 30)" ;;
    *) printf 'note P: the host is busy (or the pid counter wrapped) — a count is over the budget of 30 with others'"'"' forks in it: reported, not asserted\n' ;;
  esac
done
st_ok "P: a held tick is a small constant, whatever the number of windows"

printf 'PASS %s\n' "${0##*/}"
