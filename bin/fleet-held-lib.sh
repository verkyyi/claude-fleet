# shellcheck shell=bash
# fleet-held-lib.sh — the shared harness of a HOLD inside a periodic tick.
#
# A tick that decides the same thing every minute from the same inputs may
# remember its last verdict and exactly the inputs it rested on, and skip the
# expensive work while those inputs are unchanged — keyed on the tick's OWN read,
# with a hard time cap, never on a "something changed" signal from elsewhere. Each
# hold has ONE setting with three positions:
#
#   0       off (the default): the tick is byte for byte what it was. The kill switch.
#   report  compute the skip decision, RUN THE OLD PATH ANYWAY, and record whether
#           the old path changed anything the skip would have suppressed.
#   1       skip for real.
#
# Sourced only by a tick that has a hold, and only when its setting is not 0.
# bash 3.2; builtins only on the path a held tick takes — the one process this
# file starts on that path is the `mv` of the counter file, once a tick.
#
# What it keeps, per login (FLEET_CONF_DIR):
#
#   global/<tick>.held-report      the counters, rewritten by ONE rename at most
#                                  once a tick, and only by a tick that counted:
#                                    would_skip <n>     report: holds that would have skipped
#                                    did_work <n>       report: …whose old path then changed something
#                                    skipped <n>        1: skips taken
#                                    ran <n>            the expensive path run (any position but 0)
#                                    first <epoch>      the first tick that counted
#                                    last <epoch>       the last one
#                                    last_did_work <epoch> <window>
#                                    release <install dir name>
#                                    refused.<reason> <n>   (a tick that says why:
#                                      judgements a hold did NOT speak for, by the
#                                      first thing that stopped it — fixed words)
#                                  The totals are never reset — not by a release
#                                  (the `release` line just moves on), not by the
#                                  setting going 0 and back.
#   logs/held-report.log           append-only, size-bounded; ONE line only when a
#                                  would-skip did work:
#                                    <epoch> tick=<name> window=<id> what=<names>
#                                  names of what changed, comma-joined — never a
#                                  value, a window name, a path or a prompt.
#   global/<tick>.held.<release>/  the tick's hold files, under the INSTALL
#                                  DIRECTORY's name: a new release finds none, so
#                                  its first tick runs in full; the directories of
#                                  other releases are removed then.
#
# A hold file that is missing, unreadable or malformed means RUN IN FULL — every
# reader here and in the ticks is written that way round.
#
#   fleet_held_mode_v <value>          → _FHELD_MODE = 0 | report | 1
#   fleet_held_begin <tick> <bin dir> <now>
#                                      rc 0: the hold may be used this tick —
#                                      _FHELD_DIR is the hold directory (it exists).
#                                      rc 1: it may not (no release name, no
#                                      directory): the caller runs in full.
#   fleet_held_note <field> [<n>]      count would_skip | did_work | skipped | ran
#   fleet_held_refuse <reason>         count one refusal under a fixed word
#   fleet_held_did_work <window id> <names>
#                                      a would-skip whose old path changed <names>:
#                                      counts did_work and writes the log line
#   fleet_held_flush [<now>]           the counter file, when this tick counted
#   fleet_held_save <slot> / fleet_held_load <slot>
#                                      a tick with TWO holds keeps each one's tick
#                                      name, directory and counts in a slot of its
#                                      own (one word, letters) and loads the one
#                                      it is about to count for
#   fleet_held_carry_out / fleet_held_carry_in
#                                      a tick that counts inside a subshell hands
#                                      its counts to the shell that flushes

fleet_held_mode_v() {
  case "${1:-}" in 1) _FHELD_MODE=1 ;; report) _FHELD_MODE=report ;; *) _FHELD_MODE=0 ;; esac
}

# fleet_held_release_v <bin dir> → _FHELD_REL: the name of the directory the
# install REALLY is (a managed login's ~/.claude/fleet is a link to
# <root>/current, itself a link to <root>/<release>). `cd -P` in this shell and
# back: no process. '' when it cannot be read or is not one plain word.
fleet_held_release_v() {
  local was=$PWD d
  _FHELD_REL=''
  cd -P "${1:-.}/.." 2>/dev/null || return 1
  d=$PWD
  cd "$was" 2>/dev/null || cd / 2>/dev/null || :
  d=${d##*/}
  case "$d" in ''|.|..|*[!A-Za-z0-9._-]*) return 1 ;; esac
  _FHELD_REL=$d
}

