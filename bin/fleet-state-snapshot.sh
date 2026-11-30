#!/bin/bash
# fleet-state-snapshot.sh — the shell READER of the state service's snapshot
# (bin/fleet_state_snapshot.py writes it; docs/dev/STATE.md «The state service»).
# Sourced. bash 3.2, builtins only: loading a snapshot starts NO process.
#
# SHADOW MODE (step 1): nothing calls this for a decision yet. A later step moves
# one reader at a time onto it, each behind its own switch.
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
