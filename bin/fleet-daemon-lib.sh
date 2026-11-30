#!/bin/sh
# fleet-daemon-lib.sh — "is this interval daemon still being SCHEDULED?", asked
# of EVERY fleet daemon and asked RELATIVE TO ITS OWN INTERVAL (issue #639).
#
# Pure: sourcing defines functions only (like fleet-lib.sh / usage-lib.sh). No
# tmux, no network, no launchctl — every read here is a stamp file. The part that
# needs a daemon manager (is a tick running? kick it) lives in the one script
# that acts: bin/fleet-daemon-watch.sh.
#
# WHY WATCHING THE COLLECTOR WAS NOT ENOUGH. #636/#638 gave the collector an
# alarm (`✖ dash · stale`) and a rate-limited self-heal. Two days later the same
# machine showed the fault is not collector-shaped: launchd stopped scheduling
# EVERY StartInterval unit in this user domain, all of their logs freezing inside
# the same two minutes —
#
#   16:30:57 ledger-watch   16:31:04 base-sync     16:31:27 cleanup
#   16:31:44 dispatch       16:32:21 issue-bridge  16:32:32 quotawatch
#
# — while the two KeepAlive units (spinner, webhook) never missed a frame and
# `launchctl kickstart -k` revived each interval unit instantly. So cleanup stops
# reaping workers, dispatch stops autofilling, base-sync stops fast-forwarding
# the base, issue-bridge stops relaying comments, ledger-watch stops indexing
# closed sessions — all silently, because only the collector had a heartbeat that
# could go stale. Same-day control: the OTHER machine, on the same commit, was
# ticking normally — this is host state (13 days of uptime), not a fleet bug,
# which is exactly why the answer is VISIBILITY + SELF-HEAL on every unit rather
# than a fix to any one daemon.
#
# AND WHY AN ABSOLUTE THRESHOLD MISSED THE COMMON CASE. #638 alarmed on a
# heartbeat older than FLEET_COLLECT_STALE (600s — the collector's own supersede
# deadline). But launchd's degradation is not binary: the measured collector was
# running once per 7–14 MINUTES against StartInterval=60 — twelve times too slow,
# every number on the dash twelve times too old — and its heartbeat age never
# crossed 600s, so the verdict read `fresh 401 472` the whole time. What makes
# both shapes visible with ONE number is age measured in MULTIPLES OF THE UNIT'S
# OWN INTERVAL: a 60s unit silent for five intervals is broken, a 3600s unit
# silent for 400s is healthy. Hence FLEET_DAEMON_STALE_MULT (×5) over each unit's
# StartInterval, with FLEET_DAEMON_STALE_FLOOR (180s) so the 15s units do not
# alarm on one slow `gh` call.
#
# EVIDENCE OF LIFE is the NEWEST of two stamps, which is what keeps a slow tick
# from being mistaken for a pended one:
#   • the SCHEDULING stamp `<unit>.tick` — epoch written at the TOP of the
#     daemon's script, before any early exit, so "launchd never spawned me" stays
#     distinguishable from "I ran and had nothing to do" (a gated dispatch tick);
#   • the PROGRESS heartbeat some daemons already keep (collect.heartbeat,
#     quotawatch.heartbeat) — `phase_ts` advances at every phase boundary, so a
#     legitimately long tick keeps proving it is alive mid-run.
#
# STATE DIR — and the false `↻ dash kicked` #638 shipped with. The stamps are
# machine-wide, under the shared `global/` cache the status bar reads. That is
# right for the LIVE install and wrong for anybody else: a worker testing the
# self-heal inside its own `issue-<N>` worktree wrote `collect.kick.ts` into the
# live operator's status bar, which is how `↻ dash kicked 7m` appeared on a
# machine whose logs/collect-kick.log did not exist. So the state dir follows the
# INSTALL ROOT: the live install keeps the shared path (unchanged on-disk
# contract, same file usage-lib.sh reads), and any other checkout gets a private
# sibling whose stamps no live reader ever sees.
#
# Shell-options policy: SOURCED lib → no `set` (never impose options on a caller).

# --- the registry -------------------------------------------------------------
# "<unit> <StartInterval seconds> <evidence source>" — one line per daemon that
# launchd/systemd runs ON AN INTERVAL, which is exactly the population #639 is
# about. The two KeepAlive units (spinner, webhook) are deliberately absent: they
# are never pended, and the spinner is the hand that kicks the rest. The one
# KeepAlive row here (memguard) is listed in fleet_daemon_keepalive_units below.
#
# Evidence source (comma-separated, all MAXed with the `<unit>.tick` stamp):
#   `tick`      nothing beyond the scheduling stamp this lib writes
#   `hb:<file>` that daemon's own per-phase heartbeat in the shared global/ cache
#               (read for `phase_ts`, then `end`, then `start`)
#   `pid:<file>` an overlap-guard pid file: a LIVE tick counts as evidence NOW, not
#               as of when it started. This is what keeps a long tick from being
#               read as a pended one. The collector's phase heartbeat advances at
#               phase BOUNDARIES, and one phase can legitimately run for minutes —
#               a 551s `git` phase is on record from a big monorepo fleet — so
#               without this a 300s threshold would paint `✖ dash · stale` over a
#               collector that is working perfectly well, every single tick. A tick
#               older than FLEET_COLLECT_DEADLINE is NOT evidence: past that the
#               collector itself calls it wedged, kills it and supersedes it.
# Only `collect` gets an `hb:`.
#
# KEEP IN SYNC with launchd/*.plist.tmpl — bin/fleet-daemon-watch-selftest.sh
# parses every template's StartInterval and fails if this table disagrees, so the
# two cannot drift (the same lockstep rule dash-keymap-selftest.sh enforces).
fleet_daemon_units() {
  printf '%s\n' \
    'collect 60 hb:collect.heartbeat,pid:collect.pid' \
    'cleanup 60 tick' \
    'reconcile 60 tick' \
    'base-sync 60 tick' \
    'install-sync 1800 tick' \
    'diskguard 60 tick' \
    'ledger-watch 60 tick' \
    'worktree-autoclean 3600 tick' \
    'memguard 2 tick'
}

# fleet_daemon_keepalive_units — the registry rows that are KeepAlive loops, not
# StartInterval units. memguard (issue #1292) is one: launchd never pends it, but
# a loop can WEDGE (a `ps` hung on a dying machine), and a wedged memguard is the
# one failure nobody would see — so it stamps `<unit>.tick` every ~10s and its
# "interval" is its sample period. The spinner stays out: it is the hand that
# kicks. KEEP IN SYNC with the plists —
# bin/fleet-daemon-watch-selftest.sh checks that every KeepAlive plist in the
# registry is named here and vice versa.
fleet_daemon_keepalive_units() { printf '%s\n' memguard; }

# fleet_daemon_resident_units — the KeepAlive hands that stay OUT of the registry
# above (they are never pended, and the spinner is the one that kicks the rest),
# but can still be UNLOADED: a `launchctl bootout` takes a KeepAlive unit out of
# the domain, and launchd never brings back what it no longer knows. Nothing
# watched for that (issue #1849, audit #8), so the diskguard tick — an interval
# unit the spinner itself puts back — runs `fleet-daemon-watch.sh --resident`
# over these: each guards the other. A managed login has neither plist (the
# machine daemon runs them as KeepAlive children) and is skipped.
fleet_daemon_resident_units() { printf '%s\n' spinner; }

# fleet_daemon_client_units — the units a computer that hosts NO sessions (承载
# off, a pure client — issue #3534) still runs; every other template serves the
# sessions on this machine and is neither installed nor kept there
# (fleet-install-apply.sh's `daemons` step). The reasons, one per unit, are
# docs/dev/INSTALL.md «纯客户端装哪些后台»:
#   install-sync — the only thing that moves a full install's ~/.claude/fleet to
#                  stable (an install-line client has none: `fleet` updates it at
#                  start, fleet-client-update.sh); an interval tick, not resident,
#                  and its node half is already off on 承载 off (#2716).
# peerlink stays off: the standing links are the 看台's, and on a pure client the
# 看台 runs on its home machine — `fleet` reaches it over its own ssh.
fleet_daemon_client_units() { printf '%s\n' install-sync; }

