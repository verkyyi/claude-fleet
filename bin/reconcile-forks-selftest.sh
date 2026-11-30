#!/bin/bash
# shellcheck disable=SC1010  # `done` here is a state word handed to tmux, not the keyword
# reconcile-forks-selftest.sh — a reconcile tick with nothing to do is a small
# constant of processes, and says and leaves exactly what it did before.
#
# bin/fleet-reconcile-tick.sh runs every 60 s for every login. Counted by pid delta
# (st_proc_count in bin/selftest-lib.sh: a `$(…)`, a pipeline stage and a `( )` are
# processes too, and the PATH shim never saw them) one quiet tick was ~460
# processes on a login with three sessions and ~1840 with sixty: `fleet-alerts.sh
# write` asked the daemon registry through nested `$(…)` (239, whatever the login
# held), the re-ask handed every window that ever ran /loop to four probes (~45 a
# window), and the tick's own bookkeeping was a process a line. This test holds what
# replaced them to the old answers:
#
#   A. alerts  — `fleet-alerts.sh write` over one sandbox per case (nothing wrong ·
#                stale units and their kick traces · disk · the machine's load and
#                memory rising, standing and greying · events · stalls · a login to
#                renew · caps · the previous file's rows carried, healed and aged out
#                · a window that asks, inside tmux): its output and exit status, and
#                EVERY file it leaves — the alert file, the machine state lines, the
#                event book, the message record — are the text pinned below, taken
#                from the script as it was before. RECONCILE_GOLDEN_BIN=<a tree>/bin
#                runs that tree's script against the same pins.
#   B. twins   — the readers that now leave their answer in a variable give what the
#                printing forms print, for every registry unit over stale / fresh /
#                kicked / never-ticked stamps: fleet_daemon_overdue_list against
#                fleet_daemon_overdue a unit, fleet_daemon_recent_kick against
#                fleet_daemon_kick_age a unit, the collector's two ages, the alert
#                paths, and the alert row's cleaners on awkward text.
#   C. tick    — a whole tick on an isolated tmux: the heartbeat keeps every line
#                but an earlier tick's phase lines, a model-cap stamp keeps its
#                streak grammar, and the hub-pool fetch is started exactly when its
#                own gate would let it do something.
#   D. budget  — true process counts (asserted only on a quiet host, reported
#                otherwise): one alert write ≤ 40 (it was 239); a whole tick over 4
#                windows ≤ 150 (457) and over 34 no more than 30 above it (the 30
#                more used to cost ~2000: a third of them carry a Loop mark).
#
# Real tmux on an isolated socket for C and D. Exit 0 = pass.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_need python3 awk
GBIN="${RECONCILE_GOLDEN_BIN:-$BIN}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/reconforks.XXXXXX")" || exit 2
WORK="$(cd "$WORK" && pwd -P)"
S="rcf$$"
REAL_TMUX=$(command -v tmux 2>/dev/null || :)
cleanup() { [ -z "$REAL_TMUX" ] || "$REAL_TMUX" -L "$S" kill-server 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
unset TMUX TMUX_PANE CCQUOTA_FLEET CCQUOTA_HUB_URL FLEET_HUB_URL FLEET_HUB_POOL_SECS
# a UTF-8 locale, as every fleet daemon has (launchd/*.plist.tmpl): without one tmux
# prints a tab in a format as `_` and no tab-separated read splits
case "$(uname -s)" in Darwin) L=en_US.UTF-8 ;; *) L=C.UTF-8 ;; esac
export FLEET_SKIP_GLOBAL_CONF=1 TZ=UTC LANG="$L" LC_ALL="$L"
st_tally count miss

# --- stand-ins for what reads the machine: the same figures on every host ------------
STUB="$WORK/stub"; mkdir -p "$STUB"
mkstub() { printf '#!/bin/sh\n%s\n' "$2" > "$STUB/$1"; chmod +x "$STUB/$1"; }
mkstub sysctl 'printf "10\n1048576000\n16384\n{ 1.57 1.40 1.20 }\n"'
mkstub vm_stat 'printf "Mach Virtual Memory Statistics: (page size of 16384 bytes)\nPages active:                            55680.\nPages wired down:                            0.\nPages occupied by compressor:                0.\n"'
mkstub free 'printf "               total        used        free\nMem:            1000         870         130\n"'
mkstub getconf 'case "$1" in _NPROCESSORS_ONLN) echo 10 ;; *) exit 1 ;; esac'
mkstub hostname 'echo TestHost'
mkstub df 'printf "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/x 999999999 1 %s 1%% /\n" "${STUB_DF_KB:-524288000}"'
printf '1.57 1.40 1.20 1/100 1\n' > "$WORK/loadavg"

