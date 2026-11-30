#!/bin/bash
# shellcheck disable=SC1010  # `done` here is a state word handed to mk(), not the keyword
# cfg-restart-held-selftest.sh — the hold on the reopen judge
# (FLEET_CFG_RESTART_JUDGED in bin/fleet-cfg-restart.sh, bin/fleet-held-lib.sh).
#
# A session reopened today that carries no @loop cannot be reopened again this
# tick, yet bin/fleet-cfg-restart.sh hands it to fleet_cfg_restart_why
# (bin/fleet-lib.sh) every minute — ~50 processes — because the judge may write a
# missing @loop back from its transcript (bin/fleet_loop_mark.py backfill). The
# hold skips that judgement while everything the judge's writes rest on is what it
# was when the judge last wrote nothing. This test holds that it only ever skips a
# judgement that would have done nothing:
#
#   D. differential — three identical fixtures (real tmux, one private socket
#      each, 17 windows), whole ticks: the old road (the setting 0; HELD_OLD_BIN=
#      <another tree>/bin runs that tree's script instead) · the hold on (1) ·
#      report. After EVERY tick the three must agree on the tick's output and exit
#      status, every option of every window, the content of every file under the
#      conf dir (but the hold's own), every tmux command that is not a read, what
#      was handed to fleet-migrate.sh, and every gh / task-record read. The ticks:
#        1 seed · 2 nothing changed (every judgement skipped) · 3 ONE input changed
#        on each of twelve windows (a new turn · @human_wait set · @loop appearing ·
#        the transcript written to · a new session id · the day rolling over · the
#        ledger entry removed · an @task · an @issue · the session id gone · the
#        transcript gone · working again): none of them skipped, each left exactly
#        as the old road leaves it · 4 nothing changed · 5 the expected version
#        changing · 6 the release changing · 7 hold files damaged six ways · 8 the
#        cap elapsing.
#      Which windows were judged is read off the tmux calls (the judge's own first
#      read), not off the hold's counters; the counters are then held to it.
#   Z. off — with the setting 0 the tick leaves no hold file, no counter, no log,
#      and its one scan reads the columns it always read.
#   C. conf — the setting is the login's own: read from $FLEET_CONF_DIR/fleet.conf.
#   K. boxed — a tick cut by its time box (TERM to the group, as fleet_timebox in
#      bin/fleet-reconcile-tick.sh does) still writes what it counted.
#   T. tasks — the three reasons a tick cannot reopen a window, on finished TASK
#      sessions with an open record (the day ledger holds it · handed over less
#      than the idle span ago · this tick's reopens used up), --quiet ticks, old
#      road · hold · report: skipped, and everything left as the old road leaves
#      it but the record reads the hold does not make; the counter file says why
#      each judgement that was not skipped was not (refused.<reason>).
#   M. mutations — report must be able to catch a WRONG hold. Three copies of the
#      tick, each with one input dropped from the proof (the transcript's age · the
#      session id · the person mid-step), each on a fixture where that input moved:
#      in report the counter says did_work and the log names what the judge wrote;
#      with the same copy at 1 the write is really lost; the true tick on the same
#      fixtures skips nothing it should not and reports did_work 0.
#   L. lint — everything fleet_cfg_restart_why calls is pinned by name: a judge
#      that reads or writes something new reds here until the hold keys it or
#      refuses for it.
#   P. budget — a held tick over N unchanged reopened-today windows costs a small
#      constant and nothing a window (st_proc_budget, bin/selftest-lib.sh).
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
WORK="$(mktemp -d "${TMPDIR:-/tmp}/cfgheld-selftest.XXXXXX")" || exit 2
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
    FLEET_TASK_CLOSED_CMD="$d/path/task-closed" SHIM_DIR="$d" PATH="$d/path:$ORIG_PATH" "$@"
}
# mk <tag> <name> <n> [<option> <value>]… — a finished session on an old
# configuration, reopened today, no @loop, its own quiet transcript
mk() {
  local t=$1 nm=$2 n=$3 id d; shift 3; d=$(D "$t")
  id=$(T "$t" new-window -d -t "$S:" -n "$nm" -P -F '#{window_id}' 'sleep 900')
  printf '%s' "$id" > "$d/wid.$nm"
  T "$t" set-option -w -t "$id" @claude_state done \; set-option -w -t "$id" @claude_state_ts "$OLD" \; \
    set-option -w -t "$id" @agent_cfg bbbbbbbbbbbb \; set-option -w -t "$id" @agent_ver v1 \; \
    set-option -w -t "$id" @fleet_id "$(fid "$n")" \; set-option -w -t "$id" @cc_session_id "$(sid "$n")"
  while [ $# -ge 2 ]; do T "$t" set-option -w -t "$id" "$1" "$2"; shift 2; done
  cp "$WORK/quiet.jsonl" "$d/projects/p/$(sid "$n").jsonl"; touch -t 202601010000 "$d/projects/p/$(sid "$n").jsonl"
  printf '%s %s\n' "$NOW" "$(fid "$n")" >> "$d/conf/global/cfg-restart.ledger"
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
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\nprintf "WAITING\\n"\nexit 1\n' "$d/closed.log" > "$d/path/task-closed"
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
      codexw) mk "$t" "$nm" "$n" @cc_agent codex ;;
      *) mk "$t" "$nm" "$n" ;;
    esac
  done
}
# tick <tag> <bin> <setting> [VAR=value…] — one whole tick, under an alarm
tick() {
  local t=$1 bin=$2 mode=$3 d; shift 3; d=$(D "$t")
  : > "$d/tmux.calls"
  inx "$t" env FLEET_CFG_RESTART_MAX=2 ${mode:+FLEET_CFG_RESTART_JUDGED=$mode} "$@" \
    perl -e 'alarm shift; exec @ARGV' "$TICK_SECS" bash "$bin/fleet-cfg-restart.sh" ${TICK_QUIET:+--quiet} -- "$S" > "$d/out" 2>&1
  printf '%s\n' "$?" > "$d/rc"
}
TICK_QUIET=''
# coded <tag> <T>… — the login has these records' codes written down (ids/task-codes.tsv)
coded() {
  local d t; d="$(D "$1")/conf/ids"; shift; mkdir -p "$d"
  for t in "$@"; do printf '%s\tK%s\t\n' "$t" "${t#T}" >> "$d/task-codes.tsv"; done
}
reads() { wc -l < "$(D "$1")/closed.log" | tr -d ' '; }
# judged <tag> → the windows the judge was asked about in the last tick, by its own
# first read (the one line that names @reap_due), sorted
judged() {
  sed -n 's/^display-message -p -t \(@[0-9][0-9]*\) .*#{@reap_due}|#{@reap_seen}.*$/\1/p' "$(D "$1")/tmux.calls" | LC_ALL=C sort -u | tr '\n' ' '
}
was_judged() { case " $(judged "$1") " in *" $(wid "$1" "$2") "*) return 0 ;; esac; return 1; }
counter() { sed -n "s/^$2 //p" "$(D "$1")/conf/global/cfg-restart.held-report" 2>/dev/null; }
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
      case "$f" in */global/cfg-restart.held*|*/logs/held-report.log) continue ;; esac
      printf -- '-- %s\n' "$f"; cat "$f"
    done
    printf '== tmux writes\n'
    grep -Ev '^(list-windows|display-message|show-options|has-session|list-panes|list-clients|list-sessions|show-environment) ' "$d/tmux.calls"
    printf '== migrate\n'; LC_ALL=C sort "$d/migrate.log"
    printf '== gh\n'; cat "$d/gh.log"
    [ -n "${CAP_NO_RECORD:-}" ] || { printf '== task record\n'; cat "$d/closed.log"; }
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
WINS='u1 u2 u3 turn human loopset trans sid day gone task issue nosid tgone work codexw'
for t in O N R; do fx "$t" $WINS; done
st_eq "the three fixtures hold the same windows" "$(T O list-windows -t "=$S" -F '#{window_id} #{window_name}')" \
  "$(T N list-windows -t "=$S" -F '#{window_id} #{window_name}')"