# fleet_daemon_for_client <unit> — 0 iff a pure client keeps <unit>.
fleet_daemon_for_client() {
  case " $(fleet_daemon_client_units | tr '\n' ' ')" in *" ${1:-} "*) return 0 ;; esac
  return 1
}

# fleet_daemon_forget <unit> [root] — drop the unit's evidence of life (its tick
# stamp and any heartbeat the registry names), so a unit taken off this login on
# purpose is not read as a stalled one by the doctor or the watch.
fleet_daemon_forget() {
  _fdf_d=$(fleet_daemon_state_dir "${2:-}")
  _fdf_gl="${TMPDIR:-/tmp/claude-fleet-$(id -u)}/.claude-dash/global"
  rm -f "$_fdf_d/${1:-unknown}.tick" 2>/dev/null
  _fdf_src=$(fleet_daemon_field "${1:-}" 3)
  _fdf_ifs="$IFS"; IFS=','
  for _fdf_one in $_fdf_src; do
    case "$_fdf_one" in hb:*) rm -f "$_fdf_gl/${_fdf_one#hb:}" 2>/dev/null ;; esac
  done
  IFS="$_fdf_ifs"
  return 0
}

# fleet_daemon_unit_names — just the unit names, in registry order.
fleet_daemon_unit_names() { fleet_daemon_units | while read -r _fdn _fdi _fds; do
  [ -n "$_fdn" ] && printf '%s\n' "$_fdn"; done; }

# fleet_daemon_known <unit> — 0 iff the unit is in the registry.
fleet_daemon_known() {
  _fdk=$(fleet_daemon_units | while read -r _n _i _s; do
    [ "$_n" = "${1:-}" ] && printf 'y'; done)
  [ -n "$_fdk" ]
}

# fleet_daemon_field <unit> <2|3> — the interval or the evidence source.
fleet_daemon_field() {
  fleet_daemon_units | while read -r _n _i _s; do
    [ "$_n" = "${1:-}" ] || continue
    case "${2:-2}" in 3) printf '%s' "$_s" ;; *) printf '%s' "$_i" ;; esac
  done
}

# _fleet_daemon_key <unit> — the unit name as an env-var suffix (`-` → `_`), so a
# per-unit override reads FLEET_DAEMON_STALE_BASE_SYNC for `base-sync`.
# Forkless (issue #888): it was `printf | tr 'a-z-' 'A-Z_'`, and the status bar
# asks it twice per unit per render — 22 `tr` every 5s per attached client. POSIX
# sh has no case conversion, so it walks the name a character at a time; anything
# outside a-z and `-` passes through untouched, exactly as `tr` left it.
_fleet_daemon_key() { _fleet_daemon_key_v "${1:-}"; printf '%s' "$_fdk_out"; }
# _fleet_daemon_key_v <unit> — the same, left in $_fdk_out: no subshell to read it.
_fleet_daemon_key_v() {
  _fdk_in="${1:-}"; _fdk_out=''
  while [ -n "$_fdk_in" ]; do
    _fdk_rest="${_fdk_in#?}"; _fdk_c="${_fdk_in%"$_fdk_rest"}"; _fdk_in="$_fdk_rest"
    case "$_fdk_c" in
      a) _fdk_c=A ;; b) _fdk_c=B ;; c) _fdk_c=C ;; d) _fdk_c=D ;; e) _fdk_c=E ;;
      f) _fdk_c=F ;; g) _fdk_c=G ;; h) _fdk_c=H ;; i) _fdk_c=I ;; j) _fdk_c=J ;;
      k) _fdk_c=K ;; l) _fdk_c=L ;; m) _fdk_c=M ;; n) _fdk_c=N ;; o) _fdk_c=O ;;
      p) _fdk_c=P ;; q) _fdk_c=Q ;; r) _fdk_c=R ;; s) _fdk_c=S ;; t) _fdk_c=T ;;
      u) _fdk_c=U ;; v) _fdk_c=V ;; w) _fdk_c=W ;; x) _fdk_c=X ;; y) _fdk_c=Y ;;
      z) _fdk_c=Z ;; -) _fdk_c=_ ;;
    esac
    _fdk_out="$_fdk_out$_fdk_c"
  done
}

# --- the launchd SHAPE of a login's daemons (issue #1495) ------------------------
# One rule, read by everyone who names a unit on macOS. A console login runs its
# fleet daemons as gui LaunchAgents — ~/Library/LaunchAgents/com.claude-fleet.
# <unit>.plist, domain gui/<uid>; a guest login an admin set up (fleet-login-new.sh
# step 8, issue #1192) runs system LaunchDaemons carrying UserName —
# /Library/LaunchDaemons/com.claude-fleet.<login>.<unit>.plist, domain system.
# fleet-install-apply.sh keeps whichever shape the login has, and
# fleet-daemon-loaded.sh (hence fleet-doctor) has to look in the SAME place:
# until #1495 the probe knew only the gui `launchctl list`, so a system-shape
# login read «com.claude-fleet.cleanup is NOT installed» three lines under «13
# interval unit(s) ticking». Each script carried its own copy of the label rule;
# they live here now, so the two cannot disagree again.
# Pure: two `ls`, no launchctl — «is it loaded?» stays in the probe.
#   FLEET_LAUNCHD_AGENTS_DIR   gui plist dir     (default ~/Library/LaunchAgents)
#   FLEET_INSTALL_DAEMON_DIR   system plist dir  (default /Library/LaunchDaemons)
#   FLEET_INSTALL_LOGIN        the login         (default $USER, else `id -un`)
fleet_daemon_login()       { printf '%s' "${FLEET_INSTALL_LOGIN:-${USER:-$(id -un)}}"; }
fleet_daemon_agents_dir()  { printf '%s' "${FLEET_LAUNCHD_AGENTS_DIR:-$HOME/Library/LaunchAgents}"; }
fleet_daemon_daemons_dir() { printf '%s' "${FLEET_INSTALL_DAEMON_DIR:-/Library/LaunchDaemons}"; }

# fleet_daemon_shape [login] → `gui` | `system`. gui while ANY gui plist is
# installed (an agent outranks a system plist a removed guest login left behind),
# system when none is and a system plist for this login is, gui when neither —
# the rule fleet-install-apply.sh has always kept a login's shape by.
fleet_daemon_shape() {
  _fds_l="${1:-$(fleet_daemon_login)}"
  if ! ls "$(fleet_daemon_agents_dir)"/com.claude-fleet.*.plist >/dev/null 2>&1 \
     && ls "$(fleet_daemon_daemons_dir)/com.claude-fleet.$_fds_l".*.plist >/dev/null 2>&1; then
    printf 'system'
  else
    printf 'gui'
  fi
}

# fleet_node_manages [login] — the machine daemon (com.claude-fleet.node) runs this
# login's account tasks (issue #2332, EPIC #2329 C4): `account adopt` booted its
# own services out and wrote it into accounts.json. Then no per-login plist is
# rendered, loaded or probed for it. No accounts.json (every machine that is not
# managed) ⇒ false with no process spawned — byte for byte as before.
#   FLEET_NODE_STATE   the daemon's state dir (default /var/db/fleet-node)
fleet_node_manages() {
  _fnm_f="${FLEET_NODE_STATE:-/var/db/fleet-node}/accounts.json"
  [ -r "$_fnm_f" ] || return 1
  python3 -c 'import json, sys
try:
    a = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
sys.exit(0 if isinstance(a, dict) and isinstance(a.get(sys.argv[2]), dict) and a[sys.argv[2]].get("managed") else 1)' \
    "$_fnm_f" "${1:-$(fleet_daemon_login)}" 2>/dev/null
}

# fleet_daemon_label <unit> [shape] [login] → that unit's launchd label in that
# shape: com.claude-fleet.<unit> (gui) or com.claude-fleet.<login>.<unit>
# (system). Shape and login default to this login's.
fleet_daemon_label() {
  _fdl_l="${3:-$(fleet_daemon_login)}"
  case "${2:-$(fleet_daemon_shape "$_fdl_l")}" in
    system) printf 'com.claude-fleet.%s.%s' "$_fdl_l" "${1:-}" ;;
    *)      printf 'com.claude-fleet.%s' "${1:-}" ;;
  esac
}

# fleet_daemon_domain [shape] → the launchctl domain: gui/<uid> or system.
fleet_daemon_domain() {
  case "${1:-$(fleet_daemon_shape)}" in system) printf 'system' ;; *) printf 'gui/%s' "$(id -u)" ;; esac
}