# --- A. alerts ------------------------------------------------------------------------
NOW=$(date +%s)
# one sandbox a case: its own conf dir and cache dir
box() {   # <name> → D, G
  D="$WORK/a-$1"; G="$D/tmp/.claude-dash/global"
  mkdir -p "$G" "$D/conf/logs" "$D/home" "$D/node"
  printf '%s\tchecked\n' "$NOW" > "$G/account.reauth"   # read a moment ago: no host's own logins are asked
}
aw() {   # [VAR=value…] — one `write` in the current box, as the tick runs it
  env "$@" HOME="$D/home" TMPDIR="$D/tmp" FLEET_CONF_DIR="$D/conf" FLEET_NODE_STATE="$D/node" \
    FLEET_LIVE_ROOT="$GBIN/.." FLEET_PROC_LOADAVG="$WORK/loadavg" FLEET_ALERTS_NOW="$NOW" \
    FLEET_UI_LANG=en PATH="$STUB:$PATH" \
    bash "$GBIN/fleet-alerts.sh" write
  printf 'rc=%s\n' "$?"
}
# what a case left: every file under the box (not the lock dirs), epochs and ids masked
left() {
  ( cd "$D" && find conf tmp node -type f 2>/dev/null | LC_ALL=C sort | while IFS= read -r f; do
      printf -- '-- %s\n' "$f"; cat "$f"; done ) \
    | sed -E 's/ev-[0-9]+-[0-9]+-[0-9]+/ev-ID/g; s/[0-9]{9,}(\.[0-9]+)?/N/g; s/^(\{"ts":N,"id":)"[^"]*"/\1"X"/; s/[0-2][0-9]:[0-5][0-9]/HH:MM/g' \
    | sed "s|$D|BOX|g"
}
dump() {
  printf '== quiet\n'; box quiet; aw 2>&1; left

  printf '== units\n'; box units
  printf '%s\n' $((NOW - 10000)) > "$G/cleanup.tick"; printf '%s\n' $((NOW - 9000)) > "$G/base-sync.tick"
  printf '%s\n' "$NOW" > "$G/diskguard.tick"; printf '%s\n' $((NOW - 100)) > "$G/diskguard.kick.ts"
  printf 'start=%s\nphase_ts=%s\n' $((NOW - 20000)) $((NOW - 8000)) > "$G/collect.heartbeat"
  printf '%s\n' $((NOW - 200)) > "$G/collect.kick.ts"
  aw 2>&1; left
  printf '== units healed\n'
  printf '%s\n' "$NOW" > "$G/cleanup.tick"; printf '%s\n' "$NOW" > "$G/base-sync.tick"
  printf 'phase_ts=%s\n' "$NOW" > "$G/collect.heartbeat"
  aw 2>&1; left

  printf '== disk\n'; box disk
  aw STUB_DF_KB=5242880 2>&1; aw STUB_DF_KB=16777216 2>&1; aw 2>&1; left

  printf '== machine\n'; box machine
  aw FLEET_ALERTS_LOAD_PCT=10 FLEET_ALERTS_HOLD_SECS=0 FLEET_ALERTS_MEM_PCT=80 2>&1; left
  printf '== machine stands\n'
  aw FLEET_ALERTS_LOAD_PCT=10 FLEET_ALERTS_HOLD_SECS=0 FLEET_ALERTS_MEM_PCT=80 2>&1; left
  printf '== machine greys\n'
  aw FLEET_ALERTS_LOAD_LO_PCT=50 FLEET_ALERTS_MEM_PCT=99 FLEET_ALERTS_MEM_LO_PCT=95 FLEET_ALERTS_CALM_SECS=0 2>&1; left

  printf '== books\n'; box books
  mkdir -p "$G/alerts.stall"
  printf '%s\tev-1\tcfg-stale\tw1: 配置旧，空闲中 · runs an old configuration\n' $((NOW - 60)) > "$G/alerts.events"
  printf '%s\tev-2\tbreakage\ta "quoted" \\ word\n' $((NOW - 30)) >> "$G/alerts.events"
  printf '%s\tev-3\taccount-reauth\tnever a row of its own\n' $((NOW - 20)) >> "$G/alerts.events"
  printf '%s\tev-4\told\tpast its hour\n' $((NOW - 7200)) >> "$G/alerts.events"
  printf 'x\tev-5\tjunk\tno time\n' >> "$G/alerts.events"
  printf '%s\tissue-7\tacme:issue-7\tno answer for 20 min\n' $((NOW - 1200)) > "$G/alerts.stall/acme:issue-7"
  printf '%s\tgone\tacme:issue-8\texpired\n' $((NOW - 90000)) > "$G/alerts.stall/acme:issue-8"
  printf '%s\tok\n%s\tclaude\twork\talice@example.com\treauth_required\tclaude /login\n%s\tcodex\tmain\t\tok\t\n' \
    "$NOW" $((NOW - 500)) $((NOW - 400)) > "$G/account.reauth"
  printf '%s\t%s\n' $((NOW - 60)) $((NOW + 3600)) > "$G/account.all-capped"
  printf 'work\tfable\t%s\nwork\tfable\t%s\nwork\told\t%s\n' $((NOW + 600)) $((NOW + 900)) $((NOW - 5)) > "$G/account.model-limited"
  { printf '{"id":"gone-alarm","severity":"alarm","subject":"daemon","condition":"stale","value":"2 units","since":%s,"action":"kick-daemons","healed_at":0,"target":"","detail":"x"}\n' $((NOW - 900))
    printf '{"id":"old-trace","severity":"healed","subject":"disk","condition":"low","value":"3 GB","since":%s,"action":"disk","healed_at":%s,"target":"","detail":""}\n' $((NOW - 9000)) $((NOW - 4000))
    printf '{"id":"new-trace","severity":"healed","subject":"disk","condition":"low","value":"4 GB","since":%s,"action":"disk","healed_at":%s,"target":"","detail":""}\n' $((NOW - 900)) $((NOW - 600))
    printf '{"id":"needs-f-@3","severity":"needs","subject":"#12","condition":"question","value":"","since":%s,"action":"jump","healed_at":0,"target":"f:@3","detail":"which one?"}\n' $((NOW - 50))
    printf '{"id":"stall-acme:issue-7","severity":"needs","subject":"issue-7","condition":"stalled","value":"1m","since":%s,"action":"jump","healed_at":0,"target":"acme:issue-7","detail":"no answer"}\n' $((NOW - 1200))
    printf 'not a row\n'; } > "$G/alerts.ndjson"
  mkdir -p "$D/node/entry" "$D/node/fseventsd"
  printf '{"host_key_changed": {"old": "SHA256:aaaa", "new": "SHA256:bbbb"}}' > "$D/node/entry/reach.json"
  printf '{"at": 1.5, "message": "fseventsd restarted"}\n' > "$D/node/fseventsd/alert.json"
  aw 2>&1; left
  printf '== books again\n'; aw 2>&1; left
}