REL1=${BIN%/*}; REL1=${REL1##*/}
NBIN=$BIN
round() {   # <what> [VAR=value…] — the same tick on all three, at once
  local what=$1; shift
  tick O "$OLD_BIN" '' "$@" & tick N "$NBIN" 1 "$@" & tick R "$NBIN" report "$@" & wait
  settle
  st_eq "D: $what — the old road's tick ended 0" 0 "$(cat "$(D O)/rc")"
  same "$what" O N R
  # the hold's own books, against what tmux saw
  SK_N=$(counter N skipped); RAN_N=$(counter N ran); WS_R=$(counter R would_skip); RAN_R=$(counter R ran)
  ALL_O=$((ALL_O + $(judged O | wc -w)))
  st_eq "D: $what — report judged exactly the windows the old road judged" "$(judged O)" "$(judged R)"
  st_eq "D: $what — report would have skipped exactly what the hold has skipped so far" "${SK_N:-0}" "${WS_R:-0}"
  st_eq "D: $what — report counts every judgement the old road ran" "$ALL_O" "${RAN_R:-0}"
  st_eq "D: $what — judged + skipped is every judgement the old road ran" "$ALL_O" "$(( ${RAN_N:-0} + ${SK_N:-0} ))"
  st_eq "D: $what — the hold's «ran» is what tmux saw it judge" "$((RAN_SEEN += $(judged N | wc -w)))" "${RAN_N:-0}"
  st_eq "D: $what — report: no would-skip did work" 0 "$(counter R did_work)"
}
ALL_O=0; RAN_SEEN=0
need_judged() { local what=$1 w; shift; for w in "$@"; do was_judged N "$w" || st_fail "D: $what — the hold skipped «${w}», whose input changed (judged: $(judged N))"; done; }
need_held() { local what=$1 w; shift; for w in "$@"; do ! was_judged N "$w" || st_fail "D: $what — «${w}» was judged again though nothing it rests on moved"; done; }