# fleet_daemon_plist <unit> [shape] [login] → where that unit's plist lives.
fleet_daemon_plist() {
  _fdp_l="${3:-$(fleet_daemon_login)}"
  case "${2:-$(fleet_daemon_shape "$_fdp_l")}" in
    system) printf '%s/%s.plist' "$(fleet_daemon_daemons_dir)" "$(fleet_daemon_label "${1:-}" system "$_fdp_l")" ;;
    *)      printf '%s/%s.plist' "$(fleet_daemon_agents_dir)"  "$(fleet_daemon_label "${1:-}" gui)" ;;
  esac
}

# --- system-shape units that name a log file in their plist ----------------------
# launchd opens StandardOutPath / StandardErrorPath before it switches to the
# job's UserName, so the system shape names /dev/null there and the job's own
# /bin/sh wrapper opens its log as the login (fleet-install-apply.sh
# render_system). A unit installed before that still names its log in the plist.
# Replacing a system plist takes an admin; the login's own apply leaves such a
# unit running as installed and prints fleet_daemon_homelog_line once.
# fleet_daemon_plist_logs <plist> — 0 iff the plist sets StandardOutPath or
# StandardErrorPath to anything but /dev/null (plutil, else python3 plistlib).
fleet_daemon_plist_logs() {
  for _fpl_k in StandardOutPath StandardErrorPath; do
    if command -v plutil >/dev/null 2>&1; then
      _fpl_v=$(plutil -extract "$_fpl_k" raw -o - "$1" 2>/dev/null) || continue
    else
      _fpl_v=$(python3 -I -c 'import plistlib, sys
try:
    v = plistlib.load(open(sys.argv[1], "rb"))[sys.argv[2]]
except Exception:
    sys.exit(1)
print(v)' "$1" "$_fpl_k" 2>/dev/null) || continue
    fi
    [ -n "$_fpl_v" ] && [ "$_fpl_v" != /dev/null ] && return 0
  done
  return 1
}
# fleet_daemon_homelog_units [login] → the units (one per line) of that login's
# installed system plists (com.claude-fleet.<login>.<unit>.plist) that name a
# log file — nothing for a gui-shape login or one with no system plists.
fleet_daemon_homelog_units() {
  _fhu_l="${1:-$(fleet_daemon_login)}"
  for _fhu_f in "$(fleet_daemon_daemons_dir)/com.claude-fleet.$_fhu_l".*.plist; do
    [ -f "$_fhu_f" ] || continue
    fleet_daemon_plist_logs "$_fhu_f" || continue
    _fhu_u=${_fhu_f##*/com.claude-fleet."$_fhu_l".}; printf '%s\n' "${_fhu_u%.plist}"
  done
}
# fleet_daemon_homelog_line <login> <count> → the one line a login, its apply
# and its doctor show for those units (the same words everywhere).
fleet_daemon_homelog_line() {
  printf '%s of %s'"'"'s background services (system LaunchDaemons) still have launchd open their log in the home; they keep running as installed, and only an admin can replace them — ask the operator to run: ~/.claude/fleet/bin/fleet-login-new.sh %s --daemons-only --apply' \
    "$2" "$1" "$1"
}

# fleet_now — epoch seconds. `date +%s` unless the calling script PINNED its clock
# with fleet_now_pin: then the pin plus the shell's own $SECONDS since pinning, so
# every age this lib (and usage-lib.sh, which delegates here) computes shares ONE
# `date` fork per script run instead of paying one per age (issue #888: the status
# bar forked `date` 26 times per render). It stays live — accurate to ±1s — however
# long the script runs; a shell without $SECONDS (dash) holds the pinned value,
# which only a one-shot script should rely on. Neither bash 3.2 nor POSIX sh has
# $EPOCHSECONDS.
#
# The pin is keyed on $$ (unchanged in a subshell, different in any child process),
# so an accidentally exported pin cannot leak into a child script: the child's
# $SECONDS restarted at 0, and it simply falls back to `date`.
# shellcheck disable=SC3028  # $SECONDS is optional by design: absent (dash) → held pin
fleet_now() {
  if [ -n "${_FLEET_NOW:-}" ] && [ "${_FLEET_NOW_PID:-}" = "$$" ]; then
    if [ -n "${_FLEET_NOW_S0:-}" ]; then
      printf '%s' $(( _FLEET_NOW + SECONDS - _FLEET_NOW_S0 ))
    else
      printf '%s' "$_FLEET_NOW"
    fi
  else
    date +%s
  fi
}
# shellcheck disable=SC3028  # see fleet_now
fleet_now_pin() { _FLEET_NOW=$(date +%s); _FLEET_NOW_S0="${SECONDS:-}"; _FLEET_NOW_PID=$$; }

# fleet_daemon_state_dir [root] — where this install's daemon stamps live.
# The LIVE install (or an unknown root) gets the shared machine-wide global/ dir
# the status bar and fleet-doctor read; any other checkout gets a private sibling
# so a worker's test cannot write the operator's live status bar (see header).
# `root` is the install root, i.e. the caller's "$BIN/..".
fleet_daemon_state_dir() {
  _fd_root="${1:-${FLEET_DAEMON_ROOT:-}}"
  _fd_base="${TMPDIR:-/tmp/claude-fleet-$(id -u)}/.claude-dash"
  if [ -n "$_fd_root" ]; then
    _fd_rp=$(cd "$_fd_root" 2>/dev/null && pwd -P) || _fd_rp=''
    _fd_lp=$(cd "${FLEET_LIVE_ROOT:-$HOME/.claude/fleet}" 2>/dev/null && pwd -P) || _fd_lp=''
    if [ -n "$_fd_rp" ] && [ "$_fd_rp" != "$_fd_lp" ]; then
      printf '%s/dev-%s' "$_fd_base" "$(printf '%s' "$_fd_rp" | cksum | tr -cd '0-9')"
      return 0
    fi
  fi
  printf '%s/global' "$_fd_base"
}

# fleet_daemon_interval <unit> — the unit's StartInterval in seconds. Overridable
# per unit (FLEET_DAEMON_INTERVAL_<UNIT>) for a host that templated a different
# cadence; an unknown unit falls back to 60.
fleet_daemon_interval() {
  _fd_i=$(fleet_daemon_field "${1:-}" 2)
  _fd_o=''   # the eval below sets it from the per-unit env override, if any
  eval "_fd_o=\${FLEET_DAEMON_INTERVAL_$(_fleet_daemon_key "${1:-}"):-}"
  case "$_fd_o" in ''|*[!0-9]*) : ;; *) [ "$_fd_o" -gt 0 ] && _fd_i="$_fd_o" ;; esac
  case "$_fd_i" in ''|*[!0-9]*) _fd_i=60 ;; esac
  [ "$_fd_i" -gt 0 ] || _fd_i=60
  printf '%s' "$_fd_i"
}

# fleet_daemon_fair_budget <remaining-secs> <units-left-including-this> [floor] —
# an even split of a tick's remaining budget across the units (fleets) still to
# visit, so one slow unit cannot starve the rest WITHIN a tick (issue #850). The
# caller's cursor rotation already gives fairness ACROSS ticks; this gives it
# within one. Adaptive: a unit that finishes early shrinks the divisor for the
# next, handing over its leftover. Floored (default 5s) so every unit gets a
# usable slice, and capped at what remains so the total never overruns the tick.
fleet_daemon_fair_budget() {
  _fd_rem="${1:-0}"; _fd_n="${2:-1}"; _fd_fl="${3:-5}"
  case "$_fd_rem" in ''|*[!0-9]*) _fd_rem=0 ;; esac
  case "$_fd_n"   in ''|*[!0-9]*) _fd_n=1 ;; esac
  case "$_fd_fl"  in ''|*[!0-9]*) _fd_fl=5 ;; esac
  [ "$_fd_n" -ge 1 ] || _fd_n=1
  _fd_b=$(( _fd_rem / _fd_n ))
  [ "$_fd_b" -lt "$_fd_fl" ] && _fd_b="$_fd_fl"
  [ "$_fd_b" -gt "$_fd_rem" ] && _fd_b="$_fd_rem"
  printf '%s' "$_fd_b"
}


