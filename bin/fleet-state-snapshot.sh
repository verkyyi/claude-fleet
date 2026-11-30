#!/bin/bash
# fleet-state-snapshot.sh — the shell READER of the state service's snapshot
# (bin/fleet_state_snapshot.py writes it; docs/dev/STATE.md «The state service»).
# Sourced. bash 3.2, builtins only: loading a snapshot starts NO process.
#
# Step 2: two readers may take their window table from it, each behind its own
# switch, OFF by default — the task list's rows (bin/tmux-dashboard-rows.sh --rows,
# FLEET_STATE_READ_PANEL) and the hub report's inventory (bin/fleet-control-read.sh
# workers, FLEET_STATE_READ_WORKERS). They go through fleet_state_read_open, which
# adds the READER's rules to the staleness rule below; a reader that is refused
# reads tmux itself, in the same call.
#
#   fleet_state_snapshot_load <fleet> <now> [max-age]
#       rc 0 — the snapshot is whole, live and fresh:
#                FLEET_SNAP_ROWS    one element a window, still escaped
#                FLEET_SNAP_FIELDS  the column names, in order
#                FLEET_SNAP_SEQ · FLEET_SNAP_HEARTBEAT · FLEET_SNAP_READ (epoch of
#                the last read of tmux: how fresh the `slow` columns are) ·
#                FLEET_SNAP_SLOW (their names)
#       rc 1 — STALE; FLEET_SNAP_STALE says why and the caller reads tmux itself:
#                missing (no service ever wrote one — a login with no session is
#                this, never «an empty fleet») · unreadable · torn · schema · fleet ·
#                down (the service lost its tmux) · old (heartbeat past max-age,
#                15 s) · writer (its process is gone) · clock (no <now> given and
#                this bash has no EPOCHSECONDS — bash 3.2 has no clock builtin, so
#                a caller there passes the one it already read)
#   fleet_state_snapshot_row <row>    FLEET_SNAP_ROW = its values, unescaped
#   fleet_state_snapshot_col <name>   FLEET_SNAP_COL = that column's index; rc 1 unknown
#
#   fleet_state_read_open <fleet> <now> <after>
#       fleet_state_snapshot_load, then what only a reader that ACTS on the table
#       must also hold (rc 1 + FLEET_SNAP_STALE otherwise):
#         unchecked — the service's counters cannot be read, or its comparator has
#                     not compared for 900 seconds (three full reads):
#                     nobody is holding this snapshot against tmux
#         mismatch  — the comparator found the snapshot WRONG less than
#                     FLEET_STATE_READ_MISMATCH_SECS (600) ago: it has been
#                     repaired since, and is not believed yet
#         hint      — the caller did not say what it needs (<after> is no number)
#         behind    — the service last read tmux at second FLEET_SNAP_READ, and the
#                     caller needs a read strictly AFTER second <after> (the last
#                     signal it heard: a nudge, a window probe). tmux tells the
#                     service about a change up to a second after it happened, so
#                     a read asked for because of that change must not be answered
#                     from before it
#       FLEET_SNAP_CONNECTS = the transports the service has opened (a tmux
#       server restart is one more): what a per-server fact is keyed by
#   fleet_state_read_cols <name>…     the columns a reader needs: _fsc_<name> (the
#       `@` dropped) = its index; rc 1 + FLEET_SNAP_STALE=field when one is missing
#   fleet_state_read_count <reader> <fleet> <now> served|<reason>
#       one line of state/<fleet>/read-<reader>, rewritten in place (builtins, no
#       process, no log line a call): `served <n>` · `fallback <n>` ·
#       `why.<reason> <n>` · `last_served <epoch>` · `last_fallback <epoch> <reason>`.
#       Two readers at once can lose a count; nothing is decided from this file.
#
# A sourced library: no `set` here (CONTRIBUTING «set -u + pipefail policy»).
# shellcheck disable=SC2034  # the FLEET_SNAP_* names are this library's answers

_fss_stale() { FLEET_SNAP_ROWS=(); FLEET_SNAP_FIELDS=(); FLEET_SNAP_STALE=$1; return 1; }