# 1. seed: nothing is held yet
round "tick 1 (seed)"
st_eq "D: tick 1 — the old road judges every reopened-today window with no @loop" 15 "$(judged O | wc -w | tr -d ' ')"
st_eq "D: tick 1 — and so does the hold, the first time" "$(judged O)" "$(judged N)"
# 2. nothing changed: nothing is judged
round "tick 2 (nothing changed)"
st_eq "D: tick 2 — nothing changed, the old road judges all 15 again" 15 "$(judged O | wc -w | tr -d ' ')"
st_eq "D: tick 2 — and the hold judges none" "" "$(judged N)"
st_eq "D: tick 2 — fifteen skips counted" 15 "$(counter N skipped)"
# 3. one input changes on each of twelve windows
HNOW=$(date +%s)
for t in O N R; do
  d=$(D "$t")
  T "$t" set-option -w -t "$(wid "$t" turn)" @claude_state_ts "$((OLD + 60))"
  T "$t" set-option -w -t "$(wid "$t" human)" @human_wait "$HNOW"
  T "$t" set-option -w -t "$(wid "$t" loopset)" @loop 'kind=wakeup next=1 ttl=0'
  cat "$WORK/pending.jsonl" >> "$d/projects/p/$(sid 7).jsonl"
  cp "$WORK/pending.jsonl" "$d/projects/p/$(sid 99).jsonl"; touch -t 202601010000 "$d/projects/p/$(sid 99).jsonl"
  T "$t" set-option -w -t "$(wid "$t" sid)" @cc_session_id "$(sid 99)"
  awk -v day="$(fid 9)" -v gone="$(fid 10)" -v old="$((NOW - 86400 - 100))" \
    '$2 == gone { next } $2 == day { $1 = old } { print }' "$d/conf/global/cfg-restart.ledger" > "$d/ledger.new" \
    && mv "$d/ledger.new" "$d/conf/global/cfg-restart.ledger"
  T "$t" set-option -w -t "$(wid "$t" task)" @task T12
  T "$t" set-option -w -t "$(wid "$t" issue)" @issue 77
  T "$t" set-option -wu -t "$(wid "$t" nosid)" @cc_session_id
  rm -f "$d/projects/p/$(sid 14).jsonl"
  T "$t" set-option -w -t "$(wid "$t" work)" @claude_state working
done
round "tick 3 (one input changed on each of twelve windows)"
need_judged "tick 3" turn human trans sid day gone task issue nosid tgone
need_held "tick 3" u1 u2 u3
c=$(cat "$WORK/cap.N")
optsof() { printf '%s\n' "$c" | awk -v w="-- $(wid N "$1")" '$0 == w { on = 1; next } /^(--|==) / { on = 0 } on'; }
st_has "D: tick 3 — the transcript written to: its Loop is marked, as the old road marks it" "$(optsof trans)" "@loop \"kind=wakeup"
st_has "D: tick 3 — the new session id: ITS transcript's Loop is marked" "$(optsof sid)" "@loop \"kind=wakeup"
st_has "D: tick 3 — the person mid-step is noted" "$c" "\"hold\": \"reopen\", \"session\": \"$S\", \"wid\": \"$(wid N human)\", \"why\": \"human:report\""
st_has "D: tick 3 — …and stamped" "$(optsof human)" "@human_hold_reopen N"
st_has "D: tick 3 — the day rolled over: reopened" "$c" "--cfg-stale --session $S --alert $(wid N day)"
st_has "D: tick 3 — the ledger entry gone: reopened" "$c" "--cfg-stale --session $S --alert $(wid N gone)"
st_has "D: tick 3 — the @task's record is read" "$c" "T12"
st_has "D: tick 3 — the @issue's ticket is read" "$c" "issue view 77"
st_ok "D: tick 3 — twelve windows, one changed input each: none skipped, each left as the old road leaves it"
# 4. nothing changed again: the windows whose judge wrote nothing at tick 3 are held again
round "tick 4 (nothing changed)"
need_held "tick 4" u1 u2 u3 turn
need_judged "tick 4" human task issue nosid tgone
# (`day` and `gone` were reopened at tick 3 and are booked again: the judgement of
# tick 1 still stands for them — nothing it rested on has moved)
need_held "tick 4" day gone
# 5. the expected version moves: every hold is void
for t in O N R; do printf 'claude aaaaaaaaaaaa fleet=1\ncodex cccccccccccc fleet=1\nver v3\n' > "$(D "$t")/conf/global/agent-cfg.expected"; done
round "tick 5 (the expected version changed)"
need_judged "tick 5" u1 u2 u3 turn day gone
# 6. a new release: the same files under another install directory's name
NBIN="$WORK/rel2/bin"
skip_before=$(counter N skipped)
round "tick 6 (the release changed)"
need_judged "tick 6" u1 u2 u3 turn day gone
st_eq "D: tick 6 — a new release's first tick skips nothing" "$skip_before" "$(counter N skipped)"
st_eq "D: tick 6 — the counter file names the new release" rel2 "$(counter N release)"
[ ! -d "$(D N)/conf/global/cfg-restart.held.$REL1" ] || st_fail "D: tick 6 — the old release's hold files were left behind"
[ -d "$(D N)/conf/global/cfg-restart.held.rel2" ] || st_fail "D: tick 6 — the new release has no hold directory"
round "tick 6b (nothing changed, the new release)"
need_held "tick 6b" u1 u2 u3 turn day gone
# 7. hold files damaged
for t in N R; do
  h="$(D "$t")/conf/global/cfg-restart.held.rel2"
  printf 'garbage\n' > "$h/$S.$(fid 1).key"                                   # not a key
  : > "$h/$S.$(fid 2).note"                                                   # the judge's word gone
  printf 'extra\n' >> "$h/$S.$(fid 3).note"                                   # more than the judge wrote
  rm -f "$h/$S.$(fid 4).key"                                                  # missing
  sed "s/^at .*/at $((NOW + 99999))/" "$h/$S.$(fid 9).key" > "$h/x" && mv "$h/x" "$h/$S.$(fid 9).key"       # judged in the future
  printf 'skip none\ntranscript /x\nend\nsomething else\n' > "$h/$S.$(fid 10).note"                           # not the tick's word under the judge's