# fleet_daemon_stale_secs <unit> — the staleness threshold, RELATIVE to the unit's
# own interval: max(MULT × interval, FLOOR). An absolute per-unit override wins
# outright (FLEET_DAEMON_STALE_<UNIT>, and FLEET_COLLECT_STALE for `collect` so
# #638's knob keeps working).
#
# Defaults: MULT=5, FLOOR=180. Five intervals is well clear of one slow tick
# (the collector's phases are 1–3 min) yet far below the 7–14 min cadence #639
# measured; the floor keeps a short-interval unit from alarming on a single
# slow round-trip. Raise MULT on a fleet whose ticks
# are genuinely long — a big monorepo has been seen with a 551s git phase, and
# that host wants FLEET_DAEMON_STALE_COLLECT (or a bigger MULT), not silence.
fleet_daemon_stale_secs() {
  _fd_u="${1:-}"
  _fd_ov=''   # the eval below sets it from the per-unit env override, if any
  eval "_fd_ov=\${FLEET_DAEMON_STALE_$(_fleet_daemon_key "$_fd_u"):-}"
  [ "$_fd_u" = collect ] && [ -z "$_fd_ov" ] && _fd_ov="${FLEET_COLLECT_STALE:-}"
  case "$_fd_ov" in ''|*[!0-9]*) : ;; *) printf '%s' "$_fd_ov"; return 0 ;; esac
  _fd_m="${FLEET_DAEMON_STALE_MULT:-5}"; case "$_fd_m" in ''|*[!0-9]*) _fd_m=5 ;; esac
  [ "$_fd_m" -gt 0 ] || _fd_m=5
  _fd_f="${FLEET_DAEMON_STALE_FLOOR:-180}"; case "$_fd_f" in ''|*[!0-9]*) _fd_f=180 ;; esac
  _fd_t=$(( _fd_m * $(fleet_daemon_interval "$_fd_u") ))
  [ "$_fd_t" -ge "$_fd_f" ] || _fd_t="$_fd_f"
  printf '%s' "$_fd_t"
}

# fleet_daemon_wedged_secs <unit> — how long a RUNNING unit may show no progress
# before it counts as WEDGED rather than slow (issue #682). 0 disables it, and a
# unit is never wedged while it is still advancing its heartbeat.
#
# Why this exists. #639's self-heal has a deliberate guard: a unit whose state is
# `running` is never kicked, because `launchctl kickstart -k` KILLS the current
# invocation and aborting a merely-slow tick is worse than waiting for it. That
# was right about the remedy and wrong about the question — it treated "slow" and
# "stopped for ever" as one state. On 2026-09-15 collect and quotawatch each sat
# `running` and frozen for ~54 minutes; `--status` reported both `stale`, the
# alarm was accurate, and the self-heal stood down by design while the dash served
# 53-minute-old data with nothing left that could recover it.
#
# DURATION is what separates the two, and staleness is the honest duration to
# measure: a tick that is slow but alive stamps `phase_ts` at every phase boundary
# (see _fleet_daemon_hb_ts), so however long that tick runs its staleness stays
# small. A unit that has been stale for several whole alarm windows is not behind
# — it has stopped advancing its own heartbeat, and only then does it go down the
# normal ladder (kick → count → bootout/bootstrap).
#
# The threshold is a MULTIPLE of the unit's own staleness threshold, which is
# already per-unit and interval-derived, so a host that legitimately runs long
# ticks raises one knob and both numbers move together. Default MULT=3, i.e. 900s
# for a 60s unit like collect (3 x max(5 x 60, 180)). Note this is ~7x collect's
# 120s tick budget, not the 3x the issue first proposed: the budget is not visible
# from here, and a generous first setting is the right bias when the remedy aborts
# a live tick. FLEET_DAEMON_WEDGED_MULT retunes every unit;
# FLEET_DAEMON_WEDGED_<UNIT> sets one outright; either set to 0 restores the
# pre-#682 behaviour of never touching a running unit.
fleet_daemon_wedged_secs() {
  _fd_u="${1:-}"
  _fd_wo=''   # the eval below sets it from the per-unit env override, if any
  eval "_fd_wo=\${FLEET_DAEMON_WEDGED_$(_fleet_daemon_key "$_fd_u"):-}"
  case "$_fd_wo" in ''|*[!0-9]*) : ;; *) printf '%s' "$_fd_wo"; return 0 ;; esac
  _fd_wm="${FLEET_DAEMON_WEDGED_MULT:-3}"; case "$_fd_wm" in ''|*[!0-9]*) _fd_wm=3 ;; esac
  [ "$_fd_wm" -gt 0 ] || { printf '0'; return 0; }
  printf '%s' $(( _fd_wm * $(fleet_daemon_stale_secs "$_fd_u") ))
}

# _fleet_daemon_epoch <file> — the first line of <file> iff it is a positive
# integer, else 0. Builtin `read`, no fork: the status bar calls this ~10× every
# 5s per attached client.
_fleet_daemon_epoch() { _fleet_daemon_epoch_v "${1:-}"; printf '%s' "$_fd_e"; }
# _fleet_daemon_epoch_v <file> — the same, left in $_fd_e.
_fleet_daemon_epoch_v() {
  _fd_e=''
  [ -f "${1:-}" ] && IFS= read -r _fd_e < "$1" 2>/dev/null
  case "$_fd_e" in ''|*[!0-9]*) _fd_e=0 ;; esac
}

# _fleet_daemon_hb_ts <file> — a daemon's own per-phase heartbeat, as an epoch:
# `phase_ts` (written at every phase boundary, so it advances mid-tick), then
# `end`, then `start` for a partial or older file. 0 when there is none. Forkless
# for the same reason as above.
_fleet_daemon_hb_ts() { _fleet_daemon_hb_ts_v "${1:-}"; printf '%s' "$_fd_hb"; }
# _fleet_daemon_hb_ts_v <file> — the same, left in $_fd_hb.
_fleet_daemon_hb_ts_v() {
  _fd_p=0; _fd_n=0; _fd_s=0; _fd_hb=0
  [ -f "${1:-}" ] || return 0
  while IFS='=' read -r _fd_k _fd_v; do
    case "$_fd_v" in ''|*[!0-9]*) continue ;; esac
    case "$_fd_k" in
      phase_ts) _fd_p="$_fd_v" ;;
      end)      _fd_n="$_fd_v" ;;
      start)    _fd_s="$_fd_v" ;;
    esac
  done < "$1"
  if [ "$_fd_p" -gt 0 ]; then _fd_hb="$_fd_p"
  elif [ "$_fd_n" -gt 0 ]; then _fd_hb="$_fd_n"
  else _fd_hb="$_fd_s"; fi
}

# fleet_daemon_stamp_tick <unit> [root] — the SCHEDULING heartbeat. Called once at
# the top of each interval daemon, BEFORE any early exit, so a gated tick that
# does nothing still proves launchd spawned it. Never fatal: a daemon must not
# die because a stamp could not be written.
fleet_daemon_stamp_tick() {
  _fd_d=$(fleet_daemon_state_dir "${2:-}")
  [ -d "$_fd_d" ] || mkdir -p "$_fd_d" 2>/dev/null || return 0   # test first: no exec once it exists (#888)
  date +%s > "$_fd_d/${1:-unknown}.tick" 2>/dev/null || return 0
  return 0
}