fleet_state_snapshot_load() {
  local _f _line _key _val _magic='' _fleet='' _status='' _seq='' _beat='' _count='' _writer='' _fields='' _n=0
  local _now=${2:-${EPOCHSECONDS:-}} _max=${3:-15} _age
  FLEET_SNAP_ROWS=(); FLEET_SNAP_FIELDS=(); FLEET_SNAP_STALE=''; FLEET_SNAP_SEQ=''; FLEET_SNAP_HEARTBEAT=''
  FLEET_SNAP_READ=''; FLEET_SNAP_SLOW=''
  _f="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/state/${1:-_}/snapshot"
  [ -f "$_f" ] || { FLEET_SNAP_STALE=missing; return 1; }
  [ -r "$_f" ] || { FLEET_SNAP_STALE=unreadable; return 1; }
  {
    while IFS= read -r _line; do
      [ "$_line" = rows ] && { _status="$_status+"; break; }
      _key=${_line%% *}; _val=${_line#* }
      case "$_key" in
        fleet-state) _magic=$_val ;;
        fleet)       _fleet=$_val ;;
        status)      _status=$_val ;;
        seq)         _seq=$_val ;;
        heartbeat)   _beat=$_val ;;
        read)        FLEET_SNAP_READ=$_val ;;
        slow)        FLEET_SNAP_SLOW=$_val ;;
        windows)     _count=$_val ;;
        writer)      _writer=$_val ;;
        fields)      _fields=$_val ;;
      esac
    done
    # a last line with no newline (a torn file) is not kept: `read` fails on it
    while IFS= read -r _line; do FLEET_SNAP_ROWS[_n]=$_line; _n=$((_n + 1)); done
  } < "$_f" 2>/dev/null || { FLEET_SNAP_ROWS=(); FLEET_SNAP_STALE=unreadable; return 1; }
  case "$_status" in *+) _status=${_status%+} ;; *) _fss_stale torn; return 1 ;; esac
  [ "$_magic" = 1 ] || { _fss_stale schema; return 1; }
  [ "$_fleet" = "${1:-}" ] || { _fss_stale fleet; return 1; }
  # the trailer proves the file is whole: `end <seq>` and nothing after it
  [ "$_n" -ge 1 ] && [ "${FLEET_SNAP_ROWS[_n - 1]}" = "end $_seq" ] || { _fss_stale torn; return 1; }
  unset "FLEET_SNAP_ROWS[$((_n - 1))]"; _n=$((_n - 1))
  [ "$_status" = live ] || { _fss_stale down; return 1; }
  case "$_beat$_count$_writer$_seq" in ''|*[!0-9]*) _fss_stale torn; return 1 ;; esac
  case "$_now" in ''|*[!0-9]*) _fss_stale clock; return 1 ;; esac
  _age=$((_now - _beat))
  { [ "$_age" -le "$_max" ] && [ "$_age" -ge -5 ]; } || { _fss_stale old; return 1; }
  kill -0 "$_writer" 2>/dev/null || { _fss_stale writer; return 1; }
  { [ "$_n" = "$_count" ] && [ "$_n" -ge 1 ]; } || { _fss_stale torn; return 1; }
  IFS=' ' read -r -a FLEET_SNAP_FIELDS <<< "$_fields"
  FLEET_SNAP_SEQ=$_seq; FLEET_SNAP_HEARTBEAT=$_beat
  return 0
}

# One row → FLEET_SNAP_ROW. The separator is US (\037), never IFS whitespace, so
# an empty value keeps its place; the sentinel keeps the trailing empty ones.
fleet_state_snapshot_row() {
  local _i _j _v _o _c
  IFS=$'\037' read -r -a FLEET_SNAP_ROW <<< "${1:-}"$'\037'.
  unset "FLEET_SNAP_ROW[$((${#FLEET_SNAP_ROW[@]} - 1))]"
  case "${1:-}" in *\\*) ;; *) return 0 ;; esac
  for _i in "${!FLEET_SNAP_ROW[@]}"; do
    _v=${FLEET_SNAP_ROW[_i]}
    case "$_v" in *\\*) ;; *) continue ;; esac
    _o=''; _j=0
    while [ "$_j" -lt "${#_v}" ]; do
      _c=${_v:_j:1}
      if [ "$_c" = \\ ]; then
        _j=$((_j + 1)); _c=${_v:_j:1}
        case "$_c" in n) _c=$'\n' ;; r) _c=$'\r' ;; _) _c=$'\037' ;; esac
      fi
      _o="$_o$_c"; _j=$((_j + 1))
    done
    FLEET_SNAP_ROW[_i]=$_o
  done
}

fleet_state_snapshot_col() {
  local _i
  FLEET_SNAP_COL=''
  for _i in "${!FLEET_SNAP_FIELDS[@]}"; do
    [ "${FLEET_SNAP_FIELDS[_i]}" = "${1:-}" ] && { FLEET_SNAP_COL=$_i; return 0; }
  done
  return 1
}

# ---- step 2: the readers' gate ------------------------------------------------
# A truth test as tmux's own (#{?x,…}): empty and the single character 0 are false.
fleet_state_true() { case "${1:-}" in ''|0) return 1 ;; esac; return 0; }