if [ -n "$REAL_TMUX" ]; then
  T() { "$REAL_TMUX" -L "$S" "$@"; }
  T -f /dev/null new-session -d -s "$S" -n home -x 200 -y 50 'exec sleep 600' 2>/dev/null || st_fail "could not start an isolated tmux server"
  SOCKP=$(T display-message -p '#{socket_path}')
  mkw() {   # <name> [<option> <value>]… → window id
    local id; id=$(T new-window -d -t "$S:" -n "$1" -P -F '#{window_id}' 'exec sleep 600'); shift
    while [ $# -ge 2 ]; do T set-option -w -t "$id" "$1" "$2"; shift 2; done
    printf '%s' "$id"
  }
fi
dump_tmux() {   # the needs rows: only a writer inside tmux sees the windows
  printf '== needs\n'; box needs
  mkw asks @claude_state needs @claude_needs ask @claude_state_ts "$((NOW - 40))" @issue 12 \
    @claude_needs_detail "$(printf 'which of the two "plans" do you want: %0130d' 7)" >/dev/null
  mkw perm @claude_state needs @claude_needs perm @claude_state_ts "$((NOW - 30))" >/dev/null
  mkw broke @claude_state failed @claude_state_ts "$((NOW - 20))" >/dev/null
  mkw busy @claude_state working @claude_state_ts "$NOW" >/dev/null
  mkw dash @claude_state needs >/dev/null
  aw TMUX="$SOCKP,1,0" 2>&1 | sed -E "s/needs-$S-@[0-9]+/needs-S-@W/g"
  left | sed -E "s/needs-$S-@[0-9]+/needs-S-@W/g; s/\"$S:@[0-9]+\"/\"S:@W\"/g"
  for w in asks perm broke busy dash; do T kill-window -t "$S:$w" 2>/dev/null; done
}

dump > "$WORK/alerts.got" 2>&1
[ -z "$REAL_TMUX" ] || dump_tmux >> "$WORK/alerts.got" 2>&1
GOLD="$BIN/reconcile-forks-golden.txt"
if [ -n "${RECONCILE_GOLDEN_WRITE:-}" ]; then cp "$WORK/alerts.got" "$GOLD"; printf 'wrote %s\n' "$GOLD"; exit 0; fi
if [ -n "$REAL_TMUX" ]; then want=$(cat "$GOLD"); else want=$(sed '/^== needs$/,$d' "$GOLD"); fi
if [ "$want" != "$(cat "$WORK/alerts.got")" ]; then
  printf '%s\n' "$want" | diff - "$WORK/alerts.got" | head -60 >&2
  st_miss "A: fleet-alerts.sh write prints or leaves something else than the pinned text (above: pinned < > got)"
else
  CHECKS=$((CHECKS + 1))
  st_ok "A: 12 writes over 6 sandboxes — output, exit status and every file left are the pinned text"
fi
g=$(cat "$WORK/alerts.got")
st_has "A: the stale units are named" "$g" '"id":"daemon-stale","severity":"alarm","subject":"daemon","condition":"stale","value":"2 units ↻"'
st_has "A: …with the two that are overdue" "$g" '"detail":"cleanup,base-sync"'
st_has "A: a machine row carries the host" "$g" 'testhost'
st_has "A: an event's quotes and backslash are cleaned" "$g" '"detail":"a quoted  word"'
st_has "A: the login to renew is a standing row" "$g" '"id":"account-reauth-claude-work","severity":"warning","subject":"accounts","condition":"reauth","value":"work"'
if [ -n "$REAL_TMUX" ]; then
  st_has "A: a window that asks is a needs row, its question cut to 120" "$g" '"id":"needs-S-@W","severity":"needs","subject":"#12","condition":"question"'
  st_has "A: …a permission and a failure too" "$(printf '%s' "$g" | grep -c '"severity":"needs","subject":"\(perm\|broke\)"')" 2
fi

# --- B. twins -------------------------------------------------------------------------
(
  export TMPDIR="$WORK/b/tmp" HOME="$WORK/b/home" FLEET_CONF_DIR="$WORK/b/conf"
  mkdir -p "$TMPDIR" "$HOME" "$FLEET_CONF_DIR"
  # shellcheck source=/dev/null
  . "$BIN/usage-lib.sh"; . "$BIN/fleet-daemon-lib.sh"; . "$BIN/fleet-alerts.sh"
  fleet_now_pin; _FLEET_NOW_S0=''   # one held second: an age asked twice is the same age
  fail=0
  same() { [ "$2" = "$3" ] || { printf 'FAIL: B: %s — the printing form [%s], the twin [%s]\n' "$1" "$2" "$3" >&2; fail=1; }; }
  for root in "$BIN/.." ""; do
    sd=$(fleet_daemon_state_dir "$root"); mkdir -p "$sd" "$TMPDIR/.claude-dash/global"
    for fx in none stale fresh kicked mixed; do
      rm -f "$sd"/*.tick "$sd"/*.kick.ts "$TMPDIR/.claude-dash/global/collect."* 2>/dev/null
      case "$fx" in
        stale) for u in $(fleet_daemon_unit_names); do printf '%s\n' $((NOW - 99999)) > "$sd/$u.tick"; done ;;
        fresh) for u in $(fleet_daemon_unit_names); do printf '%s\n' "$NOW" > "$sd/$u.tick"; done ;;
        kicked) for u in cleanup diskguard; do printf '%s\n' $((NOW - 99999)) > "$sd/$u.tick"; printf '%s\n' $((NOW - 77)) > "$sd/$u.kick.ts"; done
                printf '%s\n' $((NOW - 33)) > "$sd/base-sync.kick.ts"; printf 'junk\n' > "$sd/reconcile.kick.ts" ;;
        mixed) printf '%s\n' $((NOW - 99999)) > "$sd/install-sync.tick"; printf '%s\n' "$NOW" > "$sd/cleanup.tick"
               printf 'phase_ts=%s\n' $((NOW - 5000)) > "$TMPDIR/.claude-dash/global/collect.heartbeat"
               printf '%s\t%s\n' "$$" "$NOW" > "$TMPDIR/.claude-dash/global/collect.pid"
               printf '%s\n' $((NOW - 400)) > "$TMPDIR/.claude-dash/global/collect.kick.ts" ;;
      esac
      for skip in "" collect cleanup; do
        want=''
        for u in $(fleet_daemon_unit_names); do
          [ "$u" = "$skip" ] && continue
          [ -n "$(fleet_daemon_overdue "$u" "$root")" ] && want="${want:+$want }$u"
        done
        same "overdue_list $fx root=[$root] skip=[$skip]" "$want" "$(fleet_daemon_overdue_list "$root" "$skip")"
        fleet_daemon_overdue_list_v "$sd" "$skip"; same "overdue_list_v $fx [$skip]" "$want" "$FLEET_DAEMON_V"
        want=''
        for u in $(fleet_daemon_unit_names); do
          [ "$u" = "$skip" ] && continue
          ka=$(fleet_daemon_kick_age "$u" "$root"); [ -n "$ka" ] || continue
          { [ -z "$want" ] || [ "$ka" -lt "$want" ]; } && want=$ka
        done
        same "recent_kick $fx root=[$root] skip=[$skip]" "$want" "$(fleet_daemon_recent_kick "$root" "$skip")"
        fleet_daemon_recent_kick_v "$sd" "$skip"; same "recent_kick_v $fx [$skip]" "$want" "$FLEET_DAEMON_V"
      done
      fleet_collect_stale_age_v; same "collect stale age ($fx)" "$(fleet_collect_stale_age)" "$FLEET_USAGE_V"
      fleet_collect_kick_age_v; same "collect kick age ($fx)" "$(fleet_collect_kick_age)" "$FLEET_USAGE_V"
      want=n; { [ -n "$(fleet_collect_stale_age)" ] && { ka=$(fleet_collect_kick_age); [ -z "$ka" ] || [ "$ka" -ge 600 ]; }; } && want=y
      got=n; fleet_collect_kick_due && got=y
      same "collect kick due ($fx)" "$want" "$got"
    done
  done
  _fa_g_v; same "cache dir" "$(fleet_usage_cache_dir)" "$_FA_G"
  # a caller's own fleet_usage_cache_dir is the word every path follows
  ( fleet_usage_cache_dir() { printf '%s' /somewhere/else; }
    _fa_paths_v; [ "$_FA_F" = /somewhere/else/alerts.ndjson ] ) || { printf 'FAIL: B: the alert paths do not follow fleet_usage_cache_dir\n' >&2; fail=1; }
  _fa_paths_v
  same "alert file" "$(fleet_usage_cache_dir)/alerts.ndjson" "$(fleet_alerts_file)"
  same "stall dir" "$(fleet_usage_cache_dir)/alerts.stall" "$(fleet_alerts_stall_dir)"
  same "event book" "$(fleet_usage_cache_dir)/alerts.events" "$(fleet_alerts_events_file)"
  long=$(printf '%0200d' 3)
  for t in '' 'plain' 'a "q" \ b' "$(printf 'tab\there\nline two')" "$(printf 'ends in a break\n\n')x" "$long" "…$long"; do
    t=${t%x}
    _fa_clean_v "$t"; same "clean [$t]" "$(_fa_clean "$t")" "$_FA_V"
    _fa_detail_v "$t"; same "detail [${t:0:20}]" "$(_fa_detail "$t")" "$_FA_V"
  done
  exit "$fail"
) || st_miss "B: a twin answers differently from the printing form it stands in for (lines above)"
CHECKS=$((CHECKS + 1))
[ "$FAIL" != 0 ] || st_ok "B: the list / age / path / cleaner twins give the printing forms' answers over every fixture"

# --- C. the tick ----------------------------------------------------------------------
if [ -z "$REAL_TMUX" ]; then
  printf 'reconcile-forks-selftest: no tmux — C and D skipped\n'
  st_done
fi
C="$WORK/c"; mkdir -p "$C/conf/fleets/$S" "$C/conf/global" "$C/conf/accounts" "$C/home" "$C/tmp"
printf 'FLEET_REPO=acme/app\n' > "$C/conf/fleets/$S/conf"
# a shadow bin whose hub-pool fetch only says it was started
SB="$WORK/sbin"; mkdir -p "$SB"
for f in "$GBIN"/* "$GBIN"/.[!.]*; do [ -e "$f" ] && ln -s "$f" "$SB/${f##*/}"; done
rm -f "$SB/fleet-hub-pool.sh"
printf '#!/bin/sh\necho started >> "%s"\n' "$C/pool.log" > "$SB/fleet-hub-pool.sh"; chmod +x "$SB/fleet-hub-pool.sh"
CG="$C/tmp/.claude-dash/global"
tick() {   # [VAR=value…] — one whole tick
  env "$@" HOME="$C/home" TMPDIR="$C/tmp" FLEET_CONF_DIR="$C/conf" FLEET_NODE_STATE="$C/node" \
    FLEET_PS_CACHE_DIR="$C/ps" FLEET_TASK_NOTIFY=0 \
    bash "$SB/fleet-reconcile-tick.sh" >"$C/out" 2>"$C/err"
  printf '%s' "$?" > "$C/rc"
}
pool() { : > "$C/pool.log"; tick "$@"; sleep 0.3; grep -c started "$C/pool.log"; }
mkw w1 @claude_state working >/dev/null
mkw w2 @claude_state 'done' @claude_state_ts "$((NOW - 3600))" >/dev/null
mkw w3 @claude_state 'done' @claude_state_ts "$((NOW - 3600))" @loop 'kind=wakeup next=1 ttl=0' >/dev/null
st_eq "C: with no hub and no hub-pool.env the fetch is not started" 0 "$(pool)"
st_eq "C: the tick exits 0 and says nothing" "0||" "$(cat "$C/rc")|$(cat "$C/out")|$(cat "$C/err")"
: > "$C/conf/hub-pool.env"
st_eq "C: with no hub, a hub-pool.env left behind starts it (it removes the file)" 1 "$(pool)"
st_eq "C: with a hub and no stamp it starts" 1 "$(pool FLEET_HUB_URL=http://127.0.0.1:9)"
date +%s > "$C/conf/.hub-pool.checked"
st_eq "C: inside its TTL it is not started" 0 "$(pool FLEET_HUB_URL=http://127.0.0.1:9)"
st_eq "C: …CCQUOTA_HUB_URL is the same gate" 0 "$(pool CCQUOTA_HUB_URL=http://127.0.0.1:9/)"
printf '%s\n' "$((NOW - 400))" > "$C/conf/.hub-pool.checked"
st_eq "C: past the TTL it starts" 1 "$(pool FLEET_HUB_URL=http://127.0.0.1:9)"
st_eq "C: …a shorter FLEET_HUB_POOL_SECS too" 1 "$(date +%s > "$C/conf/.hub-pool.checked"; sleep 1.1; pool FLEET_HUB_URL=http://127.0.0.1:9 FLEET_HUB_POOL_SECS=1)"
printf 'junk\n' > "$C/conf/.hub-pool.checked"
st_eq "C: a stamp it cannot read is the script's to judge" 1 "$(pool FLEET_HUB_URL=http://127.0.0.1:9)"
rm -f "$C/conf/hub-pool.env" "$C/conf/.hub-pool.checked"
# the heartbeat: every line but an earlier tick's phase lines; this tick's phases after them
# (the state reconcile rewrites the file at the top of a tick; one tick without it
# shows what the tick's own last step keeps)
hb="$CG/reconcile.heartbeat"
printf 'kept=1\nt_old=9\nskipped_phases=old\nlast line, no newline' > "$hb"
rm -f "$SB/fleet-state-reconcile.py"; printf 'import sys\nsys.exit(0)\n' > "$SB/fleet-state-reconcile.py"
tick
rm -f "$SB/fleet-state-reconcile.py"; ln -s "$GBIN/fleet-state-reconcile.py" "$SB/fleet-state-reconcile.py"
h=$(cat "$hb")
st_has "C: the heartbeat keeps a line that is not a phase line" "$h" 'kept=1'
st_has "C: …and a last line with no newline" "$h" 'last line, no newline'
st_hasnt "C: …drops an earlier tick's t_ line" "$h" 't_old=9'
st_hasnt "C: …and its skipped_phases" "$h" 'skipped_phases=old'
st_has "C: this tick's phases are written" "$h" 't_modelcap='
st_has "C: …the alert write among them" "$h" 't_alerts='
st_eq "C: …and the last line is this tick's skipped_phases" 'skipped_phases=' "$(tail -1 "$hb")"
st_eq "C: no heartbeat temp file is left" '' "$(find "$CG" -name 'reconcile.heartbeat.*' | head -1)"
# the model-cap stamp: its four fields, a clean streak, a time for lastok / at
mc=$(sed -E 's/[0-9]{9,}/N/' "$CG/reconcile.modelcap.$S")
st_eq "C: a probe that answered leaves streak=0 and its time" "streak=0
lastok=N
step=
at=N" "$mc"
st_eq "C: the alert file was written by the tick" 1 "$([ -f "$CG/alerts.ndjson" ] && [ -f "$CG/alerts.ndjson.ts" ] && echo 1)"
st_ok "C: the hub-pool gate, the heartbeat and the model-cap stamp"

# --- D. budget ------------------------------------------------------------------------
box budget
printf '%s\tchecked\n' "$(($(date +%s) + 600))" > "$C/tmp/.claude-dash/global/account.reauth"
printf '%s\tchecked\n' "$(($(date +%s) + 600))" > "$G/account.reauth"
# A reading is an upper bound (others' forks only add to it): one within a budget
# proves it on any host; one over it is a failure only when three runs between
# quiet windows are all over (st_proc_budget: 0 within · 1 over for sure · 2 cannot
# tell), and is reported otherwise. «30 more windows add ≤ 30» is a difference, so
# the small tick's number must be its OWN count — the least of three ticks between
# quiet windows (st_proc_sure) — before «+ 30» is a budget.
alert_write() { env HOME="$D/home" TMPDIR="$D/tmp" FLEET_CONF_DIR="$D/conf" FLEET_NODE_STATE="$D/node" bash "$BIN/fleet-alerts.sh" write; }
a_tick() { env HOME="$C/home" TMPDIR="$C/tmp" FLEET_CONF_DIR="$C/conf" FLEET_NODE_STATE="$C/node" \
        FLEET_PS_CACHE_DIR="$C/ps" FLEET_TASK_NOTIFY=0 bash "$SB/fleet-reconcile-tick.sh"; }
st_proc_budget 40 5 alert_write; a_v=$?; a_n=$ST_PROCS
st_proc_budget 150 5 a_tick; s_v=$?; t_small=$ST_PROCS
t_own=''; if st_proc_sure a_tick; then t_own=$ST_PROCS; fi
i=0
while [ "$i" -lt 30 ]; do
  case $((i % 3)) in
    0) mkw "q$i" @claude_state working >/dev/null ;;
    1) mkw "q$i" @claude_state 'done' @claude_state_ts "$((NOW - 3600))" @loop 'kind=wakeup next=1 ttl=0' >/dev/null ;;
    2) mkw "q$i" @claude_state looping @claude_wait loop @loop "kind=wakeup next=$((NOW + 3600)) ttl=3600" >/dev/null ;;
  esac
  i=$((i + 1))
