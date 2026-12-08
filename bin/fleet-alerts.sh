#!/bin/bash
# fleet-alerts.sh — the ONE producer of the fleet's alerts (issue #1238).
#
# Every tick writes $G/alerts.ndjson, one alert per line; the status bar, the
# `prefix !` popup and fleet-doctor only READ it. Before this each of them
# computed its own alarms and printed a whole sentence for each (the weekly
# pace gap, `⚠ daemon stale cleanup,dispatch+2 ↻3m`, …), so the bar's width moved with
# the bad news and a phone cut it off exactly when it mattered.
#
# THREE LEVELS + ONE TRACE — the icon and the colour always travel together:
#   ✖ alarm    (red)    what you see may be wrong / the fleet is flying blind
#   ▲ warning  (yellow) drifting, self-healing or a limit ahead — look when free
#   ● needs    (blue)   a session is waiting for a human
#   ↻ healed   (purple) not a level: a trace on the row for FLEET_ALERTS_TRACE
#                       (30m) after an alarm/warning cleared, so a recovery is
#                       never silent
#
# ONE GRAMMAR: `<icon> <subject> · <condition> · <value>`. Subjects are nouns the
# operator knows (quota, dash, daemon, disk, machine, service, accounts, model, #<issue>);
# conditions come from a closed list (stale, unreadable, uneven,
# low, load high, memory high, capped, all capped, reauth, question, permission,
# blocked, failed, waiting, stalled).
#
# A row (fixed key order — the readers parse it with ONE regex, no jq):
#   {"id":…,"severity":alarm|warning|needs|healed,"subject":…,"condition":…,
#    "value":…,"since":<epoch>,"action":…,"healed_at":<epoch|0>,
#    "target":…,"detail":…}
# action ∈ accounts | relogin | kick-collect | kick-daemons | disk | machine | services | jump | event  (every
# row has one: an alert with nothing to do about it is demoted or deleted, not shown).
#
# EVENTS (issue #1617): a background script never flashes a `display-message`
# of its own any more — a toast nobody was looking at is gone in 2s and cannot
# be read back. It calls `fleet-alerts.sh event <kind> <text>` (fleet_alert,
# THE one exit), which appends to $G/alerts.events (30-day rolling); compute
# turns an event younger than FLEET_ALERTS_EVENT_LIVE (1h) into a ▲ row (the
# bar's count goes up by one, ↵ in the popup reads the full text) and the popup
# lists the older ones below the live rows. Only the kinds in
# FLEET_ALERT_FLASH_KINDS — the four that need you NOW — still flash too.
#
# Usage:
#   fleet-alerts.sh write [--kick]   compute + write $G/alerts.ndjson
#                                    (--kick: also self-heal a stale collector,
#                                    rate-limited — the status bar's refresh)
#   fleet-alerts.sh refresh [--kick] write only when the file is older than
#                                    FLEET_ALERTS_TTL (5s), one writer at a time
#   fleet-alerts.sh counts           "<alarm> <warning> <needs>" (muted excluded)
#   fleet-alerts.sh bar              the status bar's fixed-width count segment
#   fleet-alerts.sh list [--level L] [--plain] [--history]   the popup's rows
#                                    (L = alarm | warning | needs | all;
#                                    --history: + the events past their hour)
#   fleet-alerts.sh mute <id>        silence a warning/needs for 1h (never an alarm)
#   fleet-alerts.sh act <id>         run the row's action (a kick detaches:
#                                    `kick` is its background half, #1242)
#   fleet-alerts.sh popup [--level L]  the `prefix !` popup (fzf)
#   fleet-alerts.sh stall <id> <subject> <target> [detail]
#                                    raise a `● <subject> · stalled` needs row
#                                    until `unstall <id>` (the last rung of
#                                    fleet-await.sh's stall ladder, issue #1268;
#                                    FLEET_ALERTS_STALL_TTL, 6h, ends a forgotten one)
#   fleet-alerts.sh unstall <id>     clear it
#   fleet-alerts.sh event [-L sock] <kind> <text>
#                                    record a background event (issue #1617);
#                                    a FLEET_ALERT_FLASH_KINDS kind also flashes
#                                    on <sock> (or the current server)
#
# Sourced (fleet-topbar.py does, every 5s per client) it only defines functions;
# the caller must already have usage-lib.sh + fleet-daemon-lib.sh loaded.

# its own directory with no process when the path it was run or sourced by is
# already what `cd … && pwd` prints — absolute, no `//`, `/./`, `/../`
_FA_BIN=${BASH_SOURCE[0]%/*}; case "$_FA_BIN/" in */./*|*/../*|*//*) _FA_BIN= ;; /*) [ -d "$_FA_BIN" ] || _FA_BIN= ;; *) _FA_BIN= ;; esac
if [ -z "$_FA_BIN" ]; then
  case "${BASH_SOURCE[0]}" in */*) _FA_BIN="${BASH_SOURCE[0]%/*}" ;; *) _FA_BIN=. ;; esac
  _FA_BIN="$(cd "${_FA_BIN:-/}" && pwd)"
fi

_FA_RE='^\{"id":"([^"]*)","severity":"([^"]*)","subject":"([^"]*)","condition":"([^"]*)","value":"([^"]*)","since":([0-9]+),"action":"([^"]*)","healed_at":([0-9]+),"target":"([^"]*)","detail":"([^"]*)"\}$'

# _fa_g_v → $_FA_G, the cache dir (fleet_usage_cache_dir's word — a caller may have
# its own). ONE `$(…)` a pass: a writer resolves it into its own local _FA_PASS_G,
# which every function it calls reads; a function called alone asks for itself.
# (Each of a dozen readers asked through its own subshell, every write.)
_fa_g_v() {
  if [ -n "${_FA_PASS_G:-}" ]; then _FA_G=$_FA_PASS_G; else _FA_G=$(fleet_usage_cache_dir); fi
}
# _fa_paths_v — where the alert files live, in variables (the ONE spelling of each
# name; the printing forms below read them): $_FA_G the cache dir, $_FA_F the
# alert file, $_FA_STALL the stall dir, $_FA_EVENTS the event book.
_fa_paths_v() {
  _fa_g_v
  _FA_F="$_FA_G/alerts.ndjson"; _FA_STALL="$_FA_G/alerts.stall"; _FA_EVENTS="$_FA_G/alerts.events"
}
fleet_alerts_file() { _fa_paths_v; printf '%s' "$_FA_F"; }
fleet_alerts_mute_file() { printf '%s/alerts.mute' "$(fleet_usage_cache_dir)"; }
fleet_alerts_stall_dir() { _fa_paths_v; printf '%s' "$_FA_STALL"; }

# fleet_alerts_stall <id> <subject> <target> [detail] / fleet_alerts_unstall <id>
# — a stall is raised by a PROCESS (fleet-await.sh), not observed by compute, so
# it is a file compute reads: one per id, `since<TAB>subject<TAB>target<TAB>detail`.
_fa_stall_id() { printf '%s' "${1:-}" | LC_ALL=C tr -cd 'A-Za-z0-9._:-'; }
# _fa_lw <fmt> — `tmux list-windows -a -F <fmt>`, every window once: a shell's view
# session (`<fleet>@view-<id>`, issue #1489) shares the fleet's windows and lists
# each again. Inline copy of fleet_lw in bin/fleet-lib.sh (the bar refreshes this
# script too often to source the lib) — KEEP IN SYNC.
_fa_lw() {
  tmux list-windows -a -F "#{window_id}:#{session_id}:#{session_name} $1" 2>/dev/null \
    | awk '{ if ($0 !~ /^@[0-9]+:\$[0-9]+:[^ ]+ /) { print; next }    # not a fleet_lw_fmt row (a test shim: canned rows): untouched
             i = index($0, " "); pre = substr($0, 1, i - 1); id = pre; sub(/:.*/, "", id)
             s = pre; sub(/^[^:]*:[^:]*:/, "", s)
             if (index(s, "@view-") || (id in seen)) next
             seen[id] = 1; print substr($0, i + 1) }'
}
fleet_alerts_stall() {
  local id d
  id=$(_fa_stall_id "${1:-}"); [ -n "$id" ] && [ -n "${2:-}" ] || {
    echo 'fleet-alerts.sh stall <id> <subject> <target> [detail]' >&2; return 2; }
  d=$(fleet_alerts_stall_dir); mkdir -p "$d" 2>/dev/null || return 1
  [ -f "$d/$id" ] && return 0                  # already raised: keep its since
  printf '%s\t%s\t%s\t%s\n' "$(fleet_now)" "$(_fa_clean "$2")" "$(_fa_clean "${3:-}")" \
    "$(_fa_clean "${4:-}")" > "$d/.$id.$$" && mv -f "$d/.$id.$$" "$d/$id"
}
fleet_alerts_unstall() {
  local id; id=$(_fa_stall_id "${1:-}"); [ -n "$id" ] || return 2
  rm -f "$(fleet_alerts_stall_dir)/$id"
}

# --- events (issue #1617) -----------------------------------------------------
# The flash whitelist — THE one place it is written. Everything else a daemon,
# hook or background helper has to say is recorded, never flashed:
#   hub-lost       the hub has not answered for FLEET_ALERTS_HUB_FLASH_SECS (5 min)
#   disk-red       free disk is at the spawn-refusal floor
#   account-reauth a profile's credential died and only a person signing in
#                  fixes it (issue #1469, EPIC #1665 C2) — its standing row is
#                  `▲ accounts · reauth`, this is the toast when it first happens
FLEET_ALERT_FLASH_KINDS='hub-lost disk-red account-reauth'
fleet_alerts_events_file() { _fa_paths_v; printf '%s' "$_FA_EVENTS"; }
fleet_alert_flashes() { case " $FLEET_ALERT_FLASH_KINDS " in *" ${1:-} "*) return 0 ;; esac; return 1; }