fleet_state_read_open() {
  local _fl=${1:-} _now=${2:-} _after=${3:-} _k _v _lm='' _lc='' _cn='' _win _unc
  FLEET_SNAP_CONNECTS=''
  # the caller's clock, always: a reader's rules are arithmetic on it
  case "$_now" in ''|*[!0-9]*) _fss_stale clock; return 1 ;; esac
  fleet_state_snapshot_load "$_fl" "$_now" || return 1
  # the comparator's book: who holds this snapshot against tmux, and what it found
  [ -r "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/state/$_fl/counters" ] || { _fss_stale unchecked; return 1; }
  {
    while IFS=' ' read -r _k _v; do
      case "$_k" in last_mismatch) _lm=$_v ;; last_compare) _lc=$_v ;; connects) _cn=$_v ;; esac
    done
  } 2>/dev/null < "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/state/$_fl/counters" || { _fss_stale unchecked; return 1; }
  case "$_lm$_lc$_cn" in ''|*[!0-9]*) _fss_stale unchecked; return 1 ;; esac
  [ -n "$_lm" ] && [ -n "$_lc" ] && [ -n "$_cn" ] || { _fss_stale unchecked; return 1; }
  _win=${FLEET_STATE_READ_MISMATCH_SECS:-600}; case "$_win" in ''|*[!0-9]*) _win=600 ;; esac
  _unc=900
  # a mismatch stamped in the future (a clock that stepped back) is a recent one
  if [ "$_lm" -gt 0 ] && [ $((_now - _lm)) -lt "$_win" ]; then _fss_stale mismatch; return 1; fi
  if [ "$_lc" -le 0 ] || [ $((_now - _lc)) -gt "$_unc" ]; then _fss_stale unchecked; return 1; fi
  case "$_after" in ''|*[!0-9]*) _fss_stale hint; return 1 ;; esac
  case "$FLEET_SNAP_READ" in ''|*[!0-9]*) _fss_stale torn; return 1 ;; esac
  [ "$FLEET_SNAP_READ" -gt "$_after" ] || { _fss_stale behind; return 1; }
  FLEET_SNAP_CONNECTS=$_cn
  return 0
}

fleet_state_read_cols() {
  local _n
  for _n in "$@"; do
    fleet_state_snapshot_col "$_n" || { FLEET_SNAP_STALE=field; return 1; }
    eval "_fsc_${_n#@}=\$FLEET_SNAP_COL"
  done
  return 0
}

fleet_state_read_count() {
  local _f _k _v _what=${4:-} _now=${3:-} _i=0 _n _ls='' _lf='' _bump _seen
  local -a _keys _vals
  _f="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/state/${2:-_}"
  # the service's directory (0700): no service ever ran here ⇒ nowhere to count
  [ -d "$_f" ] && [ -n "$_what" ] || return 0
  _f="$_f/read-${1:-_}"
  case "$_now" in ''|*[!0-9]*) _now=0 ;; esac
  _keys=(); _vals=()
  if [ -r "$_f" ]; then
    while IFS=' ' read -r _k _v; do
      case "$_k" in
        last_served) _ls=$_v; continue ;;
        last_fallback) _lf=$_v; continue ;;
        served|fallback|why.?*) ;;
        *) continue ;;
      esac
      case "$_v" in ''|*[!0-9]*) continue ;; esac
      _keys[_i]=$_k; _vals[_i]=$_v; _i=$((_i + 1))
    done < "$_f" 2>/dev/null
  fi
  _n=$_i
  if [ "$_what" = served ]; then _ls=$_now; set -- served
  else _lf="$_now $_what"; set -- fallback "why.$_what"; fi
  for _bump in "$@"; do
    _seen=0; _i=0
    while [ "$_i" -lt "$_n" ]; do
      [ "${_keys[_i]}" = "$_bump" ] && { _vals[_i]=$((_vals[_i] + 1)); _seen=1; }
      _i=$((_i + 1))
    done
    [ "$_seen" = 1 ] || { _keys[_n]=$_bump; _vals[_n]=1; _n=$((_n + 1)); }
  done
  {
    {
      _i=0
      while [ "$_i" -lt "$_n" ]; do printf '%s %s\n' "${_keys[_i]}" "${_vals[_i]}"; _i=$((_i + 1)); done
      [ -z "$_ls" ] || printf 'last_served %s\n' "$_ls"
      [ -z "$_lf" ] || printf 'last_fallback %s\n' "$_lf"
    } > "$_f"
  } 2>/dev/null
  return 0
}