done
round "tick 7 (six hold files damaged)"
need_judged "tick 7" u1 u2 u3 turn day gone
# 8. the cap
sleep 2
round "tick 8 (the cap elapsed)" FLEET_CFG_RESTART_JUDGED_SECS=1
need_judged "tick 8" u1 u2 u3 turn day gone
[ "$(counter N skipped)" -gt "$skip_before" ] || st_fail "D: no skip was counted after the release change"
[ "$(counter N first)" -lt "$(counter N last)" ] || st_fail "D: the counter file's first / last do not span the run"
[ ! -e "$(D R)/conf/logs/held-report.log" ] || st_fail "D: report wrote a did-work line: $(cat "$(D R)/conf/logs/held-report.log")"
printf 'differential: 10 ticks, old road %s judgements; the hold ran %s and skipped %s; report: would_skip %s, did_work %s\n' \
  "$ALL_O" "$(counter N ran)" "$(counter N skipped)" "$(counter R would_skip)" "$(counter R did_work)"
st_ok "D: old road · hold on · report — every tick's output, window options, files, tmux writes, reopens and outside reads agree"

# --- Z. off ---------------------------------------------------------------------------
if [ "$OLD_BIN" = "$BIN" ]; then
  [ -z "$(find "$(D O)/conf" -name '*held*' | head -1)" ] || st_fail "Z: with the setting 0 the tick left $(find "$(D O)/conf" -name '*held*' | head -3)"
  st_hasnt "Z: with the setting 0 the one scan reads no more columns" "$(grep '^list-windows' "$(D O)/tmux.calls")" "@cc_session_id"
  st_ok "Z: off — no hold file, no counter, no log, the scan it always made"
else
  printf 'note Z: HELD_OLD_BIN is another tree — its tick knows no hold; leg Z is this tree'"'"'s and is not run\n'
fi

# --- C. conf --------------------------------------------------------------------------
fx Cc a1 a2
printf 'FLEET_CFG_RESTART_JUDGED=1\n' > "$(D Cc)/conf/fleet.conf"
ctick() { : > "$(D Cc)/tmux.calls"; inx Cc env -u FLEET_SKIP_GLOBAL_CONF perl -e 'alarm shift; exec @ARGV' "$TICK_SECS" bash "$WORK/rel2/bin/fleet-cfg-restart.sh" -- "$S" >/dev/null 2>&1; }
ctick; st_eq "C: the first tick judges both" 2 "$(judged Cc | wc -w | tr -d ' ')"
ctick; st_eq "C: …the second, with the setting only in the login's fleet.conf, judges none" "" "$(judged Cc)"
st_eq "C: …and counts two skips" 2 "$(counter Cc skipped)"
printf 'FLEET_CFG_RESTART_JUDGED=0\n' > "$(D Cc)/conf/fleet.conf"
ctick; st_eq "C: 0 in the same file is the kill switch" 2 "$(judged Cc | wc -w | tr -d ' ')"
st_ok "C: the setting is the login's own fleet.conf"