# _fa_events_prune <file> <now> — drop rows past FLEET_ALERTS_EVENT_KEEP (30
# days). The file is chronological, so only an old FIRST row costs a rewrite.
_fa_events_prune() {
  local f="$1" now="$2" keep="${FLEET_ALERTS_EVENT_KEEP:-2592000}" t=""
  case "$keep" in ''|*[!0-9]*) keep=2592000 ;; esac
  [ -s "$f" ] || return 0
  IFS=$'\t' read -r t _ < "$f" 2>/dev/null
  case "$t" in ''|*[!0-9]*) t=0 ;; esac
  [ $(( now - t )) -ge "$keep" ] || return 0
  awk -F '\t' -v c=$(( now - keep )) '$1 ~ /^[0-9]+$/ && $1 >= c' "$f" > "$f.$$" 2>/dev/null \
    && mv -f "$f.$$" "$f" 2>/dev/null || rm -f "$f.$$"
}

# fleet_alert [-L sock] <kind> <text> — THE exit for anything a background path
# has to tell the operator. One row `epoch<TAB>id<TAB>kind<TAB>text`; the same
# kind + text within FLEET_ALERTS_EVENT_DEDUP (60s) is one event (a daemon fans
# one message out over every fleet socket). A whitelisted kind also flashes on
# <sock> — every call, so each fleet's screen gets it once.
fleet_alert() {
  local sock="" kind text f now dup=0 lt lk lx dd="${FLEET_ALERTS_EVENT_DEDUP:-60}"
  [ "${1:-}" = -L ] && { sock="${2:-}"; shift 2 2>/dev/null || shift $#; }
  kind=$(_fa_stall_id "${1:-}"); text=$(_fa_clean "${2:-}")
  [ -n "$kind" ] && [ -n "$text" ] || { echo 'fleet-alerts.sh event [-L sock] <kind> <text>' >&2; return 2; }
  case "$dd" in ''|*[!0-9]*) dd=60 ;; esac
  f=$(fleet_alerts_events_file); mkdir -p "${f%/*}" 2>/dev/null || return 1
  now=$(fleet_now)
  if [ -s "$f" ]; then
    while IFS=$'\t' read -r lt _ lk lx; do
      case "$lt" in ''|*[!0-9]*) continue ;; esac
      [ "$lk" = "$kind" ] && [ "$lx" = "$text" ] && [ $(( now - lt )) -lt "$dd" ] && dup=1
    done <<EOF
$(tail -n 20 "$f" 2>/dev/null)
EOF
  fi
  if [ "$dup" = 0 ]; then
    _fa_events_prune "$f" "$now"
    printf '%s\t%s\t%s\t%s\n' "$now" "ev-$now-$$-${RANDOM:-0}" "$kind" "$text" >> "$f"
  fi
  # the one record of what was said (T675): every event is a notice too, drawn on
  # every client of <sock> only for a kind that needs you NOW — a warn, 6 s. A
  # result nobody took (child-report) is booked by orphan() itself, with its id (T701)
  if [ "$kind" = child-report ]; then
    :
  elif fleet_alert_flashes "$kind"; then
    _fa_notice warn "$text" --all --kind alert --source "alert:$kind" ${sock:+--sock "$sock"}
  elif [ "$dup" = 0 ]; then
    _fa_notice info "$text" --no-draw --kind alert --source "alert:$kind"
  fi
  return 0
}

# _fa_notice <level> <text> [fleet_notice.py notify options…] — the one on-screen
# road (T675, bin/fleet_notice.py); never fails the caller
_fa_notice() {
  python3 "$_FA_BIN/fleet_notice.py" notify "$@" </dev/null >/dev/null 2>&1 || :
}

# _fa_hub_flash <now> — the hub-lost member of the whitelist: once per outage
# (keyed on the hub's last answer), after FLEET_ALERTS_HUB_FLASH_SECS. Only where
# the status lib is loaded (the bar) and only on a login that has a hub at all
# (global/hub_ok exists, from fleet-hub-sessions.sh); an answer older than a day
# is a hub switched off, not an outage.
_fa_hub_flash() {
  local now="$1" secs="${FLEET_ALERTS_HUB_FLASH_SECS:-300}" mk last=""
  command -v fleet_status_hub_ok >/dev/null 2>&1 || return 0
  [ -s "${FLEET_STATUS_G:-/nonexistent}/hub_ok" ] || return 0
  case "$secs" in ''|*[!0-9]*) secs=300 ;; esac
  fleet_status_hub_ok 0
  [ "${FSH_TS:-0}" -gt 0 ] || return 0
  fleet_status_hub_lost "$now" || return 0
  [ "$FSH_AGE" -ge "$secs" ] && [ "$FSH_AGE" -lt 86400 ] || return 0
  mk="$(fleet_usage_cache_dir)/alerts.hub-lost"
  [ -f "$mk" ] && IFS= read -r last < "$mk" 2>/dev/null
  [ "$last" = "$FSH_TS" ] && return 0
  printf '%s\n' "$FSH_TS" > "$mk" 2>/dev/null || return 0
  fleet_alert hub-lost "fleet: hub unreachable for $(fleet_usage_human_secs "$FSH_AGE") — remote sessions are not refreshing; sessions here keep working"
}

# _fa_reauth <now> — one `▲ accounts · reauth · <profile>` row per profile whose
# login is reauth_required, off $G/account.reauth. .fleet-account.py stamps that
# file on every read of the profiles — it is the ONE judge of a login's
# validity (EPIC #1665), so the bar never parses `ccquota codex list` itself —
# and this refreshes it through `logins` when the header is older than
# FLEET_ALERTS_REAUTH_SECS (60). The row stands while the state does (its
# first-seen time comes from the stamp; write's ↻ trace follows when it
# clears) and its detail carries the one command that fixes it. A profile NEWLY
# in that state is also an account-reauth EVENT — the flash kind — which is
# never a live row of its own (see the events loop): the standing row is the
# alert, the event is the toast plus its line in the history.
# ↵ on the row signs that profile in again (action `relogin`, target
# `<agent>/<profile>` → fleet-relogin.sh login, issue #1669). And on every refresh
# a switch the dead login stopped (handoffs/retry/*/pending — a glob, no fork
# while there is none) is handed to `fleet-relogin.sh resume`, detached: it
# retries each one whose target can log in now, so a login fixed ANYWHERE (the
# popup, another terminal, the hub) finishes the switch within a minute.
# Degenerate: no .fleet-account.py beside this script (a shell-only client,
# #1484) ⇒ nothing is refreshed or drawn; no ccquota / no Codex ⇒ the header
# says `unavailable` and nothing is drawn, retried a minute later.
_fa_reauth() {
  local now="$1" af py secs="${FLEET_ALERTS_REAUTH_SECS:-60}" at="" old="|" since agent prof acct st cmd key text
  _fa_g_v; af="$_FA_G/account.reauth"; py="$_FA_BIN/.fleet-account.py"
  case "$secs" in ''|*[!0-9]*) secs=60 ;; esac
  if [ -f "$af" ]; then
    IFS=$'\t' read -r at _ < "$af" 2>/dev/null
    # the rows under the header: the file read by the shell (it was a `tail -n +2`)
    { IFS= read -r _
      while IFS=$'\t' read -r since agent prof _; do
        [ -n "$agent" ] && [ -n "$prof" ] && old="$old$agent/$prof|"
      done; } < "$af" 2>/dev/null
  fi
  case "$at" in ''|*[!0-9]*) at=0 ;; esac
  if [ -f "$py" ] && [ $(( now - at )) -ge "$secs" ]; then
    if ! python3 "$py" logins >/dev/null 2>&1; then
      mkdir -p "${af%/*}" 2>/dev/null
      printf '%s\tunavailable\n' "$now" > "$af.$$" 2>/dev/null && mv -f "$af.$$" "$af" 2>/dev/null
    else
      _fa_retry_kick
    fi
  fi
  [ -s "$af" ] || return 0
  { IFS= read -r _
    while IFS=$'\t' read -r since agent prof acct st cmd; do
      case "$since" in ''|*[!0-9]*) continue ;; esac
      [ -n "$agent" ] && [ -n "$prof" ] && [ "$st" = reauth_required ] || continue
      key="$agent/$prof"
      text="$agent ${acct:-$prof} needs re-login — run: ${cmd:-sign in again}"
      _fa_row "account-reauth-$(_fa_stall_id "$agent-$prof")" warning accounts reauth "$prof" "$since" relogin 0 "$key" "$text"
      case "$old" in *"|$key|"*) ;; *) fleet_alert account-reauth "accounts: $text" </dev/null ;; esac
    done; } < "$af"
}