done
if [ -n "$t_own" ]; then st_proc_budget $((t_own + 30)) 5 a_tick; b_v=$?
else st_proc_count 5 a_tick; b_v=2; fi
t_big=$ST_PROCS
printf 'budget: processes, subshells included, each an upper bound — one alert write %s; a whole tick %s over 4 windows (its own count: %s), %s over 34\n' \
  "${a_n:-?}" "${t_small:-?}" "${t_own:-not read, the host is busy}" "${t_big:-?}"
[ "$a_v" != 1 ] || st_miss "D: one alert write is $a_n processes on a quiet host (budget 40)"
[ "$s_v" != 1 ] || st_miss "D: a quiet tick over 4 windows is $t_small processes on a quiet host (budget 150)"
[ "$b_v" != 1 ] || st_miss "D: 30 more quiet windows added $((t_big - t_own)) processes to a tick on a quiet host (budget 30): a process a window is back"
CHECKS=$((CHECKS + 3))
case "$a_v$s_v$b_v" in
  000) st_ok "D: the budgets hold" ;;
  *1*) ;;
  *) printf 'note D: the host is busy (or the pid counter wrapped) — verdicts: alert write %s · tick %s · 30 more windows %s (0 within · 2 not asserted)\n' "$a_v" "$s_v" "$b_v" ;;
esac
st_done