fleet_held_begin() {
  local g d
  _FHELD_TICK=${1:-}; _FHELD_NOW=${3:-0}; _FHELD_DIR=''
  _FHELD_WOULD=0; _FHELD_DID=0; _FHELD_SKIP=0; _FHELD_RAN=0; _FHELD_LDW=''; _FHELD_REF=''
  case "$_FHELD_TICK" in ''|*[!a-z0-9-]*) return 1 ;; esac
  g="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/global"
  _FHELD_REPORT="$g/$_FHELD_TICK.held-report"
  _FHELD_LOG="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/logs/held-report.log"
  fleet_held_release_v "${2:-}" || return 1
  d="$g/$_FHELD_TICK.held.$_FHELD_REL"
  if [ ! -d "$d" ]; then
    # the first tick of this release: the holds of every other one go
    for g in "$g/$_FHELD_TICK".held.*; do
      [ -d "$g" ] && [ "$g" != "$d" ] && rm -rf "$g" 2>/dev/null
    done
    mkdir -p "$d" 2>/dev/null || return 1
  fi
  [ -d "$d" ] && [ -w "$d" ] || return 1
  _FHELD_DIR=$d
}

_FHELD_VARS='TICK NOW DIR WOULD DID SKIP RAN LDW REPORT LOG REL REF'
fleet_held_save() {
  local v
  case "${1:-}" in ''|*[!A-Za-z]*) return 1 ;; esac
  for v in $_FHELD_VARS; do eval "_FHELD_$1_$v=\${_FHELD_$v:-}"; done
}
fleet_held_load() {
  local v
  case "${1:-}" in ''|*[!A-Za-z]*) return 1 ;; esac
  for v in $_FHELD_VARS; do eval "_FHELD_$v=\${_FHELD_$1_$v:-}"; done
}

fleet_held_note() {
  local n=${2:-1}
  case "${1:-}" in
    would_skip) _FHELD_WOULD=$(( _FHELD_WOULD + n )) ;;
    did_work)   _FHELD_DID=$(( _FHELD_DID + n )) ;;
    skipped)    _FHELD_SKIP=$(( _FHELD_SKIP + n )) ;;
    ran)        _FHELD_RAN=$(( _FHELD_RAN + n )) ;;
  esac
}

# fleet_held_refuse <reason> — one judgement the hold did not speak for, and the
# word for why (letters and `-` only; anything else is counted as `other`).
fleet_held_refuse() {
  case "${1:-}" in ''|*[!a-z-]*) _FHELD_REF="${_FHELD_REF:-} other" ;; *) _FHELD_REF="${_FHELD_REF:-} $1" ;; esac
}

# The log's bound: past FLEET_HELD_LOG_MAX bytes (262144) the older half goes.
# Only ever reached on a did-work line, so its processes are off the held path.
_fleet_held_log() {
  local f=$_FHELD_LOG max="${FLEET_HELD_LOG_MAX:-262144}" sz n
  case "$max" in ''|*[!0-9]*) max=262144 ;; esac
  [ -d "${f%/*}" ] || mkdir -p "${f%/*}" 2>/dev/null || return 0
  if [ -f "$f" ]; then
    sz=$(wc -c < "$f" 2>/dev/null); sz=${sz//[^0-9]/}
    if [ "${sz:-0}" -gt "$max" ]; then
      n=$(wc -l < "$f" 2>/dev/null); n=${n//[^0-9]/}
      tail -n "$(( ${n:-0} / 2 ))" "$f" > "$f.tmp.$$" 2>/dev/null && mv -f "$f.tmp.$$" "$f" 2>/dev/null
    fi
  fi
  printf '%s\n' "$1" >> "$f" 2>/dev/null || :
}

fleet_held_did_work() {
  local w=${1:--} what=${2:-}
  # an id and names, nothing else: whatever is not one is dropped, not written
  case "$w" in ''|*[!A-Za-z0-9@%._-]*) w=- ;; esac
  what=${what//[^A-Za-z0-9@_.,-]/}
  _FHELD_DID=$(( _FHELD_DID + 1 )); _FHELD_LDW="$_FHELD_NOW $w"
  _fleet_held_log "$_FHELD_NOW tick=$_FHELD_TICK window=$w what=${what:-unknown}"
}

# A tick whose counting happens in a subshell (one a fleet) appends its counts to
# global/<tick>.held-report.carry — a builtin append — and the shell that flushes
# takes them in and empties the file. The file stays, empty: no rm a tick.
# (`<now> <would_skip> <did_work> <skipped> <ran> <last_did_work…|->` a line.)
fleet_held_carry_out() {
  [ $(( _FHELD_WOULD + _FHELD_DID + _FHELD_SKIP + _FHELD_RAN )) -gt 0 ] || return 0
  printf '%s %s %s %s %s %s\n' "$_FHELD_NOW" "$_FHELD_WOULD" "$_FHELD_DID" "$_FHELD_SKIP" "$_FHELD_RAN" "${_FHELD_LDW:--}" \
    >> "$_FHELD_REPORT.carry" 2>/dev/null || :
  _FHELD_WOULD=0; _FHELD_DID=0; _FHELD_SKIP=0; _FHELD_RAN=0; _FHELD_LDW=''
}
fleet_held_carry_in() {   # the clock comes with the counts: the newest one carried
  local t a b c d e f=$_FHELD_REPORT.carry
  [ -s "$f" ] || return 0
  while read -r t a b c d e; do
    case "$t$a$b$c$d" in ''|*[!0-9]*) continue ;; esac
    [ -n "$a" ] && [ -n "$b" ] && [ -n "$c" ] && [ -n "$d" ] || continue
    [ "$t" -le "$_FHELD_NOW" ] || _FHELD_NOW=$t
    _FHELD_WOULD=$(( _FHELD_WOULD + a )); _FHELD_DID=$(( _FHELD_DID + b ))
    _FHELD_SKIP=$(( _FHELD_SKIP + c )); _FHELD_RAN=$(( _FHELD_RAN + d ))
    [ "$e" = - ] || [ -z "$e" ] || _FHELD_LDW=$e
  done < "$f"
  : > "$f" 2>/dev/null || :
}