# _fa_retry_kick — a pending retry record (issue #1669) ⇒ `fleet-relogin.sh resume`,
# detached; it holds its own one-at-a-time lock and asks each target's login.
_fa_retry_kick() {
  local f
  [ -f "$_FA_BIN/fleet-relogin.sh" ] || return 0
  for f in "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}"/handoffs/retry/*/pending; do
    [ -e "$f" ] || return 0
    _fa_detach "bash '$_FA_BIN/fleet-relogin.sh' resume"
    return 0
  done
}

# _fa_clean <s> — a value safe inside a JSON string and a TSV field.
_fa_clean() {
  local s="${1:-}"
  s=${s//\\/}; s=${s//\"/}; s=${s//$'\t'/ }; s=${s//$'\n'/ }
  printf '%s' "$s"
}
# _fa_clean_v <s> — the same value in $_FA_V: no subshell (a row cleans three).
_fa_clean_v() {
  _FA_V="${1:-}"
  _FA_V=${_FA_V//\\/}; _FA_V=${_FA_V//\"/}; _FA_V=${_FA_V//$'\t'/ }; _FA_V=${_FA_V//$'\n'/ }
}

# _fa_row id sev subject condition value since action healed_at target detail
# → one row on stdout (the compute → write interchange format), fields split by
# the ASCII unit separator: tab is IFS WHITESPACE, so `read` would collapse an
# empty field and shift every one after it.
_FA_US=$'\037'
_fa_row() {
  local v5 v9
  _fa_clean_v "$5"; v5=$_FA_V; _fa_clean_v "${9:-}"; v9=$_FA_V; _fa_clean_v "${10:-}"
  printf "%s${_FA_US}%s${_FA_US}%s${_FA_US}%s${_FA_US}%s${_FA_US}%s${_FA_US}%s${_FA_US}%s${_FA_US}%s${_FA_US}%s\n" \
    "$1" "$2" "$3" "$4" "$v5" "${6:-0}" "$7" "${8:-0}" "$v9" "$_FA_V"
}

# _fa_detail <text> → at most 120 characters (issue #1951: a needs row's question).
# The writers cut already; this is the row's own bound, builtins only.
_fa_detail() {
  local t="${1:-}"
  [ "${#t}" -gt 120 ] && t="${t:0:119}…"
  printf '%s' "$t"
}
# _fa_detail_v <text> — the same words in $_FA_V (what a `$(…)` around the one
# above gives: a trailing newline is not part of them).
_fa_detail_v() {
  _FA_V="${1:-}"
  [ "${#_FA_V}" -gt 120 ] && _FA_V="${_FA_V:0:119}…"
  while [ "${_FA_V%$'\n'}" != "$_FA_V" ]; do _FA_V=${_FA_V%$'\n'}; done
}

# _fa_json <tsv row> → the ndjson line.
_fa_json() {
  local id sev su co va si ac he ta de
  IFS=$_FA_US read -r id sev su co va si ac he ta de <<< "$1"
  case "$si" in ''|*[!0-9]*) si=0 ;; esac
  case "$he" in ''|*[!0-9]*) he=0 ;; esac
  printf '{"id":"%s","severity":"%s","subject":"%s","condition":"%s","value":"%s","since":%s,"action":"%s","healed_at":%s,"target":"%s","detail":"%s"}\n' \
    "$id" "$sev" "$su" "$co" "$va" "$si" "$ac" "$he" "$ta" "$de"
}

# _fa_hhmm <epoch> — local HH:MM (BSD date -r, GNU date -d).
_fa_hhmm() { date -r "$1" '+%H:%M' 2>/dev/null || date -d "@$1" '+%H:%M' 2>/dev/null || printf '?'; }

# _fa_loadpc <load1> <ncpu> → FA_LOADPC, the 1-minute load PER CORE in
# hundredths (`1.57` on 10 cores → 15), and FA_LOAD, the same with one decimal,
# rounded (`0.2`) — '' both when either reading is unusable. Integer math, no awk
# (the figure the bar drew as 负载 before issue #1616, the same on every machine).
_fa_loadpc() {
  local lp lf t
  FA_LOADPC='' FA_LOAD=''
  lp=${1%%.*}; lf=${1#*.}; [ "$lf" = "$1" ] && lf=0
  lf="${lf}00"; lf=${lf:0:2}
  case "$lp" in ''|*[!0-9]*) return 0 ;; esac
  case "$lf" in *[!0-9]*) lf=00 ;; esac
  case "${2:-}" in ''|*[!0-9]*|0) return 0 ;; esac
  FA_LOADPC=$(( (10#$lp * 100 + 10#$lf) / $2 )); t=$(( (FA_LOADPC + 5) / 10 ))
  # shellcheck disable=SC2034  # the rounded figure: forkless-hotpath-selftest.sh reads it
  FA_LOAD="$(( t / 10 )).$(( t % 10 ))"
}

# _fa_machine → FA_LOADPC (the 1-minute load per core, in hundredths) and
# FA_MEMPC (used memory %), '' when unreadable. One sysctl + one vm_stat on
# macOS (active + wired + compressed ≈ used, as the bar measured it), /proc +
# free on Linux; run once per FLEET_ALERTS_TTL by the one writer, never per
# client.
_fa_machine() {
  local sysv ncpu='' memsize=0 page=16384 load1='' rest used='' total='' pages
  FA_MEMPC=''
  case "${OSTYPE:-}" in
    darwin*)
      sysv=$(sysctl -n hw.ncpu hw.memsize hw.pagesize vm.loadavg 2>/dev/null)
      read -r ncpu memsize page rest <<< "${sysv//$'\n'/ }"
      rest=${rest#\{ }; load1=${rest%% *}
      case "${memsize:-}" in ''|*[!0-9]*) memsize=0 ;; esac
      case "${page:-}" in ''|*[!0-9]*|0) page=16384 ;; esac
      total=$(( memsize / 1048576 ))
      pages=$(vm_stat 2>/dev/null | awk '
        /Pages active/                 {gsub(/\./,"",$3); u+=$3}
        /Pages wired/                  {gsub(/\./,"",$4); u+=$4}
        /Pages occupied by compressor/ {gsub(/\./,"",$5); u+=$5}
        END {printf "%d", u}')
      case "${pages:-}" in ''|*[!0-9]*) pages=0 ;; esac
      used=$(( pages * page / 1048576 )) ;;
    *)
      read -r load1 rest < "${FLEET_PROC_LOADAVG:-/proc/loadavg}" 2>/dev/null   # the seam: a test's own file
      ncpu=$(getconf _NPROCESSORS_ONLN 2>/dev/null)
      command -v free >/dev/null 2>&1 && read -r used total <<< "$(free -m | awk '/Mem:/ {print $3, $2}')" ;;
  esac
  _fa_loadpc "$load1" "$ncpu"
  case "${used:-}${total:-}" in ''|*[!0-9]*) ;; *)
    [ "${total:-0}" -gt 0 ] && FA_MEMPC=$(( used * 100 / total )) ;;
  esac
  return 0
}

# _fa_figure <kind> <hundredths|%> → the figure a machine row shows: load as one
# decimal per core (`0.9`), memory as a percent.
_fa_figure() {
  local t
  if [ "$1" = load ]; then t=$(( ($2 + 5) / 10 )); printf '%s.%s' $(( t / 10 )) $(( t % 10 ))
  else printf '%s' "$2"; fi
}

# _fa_hold <kind> <reading> <hi> <lo> <now> — the machine rows' hysteresis (T899).
# One state line per kind, $G/alerts.machine.<kind>: `hi lo up peak cup cback cdone
# cpeak` — the high streak's start, the calm streak's start (0 = broken), the
# standing warning's start + its peak, and the last one that greyed (its start,
# when it fell back, when it greyed, its peak). A reading between the lines breaks
# both streaks; an unreadable one changes nothing. Sets FA_H_* to the line.
_fa_hold() {
  local f v="$2" hi="$3" lo="$4" now="$5" line="" x new
  _fa_g_v; f="$_FA_G/alerts.machine.$1"
  [ -f "$f" ] && IFS= read -r line < "$f" 2>/dev/null
  read -r FA_H_HI FA_H_LO FA_H_UP FA_H_PEAK FA_H_CUP FA_H_CBACK FA_H_CDONE FA_H_CPEAK <<< "$line"
  for x in FA_H_HI FA_H_LO FA_H_UP FA_H_PEAK FA_H_CUP FA_H_CBACK FA_H_CDONE FA_H_CPEAK; do
    case "${!x:-}" in ''|*[!0-9]*) printf -v "$x" 0 ;; esac
  done
  case "$hi" in ''|*[!0-9]*) hi=0 ;; esac
  case "$lo" in ''|*[!0-9]*) lo=0 ;; esac
  case "$v" in ''|*[!0-9]*) return 0 ;; esac
  if [ "$v" -ge "$hi" ]; then
    [ "$FA_H_HI" -gt 0 ] || FA_H_HI=$now; FA_H_LO=0
  elif [ "$v" -lt "$lo" ]; then
    [ "$FA_H_LO" -gt 0 ] || FA_H_LO=$now; FA_H_HI=0
  else
    FA_H_HI=0 FA_H_LO=0
  fi
  if [ "$FA_H_UP" = 0 ] && [ "$FA_H_HI" -gt 0 ] && [ $(( now - FA_H_HI )) -ge "${FLEET_ALERTS_HOLD_SECS:-300}" ]; then
    FA_H_UP=$FA_H_HI FA_H_PEAK=$v
  fi
  if [ "$FA_H_UP" -gt 0 ]; then
    [ "$v" -gt "$FA_H_PEAK" ] && FA_H_PEAK=$v
    if [ "$FA_H_LO" -gt 0 ] && [ $(( now - FA_H_LO )) -ge "${FLEET_ALERTS_CALM_SECS:-600}" ]; then
      FA_H_CUP=$FA_H_UP FA_H_CBACK=$FA_H_LO FA_H_CDONE=$now FA_H_CPEAK=$FA_H_PEAK FA_H_UP=0 FA_H_PEAK=0
    fi
  fi
  # the state line as it stands is not written again (it is, nearly every tick:
  # eight zeros on a calm machine) — the file's bytes are the same either way
  new="$FA_H_HI $FA_H_LO $FA_H_UP $FA_H_PEAK $FA_H_CUP $FA_H_CBACK $FA_H_CDONE $FA_H_CPEAK"
  [ "$new" = "$line" ] && [ -f "$f" ] && return 0
  [ -d "${f%/*}" ] || mkdir -p "${f%/*}" 2>/dev/null
  printf '%s\n' "$new" > "$f.$$" 2>/dev/null &&
    mv -f "$f.$$" "$f" 2>/dev/null || rm -f "$f.$$"
}

# _fa_hold_row <kind> <reading> <hi> <lo> <now> <condition> <standing key> <greyed key>
# — the machine-<kind> row: a warning while one stands (its detail is the message
# the person reads, its target the message's tag), then a healed row for
# FLEET_ALERTS_TRACE carrying the greyed words the writer amends that message to.
_fa_hold_row() {
  local kind="$1" now="$5" co="$6" host fig unit
  _fa_hold "$kind" "$2" "$3" "$4" "$now"
  unit=/core; [ "$kind" = mem ] && unit=%
  # the host is read only when a row is drawn (it was a hostname | tr per kind per tick)
  if [ "$FA_H_UP" -gt 0 ] || { [ "$FA_H_CDONE" -gt 0 ] && [ $(( now - FA_H_CDONE )) -lt "${FLEET_ALERTS_TRACE:-1800}" ]; }; then
    host=$(hostname -s 2>/dev/null | tr '[:upper:]' '[:lower:]'); host=${host%%.*}
  fi
  if [ "$FA_H_UP" -gt 0 ]; then
    case "${2:-}" in ''|*[!0-9]*) fig=$(_fa_figure "$kind" "$FA_H_PEAK") ;; *) fig=$(_fa_figure "$kind" "$2") ;; esac
    _fa_row "machine-$kind" warning machine "$co" "$fig$unit" "$FA_H_UP" machine 0 "machine-$kind-$FA_H_UP" \
      "$(sh "$_FA_BIN/fleet-ui-lang.sh" t "$7" "${host:-?}" "$fig" $(( (now - FA_H_UP) / 60 )) 2>/dev/null)"
  elif [ "$FA_H_CDONE" -gt 0 ] && [ $(( now - FA_H_CDONE )) -lt "${FLEET_ALERTS_TRACE:-1800}" ]; then
    fig=$(_fa_figure "$kind" "$FA_H_CPEAK")
    _fa_row "machine-$kind" healed machine "$co" "$fig$unit" "$FA_H_CUP" machine "$FA_H_CDONE" "machine-$kind-$FA_H_CUP" \
      "$(sh "$_FA_BIN/fleet-ui-lang.sh" t "$8" "${host:-?}" "$fig" $(( (FA_H_CBACK - FA_H_CUP) / 60 )) "$(_fa_hhmm "$FA_H_CBACK")" 2>/dev/null)"
  fi
}

# fleet_alerts_compute [--kick] — every alert that holds RIGHT NOW, as TSV rows
# (since=0 means "carry it over from the previous file, or now"). A line
# `#carry-needs` asks the writer to keep the previous file's needs rows: the
# reconcile tick writes from outside tmux, where no window is visible.
fleet_alerts_compute() {
  local kick=0 now cstale ckick trace dn du dnames
  local dkick dtrace free floor target af at nf label rest model until fb seen
  [ "${1:-}" = --kick ] && kick=1
  # FLEET_ALERTS_NOW: a selftest's clock
  # shellcheck disable=SC2154  # _fv_now: _fleet_now_v (fleet-daemon-lib.sh) leaves it
  if [ -n "${FLEET_ALERTS_NOW:-}" ]; then now=$FLEET_ALERTS_NOW; else _fleet_now_v; now=$_fv_now; fi
  trace="${FLEET_COLLECT_KICK_TRACE:-1800}"
  # Every reading below lands in a variable: a `$(…)` is a process whether or not it
  # runs a command, and this pass asked ~230 of them a tick to say «nothing is wrong»
  # (pid delta, 2026-11-29; bin/reconcile-forks-selftest.sh holds the count).
  local G sd _FA_PASS_G="${_FA_PASS_G:-}"
  _fa_paths_v; G=$_FA_G; _FA_PASS_G=$G

  # --- dash = the collector (issue #636): the stale alarm, its self-heal, its trace.
  fleet_collect_stale_age_v; cstale=$FLEET_USAGE_V
  fleet_collect_kick_age_v; ckick=$FLEET_USAGE_V
  if [ -n "$cstale" ]; then
    local cv; cv=$(fleet_usage_human_secs "$cstale")
    [ -n "$ckick" ] && [ "$ckick" -lt "$trace" ] && cv="$cv ↻"
    _fa_row dash-stale alarm dash stale "$cv" $(( now - cstale )) kick-collect 0 '' \
      'the collector stopped: every number on the dash is frozen'
    if [ "$kick" = 1 ] && fleet_collect_kick_due; then
      ( bash "$_FA_BIN/fleet-collect-kick.sh" </dev/null >/dev/null 2>&1 & ) >/dev/null 2>&1
    fi
  elif [ -n "$ckick" ] && [ "$ckick" -lt "$trace" ]; then
    _fa_row dash-stale healed dash stale kicked 0 kick-collect $(( now - ckick )) '' 'self-healed by a kick'
  fi

  # --- every other interval daemon (issue #639). collect is the dash row above.
  dtrace="${FLEET_DAEMON_KICK_TRACE:-$trace}"
  dn=0; dnames=""
  sd=$(fleet_daemon_state_dir "$_FA_BIN/..")   # resolved once for both sweeps
  fleet_daemon_overdue_list_v "$sd" collect
  for du in $FLEET_DAEMON_V; do
    dn=$((dn + 1)); dnames="${dnames:+$dnames,}$du"
  done
  fleet_daemon_recent_kick_v "$sd" collect; dkick=$FLEET_DAEMON_V
  if [ "$dn" -gt 0 ]; then
    local dv="$dn units"; [ "$dn" = 1 ] && dv="1 unit"
    [ -n "$dkick" ] && [ "$dkick" -lt "$dtrace" ] && dv="$dv ↻"
    _fa_row daemon-stale alarm daemon stale "$dv" 0 kick-daemons 0 '' "$dnames"
  elif [ -n "$dkick" ] && [ "$dkick" -lt "$dtrace" ]; then
    _fa_row daemon-stale healed daemon stale kicked 0 kick-daemons $(( now - dkick )) '' 'self-healed by a kick'
  fi

  # --- disk: the SAME volume + floor diskguard gates on (FLEET_STATUS_DISK=0 off).
  if [ "${FLEET_STATUS_DISK:-1}" != 0 ] && [ "${FLEET_ALERTS_DISK:-1}" != 0 ]; then
    # inline copy of fleet_disk_target (fleet-lib.sh) — KEEP IN SYNC (#3974)
    target="${FLEET_DISK_TARGET:-${TMPDIR:-${HOME:-/tmp}}}"; floor="${FLEET_DISK_FLOOR_GB:-12}"
    free=$(df -Pk "$target" 2>/dev/null | awk 'NR==2 { printf "%d", int($4/1048576) }')
    case "$free" in ''|*[!0-9]*) ;; *)
      if [ "$free" -le "$floor" ]; then
        _fa_row disk-low alarm disk low "$free GB" 0 disk 0 "$target" "at or below the ${floor} GB floor: spawns are refused"
      elif [ "$free" -le $(( floor * 3 / 2 )) ]; then
        _fa_row disk-low warning disk low "$free GB" 0 disk 0 "$target" "within 1.5x of the ${floor} GB floor"
      fi ;;
    esac
  fi

  # --- machine: 负载 / 内存 in the red (issue #1616). The bar stopped drawing
  # them — they took room on every client while normal — so the moment they turn
  # red is a warning here instead. They hold (T899, 错误调研 E): one sample over the
  # line raised a ▲ and the next under it a 「已恢复」, 182 messages a day on a busy
  # Mac. Now the 1-minute load PER CORE must stay ≥ 0.9 (used memory ≥ 85 %) for
  # FLEET_ALERTS_HOLD_SECS (300) before ONE warning stands, and under 0.6 (80 %)
  # for FLEET_ALERTS_CALM_SECS (600) before it greys — the same message amended,
  # never a second one (_fa_hold). FLEET_ALERTS_MACHINE=0 off.
  if [ "${FLEET_ALERTS_MACHINE:-1}" != 0 ]; then
    _fa_machine
    _fa_hold_row load "$FA_LOADPC" "${FLEET_ALERTS_LOAD_PCT:-90}" "${FLEET_ALERTS_LOAD_LO_PCT:-60}" "$now" \
      'load high' alert_load_high_fmt alert_load_back_fmt
    _fa_hold_row mem "$FA_MEMPC" "${FLEET_ALERTS_MEM_PCT:-85}" "${FLEET_ALERTS_MEM_LO_PCT:-80}" "$now" \
      'memory high' alert_mem_high_fmt alert_mem_back_fmt
  fi

  # --- service: a registered background service / scheduled task meant to run
  # that does not (issue #2526) — the hub's service_failed, read off the same
  # summary the bar's machine cell comes from (global/hub_services), and this
  # machine's own daemon for a machine the hub has no word for. One ✖ per entry;
  # since = when the hub first saw it fail. FLEET_ALERTS_SERVICES=0 off.
  local sg sid sval ssince sdet
  sg="${FLEET_STATUS_G:-$G}"
  if [ "${FLEET_ALERTS_SERVICES:-1}" != 0 ] && [ -f "$_FA_BIN/fleet-services.py" ] &&
     { [ -s "$sg/hub_services" ] || [ -s "${FLEET_NODE_STATE:-/var/db/fleet-node}/state.json" ]; }; then
    while IFS=$'\t' read -r sid sval ssince sdet; do
      [ -n "$sid" ] || continue
      case "$ssince" in ''|*[!0-9]*) ssince=0 ;; esac
      _fa_detail_v "$sdet"
      _fa_row "$sid" alarm service failed "$sval" "$ssince" services 0 '' "$_FA_V"
    done <<EOF
$(FLEET_STATUS_G="$sg" python3 "$_FA_BIN/fleet-services.py" --alerts 2>/dev/null)
EOF
  fi

  # --- accounts: every subscription at its ceiling (stamped by .fleet-account.py
  # when a launch found nothing to pick; FLEET_ALERTS_ALLCAPPED_SECS old at most).
  af="$G/account.all-capped"
  if [ -f "$af" ] && IFS=$'\t' read -r at nf < "$af" 2>/dev/null; then
    case "$at" in ''|*[!0-9]*) at=0 ;; esac
    case "$nf" in ''|*[!0-9]*) nf=0 ;; esac
    if [ $(( now - at )) -lt "${FLEET_ALERTS_ALLCAPPED_SECS:-900}" ] && { [ "$nf" = 0 ] || [ "$nf" -gt "$now" ]; }; then
      local av='no account free'; [ "$nf" -gt 0 ] && av="next free $(_fa_hhmm "$nf")"
      _fa_row accounts-capped warning accounts 'all capped' "$av" "$at" accounts 0 '' \
        'no reachable, readable subscription is under the ceiling'
    fi
  fi

  # --- accounts: a profile that needs a PERSON to sign in again (issue #1469,
  # EPIC #1665 C2) — the node-side half of the WeCom push, for when the hub is
  # unreachable or there is none.
  _fa_reauth "$now"

  # --- model: a per-model cap (issue #524) on any account, one row per model.
  af="$G/account.model-limited"
  if [ -f "$af" ]; then
    seen="|"; fb="${FLEET_MODEL_FALLBACK-opus}"
    while IFS= read -r rest || [ -n "$rest" ]; do
      label=${rest%%	*}; rest=${rest#*	}; model=${rest%%	*}; rest=${rest#*	}; until=${rest%%	*}
      case "$until" in ''|*[!0-9]*) continue ;; esac
      [ "$until" -gt "$now" ] && [ -n "$model" ] || continue
      case "$seen" in *"|$model|"*) continue ;; esac
      seen="$seen$model|"
      local mv="$model"; [ -n "$fb" ] && [ "$fb" != "$model" ] && mv="$model → $fb"
      _fa_row "model-capped-$model" warning model capped "$mv" 0 accounts 0 '' \
        "capped on $label until $(_fa_hhmm "$until")"
    done < "$af"
  fi

  # --- stalled: a child the stall ladder could not move (issue #1268). Raised
  # and cleared by fleet-await.sh; the TTL only ends one whose waiter was killed.
  local sf sid ssince ssub star sdet
  for sf in "$_FA_STALL"/*; do
    [ -f "$sf" ] || continue
    IFS=$'\t' read -r ssince ssub star sdet < "$sf" 2>/dev/null || continue
    case "$ssince" in ''|*[!0-9]*) continue ;; esac
    if [ $(( now - ssince )) -ge "${FLEET_ALERTS_STALL_TTL:-21600}" ]; then rm -f "$sf"; continue; fi
    sid=${sf##*/}
    _fa_row "stall-$sid" needs "$ssub" stalled "$(fleet_usage_human_secs $(( now - ssince )))" \
      "$ssince" jump 0 "$star" "$sdet"
  done

  # --- events (issue #1617): what a background path recorded in the last hour.
  _fa_hub_flash "$now"
  local ef et eid ek ex live="${FLEET_ALERTS_EVENT_LIVE:-3600}"
  case "$live" in ''|*[!0-9]*) live=3600 ;; esac
  ef=$_FA_EVENTS
  if [ -s "$ef" ]; then
    while IFS=$'\t' read -r et eid ek ex; do
      case "$et" in ''|*[!0-9]*) continue ;; esac
      [ $(( now - et )) -lt "$live" ] && [ -n "$eid" ] || continue
      [ "$ek" = account-reauth ] && continue   # its standing row is the alert (_fa_reauth)
      _fa_row "$eid" warning "$ek" event '' "$et" event 0 '' "$ex"
    done < "$ef"
  fi

  # --- needs: sessions waiting for a human, off each window's @claude_state.
  if [ -n "${TMUX:-}" ] && command -v tmux >/dev/null 2>&1; then
    # Every optional field has a `-`/0 sentinel: tab is IFS whitespace.
    # `detail` is the question's own words (@claude_needs_detail, issue #1951 —
    # set-claude-state.sh / fleet-codex-attention.py): the client's bar and its
    # notification say WHAT is asked. Last, so a space in it survives the read.
    # A `working` row whose state stamp AND pane output both stand still past
    # FLEET_STALE_WORKING_SECS (30 min) is `stalled` (T1392): an agent whose turn
    # died without a hook (a Codex turn failed upstream) read «working» for two
    # days. A long turn still draws (a spinner, a timer), so its pane moves.
    local s w n i st sub ts act dt cond subj value stale
    stale=${FLEET_STALE_WORKING_SECS:-1800}
    case "$stale" in ''|*[!0-9]*) stale=1800 ;; esac
    while IFS=$'\t' read -r s w n i st sub ts act dt; do
      case "$n" in dash|backlog) continue ;; esac
      value=''
      case "$act" in ''|*[!0-9]*) act=0 ;; esac
      case "$st" in
        working)
          case "$ts" in ''|*[!0-9]*) continue ;; esac
          [ "$stale" -gt 0 ] && [ "$ts" -gt 0 ] && [ $(( now - ts )) -ge "$stale" ] \
            && [ "$act" -gt 0 ] && [ $(( now - act )) -ge "$stale" ] || continue
          cond=stalled; value=$(fleet_usage_human_secs $(( now - (act > ts ? act : ts) )))
          dt='working with no output — look at the session' ;;
        needs) case "$sub" in ask) cond=question ;; perm) cond=permission ;; blocked) cond=blocked ;; error) cond=failed ;; *) cond=waiting ;; esac ;;
        failed) cond=failed ;;
        *) continue ;;
      esac
      case "$ts" in ''|*[!0-9]*) ts=0 ;; esac
      subj="$n"; [ "$i" != - ] && subj="#$i"
      [ "$dt" = - ] && dt=''
      _fa_detail_v "$dt"
      _fa_row "needs-$s-$w" needs "$subj" "$cond" "$value" "$ts" jump 0 "$s:$w" "$_FA_V"
    done <<EOF