# fleet_daemon_tick_ts <unit> [root] [state-dir] — epoch of the unit's last EVIDENCE OF LIFE:
# the newer of its scheduling stamp and its own progress heartbeat (see header).
# 0 = no evidence ever, which every caller treats as "say nothing": a fresh
# install, a host that never had this unit (#492 — ledger-watch was missing for
# months), or a daemon run by hand. Alarming there would only teach people to
# ignore the alarm.
fleet_daemon_tick_ts() {
  # A single registry sweep can pass the directory it already resolved (#4444).
  # Keep this explicit and per-call: a process-wide cache would go stale when a
  # live-root link moves or a caller switches checkouts.
  _fd_dir=${3:-}
  [ -n "$_fd_dir" ] || _fd_dir=$(fleet_daemon_state_dir "${2:-}")
  _fd_ts=$(_fleet_daemon_epoch "$_fd_dir/${1:-}.tick")
  _fd_gl="${TMPDIR:-/tmp/claude-fleet-$(id -u)}/.claude-dash/global"
  # Resolve the source list BEFORE narrowing IFS: fleet_daemon_field splits the
  # registry row with `read`, which honours IFS — running it under IFS=',' would
  # hand back the whole row instead of the third field.
  _fd_src=$(fleet_daemon_field "${1:-}" 3)
  _fd_ifs_save="$IFS"; IFS=','
  for _fd_one in $_fd_src; do
    case "$_fd_one" in
      hb:*)
        _fd_h=$(_fleet_daemon_hb_ts "$_fd_gl/${_fd_one#hb:}")
        [ "$_fd_h" -gt "$_fd_ts" ] && _fd_ts="$_fd_h" ;;
      pid:*)
        _fd_h=$(_fleet_daemon_inflight "$_fd_gl/${_fd_one#pid:}")
        [ "$_fd_h" -gt "$_fd_ts" ] && _fd_ts="$_fd_h" ;;
    esac
  done
  IFS="$_fd_ifs_save"
  printf '%s' "$_fd_ts"
}

# _fleet_daemon_inflight <pid-file> — NOW if that overlap-guard pid file ("pid<TAB>
# start-epoch") names a live process whose tick is younger than the collector's
# supersede deadline, else 0. `kill -0` is a builtin, so this stays forkless on the
# status bar's 5s path; deliberately no `ps` command check (that would fork), which
# leaves only pid REUSE as a way to be fooled — and the window is bounded by the
# deadline either way, after which a tick stops counting as alive at all.
_fleet_daemon_inflight() {
  [ -f "${1:-}" ] || { printf '0'; return 0; }
  _fd_tab=$(printf '\t')
  _fd_pid=''; _fd_pts=''
  IFS="$_fd_tab" read -r _fd_pid _fd_pts < "$1" 2>/dev/null
  case "$_fd_pid" in ''|*[!0-9]*) printf '0'; return 0 ;; esac
  case "$_fd_pts" in ''|*[!0-9]*) printf '0'; return 0 ;; esac
  kill -0 "$_fd_pid" 2>/dev/null || { printf '0'; return 0; }
  _fd_nw=$(fleet_now)
  if [ "$(( _fd_nw - _fd_pts ))" -lt "${FLEET_COLLECT_DEADLINE:-600}" ]; then
    printf '%s' "$_fd_nw"
  else
    printf '0'
  fi
}

# fleet_daemon_overdue <unit> [root] [state-dir] — evidence age in seconds IFF the unit is
# past its threshold; prints NOTHING when it is fresh or has never ticked. Same
# fail-open shape as fleet_collect_stale_age, which it generalizes.
fleet_daemon_overdue() {
  _fd_t=$(fleet_daemon_tick_ts "${1:-}" "${2:-}" "${3:-}")
  [ "$_fd_t" -gt 0 ] || return 0
  _fd_a=$(( $(fleet_now) - _fd_t ))
  [ "$_fd_a" -ge "$(fleet_daemon_stale_secs "${1:-}")" ] && printf '%s' "$_fd_a"
  return 0
}

# --- the same answers with NO fork: the watch's pass over healthy units ---------
# bin/fleet-daemon-watch.sh asks fleet_daemon_overdue of every registry unit every
# 30 s from the spinner, and on a healthy machine that is ALL it does. Each ask was
# a `$(…)` — a forked subshell — around more of them (tick_ts → epoch, field's
# pipeline, hb, stale_secs → key, interval → field, key, a `date`): ~15 processes a
# unit, ~140 a pass, none of which exec'd anything, so no PATH counter saw them
# (measured by pid delta, 2026-11-29). The functions below give the same answers in
# the CALLER's shell and leave them in variables: the registry is read once
# ($_FLEET_DAEMON_REG, one fork — it is a constant of this file), the clock once
# (fleet_now_pin), and a unit then costs none. They are twins, not replacements:
# the printing forms above stay what every other reader calls. KEEP IN SYNC —
# bin/fleet-daemon-watch-selftest.sh (the twins leg) asks both of every unit over
# every fixture and reds on a difference.
#
# fleet_daemon_unit_names_v — fleet_daemon_unit_names, space-separated, in
# $FLEET_DAEMON_V (the shape `fleet_daemon_unit_names | tr '\n' ' '` gave).
fleet_daemon_unit_names_v() {
  [ -n "${_FLEET_DAEMON_REG:-}" ] || _FLEET_DAEMON_REG=$(fleet_daemon_units)
  FLEET_DAEMON_V=''
  while read -r _fv_n _fv_i _fv_s; do
    [ -n "$_fv_n" ] && FLEET_DAEMON_V="$FLEET_DAEMON_V$_fv_n "
  done <<_FLEET_DAEMON_REG_EOF
$_FLEET_DAEMON_REG
_FLEET_DAEMON_REG_EOF
}

# _fleet_daemon_row_v <unit> — its registry row: $_fv_int (interval) $_fv_src
# (evidence source), both empty for a unit the registry does not hold.
_fleet_daemon_row_v() {
  [ -n "${_FLEET_DAEMON_REG:-}" ] || _FLEET_DAEMON_REG=$(fleet_daemon_units)
  _fv_int=''; _fv_src=''
  while read -r _fv_n _fv_i _fv_s; do
    [ "$_fv_n" = "${1:-}" ] && { _fv_int="$_fv_int$_fv_i"; _fv_src="$_fv_src$_fv_s"; }
  done <<_FLEET_DAEMON_REG_EOF
$_FLEET_DAEMON_REG
_FLEET_DAEMON_REG_EOF
}

# _fleet_now_v — fleet_now, in $_fv_now.
# shellcheck disable=SC3028  # see fleet_now
_fleet_now_v() {
  if [ -n "${_FLEET_NOW:-}" ] && [ "${_FLEET_NOW_PID:-}" = "$$" ]; then
    if [ -n "${_FLEET_NOW_S0:-}" ]; then _fv_now=$(( _FLEET_NOW + SECONDS - _FLEET_NOW_S0 ))
    else _fv_now="$_FLEET_NOW"; fi
  else
    _fv_now=$(date +%s)
  fi
}

# fleet_daemon_overdue_v <unit> <state-dir> — fleet_daemon_overdue <unit> <root>
# <state-dir>, in $FLEET_DAEMON_V: the evidence age in seconds iff the unit is past
# its threshold, empty when it is fresh or has never ticked. Call
# _fleet_daemon_row_v's registry read and fleet_now_pin are the only forks, once
# per process. Run under the default IFS, like every reader of the registry.
fleet_daemon_overdue_v() {
  FLEET_DAEMON_V=''
  _fleet_daemon_row_v "${1:-}"
  # tick_ts: the newest of the scheduling stamp and the row's own evidence
  _fleet_daemon_epoch_v "${2:-}/${1:-}.tick"; _fv_ts="$_fd_e"
  [ -n "${_FLEET_DAEMON_GL:-}" ] || _FLEET_DAEMON_GL="${TMPDIR:-/tmp/claude-fleet-$(id -u)}/.claude-dash/global"
  _fv_ifs="$IFS"; IFS=','
  for _fv_one in $_fv_src; do
    IFS="$_fv_ifs"
    case "$_fv_one" in
      hb:*)
        _fleet_daemon_hb_ts_v "$_FLEET_DAEMON_GL/${_fv_one#hb:}"
        [ "$_fd_hb" -gt "$_fv_ts" ] && _fv_ts="$_fd_hb" ;;
      pid:*)
        # _fleet_daemon_inflight: a live tick younger than the supersede deadline is evidence NOW
        _fv_pf="$_FLEET_DAEMON_GL/${_fv_one#pid:}"; _fv_pid=''; _fv_pts=''
        if [ -f "$_fv_pf" ]; then
          IFS='	' read -r _fv_pid _fv_pts < "$_fv_pf" 2>/dev/null
          case "$_fv_pid" in ''|*[!0-9]*) _fv_pts='' ;; esac
          case "$_fv_pts" in ''|*[!0-9]*) : ;; *)
            if kill -0 "$_fv_pid" 2>/dev/null; then
              _fleet_now_v
              [ "$(( _fv_now - _fv_pts ))" -lt "${FLEET_COLLECT_DEADLINE:-600}" ] \
                && [ "$_fv_now" -gt "$_fv_ts" ] && _fv_ts="$_fv_now"
            fi ;;
          esac
        fi ;;
    esac
    IFS=','
  done
  IFS="$_fv_ifs"
  [ "$_fv_ts" -gt 0 ] || return 0
  _fleet_now_v
  _fv_age=$(( _fv_now - _fv_ts ))
  # stale_secs: an absolute per-unit override, else max(MULT x interval, FLOOR)
  _fleet_daemon_key_v "${1:-}"
  _fv_thr=''
  eval "_fv_thr=\${FLEET_DAEMON_STALE_$_fdk_out:-}"
  [ "${1:-}" = collect ] && [ -z "$_fv_thr" ] && _fv_thr="${FLEET_COLLECT_STALE:-}"
  case "$_fv_thr" in ''|*[!0-9]*)
    _fv_o=''
    eval "_fv_o=\${FLEET_DAEMON_INTERVAL_$_fdk_out:-}"
    case "$_fv_o" in ''|*[!0-9]*) : ;; *) [ "$_fv_o" -gt 0 ] && _fv_int="$_fv_o" ;; esac
    case "$_fv_int" in ''|*[!0-9]*) _fv_int=60 ;; esac
    [ "$_fv_int" -gt 0 ] || _fv_int=60
    _fv_m="${FLEET_DAEMON_STALE_MULT:-5}"; case "$_fv_m" in ''|*[!0-9]*) _fv_m=5 ;; esac
    [ "$_fv_m" -gt 0 ] || _fv_m=5
    _fv_f="${FLEET_DAEMON_STALE_FLOOR:-180}"; case "$_fv_f" in ''|*[!0-9]*) _fv_f=180 ;; esac
    _fv_thr=$(( _fv_m * _fv_int ))
    [ "$_fv_thr" -ge "$_fv_f" ] || _fv_thr="$_fv_f" ;;
  esac
  [ "$_fv_age" -ge "$_fv_thr" ] && FLEET_DAEMON_V="$_fv_age"
  return 0
}