# --- K. a boxed tick -------------------------------------------------------------------
# fleet-reconcile-tick.sh runs this script under fleet_timebox: past its budget the
# whole process group gets TERM, then KILL. What the tick counted before that must
# not be lost — a login whose ticks are always cut would read zero for ever.
fx K k1 k2
T K set-option -w -t "$(wid K k2)" @issue 5
tick K "$WORK/rel2/bin" 1
: > "$(D K)/gh.slow"          # from now on the ticket read of k2 hangs
inx K env FLEET_CFG_RESTART_JUDGED=1 perl -e 'setpgrp(0, 0); open(F, ">", shift) and print(F $$) and close(F); alarm shift; exec @ARGV' \
  "$(D K)/tick.pid" "$TICK_SECS" bash "$WORK/rel2/bin/fleet-cfg-restart.sh" -- "$S" >/dev/null 2>&1 &
kjob=$!
i=0; while [ "$i" -lt 100 ] && ! grep -q 'issue view 5' "$(D K)/gh.log"; do sleep 0.1; i=$((i + 1)); done
sleep 0.3
i=0; while [ "$i" -lt 100 ] && [ "$(grep -c 'issue view 5' "$(D K)/gh.log")" -lt 2 ]; do sleep 0.1; i=$((i + 1)); done
kpid=$(cat "$(D K)/tick.pid" 2>/dev/null); case "$kpid" in ''|*[!0-9]*) st_fail "K: the boxed tick never started" ;; esac
kill -TERM -"$kpid" 2>/dev/null; wait "$kjob" 2>/dev/null
st_eq "K: a tick cut by TERM while judging its second window still wrote the skip of its first" 1 "$(counter K skipped)"
st_eq "K: …and the judgement it had started" 3 "$(counter K ran)"
rm -f "$(D K)/gh.slow"
st_ok "K: a boxed tick keeps its counts"

# --- M. mutations: report must catch a wrong hold --------------------------------------
# mutant <name> <sed script>… — a copy of the tick with one input dropped from the proof
mutant() {
  local nm=$1; shift
  farm "$WORK/mut-$nm"; rm -f "$WORK/mut-$nm/bin/fleet-cfg-restart.sh"
  sed "$@" "$BIN/fleet-cfg-restart.sh" > "$WORK/mut-$nm/bin/fleet-cfg-restart.sh"
  ! cmp -s "$BIN/fleet-cfg-restart.sh" "$WORK/mut-$nm/bin/fleet-cfg-restart.sh" \
    || st_fail "M: the mutation «${nm}» no longer applies to fleet-cfg-restart.sh — rewrite it against the new text"
  bash -n "$WORK/mut-$nm/bin/fleet-cfg-restart.sh" || st_fail "M: the mutation «${nm}» is not a script any more"
}
# shellcheck disable=SC2016  # sed patterns over the script's own text
mutant age 's|^  \[ -f "\$p" \] && \[ "\$HKF" -nt "\$p" \] \|\| { HWHY=transcript; return 1; }$|  [ -f "$p" ] \|\| return 1|'
# shellcheck disable=SC2016
mutant sid 's/|\$sid|\${s_hw\[i\]}|/|${s_hw[i]}|/'
# shellcheck disable=SC2016
mutant person -e '/^  judge_writes_nothing x 0 /d' -e 's/|\${s_hw\[i\]}|\${s_noloop\[i\]}|/|${s_noloop[i]}|/'
# move <tag> <mutation> — the input that mutation no longer looks at, changing
move() {
  local t=$1 d; d=$(D "$1")
  case "$2" in
    age) cat "$WORK/pending.jsonl" >> "$d/projects/p/$(sid 1).jsonl" ;;
    sid) cp "$WORK/pending.jsonl" "$d/projects/p/$(sid 99).jsonl"; touch -t 202601010000 "$d/projects/p/$(sid 99).jsonl"
         T "$t" set-option -w -t "$(wid "$t" m1)" @cc_session_id "$(sid 99)" ;;
    person) T "$t" set-option -w -t "$(wid "$t" m1)" @human_wait "$(date +%s)" ;;
  esac
}
wrote() {   # <tag> → the names of what the judge can write that window m1 now carries
  T "$1" display-message -p -t "$(wid "$1" m1)" '#{?#{@loop},@loop ,}#{?#{@human_hold_reopen},@human_hold_reopen ,}'
}
for m in age sid person; do
  case "$m" in person) want='@human_hold_reopen,attention'; wrote_want='@human_hold_reopen ' ;; *) want='@loop'; wrote_want='@loop ' ;; esac
  for run in "report mut-$m" "1 mut-$m" "report true" "1 true"; do
    mode=${run% *}; tree=${run#* }; t="M$m${mode%eport}${tree%%-*}"
    case "$tree" in true) mbin="$WORK/rel2/bin" ;; *) mbin="$WORK/$tree/bin" ;; esac
    fx "$t" m1 m2; coded "$t" T41 T42      # two TASK sessions, their records open
    T "$t" set-option -w -t "$(wid "$t" m1)" @task T41; T "$t" set-option -w -t "$(wid "$t" m2)" @task T42
    tick "$t" "$mbin" "$mode"; move "$t" "$m"; tick "$t" "$mbin" "$mode"
    case "$run" in
      "report mut-"*)
        st_eq "M: «${m}» dropped from the proof, report: the wrong would-skip is counted" 1 "$(counter "$t" did_work)"
        st_eq "M: «${m}» …and the log names what the judge wrote, and nothing else" \
          "tick=cfg-restart window=$(wid "$t" m1) what=$want" "$(sed -E 's/^[0-9]+ //' "$(D "$t")/conf/logs/held-report.log")"
        st_eq "M: «${m}» …and report still let the judge write it" "$wrote_want" "$(wrote "$t")" ;;
      "1 mut-"*)
        st_eq "M: «${m}» dropped from the proof, at 1: the write is really lost (the mutation is a real wrong hold)" "" "$(wrote "$t")" ;;
      "report true")
        st_eq "M: «${m}» moved, the true tick, report: nothing it would have skipped did work" 0 "$(counter "$t" did_work)"
        st_eq "M: «${m}» …the unchanged window beside it is the only would-skip" 1 "$(counter "$t" would_skip)"
        st_eq "M: «${m}» …and the judge wrote" "$wrote_want" "$(wrote "$t")" ;;
      "1 true")
        st_eq "M: «${m}» moved, the true tick at 1: the judge still wrote" "$wrote_want" "$(wrote "$t")"
        st_eq "M: «${m}» …and only the unchanged window was skipped" 1 "$(counter "$t" skipped)" ;;
    esac
    "$REAL_TMUX" -S "$(D "$t")/sock" kill-server 2>/dev/null
  done