$(_fa_lw '#{session_name}	#{window_id}	#{window_name}	#{?@issue,#{@issue},-}	#{?@claude_state,#{@claude_state},-}	#{?@claude_needs,#{@claude_needs},-}	#{?@claude_state_ts,#{@claude_state_ts},0}	#{?window_activity,#{window_activity},0}	#{?@claude_needs_detail,#{@claude_needs_detail},-}')
EOF
  else
    printf '#carry-needs\n'
  fi
  return 0
}

# fleet_alerts_write [--kick] — compute, merge with the previous file (carry each
# row's `since`; turn a cleared alarm/warning into a ↻ healed row for
# FLEET_ALERTS_TRACE), and publish atomically.
# _fa_entry_hostkey — this machine's entry host key changed and the hub's alert
# about it is still open (T743): its answer to the entry reach report carries
# host_key_changed into <state>/entry/reach.json (0644), and each login records
# ONE error-level message per new key in its own book. No file (a client, an
# unmanaged machine) ⇒ nothing, and no fork.
_fa_entry_hostkey() {
  local f="${FLEET_NODE_STATE:-/var/db/fleet-node}/entry/reach.json" d="" new="" old="" seen re_new re_old
  [ -r "$f" ] || return 0
  IFS= read -r -d '' d < "$f" 2>/dev/null || :
  case "$d" in *'"host_key_changed"'*) ;; *) return 0 ;; esac
  re_new='"host_key_changed"[^}]*"new": *"(SHA256:[A-Za-z0-9+/=]+)"'
  re_old='"host_key_changed"[^}]*"old": *"(SHA256:[A-Za-z0-9+/=]+|[?])"'
  [[ $d =~ $re_new ]] || return 0
  new=${BASH_REMATCH[1]}
  [[ $d =~ $re_old ]] && old=${BASH_REMATCH[1]}
  _fa_g_v; seen="$_FA_G/entry-hostkey.seen"
  if [ -f "$seen" ]; then
    local was=""
    IFS= read -r was < "$seen" 2>/dev/null
    [ "$was" = "$new" ] && return 0
  fi
  mkdir -p "${seen%/*}" 2>/dev/null
  printf '%s\n' "$new" > "$seen" 2>/dev/null || return 0
  _fa_notice error "这台机器的入口主机钥匙换了：${old:-?} → ${new}" \
    --next "手机 / Termius 连它会报「钥匙变了」；不是你换的家或重装，就先别认新钥匙，查那个地址后面是谁" \
    --source entry --kind alert --tag "entry-hostkey-${new}"
}