# fleet_daemon_kick_age <unit> [root] — seconds since this unit was last kicked, or
# nothing if it never was. The TRACE: the status bar keeps showing it for
# FLEET_DAEMON_KICK_TRACE after the unit recovers, so a self-heal is never silent.
fleet_daemon_kick_age() {
  _fd_k=$(_fleet_daemon_epoch "$(fleet_daemon_state_dir "${2:-}")/${1:-}.kick.ts")
  [ "$_fd_k" -gt 0 ] || return 0
  printf '%s' $(( $(fleet_now) - _fd_k ))
  return 0
}

# fleet_daemon_kick_cooldown <unit> — seconds between two kicks of the same unit,
# RELATIVE to the unit's own interval: max(MULT x interval, FLOOR). Same shape,
# and the same reason, as fleet_daemon_stale_secs above.
#
# WHY IT STOPPED BEING A FLAT 600s (issue #711). The flat number was chosen when
# the cooldown's only job was "do not let the kick itself become the load", and it
# was sized for the 60s units. Then the domain-wide stall arrived: when launchd
# spawns NOTHING, `launchctl kickstart` is an EXPLICIT command and therefore the
# only execution path left — so the self-heal's cooldown silently becomes every
# daemon's effective period. Measured on 2026-09-15: issue-bridge and pr-refresh,
# both StartInterval=15, running once per 600s. A comment
# relay that should land in 15s took up to ten minutes, and quotawatch — which
# exists as its own 60s unit precisely because an 85% quota watch once missed a
# whole 5-hour window (#551/#553) — was reduced to one look per ten minutes.
#
# One cooldown for units whose intervals differ by 240x cannot be right for both,
# so it now scales like every other number here. MULT=3 keeps the cooldown at or
# BELOW each unit's staleness threshold across the whole registry (3x15=45→60 vs
# 180; 3x60=180 vs 300; 3x3600 vs 18000), which is the property worth having: the
# staleness threshold — already per-unit and already tuned — goes back to being
# the thing that rate-limits kicks, and the cooldown goes back to being what it
# was for, a guard against two watch passes kicking the same unit twice in a row.
#
# FLEET_DAEMON_KICK_COOLDOWN still wins outright when set, now as an ABSOLUTE
# override rather than the default, and FLEET_COLLECT_KICK_COOLDOWN still governs
# `collect` (#638's knob). FLEET_DAEMON_KICK_COOLDOWN_<UNIT> sets one unit.
fleet_daemon_kick_cooldown() {
  _fd_u="${1:-}"
  _fd_c=''   # the eval below sets it from the per-unit env override, if any
  eval "_fd_c=\${FLEET_DAEMON_KICK_COOLDOWN_$(_fleet_daemon_key "$_fd_u"):-}"
  [ -z "$_fd_c" ] && [ "$_fd_u" = collect ] && _fd_c="${FLEET_COLLECT_KICK_COOLDOWN:-}"
  [ -z "$_fd_c" ] && _fd_c="${FLEET_DAEMON_KICK_COOLDOWN:-}"
  case "$_fd_c" in ''|*[!0-9]*) : ;; *) printf '%s' "$_fd_c"; return 0 ;; esac
  # MULT/FLOOR are read from their own names, never through the per-unit eval
  # above: no registry unit is called `mult` or `floor`, and the check below keeps
  # a garbage value from turning into a zero cooldown (i.e. no rate limit at all).
  _fd_cm="${FLEET_DAEMON_KICK_COOLDOWN_MULT:-3}"; case "$_fd_cm" in ''|*[!0-9]*) _fd_cm=3 ;; esac
  [ "$_fd_cm" -gt 0 ] || _fd_cm=3
  _fd_cf="${FLEET_DAEMON_KICK_COOLDOWN_FLOOR:-60}"; case "$_fd_cf" in ''|*[!0-9]*) _fd_cf=60 ;; esac
  _fd_ct=$(( _fd_cm * $(fleet_daemon_interval "$_fd_u") ))
  [ "$_fd_ct" -ge "$_fd_cf" ] || _fd_ct="$_fd_cf"
  printf '%s' "$_fd_ct"
}

# fleet_daemon_kick_fails <unit> [root] — how many kicks in a row have failed to
# bring this unit back. Zeroed the moment it ticks again.
#
# WHY IT IS COUNTED. A `launchctl kickstart -k` buys ONE execution, not restored
# scheduling. Measured on the #639 host over a 27.8-minute window, by `runs`:
#
#   collect       2650 → 2653   (3 runs where ~28 were due)
#   cleanup       1877 → 1877   (0)    base-sync    1774 → 1774   (0)
#   dispatch      1929 → 1929   (0)    ledger-watch 6931 → 6931   (0)
#   issue-bridge 15684 → 15684  (0)    quotawatch   1583 → 1583   (0)
#
# Six of the seven were not throttled, they were DEAD — and each had been kicked
# by hand minutes before the window opened: that hand-kick was their last run. So
# a self-heal that only ever kickstarts keeps a 60s unit alive at one run per
# cooldown and never restores its cadence. Past FLEET_DAEMON_RELOAD_AFTER
# ineffective kicks, bin/fleet-daemon-watch.sh escalates to a real unload+reload
# of the unit, which is what an operator does by hand in this situation.
fleet_daemon_kick_fails() {
  printf '%s' "$(_fleet_daemon_epoch "$(fleet_daemon_state_dir "${2:-}")/${1:-}.kick.fails")"
}

# fleet_daemon_reload_after — ineffective kicks before escalating to a reload
# (0 disables the escalation and leaves kickstart as the only remedy).
fleet_daemon_reload_after() {
  _fd_ra="${FLEET_DAEMON_RELOAD_AFTER:-3}"
  case "$_fd_ra" in ''|*[!0-9]*) _fd_ra=3 ;; esac
  printf '%s' "$_fd_ra"
}

# fleet_daemon_reload_cooldown — seconds between two reloads of the same unit. Far
# longer than the kick cooldown: a reload tears the unit out of the domain and puts
# it back, so it is the heavier hammer and must not become the routine one.
fleet_daemon_reload_cooldown() {
  _fd_rc="${FLEET_DAEMON_RELOAD_COOLDOWN:-1800}"
  case "$_fd_rc" in ''|*[!0-9]*) _fd_rc=1800 ;; esac
  printf '%s' "$_fd_rc"
}

