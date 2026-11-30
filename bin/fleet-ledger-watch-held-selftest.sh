#!/bin/bash
# fleet-ledger-watch-held-selftest.sh — the hold on the ledger watch's pass
# (FLEET_LEDGER_WATCH_HELD in bin/fleet-ledger-watch.sh, bin/fleet-held-lib.sh).
#
# The ledger watch reads the window table once a minute and then walks it window by
# window to write the snapshot it wrote a minute ago. With the hold on it ends
# before that walk while everything the walk reads is what the last full pass read.
# This test holds that a held pass is one the full pass would have done nothing in:
#
#   D. differential — three identical fixtures (real tmux, one private socket
#      each): the old road (the setting 0; HELD_OLD_BIN=<another tree>/bin runs that
#      tree's script instead) · the hold on (1) · report. After EVERY pass the three
#      must agree on the pass's log and exit status, every option of every window,
#      the content of every file under the conf dir (but the hold's own), every
#      record-closed handed to fleet-history.sh, every tmux command that is not a
#      read, and the lease directory. The passes: seed · nothing changed (held) · a
#      window closing · a window moving directory · a window renamed · a new
#      window · a window's @repo changing · a window whose repo is derived from its
#      worktree's git origin (stamped by the pass) · one whose repo cannot be
#      derived (never held while it is there) · the snapshot file changed from
#      outside · the lease held by another watcher · --dry-run · the hold file
#      damaged · the release changing · the cap elapsing — and a pass with nothing
#      changed after each, which must be held again.
#      Whether a pass did the per-window work is read off the tmux calls (the
#      per-window repo read), not off the hold's counters; the counters are then
#      held to it.
#   Z. off — with the setting 0 the pass leaves no hold file, no counter, no log,
#      and makes the one read it always made.
#   C. conf — the setting is the login's own: read from $FLEET_CONF_DIR/fleet.conf.
#   M. mutations — report must be able to catch a WRONG hold: two copies of the
#      script, each with one input dropped from the proof (the windows' repo
#      stamps · the snapshot file's bytes), each on a fixture where that input
#      moved: report counts did_work and names what the pass changed; the same copy
#      at 1 really leaves the stale snapshot; the true script is not fooled.
#   P. budget — a held pass costs the same whatever the number of windows
#      (st_proc_budget, bin/selftest-lib.sh).
#
# fleet-history.sh and fleet-diskguard.sh are faked; no heartbeat is stamped (the
# sandbox install carries no fleet-daemon-lib.sh). Every pass runs under a kernel
# alarm; the tmux shim refuses past a call cap. Exit 0 = pass.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
. "$BIN/selftest-repo-fixture.sh"
st_need python3 tmux perl git
st_real_tmux
OLD_BIN="${HELD_OLD_BIN:-$BIN}"
[ -f "$OLD_BIN/fleet-ledger-watch.sh" ] || st_fail "HELD_OLD_BIN=$OLD_BIN holds no fleet-ledger-watch.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/lwheld-selftest.XXXXXX")" || exit 2
WORK="$(cd "$WORK" && pwd -P)"
S=lwfleet
SOCKS=''
# shellcheck disable=SC2329  # the EXIT trap's
cleanup() { local s; for s in $SOCKS; do "$REAL_TMUX" -S "$s" kill-server 2>/dev/null; done; [ -n "${HELD_KEEP:-}" ] || rm -rf "$WORK"; }
trap cleanup EXIT INT TERM
unset TMUX TMUX_PANE
export FLEET_SKIP_GLOBAL_CONF=1
ORIG_PATH=$PATH
PASS_SECS=120       # the kernel alarm on every pass
SHIM_CAP=6000       # tmux calls one fixture may make in its life