# Root's fseventsd event belongs to the machine. Mirror it once into each
# login's message book, like entry-hostkey above; nobody reads root's book.
_fa_fseventsd() {
  local f="${FLEET_NODE_STATE:-/var/db/fleet-node}/fseventsd/alert.json" d="" at message seen was=""
  local re_at='"at": *([0-9]+([.][0-9]+)?)' re_message='"message": *"([^"\\]*)"'
  [ -r "$f" ] || return 0
  IFS= read -r d < "$f" || return 0
  [[ $d =~ $re_at ]] || return 0
  at=${BASH_REMATCH[1]}
  [[ $d =~ $re_message ]] || return 0
  message=${BASH_REMATCH[1]}
  _fa_g_v; seen="$_FA_G/fseventsd.seen"
  [ ! -f "$seen" ] || IFS= read -r was < "$seen"
  [ "$was" != "$at" ] || return 0
  mkdir -p "${seen%/*}" 2>/dev/null
  printf '%s\n' "$at" > "$seen" 2>/dev/null || return 0
  fleet_alert fseventsd "$message"
}

fleet_alerts_write() {
  local f cur prev="" now trace line row id sev su co va si ac he ta de out="" ids="|" carry=0 pid act="|" said=""
  local _FA_PASS_G=''
  _fa_paths_v; f=$_FA_F; _FA_PASS_G=$_FA_G
  [ -d "${f%/*}" ] || mkdir -p "${f%/*}" 2>/dev/null
  # shellcheck disable=SC2154  # _fv_now: _fleet_now_v (fleet-daemon-lib.sh) leaves it
  if [ -n "${FLEET_ALERTS_NOW:-}" ]; then now=$FLEET_ALERTS_NOW; else _fleet_now_v; now=$_fv_now; fi
  trace="${FLEET_ALERTS_TRACE:-1800}"
  cur=$(fleet_alerts_compute "$@")
  _fa_entry_hostkey
  _fa_fseventsd
  [ -f "$f" ] && prev=$(<"$f")   # builtin read: the bar's render path execs no cat (#888)
  # what was standing last tick: an alarm / warning that appears or heals is a
  # message in the one book (T701) — only then, never every tick
  while IFS= read -r line; do
    [[ $line =~ $_FA_RE ]] || continue
    case "${BASH_REMATCH[2]}" in alarm|warning) act="$act${BASH_REMATCH[1]}|" ;; esac
  done <<< "$prev"
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    [ "$row" = '#carry-needs' ] && { carry=1; continue; }
    IFS=$_FA_US read -r id sev su co va si ac he ta de <<< "$row"
    case "$ids" in *"|$id|"*) continue ;; esac   # first row per id wins
    if [ "$si" = 0 ] && [ "$sev" != healed ]; then
      si=$now
      while IFS= read -r line; do
        [[ $line =~ $_FA_RE ]] || continue
        [ "${BASH_REMATCH[1]}" = "$id" ] && [ "${BASH_REMATCH[2]}" != healed ] && { si=${BASH_REMATCH[6]}; break; }
      done <<< "$prev"
    fi
    ids="$ids$id|"
    # _fa_json's line, built here (a `$(…)` a row): the fields are already split
    case "$si" in ''|*[!0-9]*) si=0 ;; esac
    case "$he" in ''|*[!0-9]*) he=0 ;; esac
    printf -v line '{"id":"%s","severity":"%s","subject":"%s","condition":"%s","value":"%s","since":%s,"action":"%s","healed_at":%s,"target":"%s","detail":"%s"}' \
      "$id" "$sev" "$su" "$co" "$va" "$si" "$ac" "$he" "$ta" "$de"
    out="$out$line"$'\n'
    case "$sev:$id:$act" in
      alarm:ev-*|warning:ev-*) ;;
      # a machine row's message is its detail, tagged so the greying amends it (T899)
      warning:machine-*) case "$act" in *"|$id|"*) ;; *) said="$said$sev$_FA_US$de$_FA_US$ta"$'\n' ;; esac ;;
      healed:machine-*) case "$act" in *"|$id|"*) said="${said}amend$_FA_US$de$_FA_US$ta"$'\n' ;; esac ;;
      alarm:*|warning:*) case "$act" in *"|$id|"*) ;; *) said="$said$sev$_FA_US$su · $co${va:+ · $va}"$'\n' ;; esac ;;
    esac
  done <<< "$cur"
  # What the previous file had and this tick does not: a cleared alarm/warning
  # becomes a ↻ trace; a trace lives out FLEET_ALERTS_TRACE; needs rows survive
  # only a writer that cannot see tmux.
  while IFS= read -r line; do
    [[ $line =~ $_FA_RE ]] || continue
    id=${BASH_REMATCH[1]}; sev=${BASH_REMATCH[2]}; he=${BASH_REMATCH[8]}
    case "$ids" in *"|$id|"*) continue ;; esac
    # dash/daemon carry their OWN trace (the kick stamp, FLEET_*_KICK_TRACE):
    # compute emits it when there is one, so a generic trace would only outlive it.
    case "$id" in dash-stale|daemon-stale) continue ;; esac
    # an event past its hour is history (the popup's tail), not a recovery
    case "$id" in ev-*) continue ;; esac
    case "$sev" in
      alarm|warning)
        line="${line/\"severity\":\"$sev\"/\"severity\":\"healed\"}"
        line="${line/\"healed_at\":0,/\"healed_at\":$now,}"
        # a machine row never says 「已恢复」: its own message greys (T899)
        case "$id" in machine-*) ;; *) said="${said}healed$_FA_US${BASH_REMATCH[3]} · ${BASH_REMATCH[4]}"$'\n' ;; esac ;;
      healed) [ $(( now - he )) -lt "$trace" ] || continue ;;
      needs) [ "$carry" = 1 ] || continue ;;
      *) continue ;;
    esac
    ids="$ids$id|"; out="$out$line"$'\n'
  done <<< "$prev"
  pid=$$
  printf '%s' "$out" > "$f.$pid" 2>/dev/null && mv -f "$f.$pid" "$f" 2>/dev/null || rm -f "$f.$pid"
  printf '%s\n' "$now" > "$f.ts.$pid" 2>/dev/null && mv -f "$f.ts.$pid" "$f.ts" 2>/dev/null || rm -f "$f.ts.$pid"
  while IFS=$_FA_US read -r sev su ta; do
    case "$sev" in
      alarm) _fa_notice error "$su" --no-draw --kind alert --source alert:appear ;;
      warning) _fa_notice warn "$su" --no-draw --kind alert --source alert:appear ${ta:+--tag "$ta"} ;;
      amend) python3 "$_FA_BIN/fleet_notice.py" amend "$ta" info "$su" </dev/null >/dev/null 2>&1 || : ;;
      healed) _fa_notice info "$(sh "$_FA_BIN/fleet-ui-lang.sh" t alert_healed_fmt "$su" 2>/dev/null)" --no-draw --kind alert --source alert:healed ;;
    esac
  done <<< "$said"
  return 0
}