# fleet_daemon_kick_due <unit> [root] — 0 iff the unit is overdue AND its last kick
# is older than the cooldown. The cheap PRE-FILTER (two file reads, no fork) that
# callers gate on before spawning the watcher; the watcher re-checks and claims
# atomically, which is the actual rate limit.
fleet_daemon_kick_due() {
  [ -n "$(fleet_daemon_overdue "${1:-}" "${2:-}")" ] || return 1
  _fd_ka=$(fleet_daemon_kick_age "${1:-}" "${2:-}")
  [ -n "$_fd_ka" ] || return 0
  [ "$_fd_ka" -ge "$(fleet_daemon_kick_cooldown "${1:-}")" ]
}

# fleet_daemon_overdue_list [root] [skip-unit] — space-separated names of every
# registry unit that is currently overdue, in registry order. What the status bar
# renders and what fleet-doctor reports; empty in the healthy case. `skip-unit`
# drops one name (the bar renders `collect` in its own `✖ dash · stale` alert,
# because a frozen dash is the symptom operators already know that phrase for).
fleet_daemon_overdue_list() {
  fleet_daemon_overdue_list_v "$(fleet_daemon_state_dir "${1:-}")" "${2:-}"
  printf '%s' "$FLEET_DAEMON_V"
}
# fleet_daemon_overdue_list_v <state-dir> [skip-unit] — the same list in
# $FLEET_DAEMON_V, from the state dir the caller already resolved: no process a
# unit (the registry's one read aside — see the twins above). It was a `$(…)`
# around fleet_daemon_overdue per unit, each resolving the state dir again: 115
# processes a call, every alert write (pid delta, 2026-11-29).
fleet_daemon_overdue_list_v() {
  _fd_out=''; _fd_sd="${1:-}"
  fleet_daemon_unit_names_v; _fd_names="$FLEET_DAEMON_V"
  for _fd_u in $_fd_names; do
    [ "$_fd_u" = "${2:-}" ] && continue
    fleet_daemon_overdue_v "$_fd_u" "$_fd_sd"
    [ -n "$FLEET_DAEMON_V" ] || continue
    _fd_out="${_fd_out:+$_fd_out }$_fd_u"
  done
  FLEET_DAEMON_V="$_fd_out"
}

# fleet_daemon_recent_kick [root] [skip-unit] — age in seconds of the MOST RECENT
# self-heal across the registry, or nothing if nothing was ever kicked. This is
# the aggregate TRACE: the status bar keeps showing it for FLEET_DAEMON_KICK_TRACE
# after the units recover, so a self-heal is never a silent one — #636's whole
# complaint was that the outage left no mark once it was over.
fleet_daemon_recent_kick() {
  fleet_daemon_recent_kick_v "$(fleet_daemon_state_dir "${1:-}")" "${2:-}"
  printf '%s' "$FLEET_DAEMON_V"
}
# fleet_daemon_recent_kick_v <state-dir> [skip-unit] — the same age in
# $FLEET_DAEMON_V, from the state dir the caller already resolved (it was 75
# processes a call: fleet_daemon_kick_age in a `$(…)` per unit).
fleet_daemon_recent_kick_v() {
  _fd_min=''; _fd_sd="${1:-}"
  fleet_daemon_unit_names_v; _fd_names="$FLEET_DAEMON_V"
  for _fd_u in $_fd_names; do
    [ "$_fd_u" = "${2:-}" ] && continue
    _fleet_daemon_epoch_v "$_fd_sd/$_fd_u.kick.ts"
    [ "$_fd_e" -gt 0 ] || continue
    _fleet_now_v; _fd_ka=$(( _fv_now - _fd_e ))
    { [ -z "$_fd_min" ] || [ "$_fd_ka" -lt "$_fd_min" ]; } && _fd_min="$_fd_ka"
  done
  FLEET_DAEMON_V="$_fd_min"
}

# --- the launchd DOMAIN verdict (issue #711) -----------------------------------
# Everything above this line asks "is THIS unit being scheduled?". These three ask
# the question one level up — "is this user's launchd domain scheduling ANYTHING?"
# — and they are pure cache accessors, because the measurement that answers it
# needs launchctl and 40 seconds of wall clock, and neither belongs in a lib the
# status bar sources ten times every five seconds. bin/fleet-launchd-probe.sh does
# the measuring and writes the line; fleet-doctor reads it.
#
# WHY THE ANSWER IS WORTH CACHING AT ALL. On 2026-09-15 the whole gui/501 domain
# stopped spawning jobs on this host — nine of nine interval units at `Δruns = 0`,
# and a brand-new throwaway agent bootstrapped alongside them never ran once, not
# even its RunAtLoad. Every per-unit alarm above was telling the truth and the
# nine of them together told a lie: that the FLEET's daemons were broken. They
# were not; the same install on the same commit was ticking normally on the other
# machine. One line that says "the domain stopped spawning, this is machine state,
# log out or reboot" is worth more than nine accurate ones that send the operator
# to read plists.
#
# Line format (TSV, one line): <epoch> <verdict> <ticks> <window> <interval> <runs>
# Verdicts: ok · no-interval (RunAtLoad only) · no-spawn (nothing at all).
# `unknown` is never written — an unmeasured run must not overwrite a real verdict.
_fleet_daemon_probe_file() { printf '%s/launchd-probe.verdict' "$(fleet_daemon_state_dir "${1:-}")"; }

# fleet_daemon_probe_write <verdict> <ticks> <window> <interval> <runs> [root]
fleet_daemon_probe_write() {
  _fd_pf=$(_fleet_daemon_probe_file "${6:-}")
  mkdir -p "$(fleet_daemon_state_dir "${6:-}")" 2>/dev/null || return 0
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$(date +%s)" "${1:-unknown}" "${2:-0}" \
    "${3:-0}" "${4:-0}" "${5:--}" > "$_fd_pf" 2>/dev/null || return 0
  return 0
}

# fleet_daemon_probe_line [root] — the raw cached line, or nothing.
fleet_daemon_probe_line() {
  _fd_pf=$(_fleet_daemon_probe_file "${1:-}")
  [ -f "$_fd_pf" ] || return 0
  IFS= read -r _fd_pl < "$_fd_pf" 2>/dev/null || return 0
  printf '%s' "${_fd_pl:-}"
}

# fleet_daemon_probe_age [root] — seconds since the verdict was measured, or
# nothing if none was.
fleet_daemon_probe_age() {
  _fd_pt=''
  _fd_pline=$(fleet_daemon_probe_line "${1:-}")
  [ -n "$_fd_pline" ] || return 0
  _fd_pt=${_fd_pline%%	*}
  case "$_fd_pt" in ''|*[!0-9]*) return 0 ;; esac
  printf '%s' $(( $(fleet_now) - _fd_pt ))
}

# fleet_daemon_probe_verdict [root] [ttl] — the cached verdict iff it is younger
# than `ttl` (default FLEET_LAUNCHD_PROBE_TTL, 900s; 0 = any age). Empty means
# "nobody has measured this recently", which is NOT the same as "fine" — every
# caller must treat the two differently or it reintroduces the confident-but-
# unmeasured answer this whole mechanism exists to avoid.
fleet_daemon_probe_verdict() {
  _fd_pline=$(fleet_daemon_probe_line "${1:-}")
  [ -n "$_fd_pline" ] || return 0
  _fd_pa=$(fleet_daemon_probe_age "${1:-}")
  [ -n "$_fd_pa" ] || return 0
  _fd_pttl="${2:-${FLEET_LAUNCHD_PROBE_TTL:-900}}"
  case "$_fd_pttl" in ''|*[!0-9]*) _fd_pttl=900 ;; esac
  [ "$_fd_pttl" -eq 0 ] || [ "$_fd_pa" -lt "$_fd_pttl" ] || return 0
  # field 2 of the TSV line
  _fd_pv=${_fd_pline#*	}; _fd_pv=${_fd_pv%%	*}
  case "$_fd_pv" in ok|no-interval|no-spawn) printf '%s' "$_fd_pv" ;; esac
  return 0
}