fleet_held_flush() {
  local now=${1:-$_FHELD_NOW} f=$_FHELD_REPORT k v rest
  local would=0 did=0 skip=0 ran=0 first='' ldw='0 -' rn='' rc='' w i n out
  [ $(( _FHELD_WOULD + _FHELD_DID + _FHELD_SKIP + _FHELD_RAN )) -gt 0 ] || [ -n "${_FHELD_REF:-}" ] || return 0
  if [ -f "$f" ]; then
    while read -r k v rest; do
      case "$k" in
        would_skip|did_work|skipped|ran|first)
          case "$v" in ''|*[!0-9]*) continue ;; esac
          case "$k" in would_skip) would=$v ;; did_work) did=$v ;; skipped) skip=$v ;; ran) ran=$v ;; first) first=$v ;; esac ;;
        last_did_work)
          case "$v" in ''|*[!0-9]*) continue ;; esac
          case "$rest" in ''|*[!A-Za-z0-9@%._-]*) rest=- ;; esac
          ldw="$v $rest" ;;
        refused.*)   # kept, in the order they first appeared: two words in step
          case "$v" in ''|*[!0-9]*) continue ;; esac
          k=${k#refused.}; case "$k" in ''|*[!a-z-]*) continue ;; esac
          rn="$rn $k"; rc="$rc $v" ;;
      esac
    done < "$f" 2>/dev/null
  fi
  [ -z "$_FHELD_LDW" ] || ldw=$_FHELD_LDW
  [ -d "${f%/*}" ] || mkdir -p "${f%/*}" 2>/dev/null || return 0
  # this tick's refusals onto the kept ones (a handful of words: a loop, no process)
  for w in ${_FHELD_REF:-}; do
    out='' i=0 n=''
    set -- $rc
    for k in $rn; do
      i=$((i + 1)); eval "v=\${$i}"
      if [ "$k" = "$w" ]; then v=$((v + 1)); n=1; fi
      out="$out $v"
    done
    if [ -n "$n" ]; then rc=$out; else rn="$rn $w"; rc="$rc 1"; fi
  done
  out='' i=0
  set -- $rc
  for k in $rn; do i=$((i + 1)); eval "v=\${$i}"; out="${out}refused.$k $v"$'\n'; done
  printf 'would_skip %s\ndid_work %s\nskipped %s\nran %s\nfirst %s\nlast %s\nlast_did_work %s\nrelease %s\n%s' \
    "$(( would + _FHELD_WOULD ))" "$(( did + _FHELD_DID ))" "$(( skip + _FHELD_SKIP ))" "$(( ran + _FHELD_RAN ))" \
    "${first:-$now}" "$now" "$ldw" "$_FHELD_REL" "$out" > "$f.tmp.$$" 2>/dev/null \
    && mv -f "$f.tmp.$$" "$f" 2>/dev/null
  _FHELD_WOULD=0; _FHELD_DID=0; _FHELD_SKIP=0; _FHELD_RAN=0; _FHELD_LDW=''; _FHELD_REF=''
}