# fleet_alerts_refresh [--kick] — the status bar's path: rewrite only when the
# file is older than FLEET_ALERTS_TTL (default 5 = status-interval); one writer
# at a time across every attached client (mkdir lock; a holder older than 30s
# is a dead one's). FLEET_ALERTS_TTL=0 always writes.
fleet_alerts_refresh() {
  local f ttl="${FLEET_ALERTS_TTL:-5}" ts="" lock now
  case "$ttl" in ''|*[!0-9]*) ttl=5 ;; esac
  f=$(fleet_alerts_file); lock="$f.lock"; now=$(fleet_now)
  # The age rides in $f.ts (read with a builtin): no stat fork per render.
  [ -f "$f.ts" ] && IFS= read -r ts < "$f.ts" 2>/dev/null
  case "$ts" in ''|*[!0-9]*) ts=0 ;; esac
  [ "$ttl" -gt 0 ] && [ -f "$f" ] && [ $(( now - ts )) -lt "$ttl" ] && [ "$ts" -le "$now" ] && return 0
  mkdir -p "${f%/*}" 2>/dev/null
  if ! mkdir "$lock" 2>/dev/null; then
    # Held — by a live writer unless the file has not moved for 30s past its TTL.
    [ $(( now - ts )) -gt $(( ttl + 30 )) ] || return 0
    rmdir "$lock" 2>/dev/null; mkdir "$lock" 2>/dev/null || return 0
  fi
  fleet_alerts_write "$@"
  rmdir "$lock" 2>/dev/null
  return 0
}

# _fa_muted <id> <mute-file-contents> <now> — 0 iff muted and not expired.
_fa_muted() {
  local mid mu
  while IFS=$'\t' read -r mid mu; do
    [ "$mid" = "$1" ] || continue
    case "$mu" in ''|*[!0-9]*) continue ;; esac
    [ "$mu" -gt "$3" ] && return 0
  done <<< "$2"
  return 1
}

# fleet_alerts_counts — sets FA_ALARM / FA_WARNING / FA_NEEDS (muted rows and ↻
# traces never count; an alarm cannot be muted). Builtins only: the bar calls it.
fleet_alerts_counts() {
  local f mf mutes="" line now
  FA_ALARM=0; FA_WARNING=0; FA_NEEDS=0
  f=$(fleet_alerts_file); mf=$(fleet_alerts_mute_file)
  [ -f "$f" ] || return 0
  [ -f "$mf" ] && mutes=$(<"$mf")
  now=$(fleet_now)
  while IFS= read -r line; do
    [[ $line =~ $_FA_RE ]] || continue
    case "${BASH_REMATCH[2]}" in
      alarm) FA_ALARM=$((FA_ALARM + 1)) ;;
      warning) _fa_muted "${BASH_REMATCH[1]}" "$mutes" "$now" || FA_WARNING=$((FA_WARNING + 1)) ;;
      needs) _fa_muted "${BASH_REMATCH[1]}" "$mutes" "$now" || FA_NEEDS=$((FA_NEEDS + 1)) ;;
    esac
  done < "$f"
  return 0
}

# fleet_alerts_bar — `✖ N ▲ N`, each count drawn ONLY when it is not zero
# (issue #1616: the bar draws what wants a hand; #1238's fixed-width blanks held
# 13 columns of a 54-column phone bar while nothing was wrong). A count past 99
# reads 99; each sits in a clickable range that opens the popup filtered to that
# level (a node's MouseDown1Status until issue #1714 took the person's keys and
# bar off the node; the client's bar draws the counts).
# Sets $FA_BAR, '' when there is nothing (no subshell: the bar renders every 2s
# per client).
fleet_alerts_bar() {
  local a w r='' y=''
  # colours: conf/fleet-palette.conf (issue #1534) — the bar's caller has loaded
  # it already; loaded here only for a caller that has not
  [ -n "${PAL_RED:-}" ] || { . "$_FA_BIN/fleet-palette.sh" && fleet_palette_load; }
  [ -n "${PAL_RED:-}" ] && { r="#[fg=$PAL_RED,bold]"; y="#[fg=$PAL_YELLOW]"; }
  fleet_alerts_counts
  a=$FA_ALARM; w=$FA_WARNING
  [ "$a" -gt 99 ] && a=99; [ "$w" -gt 99 ] && w=99
  FA_BAR=''
  [ "$a" -gt 0 ] && FA_BAR="#[range=user|alarm]${r}✖ ${a}#[nobold]#[norange]"
  [ "$w" -gt 0 ] && FA_BAR="${FA_BAR:+$FA_BAR }#[range=user|warning]${y}▲ ${w}#[norange]"
  return 0
}