done
st_ok "M: three wrong holds on task windows (the transcript's age · the session id · the person mid-step): report counts each and names what was written; the true tick never skips them"

# …and the two reasons a tick cannot reopen that are read off a clock and a count: a
# hold that takes «tried lately» or «the quota is used» for true when it is not
# skips a window the tick would have REOPENED.
# shellcheck disable=SC2016
mutant tried 's/if \[ \$(( NOW - ts )) -lt "\$IDLE" \]; then HCANT=tried/if :; then HCANT=tried/'
# shellcheck disable=SC2016
mutant quota 's/\[ "\$picked" -ge "\$MAX" \]; then HCANT=quota/[ 1 = 1 ]; then HCANT=quota/'
TICK_QUIET=1
for m in tried quota; do
  for run in "report mut-$m" "1 mut-$m" "report true"; do
    mode=${run% *}; tree=${run#* }; t="N$m${mode%eport}${tree%%-*}"
    case "$tree" in true) mbin="$WORK/rel2/bin" ;; *) mbin="$WORK/$tree/bin" ;; esac
    fx "$t" m1; coded "$t" T41; : > "$(D "$t")/conf/global/cfg-restart.ledger"      # a task session, not reopened today
    T "$t" set-option -w -t "$(wid "$t" m1)" @task T41
    case "$m" in
      tried) T "$t" set-option -w -t "$(wid "$t" m1)" @cfg_restart_ts "$(date +%s)"
             tick "$t" "$mbin" "$mode"
             T "$t" set-option -w -t "$(wid "$t" m1)" @cfg_restart_ts "$OLD"       # the idle span is over
             tick "$t" "$mbin" "$mode" ;;
      quota) tick "$t" "$mbin" "$mode" FLEET_CFG_RESTART_MAX=0
             tick "$t" "$mbin" "$mode" FLEET_CFG_RESTART_MAX=1 ;;                  # now there is room for one
    esac
    settle
    case "$run" in
      "report mut-"*)
        st_eq "M: «${m}» taken for true, report: the wrong would-skip is counted" 1 "$(counter "$t" did_work)"
        st_eq "M: «${m}» …and named: the tick went on to reopen the window" \
          "tick=cfg-restart window=$(wid "$t" m1) what=reopen" "$(sed -E 's/^[0-9]+ //' "$(D "$t")/conf/logs/held-report.log")"
        st_has "M: «${m}» …which report still let it do" "$(cat "$(D "$t")/migrate.log")" "--alert $(wid "$t" m1)" ;;
      "1 mut-"*)
        st_eq "M: «${m}» taken for true, at 1: the reopen is really lost" "" "$(cat "$(D "$t")/migrate.log")" ;;
      "report true")
        st_eq "M: «${m}» over, the true tick, report: not a would-skip, nothing counted" "0 0" "$(counter "$t" would_skip) $(counter "$t" did_work)"
        st_has "M: «${m}» …and the window is reopened" "$(cat "$(D "$t")/migrate.log")" "--alert $(wid "$t" m1)" ;;
    esac
    "$REAL_TMUX" -S "$(D "$t")/sock" kill-server 2>/dev/null
  done
done
TICK_QUIET=''
st_ok "M: «tried lately» and «the quota is used» taken for true when they are not: report counts the lost reopen"