# fleet_daemon_kicked_recently [root] [window] — how many registry units the
# self-heal has kicked inside `window` seconds (default 3600).
#
# THE SIGNAL THAT SURVIVES A WORKING SELF-HEAL (issue #711). "How many units are
# overdue right now" is the obvious way to spot a domain-wide stall, and it is the
# one that stops working the moment the self-heal is any good: each kick buys one
# execution, so the unit reads FRESH again for a whole interval and the count of
# simultaneously-overdue units collapses to one or two. Measured on the wedged
# host with kicks running: 1 unit overdue, and 9 units each kicked ~110 seconds
# earlier, every one of them logging the same `kick → stale again → kick` cycle.
#
# So the count of units under active self-heal is the honest measure of "this is
# not one broken daemon". On a healthy machine it is 0 — a kick only ever happens
# because something stopped being scheduled, which is why #636 made the trace
# visible in the first place.
fleet_daemon_kicked_recently() {
  _fd_kw="${2:-3600}"; case "$_fd_kw" in ''|*[!0-9]*) _fd_kw=3600 ;; esac
  _fd_kn=0
  for _fd_ku in $(fleet_daemon_unit_names); do
    _fd_ka=$(fleet_daemon_kick_age "$_fd_ku" "${1:-}")
    [ -n "$_fd_ka" ] || continue
    [ "$_fd_ka" -lt "$_fd_kw" ] && _fd_kn=$(( _fd_kn + 1 ))
  done
  printf '%s' "$_fd_kn"
}

# --- the IDLE GATE (issue #1077) ----------------------------------------------
# A fleet with no live tmux server has nothing for collect / quotawatch to look
# at, yet launchd still starts each of them every 60s: on 2026-09-24 two logins
# with zero sessions (vincent, zx) did 2 fleets × 2 units × 60 = 240 full ticks an
# hour, plus a spinner stamping a heartbeat every 2s, all of it for nobody.
#
# launchd cannot be asked to slow a StartInterval down, so the daemon asks
# ITSELF, first thing, whether this tick has any work: `fleet_idle_gate <unit>`.
#   · any live fleet socket          → work (and forget the idle spell);
#   · no socket, idle < IDLE_AFTER    → work (a grace window: a fleet that was
#                                       just brought down still settles its caches);
#   · no socket, idle ≥ IDLE_AFTER    → work only when the last WORKING tick is
#                                       IDLE_AFTER old — so a 60s unit does ≤ 12
#                                       real ticks an hour instead of 60;
#   · a WAKE marker newer than the spell (fleet_daemon_wake, touched by every
#     spawn path and by fleet-up) → work now and restart the grace window, so a
#     session that is coming up never waits out a 5-minute gap.
# launchd's own `runs =` still counts every START — a gated tick is a process
# start, one stamp and a few file reads, then exit 0. What the gate removes is
# the WORK (gh fetches, git/ctx/usage scans, the model-cap sweep). The idle file
# counts both (`worked=` / `skipped=`) so the saving is readable after the fact.
#
# Knob: FLEET_DAEMON_IDLE_AFTER (seconds, default 300; 0 = off, the pre-#1077
# behaviour of working every tick). Fail OPEN everywhere: no socket enumerator,
# an unreadable state dir, a malformed stamp — each means "work", because a skipped
# tick is a saving and a wrongly-skipped one is a blind dash.
#
# The scheduling stamp (fleet_daemon_stamp_tick) is written BEFORE this gate by
# every caller, so a gated tick still proves launchd spawned it: the idle gate can
# never make a unit read `stale` to fleet-daemon-watch.

# fleet_idle_after — the knob, sanitized: seconds, 0 = gate off.
fleet_idle_after() {
  _fi_a="${FLEET_DAEMON_IDLE_AFTER-300}"
  case "$_fi_a" in ''|*[!0-9]*) _fi_a=300 ;; esac
  printf '%s' "$_fi_a"
}

# fleet_daemon_wake [root] — "a session is on its way": stamp <state>/wake with
# now, so every gated daemon works on its very next tick. Called by fleet-up and
# the spawn choke points. Never fatal, never prints.
fleet_daemon_wake() {
  _fw_d=$(fleet_daemon_state_dir "${1:-}")
  [ -d "$_fw_d" ] || mkdir -p "$_fw_d" 2>/dev/null || return 0
  fleet_now > "$_fw_d/wake.$$" 2>/dev/null && mv -f "$_fw_d/wake.$$" "$_fw_d/wake" 2>/dev/null
  return 0
}

# fleet_idle_gate <unit> [root] [live] — exit 0 = do this tick's work, 1 = skip it.
# `live` is the number of live fleet sockets when the caller already knows it;
# omitted, the gate asks fleet_sockets itself (the caller must have sourced
# fleet-lib.sh — without it the gate fails open). State: <state>/<unit>.idle, one
# line `since last worked skipped` (epochs, then counts), present only while idle.
fleet_idle_gate() {
  _fi_u="${1:-unknown}"
  _fi_after=$(fleet_idle_after)
  [ "$_fi_after" -gt 0 ] || return 0
  _fi_live="${3:-}"
  if [ -z "$_fi_live" ]; then
    command -v fleet_sockets >/dev/null 2>&1 || return 0
    # Boxed when fleet-lib's fleet_timebox is there (issue #653): a wedged tmux
    # server can hang `has-session`, and a probe that timed out found a server —
    # so a timeout counts as live, i.e. work.
    if command -v fleet_timebox >/dev/null 2>&1; then
      _fi_list=$(fleet_timebox "${FLEET_DAEMON_IDLE_PROBE_BUDGET:-20}" fleet_sockets 2>/dev/null)
      [ "$?" = 124 ] && return 0
    else
      _fi_list=$(fleet_sockets 2>/dev/null)
    fi
    _fi_live=0
    for _fi_s in $_fi_list; do _fi_live=$(( _fi_live + 1 )); done
  fi
  case "$_fi_live" in ''|*[!0-9]*) return 0 ;; esac
  _fi_d=$(fleet_daemon_state_dir "${2:-}")
  _fi_f="$_fi_d/$_fi_u.idle"
  if [ "$_fi_live" -gt 0 ]; then
    [ -f "$_fi_f" ] && rm -f "$_fi_f" 2>/dev/null   # test first: no fork on the busy path
    return 0
  fi
  [ -d "$_fi_d" ] || mkdir -p "$_fi_d" 2>/dev/null || return 0
  _fi_now=$(fleet_now)
  _fi_since='' _fi_last='' _fi_w='' _fi_k=''
  [ -f "$_fi_f" ] && read -r _fi_since _fi_last _fi_w _fi_k < "$_fi_f" 2>/dev/null
  case "$_fi_since" in ''|*[!0-9]*) _fi_since=$_fi_now _fi_last=0 _fi_w=0 _fi_k=0 ;; esac
  case "$_fi_last" in ''|*[!0-9]*) _fi_last=0 ;; esac
  case "$_fi_w" in ''|*[!0-9]*) _fi_w=0 ;; esac
  case "$_fi_k" in ''|*[!0-9]*) _fi_k=0 ;; esac
  _fi_wake=$(_fleet_daemon_epoch "$_fi_d/wake")
  _fi_go=0
  if [ "$_fi_wake" -gt 0 ] && [ "$_fi_wake" -ge "$_fi_since" ] && [ "$_fi_wake" -ge "$_fi_last" ]; then
    _fi_since=$_fi_now                                # a spawn: restart the grace window
  elif [ $(( _fi_now - _fi_since )) -lt "$_fi_after" ]; then
    :                                                 # grace: still settling
  elif [ $(( _fi_now - _fi_last )) -ge "$_fi_after" ]; then
    :                                                 # the quiet fleet's once-per-IDLE_AFTER tick
  else
    _fi_go=1
  fi
  if [ "$_fi_go" = 0 ]; then
    _fi_last=$_fi_now; _fi_w=$(( _fi_w + 1 ))
  else
    [ "$_fi_k" -eq 0 ] && printf 'fleet-idle: %s — no live fleet for %ss; working once every %ss until a session appears (FLEET_DAEMON_IDLE_AFTER=0 turns this off)\n' \
      "$_fi_u" $(( _fi_now - _fi_since )) "$_fi_after" >&2
    _fi_k=$(( _fi_k + 1 ))
  fi
  printf '%s %s %s %s\n' "$_fi_since" "$_fi_last" "$_fi_w" "$_fi_k" > "$_fi_f.$$" 2>/dev/null \
    && mv -f "$_fi_f.$$" "$_fi_f" 2>/dev/null
  return "$_fi_go"
}