# fleet_alerts_list [--level L] [--plain] [--history] — the popup's rows, alarm →
# warning → needs → ↻, longest-standing first within a level; --history adds the
# events past their hour (issue #1617), newest first, below everything (`all` and
# `warning` only — they are what ▲ was). Each line is `<id>\t<rendered row>`;
# --plain drops the colour (fleet-doctor, selftests).
fleet_alerts_list() {
  local level=all plain=0 hist=0 f mf mutes="" now line rank dur icon r x tail mute pad
  while [ $# -gt 0 ]; do
    case "$1" in
      --level) level="${2:-all}"; shift ;;
      --plain) plain=1 ;;
      --history) hist=1 ;;
    esac
    shift
  done
  f=$(fleet_alerts_file); mf=$(fleet_alerts_mute_file)
  [ -f "$f" ] && [ -f "$mf" ] && mutes=$(<"$mf")
  now=$(fleet_now)
  local R=$'\033[31m' Y=$'\033[33m' B=$'\033[34m' P=$'\033[35m' D=$'\033[2m' Z=$'\033[0m'
  [ "$plain" = 1 ] && { R=''; Y=''; B=''; P=''; D=''; Z=''; }
  {
  [ -f "$f" ] && while IFS= read -r line; do
    [[ $line =~ $_FA_RE ]] || continue
    local id=${BASH_REMATCH[1]} sev=${BASH_REMATCH[2]} su=${BASH_REMATCH[3]} co=${BASH_REMATCH[4]}
    local va=${BASH_REMATCH[5]} si=${BASH_REMATCH[6]} ac=${BASH_REMATCH[7]} he=${BASH_REMATCH[8]}
    local de=${BASH_REMATCH[10]}
    case "$level" in all|"$sev") ;; *) continue ;; esac
    case "$sev" in
      alarm) rank=1; icon="${R}✖${Z}" ;;
      warning) rank=2; icon="${Y}▲${Z}" ;;
      needs) rank=3; icon="${B}●${Z}" ;;
      healed) rank=4; icon="${P}↻${Z}" ;;
      *) continue ;;
    esac
    r="$su · $co"; [ -n "$va" ] && r="$r · $va"
    [ "$ac" = event ] && r="$de"                  # an event's row IS its text
    case "$ac" in
      accounts) x='see accounts' ;; relogin) x='↵ re-login' ;; kick-collect|kick-daemons) x='restart daemon' ;;
      disk) x='see disk' ;; machine) x='see top' ;; services) x='see services' ;; jump) x='↵ go to window' ;; event) x='↵ read' ;; *) x='' ;;
    esac
    tail=""
    if [ "$sev" = healed ]; then
      tail=" ${P}↻${Z} ${D}healed $(fleet_usage_human_secs $(( now - he ))) ago${Z}"; dur=''

      rank="$rank$(printf '%012d' $(( 999999999999 - he )))"
    else
      [ "$si" -gt 0 ] && dur=$(fleet_usage_human_secs $(( now - si ))) || dur='?'
      # an event is news: newest first; a condition: longest-standing first
      if [ "$ac" = event ]; then rank="$rank$(printf '%012d' $(( 999999999999 - si )))"
      else rank="$rank$(printf '%012d' "$si")"; fi
    fi
    mute=""
    [ "$sev" != alarm ] && _fa_muted "$id" "$mutes" "$now" && mute=" ${D}(muted)${Z}"
    # Pad by CHARACTERS: printf's %-Ns counts bytes, and `·` / `→` are several.
    pad=$(( 40 - ${#r} )); [ "$pad" -lt 1 ] && pad=1
    printf '%s\t%s\t%s  %s%*s%6s  %s%s%s\n' "$rank" "$id" "$icon" "$r" "$pad" '' "$dur" "${D}$x${Z}" "$tail" "$mute"
  done < "$f"
  if [ "$hist" = 1 ]; then
    case "$level" in all|warning) _fa_history_rows "$now" "$D" "$Z" ;; esac
  fi
  } | LC_ALL=C sort -t "$(printf '\t')" -k1,1 | cut -f2-
}

# _fa_history_rows <now> <dim> <reset> — the events past FLEET_ALERTS_EVENT_LIVE,
# the newest FLEET_ALERTS_HISTORY_ROWS (100) of them, as list rows (rank 5).
_fa_history_rows() {
  local now="$1" D="$2" Z="$3" ef et eid ek ex pad live="${FLEET_ALERTS_EVENT_LIVE:-3600}" n="${FLEET_ALERTS_HISTORY_ROWS:-100}"
  case "$live" in ''|*[!0-9]*) live=3600 ;; esac
  case "$n" in ''|*[!0-9]*) n=100 ;; esac
  ef=$(fleet_alerts_events_file); [ -s "$ef" ] || return 0
  while IFS=$'\t' read -r et eid ek ex; do
    case "$et" in ''|*[!0-9]*) continue ;; esac
    pad=$(( 40 - ${#ex} )); [ "$pad" -lt 1 ] && pad=1
    printf '5%012d\t%s\t%s·%s  %s%*s%6s  %s↵ read%s\n' $(( 999999999999 - et )) "$eid" "$D" "$Z" "$ex" "$pad" '' \
      "$(fleet_usage_human_secs $(( now - et )))" "$D" "$Z"
  done <<EOF
$(awk -F '\t' -v c=$(( now - live )) '$1 ~ /^[0-9]+$/ && $1 < c' "$ef" | tail -n "$n")
EOF
}

# fleet_alerts_event_show <id> — ↵ on an event row: the full text, its kind and
# when, until a key (an event's popup row may be cut at the popup's width).
fleet_alerts_event_show() {
  local ef et eid ek ex
  ef=$(fleet_alerts_events_file)
  [ -s "$ef" ] && while IFS=$'\t' read -r et eid ek ex; do
    [ "$eid" = "${1:-}" ] || continue
    printf '\n  %s · %s\n\n  %s\n' "$(_fa_hhmm "$et")" "$ek" "$ex" | fold -s -w "${COLUMNS:-80}"
    break
  done < "$ef"
  printf '\n  press any key to close\n'; IFS= read -rsn1 _ 2>/dev/null || true
}

# fleet_alerts_mute <id> — FLEET_ALERTS_MUTE_SECS (1h). Refuses an alarm.
fleet_alerts_mute() {
  local id="${1:-}" f mf line sev="" now keep=""
  [ -n "$id" ] || { echo "fleet-alerts: mute <id>" >&2; return 2; }
  f=$(fleet_alerts_file); mf=$(fleet_alerts_mute_file); now=$(fleet_now)
  [ -f "$f" ] && while IFS= read -r line; do
    [[ $line =~ $_FA_RE ]] && [ "${BASH_REMATCH[1]}" = "$id" ] && { sev=${BASH_REMATCH[2]}; break; }
  done < "$f"
  case "$sev" in
    '') echo "fleet-alerts: no alert '$id'" >&2; return 1 ;;
    alarm) echo "fleet-alerts: an alarm cannot be muted" >&2; return 3 ;;
  esac
  if [ -f "$mf" ]; then
    local mid mu
    while IFS=$'\t' read -r mid mu; do
      [ -n "$mid" ] && [ "$mid" != "$id" ] || continue
      case "$mu" in ''|*[!0-9]*) continue ;; esac
      [ "$mu" -gt "$now" ] && keep="$keep$mid	$mu"$'\n'
    done < "$mf"
  fi
  printf '%s%s\t%s\n' "$keep" "$id" $(( now + ${FLEET_ALERTS_MUTE_SECS:-3600} )) > "$mf.$$" && mv -f "$mf.$$" "$mf"
}

# _fa_detach <cmd> — run <cmd> detached from the popup, so ↵ closes it at once
# (issue #1242: a kick run inline held a blank popup open for seconds). Inside
# tmux it is `run-shell -b` (fleet_bg's idiom — the job belongs to the server,
# not to the popup that is about to die); outside, a detached double fork.
_fa_detach() {
  if [ -n "${TMUX:-}" ]; then
    tmux run-shell -b "( $1
) >/dev/null 2>&1 || :" 2>/dev/null && return 0
  fi
  ( python3 "$_FA_BIN/fleet-detach.py" sh -c "$1" </dev/null >/dev/null 2>&1 & ) >/dev/null 2>&1
}