# an install: every file of <src bin> linked, the ledger's owner and the disk gate
# faked, no heartbeat library
install() {   # <dir> [<src bin>]
  local src=${2:-$BIN}
  mkdir -p "$1/bin" && ln -s "$src"/* "$1/bin/" || st_fail "could not link an install at $1"
  rm -f "$1/bin/fleet-history.sh" "$1/bin/fleet-diskguard.sh" "$1/bin/fleet-daemon-lib.sh"
  cat > "$1/bin/fleet-history.sh" <<'EOF'
#!/bin/bash
sub="${1:-}"; printf '%s' "$sub" >> "$LW_REC"; shift
while [ "$#" -gt 0 ]; do printf ' %s' "$1" >> "$LW_REC"; shift; done
printf '\n' >> "$LW_REC"
printf 'closed-unlanded recorded → ledger (session s)\n'
EOF
  printf '#!/bin/bash\nexit 0\n' > "$1/bin/fleet-diskguard.sh"
  chmod +x "$1/bin/fleet-history.sh" "$1/bin/fleet-diskguard.sh"
}
install "$WORK/relA"; install "$WORK/relB"
if [ "$OLD_BIN" = "$BIN" ]; then OBIN="$WORK/relA/bin"; else install "$WORK/old" "$OLD_BIN"; OBIN="$WORK/old/bin"; fi
# a worktree whose git origin names a repo, and two plain directories every
# fixture's panes can stand in
mkdir -p "$WORK/shared/dirA" "$WORK/shared/dirB" "$WORK/shared/app-scratch-41"
git -C "$WORK/shared/app-scratch-41" init -q 2>/dev/null \
  && git -C "$WORK/shared/app-scratch-41" remote add origin https://github.com/acme/derived.git \
  || st_fail "could not make a git worktree for the derived-repo window"

fid() { printf 'f1ee7000-0000-4000-8000-%012d' "$1"; }
D() { printf '%s/%s' "$WORK" "$1"; }
T() { local t=$1; shift; "$REAL_TMUX" -S "$(D "$t")/sock" "$@"; }
wid() { cat "$(D "$1")/wid.$2"; }
inx() {
  local t=$1 d; shift; d=$(D "$t")
  TMPDIR="$d/tmp" TMUX_TMPDIR="$d/tmp" HOME="$d/home" FLEET_CONF_DIR="$d/conf" FLEET_DISPATCH_LEASE_DIR="$d/leases" FLEET_PS_CACHE_DIR="$d/ps" \
    LW_REC="$d/records" PATH="$d/path:$ORIG_PATH" "$@"
}
# win <tag> <name> <dir> [<option> <value>]… — one window, a shell standing in <dir>
win() {
  local t=$1 nm=$2 dir=$3 id; shift 3
  id=$(T "$t" new-window -d -t "$S:" -n "$nm" -c "$dir" -P -F '#{window_id}' 'exec sh')
  printf '%s' "$id" > "$(D "$t")/wid.$nm"
  while [ $# -ge 2 ]; do T "$t" set-option -w -t "$id" "$1" "$2"; shift 2; done
}
scratch() {   # <tag> <n> — an @raw scratch session of acme/app
  win "$1" "scratch-$2" "$WORK/shared/dirA" @raw 1 @worktree "/wk/app-scratch-$2" @repo acme/app @fleet_id "$(fid "$2")"
}
fx() {   # <tag> — one fixture: its own server, conf, home, leases, shim
  local t=$1 d; d=$(D "$t")
  mkdir -p "$d/conf/global" "$d/conf/logs" "$d/home" "$d/path" "$d/tmp" "$d/leases"
  fx_repo "$d/conf" "$S" acme/app FLEET_MAIN="$d/main"
  : > "$d/records"; : > "$d/tmux.calls"; printf '0\n' > "$d/tmux.n"
  cat > "$d/path/tmux" <<EOF
#!/bin/bash
case "\${1:-}" in -L|-S) shift 2 ;; esac
n=0; read -r n < "$d/tmux.n" 2>/dev/null; n=\$(( \${n:-0} + 1 )); printf '%s\n' "\$n" > "$d/tmux.n"
[ "\$n" -le $SHIM_CAP ] || { printf 'tmux shim: more than $SHIM_CAP calls — refused\n' >&2; exit 99; }
printf '%s\n' "\$*" >> "$d/tmux.calls"
exec "$REAL_TMUX" -S "$d/sock" "\$@"
EOF
  chmod +x "$d/path/tmux"
  SOCKS="$SOCKS $d/sock"
  T "$t" -f /dev/null new-session -d -s "$S" -n home -x 200 -y 50 -c "$WORK/shared/dirA" 2>/dev/null \
    || st_fail "could not start a private tmux server for fixture $t"
}
# pass <tag> <bin> <setting> [VAR=value…] [-- <argument…>] — one whole pass, under an alarm
pass() {
  local t=$1 bin=$2 mode=$3 d e=''; shift 3; d=$(D "$t")
  while [ $# -gt 0 ] && [ "$1" != -- ]; do e="$e $1"; shift; done
  [ $# -eq 0 ] || shift
  local try=0
  # The script takes its own job lock (fleet-job-lib.sh) and a grandchild of the
  # pass before — git's own helpers on a Mac — can still hold the inherited lock
  # for a moment: a pass that was told «busy» did not run, and is run again.
  while :; do
    : > "$d/tmux.calls"
    # shellcheck disable=SC2086  # VAR=value words
    inx "$t" env ${mode:+FLEET_LEDGER_WATCH_HELD=$mode} $e \
      perl -e 'alarm shift; exec @ARGV' "$PASS_SECS" bash "$bin/fleet-ledger-watch.sh" "$@" "$S" > "$d/out" 2>&1
    printf '%s\n' "$?" > "$d/rc"
    try=$((try + 1))
    grep -q 'fleet-job: skip: busy' "$d/out" && [ "$try" -lt 25 ] || break
    sleep 0.2
  done
}
# walked <tag> → how many windows the last pass read the repo of (its per-window work)
walked() { grep -c '^display-message -p -t @[0-9]* #{@repo}|#{@norepo}|#{@worktree}$' "$(D "$1")/tmux.calls" | tr -d ' '; }
counter() { sed -n "s/^$2 //p" "$(D "$1")/conf/global/ledger-watch.held-report" 2>/dev/null; }
capture() {
  local t=$1 d w f; d=$(D "$t")
  { printf '== rc %s\n== log\n' "$(cat "$d/rc")"; sed -E 's/^[0-9]{2}:[0-9]{2}:[0-9]{2} //' "$d/out"
    printf '== options\n'
    for w in $(T "$t" list-windows -t "=$S" -F '#{window_id}'); do
      printf -- '-- %s\n' "$w"; T "$t" show-options -w -t "$w" | LC_ALL=C sort
    done
    printf '== files\n'
    find "$d/conf" -type f | LC_ALL=C sort | while IFS= read -r f; do
      case "$f" in */global/ledger-watch.held*|*/logs/held-report.log|*/job-locks/*) continue ;; esac
      printf -- '-- %s\n' "$f"; cat "$f"
    done
    printf '== leases\n'; find "$d/leases" -mindepth 1 | LC_ALL=C sort
    printf '== tmux writes\n'
    grep -Ev '^(list-windows|display-message|show-options|has-session|list-panes|list-clients|list-sessions|show-environment) ' "$d/tmux.calls"
    printf '== record-closed\n'; cat "$d/records"
  } 2>&1 | sed -E "s#$d#ROOT#g"
}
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
SNAP=conf/fleets/$S/ledgerwatch.snap

# every leg but the budget's (HELD_BUDGET_ONLY=1 runs that one alone, for a reading)
legs() {
for t in O N R; do
  fx "$t"
  scratch "$t" 1; scratch "$t" 2; scratch "$t" 3
  win "$t" worker "$WORK/shared/dirA" @issue 10 @repo acme/app @fleet_id "$(fid 10)"
  win "$t" tasker "$WORK/shared/dirA" @raw 1 @task T5 @task_line 'do the thing' @repo acme/app @fleet_id "$(fid 11)"
  win "$t" norepo "$WORK/shared/dirA" @raw 1 @task T6 @norepo 1 @fleet_id "$(fid 12)"
done
NBIN="$WORK/relA/bin"
FULL=0 HELDN=0
# round <what> <full|held> [VAR=value…] [-- <argument…>] — the same pass on all three
round() {
  local what=$1 want=$2; shift 2
  pass O "$OBIN" '' "$@" & pass N "$NBIN" 1 "$@" & pass R "$NBIN" report "$@" & wait
  st_eq "D: $what — the old road's pass ended 0" 0 "$(cat "$(D O)/rc")"
  same "$what" O N R
  st_eq "D: $what — report walks what the old road walks" "$(walked O)" "$(walked R)"
  case "$want" in
    held) st_eq "D: $what — nothing the walk reads moved: the held pass reads no window's repo" 0 "$(walked N)"
          HELDN=$((HELDN + 1)) ;;
    full) st_eq "D: $what — an input moved: the pass walks every window the old road walks" "$(walked O)" "$(walked N)"
          FULL=$((FULL + 1)) ;;
    none) st_eq "D: $what — the old road walks nothing here, nor does the hold" "0 0" "$(walked O) $(walked N)" ;;
  esac
  st_eq "D: $what — skips counted so far" "$HELDN" "$(counter N skipped)"
  st_eq "D: $what — report would have skipped as often" "$HELDN" "$(counter R would_skip)"
  st_eq "D: $what — full passes counted so far" "$FULL" "$(counter N ran)"
  st_eq "D: $what — report: no would-skip did work" 0 "$(counter R did_work)"
}
each() { local t; for t in O N R; do "$@" "$t"; done; }
cwd_is() {   # <tag> <window> <dir> — wait until tmux reports the pane there
  local i=0
  while [ "$i" -lt 50 ]; do
    [ "$(T "$1" display-message -p -t "$(wid "$1" "$2")" '#{pane_current_path}')" = "$3" ] && return 0
    sleep 0.1; i=$((i + 1))
  done
  st_fail "D: fixture $1: the pane of «$2» never reported $3"
}

round "seed" full
[ -s "$(D N)/$SNAP" ] || st_fail "D: seed — no snapshot was written"
st_eq "D: seed — five session windows walked (three scratches, a worker, a task; the no-repo task too)" 6 "$(walked O)"
round "nothing changed" held
round "nothing changed, again" held

m_close() { T "$1" kill-window -t "$(wid "$1" scratch-2)"; }
each m_close; round "a window closed" full
st_has "D: a window closed — handed to record-closed under its key" "$(cat "$(D N)/records")" "record-closed --repo acme/app --session $S --key scratch-2 "
round "after the close" held

m_move() { T "$1" send-keys -t "$(wid "$1" worker)" "cd $WORK/shared/dirB" Enter; cwd_is "$1" worker "$WORK/shared/dirB"; }
each m_move; round "a window moved directory" full
st_has "D: a window moved directory — the snapshot carries the new one" "$(cat "$(D N)/$SNAP")" "$WORK/shared/dirB"
round "after the move" held

m_name() { T "$1" rename-window -t "$(wid "$1" scratch-1)" renamed-one; }
each m_name; round "a window renamed" full
st_has "D: a window renamed — the snapshot carries the new title" "$(cat "$(D N)/$SNAP")" "renamed-one"
round "after the rename" held

m_new() { scratch "$1" 9; }
each m_new; round "a new window" full
st_has "D: a new window — snapshotted" "$(cat "$(D N)/$SNAP")" "acme/app#scratch-9"
round "after the new window" held

m_repo() { T "$1" set-option -w -t "$(wid "$1" scratch-3)" @repo acme/other; }
each m_repo; round "a window's @repo changed" full
st_has "D: a window's @repo changed — its key moved with it" "$(cat "$(D N)/$SNAP")" "acme/other#scratch-3"
st_hasnt "D: …and it was not recorded closed (its identity lives)" "$(cat "$(D N)/records")" "--key scratch-3"
round "after the @repo change" held

# a repo worked out from the worktree's git origin: the pass that sees the window
# stamps @repo, the next one sees the stamp (the table moved), then it is held
m_derive() { win "$1" derived "$WORK/shared/dirA" @raw 1 @worktree "$WORK/shared/app-scratch-41" @fleet_id "$(fid 41)"; }
each m_derive; round "a window whose repo is derived" full
st_eq "D: a derived repo — stamped by the pass, as the old road stamps it" acme/derived "$(T N display-message -p -t "$(wid N derived)" '#{@repo}')"
round "after the stamp" full
round "after the stamp, again" held
# …and one that cannot be derived (no such worktree): never held while it is there
m_blind() { win "$1" blind "$WORK/shared/dirA" @raw 1 @worktree "/nowhere/app-scratch-42" @fleet_id "$(fid 42)"; }
each m_blind; round "a window whose repo cannot be derived" full
round "…still there" full
m_unblind() { T "$1" kill-window -t "$(wid "$1" blind)"; }
each m_unblind; round "…closed" full
round "after it closed" held

# the snapshot changed from outside: the old road rewrites it from the table
m_snap() { local f; f="$(D "$1")/$SNAP"; grep -v 'scratch-9' "$f" > "$f.x"; mv "$f.x" "$f"; }
each m_snap; round "the snapshot file changed from outside" full
st_has "D: the snapshot changed from outside — written back from the table" "$(cat "$(D N)/$SNAP")" "acme/app#scratch-9"
round "after the snapshot was written back" held

# the lease is another watcher's: nobody walks, and the hold says nothing else than the old road
m_lease() { mkdir -p "$(D "$1")/leases/ledgerwatch-acme-app.lock"; printf 'someone-else\n9999999999\n' > "$(D "$1")/leases/ledgerwatch-acme-app.lock/holder"; }
each m_lease; round "the lease is another watcher's" none
st_has "D: the lease is another watcher's — said, as the old road says it" "$(cat "$(D N)/out")" "another ledger-watcher holds the lease"
m_unlease() { rm -rf "$(D "$1")/leases/ledgerwatch-acme-app.lock"; }
each m_unlease; round "the lease is free again" held

# --dry-run is never held, and leaves the hold as it was
h0=$(cat "$(D N)/conf/global/ledger-watch.held.relA/$S.read")
pass O "$OBIN" '' -- --dry-run & pass N "$NBIN" 1 -- --dry-run & pass R "$NBIN" report -- --dry-run & wait
same "--dry-run" O N R
st_eq "D: --dry-run — walked in full" "$(walked O)" "$(walked N)"
st_eq "D: --dry-run — the hold file is untouched" "$h0" "$(cat "$(D N)/conf/global/ledger-watch.held.relA/$S.read")"
round "after --dry-run" held

# the hold file damaged
m_damage() { case "$1" in O) ;; *) printf 'at 1\ngarbage' > "$(D "$1")/conf/global/ledger-watch.held.relA/$S.read" ;; esac; }
each m_damage; round "the hold file damaged" full
round "after the damage" held
m_empty() { case "$1" in O) ;; *) : > "$(D "$1")/conf/global/ledger-watch.held.relA/$S.read" ;; esac; }
each m_empty; round "the hold file emptied" full
m_future() { case "$1" in O) ;; *) local f; f="$(D "$1")/conf/global/ledger-watch.held.relA/$S.read"; sed "1s/.*/at 99999999999/" "$f" > "$f.x"; mv "$f.x" "$f" ;; esac; }
each m_future; round "the hold file dated in the future" full
round "after the future date" held

# a new release
NBIN="$WORK/relB/bin"
round "the release changed" full
st_eq "D: the release changed — the counter file names it" relB "$(counter N release)"
[ ! -d "$(D N)/conf/global/ledger-watch.held.relA" ] || st_fail "D: the release changed — the old release's hold file was left behind"
round "after the release change" held

# the cap
sleep 2
round "the cap elapsed" full FLEET_LEDGER_WATCH_HELD_SECS=1
round "after the cap" held
[ ! -e "$(D R)/conf/logs/held-report.log" ] || st_fail "D: report wrote a did-work line: $(cat "$(D R)/conf/logs/held-report.log")"
printf 'differential: %s full passes and %s held ones, the three roads agreeing after each; report: would_skip %s, did_work %s\n' \
  "$FULL" "$HELDN" "$(counter R would_skip)" "$(counter R did_work)"
st_ok "D: old road · hold on · report — every pass's log, window options, files, record-closed calls, tmux writes and leases agree"

# --- Z. off ---------------------------------------------------------------------------
if [ "$OLD_BIN" = "$BIN" ]; then
  [ -z "$(find "$(D O)/conf" -name '*held*' | head -1)" ] || st_fail "Z: with the setting 0 the pass left $(find "$(D O)/conf" -name '*held*' | head -3)"
  st_eq "Z: with the setting 0 the table is read by the one list-windows it always was" 1 "$(grep -c '^list-windows' "$(D O)/tmux.calls" | tr -d ' ')"
  st_hasnt "Z: …with no second table behind it" "$(grep '^list-windows' "$(D O)/tmux.calls")" "DERIVE"
  st_ok "Z: off — no hold file, no counter, no log, the read it always made"
else
  printf 'note Z: HELD_OLD_BIN is another tree — its script knows no hold; leg Z is this tree'"'"'s and is not run\n'
fi
st_eq "Z: the hold's read is still ONE tmux process" 1 "$(grep -c '^list-windows' "$(D N)/tmux.calls" | tr -d ' ')"

# --- C. conf --------------------------------------------------------------------------
fx Cc; scratch Cc 1; scratch Cc 2
printf 'FLEET_LEDGER_WATCH_HELD=1\n' > "$(D Cc)/conf/fleet.conf"
cpass() { : > "$(D Cc)/tmux.calls"; inx Cc env -u FLEET_SKIP_GLOBAL_CONF perl -e 'alarm shift; exec @ARGV' "$PASS_SECS" bash "$WORK/relA/bin/fleet-ledger-watch.sh" "$S" >/dev/null 2>&1; sleep 0.3; }
cpass; st_eq "C: the first pass walks both" 2 "$(walked Cc)"
cpass; st_eq "C: …the second, with the setting only in the login's fleet.conf, walks none" 0 "$(walked Cc)"
st_eq "C: …and counts the skip" 1 "$(counter Cc skipped)"
printf 'FLEET_LEDGER_WATCH_HELD=0\n' > "$(D Cc)/conf/fleet.conf"
cpass; st_eq "C: 0 in the same file is the kill switch" 2 "$(walked Cc)"
st_ok "C: the setting is the login's own fleet.conf"

# --- M. mutations: report must catch a wrong hold --------------------------------------
mutant() {
  local nm=$1; shift
  install "$WORK/mut-$nm"; rm -f "$WORK/mut-$nm/bin/fleet-ledger-watch.sh"
  sed "$@" "$BIN/fleet-ledger-watch.sh" > "$WORK/mut-$nm/bin/fleet-ledger-watch.sh"
  ! cmp -s "$BIN/fleet-ledger-watch.sh" "$WORK/mut-$nm/bin/fleet-ledger-watch.sh" \
    || st_fail "M: the mutation «${nm}» no longer applies to fleet-ledger-watch.sh — rewrite it against the new text"
  bash -n "$WORK/mut-$nm/bin/fleet-ledger-watch.sh" || st_fail "M: the mutation «${nm}» is not a script any more"
}
# the windows' repo stamps dropped from the key
# shellcheck disable=SC2016  # sed patterns over the script's own text
mutant stamps 's/"\$raw"\$'"'"'\\n'"'"'"--"\$'"'"'\\n'"'"'"\$lw_x"\$'"'"'\\n'"'"'"--"/"$raw"$'"'"'\\n'"'"'"--"$'"'"'\\n'"'"'"--"/g'
# the snapshot file's bytes dropped: any snapshot passes for the one last written
# shellcheck disable=SC2016
mutant snapbytes 's/\[ "\$lw_saved" = "\$lw_key\$lw_old--ok" \]/[ "${lw_saved#"$lw_key"}" != "$lw_saved" ]/'
move() {
  case "$2" in
    stamps) T "$1" set-option -w -t "$(wid "$1" scratch-1)" @repo acme/other ;;
    snapbytes) local f; f="$(D "$1")/$SNAP"; grep -v 'scratch-2' "$f" > "$f.x"; mv "$f.x" "$f" ;;
  esac
}
fixed() {   # <tag> <mutation> → 1 when the snapshot is what the table says now
  case "$2" in
    stamps) grep -c '^acme/other#scratch-1	' "$(D "$1")/$SNAP" | tr -d ' ' ;;
    snapbytes) grep -c '^acme/app#scratch-2	' "$(D "$1")/$SNAP" | tr -d ' ' ;;
  esac
}
for m in stamps snapbytes; do
  for run in "report mut-$m" "1 mut-$m" "report true" "1 true"; do
    mode=${run% *}; tree=${run#* }; t="M$m${mode%eport}${tree%%-*}"
    case "$tree" in true) mbin="$WORK/relA/bin" ;; *) mbin="$WORK/$tree/bin" ;; esac
    fx "$t"; scratch "$t" 1; scratch "$t" 2
    pass "$t" "$mbin" "$mode"; move "$t" "$m"; pass "$t" "$mbin" "$mode"
    case "$run" in
      "report mut-"*)
        st_eq "M: «${m}» dropped from the proof, report: the wrong would-skip is counted" 1 "$(counter "$t" did_work)"
        st_eq "M: «${m}» …and the log names what the pass changed" "tick=ledger-watch window=- what=snapshot" \
          "$(sed -E 's/^[0-9]+ //' "$(D "$t")/conf/logs/held-report.log")"
        st_eq "M: «${m}» …and report still let the pass write the snapshot" 1 "$(fixed "$t" "$m")" ;;
      "1 mut-"*)
        st_eq "M: «${m}» dropped from the proof, at 1: the stale snapshot really stays (the mutation is a real wrong hold)" 0 "$(fixed "$t" "$m")" ;;
      "report true")
        st_eq "M: «${m}» moved, the true script, report: not a would-skip at all" "0 0" "$(counter "$t" would_skip) $(counter "$t" did_work)"
        st_eq "M: «${m}» …and the snapshot follows" 1 "$(fixed "$t" "$m")" ;;
      "1 true")
        st_eq "M: «${m}» moved, the true script at 1: the snapshot follows" 1 "$(fixed "$t" "$m")"
        st_eq "M: «${m}» …nothing was skipped" "" "$(counter "$t" skipped | grep -v '^0$')" ;;
    esac
    "$REAL_TMUX" -S "$(D "$t")/sock" kill-server 2>/dev/null
  done