# --- T. the three classes on task windows: old road · hold · report ---------------------------
# What production is made of: finished TASK sessions with an OPEN record. (a) the day
# ledger holds it · (b) it was handed over less than the idle span ago · (c) this
# tick's one reopen is already used. A --quiet tick, as fleet-reconcile-tick.sh runs it.
TICK_QUIET=1; CAP_NO_RECORD=1
for t in O2 N2 R2; do
  fx "$t" ta tb tc1 tc2 tc3 tn; coded "$t" T51 T52 T53 T54 T55
  n=0; for w in ta tb tc1 tc2 tc3 tn; do n=$((n + 1)); T "$t" set-option -w -t "$(wid "$t" "$w")" @task "T$((50 + n))"; done
  printf '%s %s\n' "$NOW" "$(fid 1)" > "$(D "$t")/conf/global/cfg-restart.ledger"       # only `ta` was reopened today
  T "$t" set-option -w -t "$(wid "$t" tb)" @cfg_restart_ts "$(date +%s)"                # `tb` was handed over just now
  T "$t" set-option -w -t "$(wid "$t" tn)" @cfg_restart_ts "$(date +%s)"                # `tn` too — its record's code is not written down
done
tround() {   # <what> — the same quiet tick on all three, one reopen a tick
  local what=$1 t
  for t in O2 N2 R2; do : > "$(D "$t")/closed.log"; done
  tick O2 "$OLD_BIN" '' FLEET_CFG_RESTART_MAX=1 & tick N2 "$WORK/rel2/bin" 1 FLEET_CFG_RESTART_MAX=1 & tick R2 "$WORK/rel2/bin" report FLEET_CFG_RESTART_MAX=1 & wait
  settle
  same "$what" O2 N2 R2
  st_eq "T: $what — report judged exactly the windows the old road judged" "$(judged O2)" "$(judged R2)"
  st_eq "T: $what — report would have skipped exactly what the hold has skipped so far" "$(counter N2 skipped)" "$(counter R2 would_skip)"
  st_eq "T: $what — report: no would-skip did work" 0 "$(counter R2 did_work)"
}
tj() { case " $(judged N2) " in *" $(wid N2 "$1") "*) return 0 ;; esac; return 1; }
tround "tick 1"
st_eq "T: tick 1 — all six judged, the first reopenable one reopened" "6 --cfg-stale --session $S --alert $(wid N2 tc1)" "$(judged N2 | wc -w | tr -d ' ') $(cat "$(D N2)/migrate.log")"
tround "tick 2"
for w in ta tb tc3; do ! tj "$w" || st_fail "T: tick 2 — «${w}» was judged again (a: the day ledger · b: tried lately · c: the quota used by tc2)"; done
for w in tc1 tc2 tn; do tj "$w" || st_fail "T: tick 2 — «${w}» was not judged (tc1: no judgement to rest on yet · tc2: it is the one that can be reopened · tn: its code is not written down)"; done
st_eq "T: tick 2 — three skips" 3 "$(counter N2 skipped)"
st_eq "T: tick 2 — the old road read the hub for six records, the hold for three" "6 3" "$(reads O2) $(reads N2)"
st_has "T: tick 2 — the reopen went to the next in line, as on the old road" "$(cat "$(D N2)/migrate.log")" "--alert $(wid N2 tc2)"
tround "tick 3"
for w in ta tb tc1; do ! tj "$w" || st_fail "T: tick 3 — «${w}» was judged again"; done
tj tc3 || st_fail "T: tick 3 — tc3's turn came and it was not judged"
st_has "T: tick 3 — and it is reopened" "$(cat "$(D N2)/migrate.log")" "--alert $(wid N2 tc3)"
# one input moves on the day-held task window: judged, and left as the old road leaves it
for t in O2 N2 R2; do cat "$WORK/pending.jsonl" >> "$(D "$t")/projects/p/$(sid 1).jsonl"; done
tround "tick 4 (the task window's transcript written to)"
tj ta || st_fail "T: tick 4 — the day-held task window's transcript was written to and it was not judged"
st_has "T: tick 4 — its Loop is marked" "$(T N2 show-options -w -t "$(wid N2 ta)")" "@loop \"kind=wakeup"
# what a person reading the host sees
rf() { sed -n "s/^refused\\.$2 //p" "$(D "$1")/conf/global/cfg-restart.held-report"; }
st_has "T: the hold file says which class — the judge's word under its own lines" "$(cat "$(D N2)/conf/global/cfg-restart.held.rel2/$S.$(fid 2).note")" "verdict reopen"
st_has "T: …and why the tick could not reopen it" "$(cat "$(D N2)/conf/global/cfg-restart.held.rel2/$S.$(fid 2).key")" " tried"
[ "$(rf N2 task)" -ge 3 ] 2>/dev/null || st_fail "T: the counter file does not say «refused.task» for the record whose code is not written down ($(grep refused "$(D N2)/conf/global/cfg-restart.held-report" | tr '\n' ' '))"
[ "$(rf N2 open)" -ge 3 ] 2>/dev/null || st_fail "T: the counter file does not say «refused.open» for the windows that could be reopened"
[ "$(rf N2 no-prior)" -ge 3 ] 2>/dev/null || st_fail "T: the counter file does not say «refused.no-prior» for first judgements"
sum=0; for v in $(sed -n 's/^refused\.[a-z-]* //p' "$(D R2)/conf/global/cfg-restart.held-report"); do sum=$((sum + v)); done
st_eq "T: report — every judgement is a would-skip or a refusal with its reason" "$(counter R2 ran)" "$(( sum + $(counter R2 would_skip) ))"
TICK_QUIET=''; CAP_NO_RECORD=''
printf 'task windows: 4 quiet ticks; the hold skipped %s judgements (%s judged — why not skipped: %s)\n' "$(counter N2 skipped)" "$(counter N2 ran)" \
  "$(sed -n 's/^refused\.//p' "$(D N2)/conf/global/cfg-restart.held-report" | tr '\n' ' ')"