# _fa_kick_units <detail> — the stale units a kick-daemons row names (its detail
# is the comma list the compute step wrote), known units only, space-separated.
# A ↻ healed row's detail is a sentence, which yields nothing — nothing to kick.
_fa_kick_units() {
  local u out="" d="${1:-}"
  # Split on the default IFS: fleet_daemon_known `read`s the registry with it.
  for u in ${d//,/ }; do
    [ -n "$u" ] && fleet_daemon_known "$u" 2>/dev/null && out="${out:+$out }$u"
  done
  printf '%s' "$out"
}

# fleet_alerts_kick <action> [unit…] — the background half of a kick (issue #1242):
# run fleet-daemon-watch on exactly these units — NO --force for kick-daemons, so
# the cooldown and the running-tick guard hold and a healthy unit is never kicked
# — then toast what happened to each: kicked / running (not touched) / cooldown /
# not loaded / fresh (already ticking again, nothing done).
fleet_alerts_kick() {
  local ac="${1:-}" out u line k="" r="" c="" n="" x="" f="" msg a
  shift
  case "$ac" in
    kick-collect) out=$(bash "$_FA_BIN/fleet-daemon-watch.sh" --unit collect --force </dev/null 2>&1) ;;
    kick-daemons)
      [ $# -gt 0 ] || { _fa_notice info 'fleet: daemon restart — no stale unit named, nothing to do'; return 0; }
      a=""; for u in "$@"; do a="$a --unit $u"; done
      # shellcheck disable=SC2086  # $a is --unit <known name> pairs, word-split on purpose
      out=$(bash "$_FA_BIN/fleet-daemon-watch.sh" $a </dev/null 2>&1) ;;
    *) return 1 ;;
  esac
  [ "$ac" = kick-collect ] && set -- collect
  for u in "$@"; do
    line=$(printf '%s\n' "$out" | grep "^fleet-daemon-watch: $u " | tail -1)
    case "$line" in
      '') f="${f:+$f,}$u" ;;
      *'is RUNNING but WEDGED'*|*' — kicked '*|*RELOADED*|*bootstrapped*) k="${k:+$k,}$u" ;;
      *'a tick is RUNNING'*) r="${r:+$r,}$u" ;;
      *cooldown*) c="${c:+$c,}$u" ;;
      *'not loaded'*|*FAILED*) n="${n:+$n,}$u" ;;
      *) x="${x:+$x,}$u" ;;
    esac
  done
  msg=""
  [ -n "$k" ] && msg="$msg · kicked $k"
  [ -n "$r" ] && msg="$msg · running, not touched $r"
  [ -n "$c" ] && msg="$msg · cooldown $c"
  [ -n "$n" ] && msg="$msg · not loaded $n"
  [ -n "$f" ] && msg="$msg · fresh $f"
  [ -n "$x" ] && msg="$msg · ? $x"
  _fa_notice info "fleet: daemon restart${msg}"
  return 0
}

# fleet_alerts_act <id> — do the row's one action. A kick returns at once and
# finishes in the background (fleet_alerts_kick toasts the outcome).
fleet_alerts_act() {
  local id="${1:-}" f line ac="" ta="" de="" units self
  f=$(fleet_alerts_file)
  [ -f "$f" ] && while IFS= read -r line; do
    [[ $line =~ $_FA_RE ]] && [ "${BASH_REMATCH[1]}" = "$id" ] && { ac=${BASH_REMATCH[7]}; ta=${BASH_REMATCH[9]}; de=${BASH_REMATCH[10]}; break; }
  done < "$f"
  self="bash '$_FA_BIN/fleet-alerts.sh'"
  case "$id" in ev-*) fleet_alerts_event_show "$id"; return 0 ;; esac
  case "$ac" in
    accounts) exec bash "$_FA_BIN/usage-modal.sh" ;;
    relogin)
      # sign <agent>/<profile> in again, then finish what it stopped (issue #1669)
      [ -f "$_FA_BIN/fleet-relogin.sh" ] || exec bash "$_FA_BIN/usage-modal.sh"
      exec bash "$_FA_BIN/fleet-relogin.sh" login "$ta" ;;
    kick-collect)
      _fa_notice info 'fleet: dash (collector) restart requested…'
      _fa_detach "$self kick kick-collect" ;;
    kick-daemons)
      units=$(_fa_kick_units "$de")
      if [ -z "$units" ]; then
        _fa_notice info 'fleet: daemon restart — no stale unit named, nothing to do'
      else
        _fa_notice info "fleet: daemon restart requested: ${units// /,}…"
        _fa_detach "$self kick kick-daemons $units"
      fi ;;
    disk)
      df -h "${ta:-${TMPDIR:-/tmp}}" 2>/dev/null
      printf '\n'; bash "$_FA_BIN/fleet-diskguard.sh" --free 2>/dev/null
      printf '\n  press any key to close\n'; IFS= read -rsn1 _ 2>/dev/null || true ;;
    machine)
      # what is eating the box: the top CPU / memory processes, then any orphaned
      # runaway the worktree- and pane-keyed reapers cannot see (#697)
      printf '  PID  %%CPU %%MEM COMMAND\n'
      ps -Ao pid=,pcpu=,pmem=,comm= 2>/dev/null | sort -k2,2 -nr | head -n 10
      printf '\n'; bash "$_FA_BIN/fleet-diskguard.sh" --orphans 2>/dev/null
      printf '\n  press any key to close\n'; IFS= read -rsn1 _ 2>/dev/null || true ;;
    services)
      # the registered services, a failed one red, then its log: fleet service logs (#2526)
      python3 "$_FA_BIN/fleet-services.py" 2>&1
      printf '\n  %s\n  press any key to close\n' "$de"; IFS= read -rsn1 _ 2>/dev/null || true ;;
    jump)
      tmux switch-client -t "$ta" 2>/dev/null
      tmux select-window -t "${ta#*:}" 2>/dev/null ;;
    *) return 1 ;;
  esac
}

# _fa_prompt_level <fzf prompt> — the level the popup is showing, read back off
# its prompt (`alerts (warning) ▸ `): fzf exports $FZF_PROMPT to every command it
# runs, so a reload after a mute keeps the filter the operator picked.
_fa_prompt_level() {
  case "${1:-}" in
    *'(alarm)'*) printf alarm ;; *'(warning)'*) printf warning ;;
    *'(needs)'*) printf needs ;; *) printf all ;;
  esac
}

# fleet_alerts_rows <level> — the popup's body: the rows + a closing line.
fleet_alerts_rows() {
  fleet_alerts_list --level "${1:-all}" --history
  printf -- '-\t  \033[2m(no more alerts)\033[0m\n'
}

# fleet_alerts_popup_mute <id> <fzf prompt> — `m` in the popup: prints the fzf
# actions to run — a reload on success, a header note when it refuses.
fleet_alerts_popup_mute() {
  local err rc self="bash '$_FA_BIN/fleet-alerts.sh'"
  [ "${1:-}" != - ] || return 0
  err=$(fleet_alerts_mute "$1" 2>&1); rc=$?
  case "$rc" in
    0) printf 'reload(%s rows %s)' "$self" "$(_fa_prompt_level "${2:-}")" ;;
    3) printf 'change-header(✖ an alarm cannot be muted — ↵ acts on it · esc closes)' ;;
    *) printf 'change-header(%s)' "${err//)/}" ;;
  esac
}

# fleet_alerts_popup [--level L] — the `prefix !` table.
fleet_alerts_popup() {
  local level=all self="bash '$_FA_BIN/fleet-alerts.sh'" l
  [ "${1:-}" = --level ] && level="${2:-all}"
  case "$level" in alarm|warning|needs) ;; *) level=all ;; esac
  fleet_alerts_refresh
  # The key line is the popup frame's bottom hint (issue #1619): one line that
  # fits 54 columns, from the one string table; a tap on its ✕ closes.
  . "$_FA_BIN/fleet-ui-lang.sh"; . "$_FA_BIN/fleet-popup-lib.sh"
  fleet_fzf_hint "$(fleet_ui_t hint_alerts)"
  fleet_fzf_click 'transform:case "$FZF_CLICK_FOOTER_WORD$FZF_CLICK_HEADER_WORD" in *✕*|*close*) echo abort ;; esac'
  set --
  for l in 1:alarm 2:warning 3:needs 0:all; do
    set -- "$@" --bind "${l%%:*}:reload($self rows ${l#*:})+change-prompt(alerts (${l#*:}) ▸ )"
  done
  fleet_alerts_rows "$level" \
    | fzf --ansi --no-sort --layout=reverse --height=100% --disabled --no-info \
          --delimiter='\t' --with-nth=2.. --prompt="alerts ($level) ▸ " ${FZF_HINT[@]+"${FZF_HINT[@]}"} \
          "$@" \
          --bind "m:transform($self popup-mute {1} \"\$FZF_PROMPT\")" \
          --bind "enter:become([ {1} = - ] || $self act {1})" \
          ${FZF_CLICK[@]+"${FZF_CLICK[@]}"}
  return 0
}

if [ "${BASH_SOURCE[0]:-}" = "$0" ]; then
  set -uo pipefail
  [ -f "$_FA_BIN/../fleet.conf" ] && . "$_FA_BIN/../fleet.conf"
  _fs="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}"; [ -f "$_fs/fleet.settings" ] && . "$_fs/fleet.settings"; [ -f "$_fs/fleet.conf" ] && . "$_fs/fleet.conf"
  . "$_FA_BIN/usage-lib.sh"
  . "$_FA_BIN/fleet-daemon-lib.sh"
  fleet_now_pin
  cmd="${1:-list}"; [ $# -gt 0 ] && shift
  case "$cmd" in
    write) fleet_alerts_write "$@" ;;
    refresh) fleet_alerts_refresh "$@" ;;
    counts) fleet_alerts_counts; printf '%s %s %s\n' "$FA_ALARM" "$FA_WARNING" "$FA_NEEDS" ;;
    bar) fleet_alerts_bar; printf '%s' "$FA_BAR" ;;
    list) fleet_alerts_list "$@" ;;
    mute) fleet_alerts_mute "$@" ;;
    act) fleet_alerts_act "$@" ;;
    kick) fleet_alerts_kick "$@" ;;             # act's detached half
    popup) fleet_alerts_popup "$@" ;;
    rows) fleet_alerts_rows "$@" ;;              # the popup's own reloads
    popup-mute) fleet_alerts_popup_mute "$@" ;;  # the popup's `m`
    stall) fleet_alerts_stall "$@" ;;
    unstall) fleet_alerts_unstall "$@" ;;
    event) fleet_alert "$@" ;;
    *) echo "fleet-alerts.sh: unknown command '$cmd' (write|refresh|counts|bar|list|mute|act|popup|stall|unstall|event)" >&2; exit 2 ;;
  esac
fi