done
st_ok "M: two wrong holds (the windows' repo stamps · the snapshot's bytes): report counts each and names what changed; the true script is not fooled"

}
[ -n "${HELD_BUDGET_ONLY:-}" ] || legs

# --- P. budget --------------------------------------------------------------------------
fx P; i=1; while [ "$i" -le 10 ]; do scratch P "$i"; i=$((i + 1)); done
ppass() { inx P env ${1:+FLEET_LEDGER_WATCH_HELD=$1} perl -e 'alarm shift; exec @ARGV' "$PASS_SECS" bash "$WORK/relA/bin/fleet-ledger-watch.sh" "$S"; }
ppass '' >/dev/null 2>&1
st_proc_count "${HELD_TRIES:-3}" ppass ''; before10=${ST_PROCS:-?}
ppass 1 >/dev/null 2>&1    # the full pass the hold rests on
st_proc_count "${HELD_TRIES:-5}" ppass 1; held10=${ST_PROCS:-?}
while [ "$i" -le 30 ]; do scratch P "$i"; i=$((i + 1)); done
ppass '' >/dev/null 2>&1
st_proc_count "${HELD_TRIES:-3}" ppass ''; before30=${ST_PROCS:-?}
ppass 1 >/dev/null 2>&1
BUDGET=45
st_proc_budget "$BUDGET" "${HELD_TRIES:-5}" ppass 1; v=$?; held30=${ST_PROCS:-?}
s0=$(counter P skipped); ppass 1 >/dev/null 2>&1
st_eq "P: at 30 windows the pass is held" 1 "$(( $(counter P skipped) - s0 ))"
printf 'budget: one pass over 10 windows — the old road at most %s processes, held at most %s; over 30 — the old road at most %s, held at most %s (budget %s whatever the number, subshells included)\n' \
  "$before10" "$held10" "$before30" "$held30" "$BUDGET"
case "$v" in
  0) ;;
  1) st_fail "P: a held pass over 30 windows is $held30 processes on a quiet host (budget $BUDGET)" ;;
  *) printf 'note P: the host is busy (or the pid counter wrapped) — the count is over the budget of %s with others'"'"' forks in it: reported, not asserted\n' "$BUDGET" ;;
esac
st_ok "P: a held pass costs the same whatever the number of windows"

printf 'PASS %s\n' "${0##*/}"