st_ok "T: task windows with an open record — the day ledger, tried lately, the quota used: skipped; everything left as the old road leaves it"

# --- L. lint: what the judge calls is pinned -------------------------------------------
calls=$(awk '/^fleet_cfg_restart_why\(\) \{/ { on = 1 } on { print } on && /^}/ { exit }' "$BIN/fleet-lib.sh" \
  | grep -v '^ *#' | grep -oE '_?fleet_[a-z_]+( "\$bin\/[a-z_]+\.py"\)? ?[a-z-]*)?|python3 "\$bin/[a-z_]+\.py" [a-z-]+|gh issue view|date \+%s' \
  | sed -E 's/ +$//' | LC_ALL=C sort -u | tr '\n' ';')
want='_fleet_tmux;date +%s;fleet_cfg_broken_load;fleet_cfg_expected_load;fleet_cfg_restart_why;fleet_cfg_state;fleet_cfg_work_over;fleet_handoff_cycle_live;fleet_human_hold_note;fleet_id;fleet_loop_mark;fleet_reap_policy;fleet_socket;fleet_timebox;fleet_window_bg_busy;fleet_window_human;fleet_window_repo;fleet_window_tool_busy;gh issue view;python3 "$bin/fleet_loop_mark.py" backfill;python3 "$bin/fleet_loop_mark.py" status;python3 "$bin/fleet_reap_policy.py" idle-owned;'
st_eq "L: fleet_cfg_restart_why calls something new, or no longer calls something — the hold in fleet-cfg-restart.sh (held_can / held_fresh, and its header) lists every input of the judge: key the new one or refuse for it, then pin it here" "$want" "$calls"
st_ok "L: every call of the judge is one the hold accounts for"

}
[ -n "${HELD_BUDGET_ONLY:-}" ] || legs

# --- P. budget --------------------------------------------------------------------------
names() { local i=0 o=''; while [ "$i" -lt "$1" ]; do o="$o q$i"; i=$((i + 1)); done; printf '%s' "$o"; }
# shellcheck disable=SC2046
fx P $(names 10)
ptick() { inx P env ${1:+FLEET_CFG_RESTART_JUDGED=$1} perl -e 'alarm shift; exec @ARGV' "$TICK_SECS" bash "$BIN/fleet-cfg-restart.sh" --quiet -- "$S"; }
st_proc_count "${HELD_TRIES:-2}" ptick ''; before10=${ST_PROCS:-?}
ptick 1 >/dev/null 2>&1    # seed the holds
st_proc_budget 30 "${HELD_TRIES:-5}" ptick 1; v10=$?; held10=${ST_PROCS:-?}
i=10; while [ "$i" -lt 25 ]; do mk P "q$i" "$((i + 1))"; i=$((i + 1)); done
ptick 1 >/dev/null 2>&1
st_proc_budget 30 "${HELD_TRIES:-5}" ptick 1; v25=$?; held25=${ST_PROCS:-?}
s0=$(counter P skipped); ptick 1 >/dev/null 2>&1
st_eq "P: at 25 one tick skips every one of them" 25 "$(( $(counter P skipped) - s0 ))"
printf 'budget: one tick over 10 unchanged reopened-today windows — the old road at most %s processes, held at most %s; held over 25: at most %s (budget 30 whatever the number, subshells included)\n' \
  "$before10" "$held10" "$held25"
for v in "$v10:$held10:10" "$v25:$held25:25"; do
  case "${v%%:*}" in
    0) ;;
    1) v=${v#*:}; st_fail "P: a held tick over ${v#*:} unchanged windows is ${v%%:*} processes on a quiet host (budget 30)" ;;
    *) printf 'note P: the host is busy (or the pid counter wrapped) — a count is over the budget of 30 with others'"'"' forks in it: reported, not asserted\n' ;;
  esac
done
st_ok "P: a held tick is a small constant, whatever the number of windows"

printf 'PASS %s\n' "${0##*/}"
