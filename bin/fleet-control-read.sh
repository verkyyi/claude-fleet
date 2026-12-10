#!/bin/bash
# Private, noninteractive adapter for fleet_control.py. All inputs are argv.
set -uo pipefail
# dirname with no process: `capacity` runs every 20 s per login, twice through
# this line (fleet_job_guard re-execs the script under its lock)
case "$0" in */*) BIN="${0%/*}" ;; *) BIN=. ;; esac
# …and no subshell either when the path is already what `cd … && pwd` would print:
# absolute, no `//`, `/./` or `/../` (every caller hands this script that way).
case "$BIN" in
  /*) case "$BIN/" in *//*|*/./*|*/../*) BIN="$(cd "${BIN:-/}" && pwd)" ;; esac ;;
  *) BIN="$(cd "${BIN:-/}" && pwd)" ;;
esac
if [ "${1:-}" = capacity ]; then
  . "$BIN/fleet-job-lib.sh" || exit 1
  fleet_job_guard capacity "$@"
fi
# The callers have no TMPDIR — an SSH forced command, and ccquota's agent (a
# LaunchDaemon) reading `workers` for its heartbeat — while the daemons that
# write the cache run with the per-user one (fleet-install-apply.sh). So read
# the same dir, BEFORE fleet-lib.sh fixes $FLEET_C off it: with /tmp the
# inventory found no issue cache and sent every row's `title=` empty (issue
# #2355 — the other machines' sidebars showed scratch-N / issue-N, not the
# task). No getconf (Linux) ⇒ /tmp as before.
if [ -z "${TMPDIR:-}" ] && t=$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null) && [ -d "$t" ]; then
  export TMPDIR="$t"
fi
. "$BIN/fleet-lib.sh"
mode="${1:-}"
sess="${2:-}"
# A fleet hosting 2+ repos (issue #790): which repo a key belongs to is the
# WINDOW's (or the ledger's) business, never the fleet conf's FLEET_REPO — two
# repos can both have an issue-12. A key may name its repo, `<repo>:issue-N`
# (the #789 spelling; <repo> = owner/name, slug or bare name); a bare one is
# resolved below and REFUSED when it matches more than one repo — one rule
# however many repos the fleet hosts (fleet_target_repo, issue #1938).
key_repo_split() { # <key> → sets krepo (hosted owner/name, or empty) + kbare
  krepo=''; kbare=$1
  case "$1" in *:issue-*|*:scratch-*)
    krepo=$(fleet_repo_for_slug "$sess" "${1%%:*}") || exit 2
    kbare=${1#*:} ;;
  esac
}
# The `busy=` column's facts (issue #1607): `<window_id> <pane_pid> <@claude_state>
# <@loop> <@cc_agent>` per window, US-separated — is a window whose turn is over
# still working? `looping`: a `done` window whose @loop still holds a round
# (fleet_loop_mark.status); `bg`: its Claude still owns a Bash-tool shell
# (`…/shell-snapshots/snapshot-…` in the argv of one of its direct children). A
# window mid-turn is already `working`, and a Codex agent has no cheap answer (its
# column stays empty — the hub then knows what it knew before). The answer is the
# join's (the python that ends `workers`): one process for every window, where a
# python a looping candidate, a python for the pane→Claude walk, a ps reader and
# an awk used to run.
WORKERS_BUSY_FMT=$'#{window_id}\037#{pane_pid}\037#{@claude_state}\037#{@loop}\037#{@cc_agent}'
# the sentinels the rows carry in `busy=`, `orphanrep=` and `notices=` until the
# join fills them
WORKERS_BUSY_MARK=$'\001busy\001'
WORKERS_OREP_MARK=$'\001orphanrep\001'
WORKERS_NTC_MARK=$'\001notices\001'

# The inventory's per-window lookups, forkless (load: `workers` ran three awk /
# cut pipelines a window — 761 processes a read at 50 windows, every 15 s per
# login). Each answers exactly what the pipeline it replaced printed.
# inv_pick <array name> <index> <window id> → PICK = the array's FIRST line whose
# first tab field is the id (awk -F'\t' '$1 == w { print; exit }'), '' + rc 1 when
# none. The lists are one list-windows order, so the line at <index> is tried first.
inv_pick() {
  local _n _i _l
  eval "_l=\${$1[$2]-}"
  case "$_l" in "$3"|"$3"$'\t'*) PICK=$_l; return 0 ;; esac
  eval "_n=\${#$1[@]}"; _i=0
  while [ "$_i" -lt "$_n" ]; do
    eval "_l=\${$1[$_i]-}"
    case "$_l" in "$3"|"$3"$'\t'*) PICK=$_l; return 0 ;; esac
    _i=$((_i + 1))
  done
  PICK=''; return 1
}
# inv_field <string> <n> → FLD = its n-th tab field (`cut -f<n>` of one line: a
# string with no tab at all is its own every field, a field past the end is empty).
inv_field() {
  local _s=$1 _k=1
  case "$_s" in *$'\t'*) ;; *) FLD=$_s; return 0 ;; esac
  while [ "$_k" -lt "$2" ]; do
    case "$_s" in *$'\t'*) _s=${_s#*$'\t'} ;; *) FLD=''; return 0 ;; esac
    _k=$((_k + 1))
  done
  FLD=${_s%%$'\t'*}
}

# THE STATE SERVICE (docs/dev/STATE.md «The readers»): with
# FLEET_STATE_READ_WORKERS=1 the BEAT's whole-list read takes its window lists
# from the snapshot the resident spinner keeps — a file, no tmux client — and
# hands the rest of `workers` the very text the one tmux call prints (each list
# led by its letter), so everything below it is unchanged. OFF by default.
#   · only a caller that says what it needs is served (FLEET_STATE_READ_NOW /
#     _AFTER, bin/fleet_control.py state_hints — the beat's read): an operation's
#     read and the one-window form are always tmux's own answer;
#   · a window whose KEY is cut from its pane's directory (a raw scratch with no
#     @worktree) is never answered from the snapshot — pane_current_path is its
#     `slow` class, as old as the service's last read;
#   · the US byte: tmux ≤ 3.5 prints it in a format as the text `\037`, newer ones
#     as the byte, and the busy / census lists are cut on it. Which this SERVER
#     does is learned from a direct read (workers_snap_learn) and kept beside the
#     counter, keyed by the service's transport count — a server restart is a new
#     transport, and the next read is tmux's again.
# workers_snap_v <fleet> → $all ; rc 1 + $WORKERS_SNAP_WHY = read tmux.
workers_snap_v() {
  local _fl=$1 _dir _c='' _sty='' _u _r _o='' _w _st _ag _nm _tid _cfg _born _left _pct _est _band _src _man
  WORKERS_SNAP_WHY=''
  fleet_state_read_open "$_fl" "${FLEET_STATE_READ_NOW:-}" "${FLEET_STATE_READ_AFTER:-}" || { WORKERS_SNAP_WHY=$FLEET_SNAP_STALE; return 1; }
  [ $((FLEET_STATE_READ_NOW - FLEET_SNAP_READ)) -le 90 ] || { WORKERS_SNAP_WHY=slow; return 1; }
  _dir="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/state/$_fl"
  [ -r "$_dir/read-workers.tmux" ] && IFS=' ' read -r _c _sty < "$_dir/read-workers.tmux" 2>/dev/null
  [ -n "$_c" ] && [ "$_c" = "$FLEET_SNAP_CONNECTS" ] || { WORKERS_SNAP_WHY=learn; return 1; }
  case "$_sty" in raw) _u=$'\037' ;; esc) _u='\037' ;; *) WORKERS_SNAP_WHY=learn; return 1 ;; esac
  fleet_state_read_cols session_name window_id window_name window_created pane_current_path pane_pid \
    @issue @raw @worktree @parked @park_held @claude_state @cc_agent @wid @repo @origin_wid @claude_needs @fleet_id \
    @norepo @agent_cfg @agent_ver @born @reap_policy @claude_needs_detail @epic @backfill @test_identity @task_line \
    @name_manual @pin @loop @claude_wait @turn_activity_at @session_source @reap_origin @from_fid @ctx_left @ctx_pct \
    @ctx_est @ctx_band @ctx_ts @model @effort @agent_status @reap_why @session_origin @mod_accept @codex_identity \
    @fleet_role @park_saved_mb @park_wrap_ver @park_since @park_why @park_start \
    || { WORKERS_SNAP_WHY=field; return 1; }
  local _R='' _C='' _X='' _B='' _P=''
  for _r in ${FLEET_SNAP_ROWS[@]+"${FLEET_SNAP_ROWS[@]}"}; do
    fleet_state_snapshot_row "$_r"
    [ "${#FLEET_SNAP_ROW[@]}" = "${#FLEET_SNAP_FIELDS[@]}" ] || { WORKERS_SNAP_WHY=torn; return 1; }
    [ "${FLEET_SNAP_ROW[_fsc_session_name]}" = "$_fl" ] || { WORKERS_SNAP_WHY=value; return 1; }
    _w=${FLEET_SNAP_ROW[_fsc_window_id]}; _ag=${FLEET_SNAP_ROW[_fsc_cc_agent]}; _nm=${FLEET_SNAP_ROW[_fsc_window_name]}
    # its key would be cut from the pane's directory: tmux's own answer, not a slow field's
    if [ "${FLEET_SNAP_ROW[_fsc_raw]}" = 1 ] && [ -z "${FLEET_SNAP_ROW[_fsc_worktree]}" ]; then WORKERS_SNAP_WHY=slow; return 1; fi
    _st=${FLEET_SNAP_ROW[_fsc_claude_state]}
    if fleet_state_true "${FLEET_SNAP_ROW[_fsc_parked]}" && fleet_state_true "${FLEET_SNAP_ROW[_fsc_park_held]}"; then _st=parked; fi
    _R+="R:$_w"$'\t'"${FLEET_SNAP_ROW[_fsc_issue]}"$'\t'"${FLEET_SNAP_ROW[_fsc_raw]}"$'\t'"${FLEET_SNAP_ROW[_fsc_worktree]}"$'\t'"$_st"$'\t'"$_ag"$'\t'"${FLEET_SNAP_ROW[_fsc_wid]}"$'\t\t'"${FLEET_SNAP_ROW[_fsc_repo]}"$'\t'"$_nm"$'\t'"${FLEET_SNAP_ROW[_fsc_origin_wid]}"$'\t'"${FLEET_SNAP_ROW[_fsc_claude_needs]}"$'\t'"${FLEET_SNAP_ROW[_fsc_fleet_id]}"$'\n'
    _cfg=${FLEET_SNAP_ROW[_fsc_agent_cfg]}
    ! fleet_state_true "${FLEET_SNAP_ROW[_fsc_agent_ver]}" || _cfg+="/${FLEET_SNAP_ROW[_fsc_agent_ver]}"
    _born=${FLEET_SNAP_ROW[_fsc_born]}; fleet_state_true "$_born" || _born=${FLEET_SNAP_ROW[_fsc_window_created]}
    _tid=${FLEET_SNAP_ROW[_fsc_test_identity]}
    _src=${FLEET_SNAP_ROW[_fsc_session_source]}
    if ! fleet_state_true "$_src"; then
      _src=''; [ "${FLEET_SNAP_ROW[_fsc_reap_origin]}/$_tid" != probe/ ] || _src=schedule
    fi
    _man=''
    if fleet_state_true "${FLEET_SNAP_ROW[_fsc_name_manual]}" && [ "$_nm" = "${FLEET_SNAP_ROW[_fsc_name_manual]}" ]; then _man=$_nm; fi
    _C+="C:$_w"$'\t'"${FLEET_SNAP_ROW[_fsc_pane_current_path]}"$'\t'"${FLEET_SNAP_ROW[_fsc_norepo]}"$'\t'"$_ag"$'\t'"$_cfg"$'\t'"$_born"$'\t'"${FLEET_SNAP_ROW[_fsc_reap_policy]}"$'\t'
    [ "${FLEET_SNAP_ROW[_fsc_claude_state]}" != needs ] || _C+=${FLEET_SNAP_ROW[_fsc_claude_needs_detail]}
    _C+=$'\t\t'"${FLEET_SNAP_ROW[_fsc_epic]}"$'\t'
    [ "${FLEET_SNAP_ROW[_fsc_backfill]}" != failed ] || _C+=failed
    _C+=$'\t'; [ "$_tid" != 1 ] || _C+='1'
    _C+=$'\t'"${FLEET_SNAP_ROW[_fsc_task_line]}"$'\t'"$_man"$'\t'
    [ "${FLEET_SNAP_ROW[_fsc_pin]}" != 1 ] || _C+='1'
    _C+=$'\t'"${FLEET_SNAP_ROW[_fsc_loop]}"$'\t'"${FLEET_SNAP_ROW[_fsc_claude_wait]}"$'\t'"${FLEET_SNAP_ROW[_fsc_turn_activity_at]}"$'\t'"$_src"$'\t'"${FLEET_SNAP_ROW[_fsc_from_fid]}"$'\t'"norepo=${FLEET_SNAP_ROW[_fsc_norepo]}"$'\n'
    _left=${FLEET_SNAP_ROW[_fsc_ctx_left]}; _pct=${FLEET_SNAP_ROW[_fsc_ctx_pct]}; _est=${FLEET_SNAP_ROW[_fsc_ctx_est]}
    if [ -z "$_left" ] && fleet_state_true "$_pct"; then
      # #{e|-:100,…}: spelled here for a plain whole number only; anything else is tmux's to print
      case "$_pct" in [1-9]|[1-9][0-9]|[1-9][0-9][0-9]) _left=$((100 - _pct)) ;; *) WORKERS_SNAP_WHY=value; return 1 ;; esac
    fi
    if fleet_state_true "$_est" && [ -z "$_pct" ]; then
      if [ -n "${FLEET_SNAP_ROW[_fsc_ctx_left]}" ]; then _band=est; else _band=reset; fi
    else _band=${FLEET_SNAP_ROW[_fsc_ctx_band]}; fi
    _X+="X:$_w"$'\t'"=$_left"$'\t'"=$_band"$'\t'"=${FLEET_SNAP_ROW[_fsc_ctx_ts]}"$'\t'"=${FLEET_SNAP_ROW[_fsc_model]}"$'\t'"=${FLEET_SNAP_ROW[_fsc_effort]}"$'\t'"=${FLEET_SNAP_ROW[_fsc_agent_status]}"$'\t'"=${FLEET_SNAP_ROW[_fsc_reap_why]}"$'\t'"=${FLEET_SNAP_ROW[_fsc_session_origin]}"$'\t'"=$_ag:${FLEET_SNAP_ROW[_fsc_mod_accept]}:"
    ! fleet_state_true "${FLEET_SNAP_ROW[_fsc_parked]}" || _X+='1'
    _X+=:; ! fleet_state_true "${FLEET_SNAP_ROW[_fsc_codex_identity]}" || _X+='1'
    _X+=$'\n'
    _B+="B:$_w$_u${FLEET_SNAP_ROW[_fsc_pane_pid]}$_u${FLEET_SNAP_ROW[_fsc_claude_state]}$_u${FLEET_SNAP_ROW[_fsc_loop]}$_u$_ag"$'\n'
    _P+="P:$_w$_u${FLEET_SNAP_ROW[_fsc_pane_pid]}$_u${FLEET_SNAP_ROW[_fsc_fleet_role]}$_u$_nm$_u${FLEET_SNAP_ROW[_fsc_parked]}$_u${FLEET_SNAP_ROW[_fsc_park_saved_mb]}$_u${FLEET_SNAP_ROW[_fsc_park_wrap_ver]}$_u${FLEET_SNAP_ROW[_fsc_park_since]}$_u${FLEET_SNAP_ROW[_fsc_fleet_id]}$_u${FLEET_SNAP_ROW[_fsc_park_why]}$_u${FLEET_SNAP_ROW[_fsc_park_held]}$_u${FLEET_SNAP_ROW[_fsc_park_start]}"$'\n'
  done
  _o=$_R$_C$_X$_B$_P
  all=${_o%$'\n'}
  return 0
}
# workers_snap_learn <fleet> — after a direct read that answered: how this server
# prints the US byte, off the busy list it just printed, under the service's
# transport count. File reads and one small write; nothing when no service runs.
workers_snap_learn() {
  local _dir="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/state/$1" _k _v _cn='' _l _sty=''
  [ -d "$_dir" ] && [ -r "$_dir/counters" ] || return 0
  while IFS=' ' read -r _k _v; do [ "$_k" != connects ] || _cn=$_v; done < "$_dir/counters" 2>/dev/null
  case "$_cn" in ''|*[!0-9]*) return 0 ;; esac
  while IFS= read -r _l; do
    case "$_l" in
      B:*$'\037'*) _sty=raw; break ;;
      B:*'\037'*) _sty=esc; break ;;
    esac
  done <<<"$all"
  [ -n "$_sty" ] || return 0
  { printf '%s %s\n' "$_cn" "$_sty" > "$_dir/read-workers.tmux"; } 2>/dev/null
  return 0
}

case "$mode" in
  inventory)
    # The fleet's OWN identity — its conf's first repo and checkout — is what the
    # controller hashes into the fleet UUID the hub registers. fleet_identity_triplet
    # (bin/fleet-lib.sh) is the one reader, shared with fleet_uuid, so the two agree
    # byte for byte whoever runs them, from whichever pane (issues #1491, #1498).
    # Field 6 (issue #1512): every repo the fleet hosts, one per line —
    # fleet_repos, the conf's own first, then the repos/ overlays — so the hub
    # can place another repo's issue here. It is a list, never part of the UUID.
    # The UUID itself is FROZEN (issue #1936): fleet_uuid writes it to
    # fleets/<sess>/identity on its first call, and fleet_control.py reads that
    # file — the triplet only mints a fleet that has none yet, so a repo moving
    # in or out of the conf never changes the fleet the hub knows.
    while IFS=$'\t' read -r sess _conf; do
      [ -n "$sess" ] || continue
      fleet_uuid "$sess" >/dev/null 2>&1 || true
      fleet_identity_triplet "$sess"
      (
        unset TMUX TMUX_PANE
        fleet_load_conf "$sess"
        printf '%s\0' "${FLEET_AGENT:-claude}" "$(fleet_conf_file "$sess")" \
          "$(fleet_repos "$sess")"
      )
    done < <(fleet_each_conf)
    ;;
  workers)
    sock=$(fleet_socket "$sess")
    # $3 (issue #2237): one window id — the rows of that window only, by the same
    # reads (a start's post-condition check: the whole fleet's took 3.5 s at 30
    # windows, between a window opening and the operation saying so). Nothing
    # else differs; no $3 is byte for byte the whole list.
    one=''; lwf=()
    case "${3:-}" in @[0-9]*) case "${3#@}" in *[!0-9]*) ;; *) one=$3; lwf=(-f "#{==:#{window_id},$one}") ;; esac ;; esac
    # SSH forced commands often have no UTF-8 locale. Without -u, tmux
    # replaces tabs/non-ASCII in format output with underscores.
    # Column 5 says `parked` for a parked session (task HHV0: its agent's process
    # ended in its own window, @parked; locally it reads done) — the hub's board
    # draws it 空闲 and keeps addressing it as this same worker.
    # Column 8 was hibernation's lifecycle stamp (issue #808); it stays on the
    # wire, empty (= awake), since hibernation went with T548 (C8).
    fmt=$'#{window_id}\t#{@issue}\t#{@raw}\t#{@worktree}\t#{?#{&&:#{@parked},#{@park_held}},parked,#{@claude_state}}\t#{@cc_agent}\t#{@wid}\t\t'
    # Column 9 = the window's repo (issue #1018), so every key carries it: two
    # hosted repos can both have an issue-12, and since issue #1939 a one-repo
    # fleet's keys are `<slug>:issue-N` too — adding a second repo renames no
    # session. `?` = a window whose repo is unknown or @norepo — the controller
    # never guesses one; a fleet hosting NO repo leaves it empty (bare keys).
    # Columns 10-11 (issue #1423): the window name and @origin_wid, for the other
    # machines' sidebars (a remote row's label, and which parent it nests under).
    # Column 12 (issue #1475): what the window needs of its person (@claude_needs:
    # ask / perm / blocked / …), so a remote row draws the same red `?` / `⊘`.
    # Column 13 (issue #1646): the session's lifelong identity (@fleet_id), so the
    # hub finds a worker by the `<fleet UUID>/<fleet_id>` its children hold.
    xfmt=$'\t#{window_name}\t#{@origin_wid}\t#{@claude_needs}\t#{@fleet_id}'
    # Column 14 (issue #1607): `busy=<why>` — is a window whose turn is over still
    # working, as only THIS machine can see? `looping` = a `done` window whose
    # @loop still holds a round (#1331); `bg` = its Claude still owns a Bash-tool
    # job (a run_in_background acceptance run, a `--wait` gate waiter — the cheap
    # half of fleet_window_bg_busy, #864); empty = no. The epic backstop on
    # another machine reads it off the hub (a worker mid-acceptance owns its
    # merge, #921). Always present and always `busy=`-prefixed, so a window name
    # holding a tab can never pass for it.
    # The per-window facts list (its columns: the long note below), read in the
    # same call and kept as an array walked in step with the rows (inv_pick). Its
    # LAST field is `norepo=<@norepo>`, read by nothing but the repo fill right
    # below: the prefix proves the line is this format's answer.
    cfmt=$'#{window_id}\t#{pane_current_path}\t#{@norepo}\t#{@cc_agent}\t#{@agent_cfg}#{?@agent_ver,/#{@agent_ver},}\t#{?@born,#{@born},#{window_created}}\t#{@reap_policy}\t#{?#{==:#{@claude_state},needs},#{@claude_needs_detail},}\t\t#{@epic}\t#{?#{==:#{@backfill},failed},failed,}\t#{?#{==:#{@test_identity},1},1,}\t#{@task_line}\t#{?@name_manual,#{?#{==:#{window_name},#{@name_manual}},#{@name_manual},},}\t#{?#{==:#{@pin},1},1,}\t#{@loop}\t#{@claude_wait}\t#{@turn_activity_at}\t#{?@session_source,#{@session_source},#{?#{==:#{@reap_origin}/#{@test_identity},probe/},schedule,}}\t#{@from_fid}\tnorepo=#{@norepo}'
    # The measurement list (columns 24-29 and 34-36, noted below), each field
    # `=`-led so none is ever empty.
    tfmt=$'#{window_id}\t=#{?#{!=:#{@ctx_left},},#{@ctx_left},#{?@ctx_pct,#{e|-:100,#{@ctx_pct}},}}\t=#{?#{&&:#{@ctx_est},#{==:#{@ctx_pct},}},#{?#{!=:#{@ctx_left},},est,reset},#{@ctx_band}}\t=#{@ctx_ts}\t=#{@model}\t=#{@effort}\t=#{@agent_status}\t=#{@reap_why}\t=#{@session_origin}\t=#{@cc_agent}:#{@mod_accept}:#{?@parked,1,}:#{?@codex_identity,1,}'
    # The park census' own window list (fleet_park_metrics.census), read for it
    # here: every window of the session, never the one-window filter.
    pfmt=$'#{window_id}\037#{pane_pid}\037#{@fleet_role}\037#{window_name}\037#{@parked}\037#{@park_saved_mb}\037#{@park_wrap_ver}\037#{@park_since}\037#{@fleet_id}\037#{@park_why}\037#{@park_held}\037#{@park_start}'
    # ONE tmux client for the whole read (it was six: has-session, three lists
    # here, workers_busy's and the census'): the session check, then every list
    # of the same instant, each line led by its list's letter. A command that
    # fails ends the sequence, so the failure reads as it did: has-session's own
    # words decide «down» (exit 3) — a list failing after it answered is exit 1,
    # its words on stderr, as when each was its own client.
    # …or none: the beat's whole-list read, from the state service's snapshot
    # (workers_snap_v, above) when its login switched that on. Off, the one-window
    # form or a caller that says nothing ⇒ this test and the tmux call, as before.
    snapwhy=''
    if [ "${FLEET_STATE_READ_WORKERS:-0}" = 1 ] && [ -z "$one" ] && [ -n "${FLEET_STATE_READ_AFTER:-}" ]; then
      . "$BIN/fleet-state-snapshot.sh"
      if workers_snap_v "$sess"; then snapwhy=served; rc=0; else snapwhy=$WORKERS_SNAP_WHY; fi
    fi
    if [ "$snapwhy" != served ]; then
    all=$(tmux -u -L "$sock" has-session -t "=$sess" \; \
      list-windows -t "=$sess" ${lwf[@]+"${lwf[@]}"} -F "R:$fmt#{@repo}$xfmt" \; \
      list-windows -t "=$sess" ${lwf[@]+"${lwf[@]}"} -F "C:$cfmt" \; \
      list-windows -t "=$sess" ${lwf[@]+"${lwf[@]}"} -F "X:$tfmt" \; \
      list-windows -t "=$sess" ${lwf[@]+"${lwf[@]}"} -F "B:$WORKERS_BUSY_FMT" \; \
      list-windows -t "=$sess" -F "P:$pfmt" 2>&1); rc=$?
      [ -z "$snapwhy" ] || [ "$rc" != 0 ] || workers_snap_learn "$sess"
    fi
    [ -z "$snapwhy" ] || fleet_state_read_count workers "$sess" "${FLEET_STATE_READ_NOW:-}" "$snapwhy"
    if [ "$rc" != 0 ]; then
      case $'\n'"$all" in
        *$'\n'[RCXBP]:*)
          while IFS= read -r _l; do
            case "$_l" in [RCXBP]:*) ;; *) printf '%s\n' "$_l" >&2 ;; esac
          done <<<"$all"
          exit 1 ;;
      esac
      case "$all" in
        *'no server running'*|*'No such file or directory'*|*"can't find session"*) exit 3 ;;
        *) printf '%s\n' "$all" >&2; exit 1 ;;
      esac
    fi
    rowl=(); cwdl=(); ctxl=(); cwds=''; busyf=''; parkf=''
    while IFS= read -r _l; do
      case "$_l" in
        R:*) rowl+=("${_l#R:}") ;;
        C:*) cwdl+=("${_l#C:}"); cwds+=${cwds:+$'\n'}${_l#C:} ;;
        X:*) ctxl+=("${_l#X:}") ;;
        B:*) busyf+=${_l#B:}$'\n' ;;
        P:*) parkf+=${_l#P:}$'\n' ;;
      esac
    done <<<"$all"
    # fleet_repos' list, in a variable (fleet_repos_v: no process for plain overlays)
    fleet_repos_v "$sess"; repos=${_frv:-}
    while :; do case "$repos" in *$'\n') repos=${repos%$'\n'} ;; *) break ;; esac; done
    unk='?'; [ -z "$repos" ] && unk=''
    only=''; case "$repos" in ''|*$'\n'*) ;; *) only=$repos ;; esac   # the fleet's ONLY repo
    # The repo fill, in this shell (it was a `$(…)` around the loop). `needttl`:
    # does any window name an issue or drive an EPIC — the only rows a title is
    # looked up for (the issue cache is not read otherwise).
    outl=(); _ri=-1; needttl=0
    for row in ${rowl[@]+"${rowl[@]}"}; do
      _ri=$((_ri + 1))
      [ -n "$row" ] || continue
      fi=${row##*$'\t'}; row=${row%$'\t'*}
      nd=${row##*$'\t'}; row=${row%$'\t'*}
      ow=${row##*$'\t'}; row=${row%$'\t'*}
      nm=${row##*$'\t'}; row=${row%$'\t'*}
      r=${row##*$'\t'}; row=${row%$'\t'*}
      if [ -z "$r" ]; then
        # fleet_window_repo's own steps on what this read already holds (it asks
        # tmux again and counts the repos, a window): @norepo ⇒ none; a worktree
        # that exists names its repo by its git origin, derived and stamped once;
        # else the fleet's only repo. A window the facts list does not answer
        # for, or one whose @norepo is anything else, still asks the function.
        inv_field "$row" 4; _wt=$FLD
        _nr='?'
        if inv_pick cwdl "$_ri" "${row%%$'\t'*}"; then _nr=${PICK##*$'\t'}; fi
        case "$_nr" in
          norepo=1) ;;
          norepo=)
            if [ -n "$_wt" ] && [ -d "$_wt" ]; then
              _u=$(fleet_origin_url "$_wt")
              [ -z "$_u" ] || r=$(fleet_norm_repo "$_u")
              case "$r" in
                ?*/?*) _fleet_tmux "$sess" set-option -w -t "${row%%$'\t'*}" @repo "$r" 2>/dev/null ;;
                *) r=$only ;;
              esac
            else
              r=$only
            fi ;;
          *) r=$(fleet_window_repo "$sess" "${row%%$'\t'*}") ;;
        esac
      fi
      inv_field "$row" 2
      case "$FLD" in ''|*[!0-9]*) ;; *) needttl=1 ;; esac
      outl+=("$row"$'\t'"${r:-$unk}"$'\t'"$nm"$'\t'"$ow"$'\t'"$nd"$'\t'"$fi")
    done
    # Two fills (issue #1749), so every session the operator's own list shows is
    # one the other machines see too:
    # - an empty @worktree takes the pane cwd when — and only when — its basename
    #   is a scratch worktree's (`…scratch-<N>`): fleet_window_okey's own fallback,
    #   so a raw scratch whose @worktree was never stamped keys as `scratch-<N>`
    #   here exactly as on its own sidebar, instead of reporting no key at all;
    # - a session window with no @fleet_id gets one minted (fleet_window_fid, the
    #   lazy mint #1646 built for an older window), so a no-repo / keyless window
    #   has an identity to be listed under. Only a SESSION is: an issue window, a
    #   raw scratch or a deliberately no-repo one (`@norepo 1`, what the local
    #   sidebar keeps, #1643) — any other keyless window (a hand-made `hub`, a
    #   panel) reports no identity, so it stays off every list as before.
    # Column 15 (issue #1750): `born=<epoch>` — the session's birth (@born, stamped
    # at spawn and carried by move/migrate; else tmux's window_created), the one
    # ruler every machine's list orders its rows by. Read off this same list.
    # Column 16 (issue #1783): `cfg=<broken|stale|renew|ok|unknown>` — is the session's
    # configuration (@agent_cfg, stamped at launch, #1782) the one a fresh session
    # gets on THIS machine now, on this machine's fleet version (@agent_ver,
    # `renew` = 待换新, #1895)? Judged here, where the expected file lives, so the
    # other machines' sidebars (the client's included) draw 配置旧 off the hub.
    # Column 18 (issue #1902): `reap=<policy>` — when the fleet may close the
    # session (@reap_policy, the cwds list's last field); empty = its kind's
    # default. Always present.
    # Column 17 (issue #1921): `title=<issue title>` — the bound issue's title off
    # THIS machine's issue cache (fleets/<repo slug>/issues, `milestone\t#num\t
    # assignee\ttitle`), joined on (repo,
    # issue) — never a bare number. The other machines' sidebars and the session's
    # top bar (#1904) show it instead of the window name's slug; empty for a
    # scratch, a no-repo window or an issue the cache does not hold (the reader
    # falls back to the name). Tabs inside a title become spaces: it is a column.
    # A window bound to no issue and driving no EPIC sends its @task_line there
    # instead (issue #2359): the first sentence its person typed, so a
    # `我的会话` / `scratch-N` row says what it is about on every machine.
    # A name the person gave the window (@name_manual, issue #3317) beats both.
    # Column 19 (issue #1951): `detail=<question>` — what a session in `needs`
    # asks, in its own words (@claude_needs_detail, ≤120 characters), so the
    # client's bar and its notification can say it; empty when it waits on nothing.
    # Column 20 (issue #1957): `role=` — no session wears a role (issues #3119,
    # #4341): sent empty on every window so every reader keeps its column count.
    # Column 21 (issue #1958): `epic=<owner/name>#<N>[:<landed>/<members>]` on the
    # window that drives a running EPIC (@epic, stamped by fleet-epic-heartbeat.sh),
    # the counts off THIS machine's mark for that batch (epic-running.d); its
    # `title=` is then the EPIC's own. The other machines' lists draw the batch as
    # one row off it. Empty on every other window.
    # Column 22 (issue #1916): `epicstale=` — the batches on this login NOBODY is
    # driving (fleet_epic_stale_list: a stale heartbeat mark, its EPIC still on the
    # open-issue list, no window here wearing its @epic), each
    # `<owner/name>#<N>\037<age s>\037<title>`, \036-joined. It is the LOGIN's,
    # not a window's, and a batch nobody drives has no window to ride on, so every
    # row carries the same cell (the hub keeps only windows); the reader takes it
    # off any of them. Empty when there is none — the common case.
    # Column 23 (issue #2235): `backfill=failed` on a window an older warm start's
    # paperwork (file the issue, bind the window — retired with #4898) left
    # @backfill; the sidebars mark the row 「单子没建上」. Empty on every other window.
    # Columns 24-28 (issue #2431): the measurement bus, so `fleet ls` on any
    # computer shows each session's context LEFT · model · effort the way its
    # header does — `ctxleft=` (% left: @ctx_left, else 100 - @ctx_pct on a
    # window stamped before it), `ctxband=` (ok|watch|handoff|est|reset), `ctxts=` (the
    # reading's epoch, empty before #2431), `model=` (@model), `effort=`.
    # Read as conf/statusline.sh stamped them, never recomputed; an unmeasured
    # window carries the five keys empty.
    # Column 29 (issue #2536, EPIC #2535 C1): `agentstatus=<json>` — the agent's
    # own report, @agent_status as bin/fleet-status-7501.py stamped it (one line of
    # JSON, no tab); inventory_row turns it into the worker's `status_kind` /
    # `status_msg`. Empty on a window whose agent never said anything.
    # Column 30 (issue #2505): `test=1` on a session the TEST identity's client
    # placed (@test_identity, `fleet --test-identity`): the person's list hides
    # it, `fleet ls` marks it 测试. Empty on every other window.
    # Column 31 (issue #3369): `orphanrep=` — the results of sessions
    # whose spawner was gone, filed for the person (global/orphan-reports.ndjson,
    # fleet-report-parent.sh) and not read yet: bin/fleet-orphan-reports.py cell —
    # `id\037ts\037repo\037child\037state\037pr\037summary`, \036-joined, at most
    # 10. The LOGIN's, like epicstale=: every row carries the same cell; empty (and
    # no fork) when the file does not exist — the common case.
    # Column 32 (issue #3517): `pin=1` on a pinned window (@pin), else `pin=` — so
    # another machine's list puts it in its 置顶 group, and the hub's worker_pin can
    # read back what it wrote.
    # Column 33 (T701): `notices=` — the login's messages not seen yet but the
    # results nobody took (those are orphanrep=): bin/fleet_notice.py cell — its
    # read mark, then `id\037ts\037level\037kind\037sub\037wid\037text`, \036-joined,
    # at most 10. The LOGIN's, on every row alike; empty (and no fork) when its book
    # does not exist. An older node's row ends at notices= or pin=.
    # Column 34 (E101): `reapwhy=<code>[:<epoch>]` — why the idle reaper has not
    # closed this finished window (@reap_why, bin/fleet-cleanup-idle.py: bg · timer
    # · dirty · keep · task-open · live · moving · waiting · parked · error-retry ·
    # report-pending · report-unknown · error-retried · error · watched · draft · park-bg · asking · old-wrapper ·
    # park-gate); the hub turns it into the list card's line. Empty on a
    # working window and on one nothing holds.
    # Column 35 (task PQ41, 会话合一): `origin=web` on a session the person's web
    # page opened (@session_origin, stamped by the home's conversation service
    # when it opens one); empty on every other — a terminal's. The hub's list
    # carries it as the row's origin.
    # Column 36 (task HHV0): `cantalk=1` when the web may say a sentence into it (the
    # session gate, bin/fleet_session_gate.py), else empty: read-only there.
    # Last, after park= and the native facts (task DDBQ): `source=agent|schedule|api`
    # — who opened a session no person opened (@session_source, the spawners); the
    # hub's list groups it apart. Absent on a person's session: the row as before.
    # A window opened before the stamp says it by its reap origin: `probe` is only
    # ever stamped by the two schedulers (fleet_schedule_run.py, fleet-task-run.sh)
    # and a test identity, so probe without @test_identity 1 is a schedule's (X24T).
    # After it (task PV5W): `from=<ID>` — the @fleet_id of the session whose spawn /
    # task tool opened this one (@from_fid); the hub's list draws it under that
    # session. Display only. Absent when it has none.
    # The windows that drive an EPIC (the facts list's field 10, @epic): what
    # fleet_epic_stale_list skips, and a second reason to read the titles.
    driven=''
    for _l in ${cwdl[@]+"${cwdl[@]}"}; do
      case "$_l" in *$'\t'*) ;; *) continue ;; esac
      inv_field "$_l" 10
      [ -z "$FLD" ] || { driven+="$FLD "; needttl=1; }
    done
    # The issue cache of every hosted repo, ONE awk for them all (it was one a
    # repo) and none when no window names an issue or an EPIC — a title is looked
    # up for nothing else. FRS: the repo of each file argument, in order.
    ttl=$'\n'; drepo=''; _nr=0; _tf=(); _tr=''
    while IFS= read -r _r; do
      [ -n "$_r" ] || continue
      _nr=$((_nr + 1)); drepo=$_r
      [ "$needttl" = 1 ] || continue
      case "$_r" in   # fleet_slug's own forkless case; anything else asks it
        *[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/-]*) _f=$(fleet_slug "$_r") ;;
        *) _f=${_r//\//-} ;;
      esac
      _f="$FLEET_C/fleets/$_f/issues"
      [ -s "$_f" ] && [ -r "$_f" ] || continue
      _tf+=("$_f"); _tr+=$_r$'\n'
    done <<<"$repos"
    if [ "${#_tf[@]}" -gt 0 ]; then
      ttl+=$(FRS="$_tr" awk -F'\t' 'BEGIN { split(ENVIRON["FRS"], fr, "\n") }
        FNR == 1 { k++ }
        $2 ~ /^#[0-9]+$/ {
          t = $0; sub(/^[^\t]*\t[^\t]*\t[^\t]*\t/, "", t); gsub(/[\t\r]/, " ", t)
          print fr[k] "\t" substr($2, 2) "\t" t }' ${_tf[@]+"${_tf[@]}"} 2>/dev/null)$'\n'
    fi
    [ "$_nr" = 1 ] || drepo=''   # a window with no repo column falls to the fleet's ONLY repo
    fleet_cfg_expected_load; fleet_cfg_broken_load     # broken (#2076): judged here too
    # The two cells that are the LOGIN's (orphanrep=, notices=): asked only when
    # their book exists, as before — and of the join, which runs the same `cell`
    # command of each script inside its own process (it was a python each a read).
    orep=''; orepmark=''
    [ -s "$FLEET_CONF_DIR/global/orphan-reports.ndjson" ] && { orep=$WORKERS_OREP_MARK; orepmark=$orep; }
    ntc=''; ntcmark=''
    [ -s "$FLEET_CONF_DIR/logs/notices.ndjson" ] && { ntc=$WORKERS_NTC_MARK; ntcmark=$ntc; }
    # No batch mark on this login (the common case since the EPIC driver retired)
    # ⇒ nothing is stale and nothing is asked: the list is fleet_epic_running_marks'
    # own directory, looked at with globs first.
    estale=''; _any=0
    for _f in "$FLEET_CONF_DIR/global/epic-running.d"/* "$FLEET_CONF_DIR/global/epic-running.d"/.[!.]* \
              "$FLEET_CONF_DIR/global/epic-running.d"/..?*; do
      { [ -e "$_f" ] || [ -L "$_f" ]; } && { _any=1; break; }
    done
    if [ "$_any" = 1 ]; then
      while IFS=$'\t' read -r _sr _sn _sa _st; do
        [ -n "$_sr" ] || continue
        estale+="${estale:+$'\036'}$_sr#$_sn"$'\037'"$_sa"$'\037'"${_st//$'\036'/ }"
      done < <(fleet_epic_stale_list "$driven" 2>/dev/null)
    fi
    _ri=-1
    # Add the optional census column after assembling the stable inventory shape.
    for row in ${outl[@]+"${outl[@]}"}; do
      _ri=$((_ri + 1))
      [ -n "$row" ] || continue
      wid=${row%%$'\t'*}; rest=${row#*$'\t'}
      c2=${rest%%$'\t'*}; rest=${rest#*$'\t'}
      c3=${rest%%$'\t'*}; rest=${rest#*$'\t'}
      wt=${rest%%$'\t'*}; rest=${rest#*$'\t'}
      # the window's line of the cwds list, its fields 2..15 (always 14 of them)
      wrow=''
      if inv_pick cwdl "$_ri" "$wid"; then
        case "$PICK" in *$'\t'*) _l=${PICK#*$'\t'} ;; *) _l='' ;; esac
        _k=0
        while [ "$_k" -lt 14 ]; do
          [ "$_k" = 0 ] || wrow+=$'\t'
          wrow+=${_l%%$'\t'*}
          case "$_l" in *$'\t'*) _l=${_l#*$'\t'} ;; *) _l='' ;; esac
          _k=$((_k + 1))
        done
      fi
      wpin=${wrow##*$'\t'}; wrow=${wrow%$'\t'*}
      [ "$wpin" = 1 ] || wpin=''
      wman=${wrow##*$'\t'}; wrow=${wrow%$'\t'*}
      wman=${wman//$'\r'/ }
      wtl=${wrow##*$'\t'}; wrow=${wrow%$'\t'*}
      wtl=${wtl//$'\r'/ }
      wtest=${wrow##*$'\t'}; wrow=${wrow%$'\t'*}
      [ "$wtest" = 1 ] || wtest=''
      wbf=${wrow##*$'\t'}; wrow=${wrow%$'\t'*}
      [ "$wbf" = failed ] || wbf=''
      wepic=${wrow##*$'\t'}; wrow=${wrow%$'\t'*}
      # a batch on hub tasks (#4957) is `#T<n>` / `#<code>` (EPIC T644 C7): carried
      # too, so another machine's view still knows the row drives a batch
      case "$wepic" in *[!A-Za-z0-9/._#-]*|*'#'*'#'*) wepic='' ;; *'#'[0-9]*|*'#'[A-Z]*) ;; *) wepic='' ;; esac
      wrow=${wrow%$'\t'*}   # the old role column, always empty (issue #4341)
      wdet=${wrow##*$'\t'}; wrow=${wrow%$'\t'*}
      wreap=${wrow##*$'\t'}; wrow=${wrow%$'\t'*}
      case "$wreap" in *[!A-Za-z0-9:.+-]*) wreap='' ;; esac
      born=${wrow##*$'\t'}; wrow=${wrow%$'\t'*}
      case "$born" in *[!0-9]*) born='' ;; esac
      wfp=${wrow##*$'\t'}; wrow=${wrow%$'\t'*}
      wag=${wrow##*$'\t'}; wrow=${wrow%$'\t'*}
      case "$wfp" in */*) wav=${wfp#*/}; wfp=${wfp%%/*} ;; *) wav='' ;; esac
      fleet_cfg_state "$wag" "$wfp" "$wav" "$sess" "$wid"
      if [ -z "$wt" ]; then
        cwd=${wrow%%$'\t'*}
        case "${cwd##*/}" in scratch-[1-9]*|*-scratch-[1-9]*)
          sn=${cwd##*scratch-}; case "$sn" in *[!0-9]*) ;; *) wt=$cwd ;; esac ;;
        esac
      fi
      fi=${rest##*$'\t'}
      if [ -z "$c2" ] && [ "$c3" != 1 ] && [ "${wrow##*$'\t'}" != 1 ]; then
        [ -z "$fi" ] || rest=${rest%$'\t'*}$'\t'   # not a session: no identity to list
      elif [ -z "$fi" ]; then
        # column 10 is the window name in both shapes (the multi-repo one put
        # @repo at 9): the 6th field from here, counting from @claude_state
        inv_field "$rest" 6; nm=$FLD
        case "$nm" in ''|dash|plan|backlog|home) ;; *)
          fi=$(fleet_window_fid "$sess" "$wid" "$sock" 2>/dev/null) || fi=''
          rest=${rest%$'\t'*}$'\t'$fi ;;
        esac
      fi
      t=''
      case "$c2" in ''|*[!0-9]*) ;; *)
        inv_field "$rest" 5; rr=$FLD; [ -n "$rr" ] || rr=$drepo   # column 9
        case "$ttl" in *$'\n'"$rr"$'\t'"$c2"$'\t'*)
          t=${ttl#*$'\n'"$rr"$'\t'"$c2"$'\t'}; t=${t%%$'\n'*} ;;
        esac ;;
      esac
      if [ -n "$wepic" ]; then
        _en=${wepic##*#}; _er=${wepic%#*}
        case "$_en" in '') wepic='' ;; *[!0-9]*) ;; *)
          case "$ttl" in *$'\n'"$_er"$'\t'"$_en"$'\t'*)
            t=${ttl#*$'\n'"$_er"$'\t'"$_en"$'\t'}; t=${t%%$'\n'*} ;;
          esac
          # fleet_epic_mark_file's path and the mark's first `landed:` / `members:`
          # lines, read here (it was three subshells and two sed | head a window)
          case "${_er:--}" in
            -) _ef=_ ;;
            *[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/-]*) _ef=$(fleet_slug "$_er") ;;
            *) _ef=${_er//\//-} ;;
          esac
          _ef="$FLEET_CONF_DIR/global/epic-running.d/$_ef-$_en"
          _el=''; _em=''; _eh=''
          if [ -f "$_ef" ] && [ -r "$_ef" ]; then
            while IFS= read -r _l || [ -n "$_l" ]; do
              case "$_l" in
                'landed: '*) case "$_eh" in *l*) ;; *) _el=${_l#landed: }; _eh+=l ;; esac ;;
                'members: '*) case "$_eh" in *m*) ;; *) _em=${_l#members: }; _eh+=m ;; esac ;;
              esac
            done < "$_ef"
          fi
          case "$_el:$_em" in *[!0-9:]*|:*|*:) ;; *) wepic="$wepic:$_el/$_em" ;; esac ;;
        esac
      fi
      # bound to nothing, driving nothing (issue #2359): the session's first
      # sentence (@task_line, set-claude-state.sh — tab-free, ≤40 characters)
      [ -z "$t" ] && [ -z "$c2" ] && [ -z "$wepic" ] && t=$wtl
      # a name the person gave it (issue #3317, @name_manual — set by every rename
      # road, sent only while the window still wears it) beats the issue title and
      # the first sentence: what every other machine's list shows. A batch
      # driver's title stays its EPIC's (the batch row's theme is read off it).
      [ -n "$wman" ] && [ -z "$wepic" ] && t=$wman
      row=$wid$'\t'$c2$'\t'$c3$'\t'$wt$'\t'$rest
      b=$WORKERS_BUSY_MARK   # the join fills it (WORKERS_BUSY_FMT, above)
      cl='' cb='' cts='' cm='' ce='' cas='' cw='' cor='' ctk=''
      if [ "${#ctxl[@]}" -gt 0 ]; then
        # each field `=`-led, so no field is ever empty: a TAB is IFS whitespace and
        # `read` would collapse an empty one (no \037 here — an older tmux prints it as _)
        inv_pick ctxl "$_ri" "$wid" || :
        IFS=$'\t' read -r _ cl cb cts cm ce cas cw cor ctk <<<"$PICK"
        cl=${cl#=} cb=${cb#=} cts=${cts#=} cm=${cm#=} ce=${ce#=} cas=${cas#=} cw=${cw#=} cor=${cor#=} ctk=${ctk#=}
        [ "$cor" = web ] || cor=''
        # can_talk (task HHV0): may the web say a sentence into it — a Claude whose
        # mod takes idle.v2, a parked one (its next start does), a Codex on its
        # app-server (fleet_session_gate.py checks the version at the sentence)
        case "$ctk" in claude:idle.v2:*|:idle.v2:*|*:*:1:*|codex:*:*:1) ctk=1 ;; *) ctk='' ;; esac
        case "$cw" in *[!a-z0-9:-]*) cw='' ;; esac
        case "$cas" in '{'*'}') ;; *) cas='' ;; esac
        case "$cl" in *[!0-9]*) cl='' ;; esac
        case "$cb" in ok|watch|handoff|est|reset) ;; *) cb='' ;; esac
        case "$cts" in *[!0-9]*) cts='' ;; esac
        case "$cm" in *[!-A-Za-z0-9\ ._\(\)+]*) cm='' ;; esac
        case "$ce" in *[!a-z]*) ce='' ;; esac
      fi
      orole=''   # column 20 is always empty (issue #4341)
      printf '%s\tbusy=%s\tborn=%s\tcfg=%s\ttitle=%s\treap=%s\tdetail=%s\trole=%s\tepic=%s\tepicstale=%s\tbackfill=%s\tctxleft=%s\tctxband=%s\tctxts=%s\tmodel=%s\teffort=%s\tagentstatus=%s\ttest=%s\torphanrep=%s\tpin=%s\tnotices=%s\treapwhy=%s\torigin=%s\tcantalk=%s\n' "$row" "$b" "$born" "$FCFG_STATE" "$t" "$wreap" "$wdet" "$orole" "$wepic" "$estale" "$wbf" "$cl" "$cb" "$cts" "$cm" "$ce" "$cas" "$wtest" "$orep" "$wpin" "$ntc" "$cw" "$cor" "$ctk"
    done | TASK_FACTS="$cwds" BUSY_FACTS="$busyf" BUSY_MARK="$WORKERS_BUSY_MARK" PARK_ROWS="$parkf" \
      OREP_MARK="$orepmark" NTC_MARK="$ntcmark" JOIN_BIN="$BIN" \
      PARK_SOCKET="$sock" PARK_SESSION="$sess" PYTHONPATH="$BIN${PYTHONPATH:+:$PYTHONPATH}" python3 -c '
import contextlib, io, json, os, sys
from pathlib import Path
from fleet_hub_common import inventory_row
from fleet_park_metrics import census as park_census, inventory_park
from fleet_loop_mark import parse, prune, status as loop_status
import re, time
facts, sources, froms = {}, {}, {}
FID = re.compile(r"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}")
for raw in os.environ["TASK_FACTS"].splitlines():
    cells = raw.split("\t")
    if len(cells) >= 17:
        plan = prune(parse(cells[15]), time.time())
        wait = cells[16] if re.fullmatch(r"[a-z,]*", cells[16]) else ""
        activity = int(cells[17]) if len(cells) > 17 and cells[17].isdigit() else 0
        facts[cells[0]] = (bool(plan.get("cron")), wait, activity)
        if len(cells) > 18 and cells[18] in ("agent", "schedule", "api"):
            sources[cells[0]] = cells[18]
        if len(cells) > 19 and FID.fullmatch(cells[19]):
            froms[cells[0]] = cells[19]
# The park census, in this process (it was a python of its own before the rows):
# the same function on the window list the one tmux read took; anything it
# cannot say is no census at all, as when that process failed.
try:
    conf = Path(os.environ.get("FLEET_CONF_DIR", Path.home() / ".config/claude-fleet"))
    census = json.loads(json.dumps(park_census(os.environ["PARK_SOCKET"], os.environ["PARK_SESSION"], conf / "global",
                                               rows=os.environ["PARK_ROWS"])))
except Exception:
    census = {}
# busy= (issue #1607), each window once: `looping` first, then `bg` — the pane to
# its Claude by the one process walk (fleet_pending_tool), a Bash-tool shell among
# the direct children of that Claude off the same process snapshot. A walk or a snapshot
# that fails says nothing for any window, as the two commands it replaces did.
busy, cands = {}, []
for raw in os.environ["BUSY_FACTS"].split("\n"):
    wid, ppid, st, loop, agent = (raw.split("\x1f", 4) + [""] * 4)[:5]
    if not wid or st in ("working", "looping", "waking"):
        continue
    if st == "done" and loop:
        try:
            live = loop_status(loop)[0] == "active"
        except Exception:
            live = False
        if live:
            busy.setdefault(wid, "looping")
            continue
    if agent != "codex" and ppid:
        cands.append((wid, ppid))
if cands:
    try:
        from fleet_pending_tool import Processes
        from fleet_ps import rows as ps_rows
        procs, claude = Processes.collect(), {}
        for _w, pane in cands:
            pid = procs.claude(pane)
            if pid:
                claude[pane] = str(pid)
        owners = set()
        if claude:
            for row in ps_rows("ppid,command").splitlines():
                if "/shell-snapshots/snapshot-" in row and row.split():
                    owners.add(row.split()[0])
        for w, pane in cands:
            if claude.get(pane) in owners:
                busy.setdefault(w, "bg")
    except Exception:
        pass
# orphanrep= / notices=: what each script prints for `cell`, read as the shell read
# it — the trailing newlines dropped, a tab or a newline a space; whatever it
# said before failing is what it said, and its stderr is nobody business.
def said(run):
    out = io.StringIO()
    try:
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            run()
    except BaseException:
        pass
    return out.getvalue().rstrip("\n").replace("\t", " ").replace("\n", " ")
def orphan_cell():
    import importlib.util
    spec = importlib.util.spec_from_file_location("fleet_orphan_reports", os.path.join(os.environ["JOIN_BIN"], "fleet-orphan-reports.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    mod.main(["fleet-orphan-reports.py", "cell"])
def notice_cell():
    import fleet_notice
    fleet_notice.main(["cell"])
fills = []
for key, name, run in (("OREP_MARK", "orphanrep", orphan_cell), ("NTC_MARK", "notices", notice_cell)):
    if os.environ.get(key):
        fills.append(("\t%s=%s\t" % (name, os.environ[key]), "\t%s=%s\t" % (name, said(run))))
mark = "\tbusy=" + os.environ["BUSY_MARK"] + "\t"
for line in sys.stdin:
    line = line.rstrip("\n")
    wid = line.split("\t", 1)[0]
    line = line.replace(mark, "\tbusy=" + busy.get(wid, "") + "\t", 1)
    for held, cell in fills:
        line = line.replace(held, cell, 1)
    p = census.get(wid)
    if p:
        parts, extra = inventory_row(line.split("\t"))
        p = inventory_park(p, parts[4], extra.get("busy"))
    mark_ = facts.get(wid)
    suffix = ("\tloop=%d\tnativewait=%s\tactivity=%d" % mark_) if mark_ is not None else ""
    # who opened it (task DDBQ): last, and only for a session a person did not open
    src = sources.get(wid)
    suffix += ("\tsource=" + src) if src else ""
    # who opened it, by ID (task PV5W): after source=
    fid = froms.get(wid)
    suffix += ("\tfrom=" + fid) if fid else ""
    print(line + "\tpark=" + (json.dumps(p, separators=(",", ":")) if p else "") + suffix)'

    ;;
  # --- wstate <sess> <@win> (issue #2238) --------------------------------------
  # A just-opened window's `<@claude_state>\t<@cc_session_id>` — what the start's
  # executor polls to stamp `t_ready` (can the person type yet?) into its
  # operation's timing. One display-message; exit 5 = no such window (tmux must
  # name it back — an answer without the id is no window, never an empty state).
  wstate)
    win="${3:-}"
    case "$win" in @[0-9]*) ;; *) exit 2 ;; esac
    case "$win" in *[!@0-9]*) exit 2 ;; esac
    out=$(tmux -L "$(fleet_socket "$sess")" display-message -p -t "$win" \
      '#{window_id}	#{@claude_state}	#{@cc_session_id}' 2>/dev/null) || exit 5
    case "$out" in "$win	"*) printf '%s\n' "${out#*	}" ;; *) exit 5 ;; esac
    ;;
  ready)
    # Can this login take a NEW session (issue #1475)? The node's heartbeat
    # carries the verdict and the hub's `auto` placement never picks a machine
    # that says no — only a `--node <name>` does. Three things, each named in
    # `missing` when absent: a gh login, a usable Claude or Codex credential (a
    # pool token file, a pool account's hub credential, Claude Code's own
    # credential file or keychain item, Codex's auth.json), and every hosted
    # repo's checkout. One JSON object on stdout; never an exit status.
    # gh is asked of a login that hosts a repo only (issue #2953): a login the
    # hub just opened for a newcomer hosts none and has no GitHub credential —
    # its first session is a HOME one — and «not ready: gh» kept every session
    # off it. `gh` still says what gh is; `missing` names what holds it. Nor does
    # the login's STARTER repo count (issue #2973): fleet-login-bootstrap.sh puts
    # every new login up on verkyyi/claude-fleet with --seed (FLEET_SEED=1, issue
    # #1167) — it only LOOKS (no autofill, no bridge, no write access), so a
    # newcomer with no GitHub credential is ready on it all the same.
    # That exemption is for a start with NO repo only (issue #3424): a start on
    # a repo — the seed one too — reads the issue, pushes and opens a PR, so
    # `repo_ready` / `repo_missing` are the verdict with gh asked whenever the
    # login hosts any repo, and the hub reads them for a start that names one.
    # A repo with no GitHub (FLEET_FORGE=none, issue #3600) needs no gh at all
    # (issue #4645): «GitHub blocked» means no gh exec, so a login whose every
    # hosted repo is forge-none never runs gh here and gh is neither met nor
    # missing for it. A login hosting no repo still asks, as before.
    missing=''
    gh_ok=false
    creds=false
    adir="${FLEET_ACCOUNTS_DIR:-${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/accounts}"
    for f in "$adir"/*; do
      [ -f "$f" ] || continue
      case "${f##*/}" in .*|*~|*.conf) continue ;; esac
      creds=true; break
    done
    if [ "$creds" = false ]; then
      for d in "$adir"/*.hub; do [ -s "$d/.credentials.json" ] && { creds=true; break; }; done
    fi
    [ "$creds" = true ] || [ -s "$HOME/.claude/.credentials.json" ] && creds=true
    if [ "$creds" = false ] && [ "$(uname -s 2>/dev/null)" = Darwin ] && command -v security >/dev/null 2>&1 \
       && security find-generic-password -s 'Claude Code-credentials' >/dev/null 2>&1; then creds=true; fi
    [ "$creds" = true ] || [ -s "${CODEX_HOME:-$HOME/.codex}/auth.json" ] && creds=true
    # A person's pod holds no credential by design (render.py --cred-central,
    # issues #3554 / #4185): node.env says CCQUOTA_FLEET_CREDS=0 and every
    # session goes through the hub's central proxy (FLEET_CRED_CENTRAL_URL).
    # That road IS its credential — «not ready: creds» kept every new session,
    # the first one a bare `fleet` asks for too, off the pod (issue #4255).
    # Whether the road answers is fleet-node-probe.sh's `route=central` verdict.
    if [ "$creds" = false ]; then
      cen="${FLEET_CRED_CENTRAL_URL:-}"
      [ -n "$cen" ] || cen=$(sed -n 's/^[[:space:]]*\(export[[:space:]]\{1,\}\)\{0,1\}FLEET_CRED_CENTRAL_URL=["'"'"']\{0,1\}\([^"'"'"' ]*\).*/\2/p' \
        "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/fleet.conf" 2>/dev/null | tail -n 1)
      [ -n "$cen" ] && [ "$(_fleet_node_env_val CCQUOTA_FLEET_CREDS 2>/dev/null)" = 0 ] && creds=true
    fi
    [ "$creds" = true ] || missing="$missing creds"
    # A registered repo with no checkout (issue T1692) is that REPO's problem,
    # never the login's: 2026-12-04 a selftest fixture left a fleet hosting
    # acme/app (no checkout) in a live conf dir and the whole login read
    # not-ready — no session of any repo, nor a home one, was placed here for a
    # day and a half. So a missing checkout is named in `repo_missing` as
    # `checkout:<fleet>/<owner/name>` (the hub passes a start over only when it
    # names THAT repo) and makes `ready` false only when NO hosted repo has one
    # — a login whose install is not done yet, the first-join case #1475 meant.
    # `checkouts` still says whether every one is in place.
    checkouts=true
    nrepos=0
    nall=0
    nnone=0
    nco=0
    cmissing=''
    while IFS=$'\t' read -r s _c; do
      [ -n "$s" ] || continue
      while IFS= read -r r; do
        [ -n "$r" ] || continue
        if [ "$(fleet_repo_forge "$r" "$s")" = none ]; then
          nnone=$((nnone + 1))
        else
          nall=$((nall + 1))
          fleet_repo_is_seed "$s" "$r" || nrepos=$((nrepos + 1))
        fi
        m=$( fleet_load_conf "$s" >/dev/null 2>&1; fleet_load_repo_conf "$s" "$r" >/dev/null 2>&1; printf '%s' "${FLEET_MAIN:-}" )
        if [ -n "$m" ] && [ -d "$m" ]; then nco=$((nco + 1))
        else checkouts=false; cmissing="$cmissing checkout:$s/$r"; fi
      done < <(fleet_repos "$s" 2>/dev/null)
    done < <(fleet_each_conf)
    if [ "$nall" -gt 0 ] || [ "$nnone" -eq 0 ]; then
      if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then gh_ok=true; fi
    fi
    gh_met=$gh_ok; [ "$gh_ok" = true ] || [ "$nrepos" -gt 0 ] || gh_met=true
    [ "$gh_met" = true ] || missing="gh$missing"
    # no hosted repo has its checkout: the install is not done — not ready
    [ "$checkouts" = true ] || [ "$nco" -gt 0 ] || missing="$missing$cmissing"
    ready=false; [ "$gh_met" = true ] && [ "$creds" = true ] && { [ "$checkouts" = true ] || [ "$nco" -gt 0 ]; } && ready=true
    rmissing=$missing
    [ "$gh_ok" = true ] || [ "$nall" -eq 0 ] || [ "$gh_met" = false ] || rmissing="gh$missing"
    [ "$nco" -eq 0 ] || rmissing="$rmissing$cmissing"
    rready=$ready; [ -z "$rmissing" ] || rready=false
    printf '{"ready":%s,"gh":%s,"creds":%s,"checkouts":%s,"missing":[' "$ready" "$gh_ok" "$creds" "$checkouts"
    sep=''; for w in $missing; do printf '%s"%s"' "$sep" "$w"; sep=','; done
    printf '],"repo_ready":%s,"repo_missing":[' "$rready"
    sep=''; for w in $rmissing; do printf '%s"%s"' "$sep" "$w"; sep=','; done
    printf ']}\n'
    ;;
  capacity)
    # This login's own session cap and the count its spawn gate reads (issue
    # #1587): the node's heartbeat carries both, and the hub never places a
    # start on a login at its cap. The same numbers fleet_session_cap_ok
    # refuses on — FLEET_GLOBAL_MAX_SESSIONS (default 0 = unlimited since #1831) against
    # the awake session windows of every fleet (a sleeper holds no slot). The
    # in-flight spawns are left out: the asker's own spawn is one of them.
    # Since #1831 that cap is 0 by default, so the number alone never says
    # "full" — and the machine's REAL gate, fleet_machine_admit, was invisible
    # to the hub, which kept placing starts here to be refused on arrival
    # (issue #1836, EPIC #2074 C5). So the object also carries the gate's own
    # verdict, the same one a spawn here meets:
    #   admit      may this machine take ONE MORE session right now
    #   admit_why  the hold's tag without its 暂停开新： prefix — 内存紧张 /
    #              负载过高（CPU 92%） / 负载过高（负载 3.10/核）: the reading that held (#4077)
    #              (only with admit false)
    #   room       fleet_machine_headroom's count: how many more fit in memory.
    #              Left out when memory is unreadable, or with FLEET_ADMIT=0 —
    #              the gate is off, so there is nothing for the hub to hold on.
    # The hub reads admit=false or room<1 as full (机器暂停接新：<原因>); a hub
    # older than #1836 reads past the fields, a read script older than it says
    # none and the hub filters nothing — byte for byte as before.
    gmax="${FLEET_GLOBAL_MAX_SESSIONS:-0}"
    case "$gmax" in ''|*[!0-9]*) gmax=0 ;; esac
    admit=true; why=''; room=''
    # The gate and the room below ask the machine the same things — its memory,
    # a session's cost (a ps over every process), the reservations — and each
    # used to ask for itself: three passes, ~170 processes a read, every 20 s
    # per login. They are taken ONCE here and handed down through the gate's
    # own seams (fleet-lib.sh: _FLEET_ADMIT_PRE_*, never exported). Only within
    # this one read: nothing is kept for the next, and a spawn asks the gate
    # itself, live. An unreadable reading is left unset — asked again below,
    # as before.
    if [ "${FLEET_ADMIT:-1}" != 0 ]; then
      # one clock for the read too (bash 3.2 has no EPOCHSECONDS: every reading
      # off machine.json and both books asked `date` for themselves)
      # …and that clock is the job lock's own when this process IS the locked
      # job (fleet_job_guard above; fleet_tick_lock.py notes the second it handed
      # the lock over, a few ms ago): no `date`.
      if [ -z "${EPOCHSECONDS:-}" ]; then
        case "${FLEET_JOB_AT:-}" in ''|*[!0-9]*) FLEET_JOB_AT='' ;; esac
        if [ -n "$FLEET_JOB_AT" ] && [ "${FLEET_JOB_PID:-}" = "$$" ] && [ "${FLEET_JOB_KEY:-}" = capacity ]; then
          EPOCHSECONDS=$FLEET_JOB_AT
        else
          EPOCHSECONDS=$(date +%s 2>/dev/null)
        fi
      fi
      # each reading in a variable (the _v twins, fleet-lib.sh): a managed login's
      # come off the machine's one reading, and capturing a function's output
      # was a process each
      _fleet_mem_probe_v; _FLEET_ADMIT_PRE_MEM=${_fleet_mp:-}
      _fleet_mem_total_mb_v; _FLEET_ADMIT_PRE_TOTAL=${_fleet_mt:-}
      if [ -n "$_FLEET_ADMIT_PRE_MEM" ] && [ -n "$_FLEET_ADMIT_PRE_TOTAL" ]; then
        _FLEET_ADMIT_PRE_COST=$(_fleet_session_cost 2>/dev/null)
        # the two books are empty on nearly every read: looked at with a glob
        # before a `find` is spent on them (an empty one says what it said)
        _FLEET_ADMIT_PRE_ROWS=''
        if _fleet_dir_any "$FLEET_ADMIT_RESERVE_DIR"; then _FLEET_ADMIT_PRE_ROWS=$(_fleet_admit_rows 2>/dev/null); fi
        [ -n "$_FLEET_ADMIT_PRE_ROWS" ] || _FLEET_ADMIT_PRE_ROWS=-
        _FLEET_ADMIT_PRE_INFLIGHT=0
        if _fleet_dir_any "$FLEET_INFLIGHT_DIR"; then _FLEET_ADMIT_PRE_INFLIGHT=$(fleet_inflight_count 2>/dev/null); fi
      fi
    fi
    if why=$(fleet_machine_admit --short 2>/dev/null); then why=''
    else admit=false; why="${why#暂停开新：}"; fi
    # With the gate admitting, room is what it admits (issue #3479): at normal
    # pressure the one-more estimate is advice, so a room below 1 the gate
    # still admits through is not «full» to the hub.
    if [ "${FLEET_ADMIT:-1}" != 0 ]; then
      # the room AFTER the gate: its hold file (the hysteresis) is the gate's to
      # make or clear, so this pass is the arithmetic again, on the same readings
      _fleet_mem_fields "${_FLEET_ADMIT_PRE_MEM:-}"
      if _fleet_machine_headroom_v "${_fleet_mf_avail:-}" 2>/dev/null; then hr=${_fleet_hr:-}; room="${hr%% *}"; else hr=''; fi
      if [ "$admit" = true ] && [ -n "${hr:-}" ]; then
        _fleet_admit_room_advised_v "$hr" 2>/dev/null && room=${_fleet_ra:-}
      fi
      case "$room" in ''|*[!0-9]*) room='' ;; esac
    fi
    case "$why" in *[\\\"]*) why=$(printf '%s' "$why" | sed 's/[\\"]/\\&/g') ;; esac
    printf '{"sessions":%d,"max_sessions":%d,"admit":%s' "$(fleet_session_count)" "$gmax" "$admit"
    [ -n "$why" ] && printf ',"admit_why":"%s"' "$why"
    [ -n "$room" ] && printf ',"room":%d' "$room"
    printf '}\n'
    ;;
  config)
    fleet_load_conf "$sess"
    # one value per fleet_hub_common.CONFIG_KEYS, in its order (autofill's two left, #3120)
    printf '%s\0' "${FLEET_MAX_SESSIONS:-0}"
    ;;
  start)
    fleet_load_conf "$sess"
    agent="${4:-${FLEET_AGENT:-claude}}"
    [ -n "$agent" ] || agent="${FLEET_AGENT:-claude}"
    case "$agent" in claude|codex) ;; *) printf 'start: unknown coding agent\n' >&2; exit 2 ;; esac
    if [ -n "${FLEET_DISPATCH:-}" ]; then
      FLEET_DISPATCH=$(python3 "$BIN/fleet_dispatch.py" --agent "$agent" --accepted "$FLEET_DISPATCH") || exit 2
      export FLEET_DISPATCH
    fi
    # $5 = which hosted repo issue $3 belongs to (issue #984): owner/name, slug
    # or bare name; an unknown/ambiguous one is refused (6) before any gate runs.
    # No $5 → the fleet's only repo (fleet_target_repo, issue #1938) — a fleet
    # hosting several refuses (6): two repos can both have an issue-12. The
    # adapter acts for the hub, never for a pane, so the pane step is off.
    srepo=''; norepo=0
    # `-` (issue #1956, the writing area's 「不关联仓库」): a scratch of no repo —
    # opened in $HOME with --no-repo; anything but a scratch is refused (6).
    if [ "${5:-}" = - ]; then
      [ "${3:-}" = scratch ] || { printf 'start: only a scratch belongs to no repo\n' >&2; exit 6; }
      norepo=1
    elif [ -n "${5:-}" ]; then
      srepo=$(fleet_repo_for_slug "$sess" "$5") || { printf 'start: %s is not a repo this fleet hosts\n' "$5" >&2; exit 6; }
    else
      srepo=$( unset TMUX TMUX_PANE; fleet_target_repo "$sess" ) || {
        [ $? = 4 ] && { printf 'start: this fleet hosts several repos; name the repo of %s\n' "$([ "${3:-}" = scratch ] && echo 'the scratch' || echo "#${3:-}")" >&2; exit 6; }
        srepo=''; }
    fi
    # A fleet whose tmux server is not running opens nothing (issue #2477): say
    # so and exit 8 — the controller files it as not attempted, so the hub tries
    # its next candidate instead of answering UNKNOWN for a start that never was.
    if _down=$(fleet_server_down "$sess"); then
      printf 'start: %s — nothing opened\n' "$_down" >&2; exit 8
    fi
    bash "$BIN/fleet-diskguard.sh" --gate >&2 || exit 4
    if [ "$agent" = codex ]; then
      # dash-issue-session.sh refuses it the same way — but only after a `new`
      # has filed its issue (issue #3097: #12013 was left on the backlog), so say
      # it here first, before anything is filed or opened. Only a `new`: an
      # issue start's spawn says the same itself, and a scratch never checked.
      if [ "${3:-}" = new ] && [ "${FLEET_CODEX_READY_CHECK:-1}" != 0 ] && ! fleet_codex_ready; then
        printf 'start: this login has no valid Codex login — run `ccquota codex login` first\n' >&2; exit 4
      fi
    else
      bash "$BIN/fleet-quotaguard.sh" --gate >&2 || exit 4
    fi
    # $6 = the parent's worker_id when another machine's node placed this start
    # here (issue #1425); the window records it as @origin_wid. A start the hub
    # sends is already placed — --node local keeps dash-issue-session from asking
    # the hub a second time (only said with the hub module on: off, the argv is
    # exactly as before).
    owid="${6:-}"
    case "$owid" in ''|*[!A-Za-z0-9/:._-]*) owid='' ;; esac
    here=''; [ "${CCQUOTA_FLEET:-0}" = 1 ] && here=local
    # $7 = the account class the asker chose (issue #1540): `local` / `pool`, the
    # kind of subscription the session must run on, replayed as --account so the
    # choice made on one machine holds on the one that opens it. Anything else
    # adds nothing.
    acls="${7:-}"
    case "$acls" in local|pool) ;; *) acls='' ;; esac
    # The hub's task record this start belongs to (issue #3325), from the
    # controller's environment (validated there: T<n>): --task to the spawner —
    # the window is stamped @task, and a no-repo scratch files no desk ticket.
    # Unset ⇒ the argv is exactly what it was.
    taskarg="${FLEET_CONTROL_TASK:-}"
    case "$taskarg" in T[1-9]*) case "${taskarg#T}" in *[!0-9]*) taskarg='' ;; esac ;; *) taskarg='' ;; esac
    # The agent file the asker started it as (issue T672): one shipped with the
    # release, so it is here too — --as to the spawner. Unset ⇒ the argv as it was.
    asarg="${FLEET_CONTROL_AS:-}"
    case "$asarg" in [A-Za-z0-9]*) case "$asarg" in *[!A-Za-z0-9_.:-]*) asarg='' ;; esac ;; *) asarg='' ;; esac
    # The model the asker chose at creation (J7BN P1, validated by the
    # controller): a DeepSeek profile only — --model to the spawner. Unset ⇒ the
    # argv is exactly what it was.
    modelarg="${FLEET_CONTROL_MODEL:-}"
    # (or a Claude model by name: opus|sonnet|haiku — an MCP worker_start's)
    case "$modelarg" in deepseek|deepseek-pro|opus|sonnet|haiku) ;; *) modelarg='' ;; esac
    if [ "${3:-}" = scratch ]; then
      # A raw scratch session the hub placed here (issue #1541): no issue, no
      # claim — dash-raw-session.sh in its headless form, with $8 (the name the
      # asker typed, validated by the controller) as --name and --print for the
      # receipt the controller reads back (`<window_id>\t<name>\t<worktree>\t<fleet_id>`).
      # $7 is read like an issue's but not replayed: dash-raw-session.sh has no
      # --account yet, so a scratch runs on the opening fleet's pick.
      # stdin (issue #1956): the writing area's text, the seed the session
      # starts working on (--prompt-file: arbitrary text never meets a shell).
      sname="${8:-}"; seedf=''
      seedflag=--prompt-file
      [ "${FLEET_CONTROL_DRAFT:-}" = 1 ] && seedflag=--draft-file
      if [ ! -t 0 ]; then
        seedf=$(mktemp "${TMPDIR:-/tmp}/fcr-seed.XXXXXX") || exit 1
        cat > "$seedf"
        [ -s "$seedf" ] || { rm -f "$seedf"; seedf=''; }
      fi
      nrarg=''; [ "$norepo" = 1 ] && nrarg=--no-repo
      # $10 = `test` (issue #2505): the TEST identity's client placed it — the
      # window is marked, named test-… and closed soon (dash-raw-session.sh).
      tiarg=''; [ "${10:-}" = test ] && tiarg=--test-identity
      exec bash "$BIN/dash-raw-session.sh" "$sess" --origin hub --print --agent "$agent" ${srepo:+--repo "$srepo"} ${nrarg:+"$nrarg"} ${owid:+--origin-wid "$owid"} ${here:+--node "$here"} ${sname:+--name "$sname"} ${9:+--reap "$9"} $tiarg ${taskarg:+--task "$taskarg"} ${asarg:+--as "$asarg"} ${modelarg:+--model "$modelarg"} ${seedf:+"$seedflag=$seedf"}
    fi
    num="${3:-}"
    if [ "$num" = new ]; then
      # The client's writing area (issue #1953): a new task. Since issue #4898 no
      # issue is filed — the session opens in a worktree of the repo bound to the
      # hub's task record (the start's --task), its first turn the person's words
      # (the body, else $8, the title), reaped once the record is closed. No record
      # ⇒ nothing opened (exit 7).
      [ -n "$srepo" ] || { printf 'start: no repo for the new task\n' >&2; exit 6; }
      [ -n "$taskarg" ] || { printf 'start: a new task needs its hub record (--task T<n>) — nothing opened (#4898)\n' >&2; exit 7; }
      nbody=$(cat)
      first=$nbody; [ -n "${first//[[:space:]]/}" ] || first=${8:-}
      wordsf=$(mktemp "${TMPDIR:-/tmp}/fcr-words.XXXXXX") || { printf 'start: no temp file\n' >&2; exit 1; }
      printf '%s\n' "$first" > "$wordsf"
      exec bash "$BIN/dash-raw-session.sh" "$sess" --origin hub --print --agent "$agent" --repo "$srepo" ${owid:+--origin-wid "$owid"} ${here:+--node "$here"} --name "${8:-}" --reap "${9:-merged}" --task "$taskarg" ${asarg:+--as "$asarg"} ${modelarg:+--model "$modelarg"} "--prompt-file=$wordsf"
    fi
    # --print (issue #2237): the window it opened, last on stdout — the controller
    # reads that one window's row back instead of the whole fleet's.
    exec bash "$BIN/dash-issue-session.sh" "$num" "$sess" --print --agent "$agent" --origin hub ${srepo:+--repo "$srepo"} ${owid:+--origin-wid "$owid"} ${here:+--node "$here"} ${acls:+--account "$acls"} ${taskarg:+--task "$taskarg"} ${asarg:+--as "$asarg"} ${modelarg:+--model "$modelarg"}
    ;;
  # --- worker lifecycle by DURABLE key (issue #834) ---------------------------
  # $3 is issue-<N> / scratch-<N>; the window is re-resolved on the fleet at
  # action time (fleet-worker-stop.sh / dash-restore-session.sh), never taken
  # from the caller — a window number is an observation, not an address.
  # --- inject <sess> <key> (issue #1554) ---------------------------------------
  # The hub's worker_message (the only road since #4898 took the issue-comment one): hand the
  # text, on stdin, to the live session directly through fleet-peer-send.sh — the
  # same local inbox channel SendMessage uses (queued if the worker is mid-turn,
  # wake-delivered to a sleeper, a Codex queue for Codex), never raw send-keys
  # (#437). <key> is the inventory's one live key: `issue-<N>`, or
  # `<slug>:issue-<N>` in a 2+ repo fleet, resolved by the peer-send resolver
  # (fleet_win_for_key) on THIS fleet's socket only. stdout is peer-send's `sent →`
  # line; its non-zero exit means nothing was sent, its stderr line says why.
  inject)
    fleet_load_conf "$sess"
    # The controller resolves keyless identities to a window on this socket.
    if [[ "${3:-}" =~ ^@[0-9]+$ ]]; then
      exec bash "$BIN/fleet-peer-send.sh" -L "$(fleet_socket "$sess")" "$3" -
    fi
    case "${3:-}" in issue-*|*:issue-*) ;; *) exit 2 ;; esac
    key_repo_split "$3"; n=${kbare#issue-}
    case "$n" in ''|*[!0-9]*) exit 2 ;; esac
    exec bash "$BIN/fleet-peer-send.sh" -L "$(fleet_socket "$sess")" ${krepo:+--repo "$krepo"} "issue:$n" -
    ;;
  # --- GitHub through the fleet's own rails (issue #1274) ----------------------
  # gh <sess> issue|pr|checks <N> [<repo>] [<fields>] — one plain gh read (the
  # fleet's local copy, fleet-gh.sh, went with issue #4899): ONE JSON object, the
  # gh --json fields plus `_source: gh` and `_age: 0`; `checks` is {bucket, checks}
  # (pass | fail | pending | none, folded over the rows). <repo> must be one this
  # fleet hosts; with none, the fleet's only repo — a fleet hosting several must
  # name it (6; fleet_target_repo, issue #1938). (`comment` left with #4898: exit 2.)
  comment)
    printf 'comment: removed (#4898) — the fleet writes no GitHub comments\n' >&2
    exit 2
    ;;
  gh)
    fleet_load_conf "$sess"
    n=${4:-}; want=${5:-}; fields=${6:-}
    case "$n" in ''|*[!0-9]*) exit 2 ;; esac
    if [ -n "$want" ]; then repo=$(fleet_repo_for_slug "$sess" "$want") || exit 6
    else repo=$( unset TMUX TMUX_PANE; fleet_target_repo "$sess" ) || exit 6
    fi
    # TMPDIR: set at the top for every mode (issue #2355).
    command -v gh >/dev/null 2>&1 || { echo 'gh: not on PATH' >&2; exit 2; }
    case "${3:-}" in
      issue)  set -- issue view "$n" --repo "$repo" --json "${fields:-number,title,state}" ;;
      pr)     set -- pr view "$n" --repo "$repo" --json "${fields:-number,headRefName,state}" ;;
      checks) set -- pr checks "$n" --repo "$repo" --json "${fields:+$fields,}bucket" ;;
      *) exit 2 ;;
    esac
    out=$(fleet_timebox 20 gh "$@")
    # `gh pr checks` exits 8 while checks are pending and 1 on a red one, the JSON
    # still on stdout: only no answer at all is a failure.
    [ -n "$out" ] || exit 1
    printf '%s' "$out" | python3 -c '
import json, sys
d = json.load(sys.stdin)
if isinstance(d, list):
    b = [c.get("bucket", "") for c in d]
    d = {"bucket": "none" if not b else "fail" if "fail" in b or "cancel" in b
         else "pending" if "pending" in b else "pass", "checks": d}
d["_source"], d["_age"] = "gh", 0
print(json.dumps(d))'
    exit $?
    ;;
  # --- taskissue (issue #3325): a task record's 「建 GitHub 单」 — removed with
  # issue #4898 (the record is the only ticket): exit 7, nothing filed.
  taskissue)
    printf 'taskissue: removed (#4898) — the hub task record is the ticket\n' >&2
    exit 7
    ;;
  stop)
    fleet_load_conf "$sess"
    exec bash "$BIN/fleet-worker-stop.sh" "$sess" "${3:-}"
    ;;
  # --- answer <sess> <key> <answer> [<actor>] (issue #1487, EPIC #1479 C8) -----
  # The hub's worker_answer: what a sidebar on another machine does to a row
  # here that is asking. `yes` / `no` are a PERMISSION prompt's — fleet-permission.sh
  # --allow / --deny, which press exactly the plain Yes / No row the screen shows
  # and only in the name of a human (--by <actor>: the hub journal's actor);
  # anything else is the option number(s) of an AskUserQuestion, fleet-answer.sh
  # --answer's own grammar, one pick per question. Both scripts re-resolve the key
  # to its window here (wid:<key>, fleet_worker_locate) and gate on the transcript
  # + the screen; their exit codes pass through unchanged (fleet_control maps them:
  # 1/3 nothing pending or refused at a gate, 2 malformed, 4 sent but unconfirmed,
  # 5 no named human), and their last stderr line is the reason the hub shows.
  answer)
    fleet_load_conf "$sess"
    key="${3:-}"; ans="${4:-}"; by="${5:-hub}"
    case "$key" in issue-*|scratch-*|*:issue-*|*:scratch-*) ;; *) exit 2 ;; esac
    case "$ans" in
      yes) exec bash "$BIN/fleet-permission.sh" --allow "wid:$key" --session "$sess" --by "$by" ;;
      no)  exec bash "$BIN/fleet-permission.sh" --deny  "wid:$key" --session "$sess" --by "$by" ;;
      '') exit 2 ;;
    esac
    # picks: digits, commas and single spaces only — each becomes one argv word.
    case "$ans" in *[!0-9,\ ]*) exit 2 ;; esac
    # shellcheck disable=SC2086  # the split IS the grammar (one pick per question)
    exec bash "$BIN/fleet-answer.sh" --answer "wid:$key" --session "$sess" $ans
    ;;
  # --- switch (issue #2102) — retired with the account pick (T550): the hub's
  # worker_switch is answered by fleet_control.py itself; an old caller of this
  # entry is told the same one line. compat-1v: 下一批删
  switch)
    echo 'switch: 已不用：订阅由池子挑 · no longer used: the pool picks the subscription' >&2
    exit 1
    ;;
  # --- rename <sess> <window_id> <fleet_id> <name> (issue #2358) --------------
  # The hub's worker_rename: a sidebar on another machine's 「改名…」 on a row
  # here. fleet_control resolved the worker to its window; this checks the
  # window still carries that @fleet_id (a recycled id is refused, exit 5),
  # then rename-window + automatic-rename off — the display name only. The name
  # is one argv word, never parsed by a shell or a tmux command string.
  rename)
    fleet_load_conf "$sess"
    win="${3:-}"; fid="${4:-}"; nm="${5:-}"
    case "$win" in @[0-9]*) ;; *) exit 2 ;; esac
    case "$win" in *[!@0-9]*) exit 2 ;; esac
    [ -n "$nm" ] || { printf 'rename: an empty name\n' >&2; exit 2; }
    sock=$(fleet_socket "$sess")
    # tmux answers a missing window id with rc 0 and another window's format, so
    # the window must name itself back before its @fleet_id counts.
    have=$(tmux -L "$sock" display-message -p -t "$win" '#{window_id} #{@fleet_id}' 2>/dev/null)
    [ "${have%% *}" = "$win" ] || { printf 'rename: no window %s on %s\n' "$win" "$sess" >&2; exit 5; }
    have=${have#* }
    if [ -n "$fid" ] && [ "$have" != "$fid" ]; then
      printf 'rename: window %s is no longer that session\n' "$win" >&2; exit 5
    fi
    nm=${nm//$'\t'/ }
    # @name_manual (issue #3317): the person's name beats the issue title — this
    # machine's inventory sends it as the row's title= while the window wears it
    python3 "$BIN/fleet_id.py" name-window --window "$win" --socket "$sock" --fid "$have" --title "$nm" --source manual \
      || { printf 'rename: persistence failed\n' >&2; exit 1; }
    printf 'renamed\n'
    ;;
  # --- pin <sess> <window_id> <fleet_id> on|off (issue #3517) -----------------
  # The hub's worker_pin: 置顶 / 取消置顶 on a row here from another machine's
  # list. The same check as rename — the window must still carry that @fleet_id
  # (a recycled id is refused, exit 5) — then @pin set or unset, the way
  # dash-pin-toggle.sh writes it (unset, never a parked 0).
  pin)
    fleet_load_conf "$sess"
    win="${3:-}"; fid="${4:-}"; how="${5:-}"
    case "$win" in @[0-9]*) ;; *) exit 2 ;; esac
    case "$win" in *[!@0-9]*) exit 2 ;; esac
    case "$how" in on|off) ;; *) printf 'pin: on or off, not %s\n' "$how" >&2; exit 2 ;; esac
    sock=$(fleet_socket "$sess")
    have=$(tmux -L "$sock" display-message -p -t "$win" '#{window_id} #{@fleet_id}' 2>/dev/null)
    [ "${have%% *}" = "$win" ] || { printf 'pin: no window %s on %s\n' "$win" "$sess" >&2; exit 5; }
    have=${have#* }
    if [ -n "$fid" ] && [ "$have" != "$fid" ]; then
      printf 'pin: window %s is no longer that session\n' "$win" >&2; exit 5
    fi
    if [ "$how" = on ]; then
      tmux -L "$sock" set-option -w -t "$win" @pin 1 || { printf 'pin: tmux refused\n' >&2; exit 1; }
      printf 'pinned\n'
    else
      tmux -L "$sock" set-option -w -t "$win" -u @pin || { printf 'pin: tmux refused\n' >&2; exit 1; }
      printf 'unpinned\n'
    fi
    ;;
  # --- transfer <sess> <window_id> <fleet_id> claude|codex (issue #4184) -------
  # The hub's worker_transfer: 换 Codex / 换 Claude on a row here from another
  # machine's menu — the same fleet-transfer.sh this machine's own menu runs. The
  # same check as rename (a recycled id is refused, exit 5), then the agent it
  # already runs (exit 1), then the transfer's own --dry-run: its refusal (a panel
  # or the hub, no worktree, the target's login) or a source still mid-turn is ONE
  # line and exit 1, nothing touched. A plan that goes runs detached on the
  # fleet's own server (run-shell -b: it outlives this adapter; the /exit and the
  # cold start take tens of seconds) into logs/transfer-remote.log; its rollback /
  # failure raises the transfer's own ▲ alert and @transfer_note here.
  transfer)
    fleet_load_conf "$sess"
    win="${3:-}"; fid="${4:-}"; to="${5:-}"
    case "$win" in @[0-9]*) ;; *) exit 2 ;; esac
    case "$win" in *[!@0-9]*) exit 2 ;; esac
    case "$to" in claude|codex) ;; *) printf 'transfer: claude or codex, not %s\n' "$to" >&2; exit 2 ;; esac
    sock=$(fleet_socket "$sess")
    have=$(tmux -L "$sock" display-message -p -t "$win" '#{window_id} #{@fleet_id}' 2>/dev/null)
    [ "${have%% *}" = "$win" ] || { printf 'transfer: no window %s on %s\n' "$win" "$sess" >&2; exit 5; }
    have=${have#* }
    if [ -n "$fid" ] && [ "$have" != "$fid" ]; then
      printf 'transfer: window %s is no longer that session\n' "$win" >&2; exit 5
    fi
    cur=$(tmux -L "$sock" display-message -p -t "$win" '#{@cc_agent}' 2>/dev/null); cur=${cur:-claude}
    [ "$cur" != "$to" ] || { printf 'transfer: the session already runs %s\n' "$to" >&2; exit 1; }
    unset TMUX TMUX_PANE
    plan=$(bash "$BIN/fleet-transfer.sh" --session "$sess" --window "$win" --to "$to" --from-panel --dry-run 2>&1); prc=$?
    if [ "$prc" != 0 ]; then
      why=$(printf '%s\n' "$plan" | sed -n 's/^fleet-transfer: //p' | tail -1)
      printf 'transfer: %s\n' "${why:-$(printf '%s\n' "$plan" | tail -1)}" >&2; exit 1
    fi
    case "$plan" in *'cutover would refuse until the source reaches done'*)
      printf 'transfer: the session is mid-turn; switch it once its turn is over\n' >&2; exit 1 ;;
    esac
    mkdir -p "$FLEET_CONF_DIR/logs" 2>/dev/null
    fleet_bg -L "$sock" "FLEET_CONF_DIR=$(printf '%q' "$FLEET_CONF_DIR") bash $(printf '%q' "$BIN/fleet-transfer.sh") --session $sess --window $win --to $to --from-panel >>$(printf '%q' "$FLEET_CONF_DIR/logs/transfer-remote.log") 2>&1"
    case "$plan" in *preparation-needed:*) printf 'preparing → %s（源仍运行）\n' "$to" ;;
      *) printf 'dispatched → %s\n' "$to" ;; esac
    ;;
  # --- reappol <sess> <window_id> <fleet_id> <policy> (issue #2368) -----------
  # The hub's worker_reap_policy: a sidebar on another machine's 「改回收方式…」 on
  # a row here. The same check as rename — the window must still carry that
  # @fleet_id (a recycled id is refused, exit 5) — then fleet-reap-policy.sh
  # set, the one setter (`set_reap` runs it too): it parses the policy with
  # fleet_reap_policy.py (exit 2 = not a policy) and clears the old countdown.
  # TMUX unset: its _tm then names the fleet's own socket.
  reappol)
    fleet_load_conf "$sess"
    win="${3:-}"; fid="${4:-}"; pol="${5:-}"
    case "$win" in @[0-9]*) ;; *) exit 2 ;; esac
    case "$win" in *[!@0-9]*) exit 2 ;; esac
    [ -n "$pol" ] || { printf 'reappol: an empty policy\n' >&2; exit 2; }
    sock=$(fleet_socket "$sess")
    have=$(tmux -L "$sock" display-message -p -t "$win" '#{window_id} #{@fleet_id}' 2>/dev/null)
    [ "${have%% *}" = "$win" ] || { printf 'reappol: no window %s on %s\n' "$win" "$sess" >&2; exit 5; }
    have=${have#* }
    if [ -n "$fid" ] && [ "$have" != "$fid" ]; then
      printf 'reappol: window %s is no longer that session\n' "$win" >&2; exit 5
    fi
    unset TMUX TMUX_PANE
    exec bash "$BIN/fleet-reap-policy.sh" set "$pol" --win "$win" --session "$sess"
    ;;
  # --- reap <sess> <key> (issue #1487) -----------------------------------------
  # The hub's worker_reap: `dash-reap.sh <key> --yes` — the dash's confirmed ⌃x,
  # unasked (a dirty worktree is still KEPT; a live agent still refuses). dash-reap
  # addresses its fleet through bare `tmux`, as every pane script does, so point
  # bare tmux at THIS fleet's server the way fleet-remote-view.sh does when it has
  # no pane: TMUX=<socket_path>,0,0. The key goes in as itself — dash-reap.sh
  # (fleet-reap-target.py) resolves issue-N / scratch-N to the one window holding
  # it at that moment; a repo-qualified key (<slug>:issue-N, issue #1018) is
  # resolved here first, since the reaper's grammar has no repo prefix. The result
  # token on stdout is the verdict (issue #869); exit 5 = no window holds the key.
  reap)
    fleet_load_conf "$sess"
    key="${3:-}"
    case "$key" in
      fid:*) fleet_is_fid "${key#fid:}" || exit 2 ;;
      issue-*|scratch-*|*:issue-*|*:scratch-*) ;;
      *) exit 2 ;;
    esac
    sock=$(fleet_socket "$sess")
    sp=$(tmux -L "$sock" display-message -p '#{socket_path}' 2>/dev/null)
    [ -n "$sp" ] || { printf 'reap: fleet %s has no running tmux server\n' "$sess" >&2; exit 5; }
    target="$key"
    # The one repo's `<slug>:issue-N` (issue #1939) is the reaper's own bare key.
    _a=$(fleet_key_alias "$sess" "$key"); [ -n "$_a" ] && { key=$_a; target=$_a; }
    case "$key" in
    fid:*)
      target=$(fleet_win_for_fid "${key#fid:}" "$sock") && [ -n "$target" ] \
        || { printf 'reap: no unique live window holds %s on %s\n' "$key" "$sess" >&2; exit 5; } ;;
    *:*)
      target=$(fleet_win_for_key "$key" "$sock") && [ -n "$target" ] \
        || { printf 'reap: no live window holds %s on %s\n' "$key" "$sess" >&2; exit 5; } ;;
    esac
    export TMUX="$sp,0,0"
    unset TMUX_PANE
    # This IS the worker's machine: a key that vanished meanwhile is refused here,
    # never handed back to the hub (dash-reap.sh's hub branch, issue #1589).
    export FLEET_REAP_LOCAL=1
    exec bash "$BIN/dash-reap.sh" "$target" --yes
    ;;
  movein)
    # A session moved here through the hub (issue #1426): $3 is the move id, the
    # rest are fleet-move-remote.sh movein's own flags, each already checked by
    # fleet_hub_common.validate_write. The bundle is where this login's ccquota
    # agent downloaded it — $FLEET_CONF_DIR/control/move-in/<id>.tar — and is
    # removed whatever happens. Exit 6 = a repo this fleet does not host; 4 =
    # the disk gate; the rest are fleet-move-remote.sh movein's.
    fleet_load_conf "$sess"
    mid="${3:-}"; shift 3
    case "$mid" in ''|*[!0-9a-f]*) exit 1 ;; esac
    bundle="$FLEET_CONF_DIR/control/move-in/$mid.tar"
    trap 'rm -f "$bundle"' EXIT
    bash "$BIN/fleet-diskguard.sh" --gate >&2 || exit 4
    bash "$BIN/fleet-move-remote.sh" movein --fleet "$sess" --bundle "$bundle" "$@"
    exit $?
    ;;
  resume)
    # A closed session by its ID (the hub's worker_resume on `<fleet>/<fid>`: the
    # 看台's 恢复 on another machine's row) — the road local 恢复 takes,
    # fleet-id.sh reopen <fid> --exec --rebuild (a reaped scratch worktree made
    # again where it was), behind the gates a start pays. Before anything opens:
    # 5 = the reopen's own refusal (its --check: the conversation not found, its
    # transcript not where the session's own agent keeps it, a worktree that
    # cannot be made again — the line on stderr; or the spawner's --strict-resume
    # refusing the same, before any window, through the exec), 4 = the disk /
    # quota gate. Headless (the node agent has no pane): bare tmux is pointed at
    # THIS fleet's server the way reap does, or dash-raw-session finds no session.
    case "${3:-}" in fid:*)
      fid=${3#fid:}
      fleet_is_fid "$fid" || exit 5
      fleet_load_conf "$sess"
      sp=$(tmux -L "$(fleet_socket "$sess")" display-message -p '#{socket_path}' 2>/dev/null)
      [ -n "$sp" ] || { printf 'resume: fleet %s has no running tmux server\n' "$sess" >&2; exit 5; }
      export FLEET_SESSION="$sess" TMUX="$sp,0,0"
      unset TMUX_PANE
      why=$(bash "$BIN/fleet-id.sh" reopen "$fid" --check --rebuild 2>&1 >/dev/null) \
        || { printf '%s\n' "${why:-resume: $fid cannot be reopened}" | tail -1 >&2; exit 5; }
      # the quota gate is a Claude / pool gate: the agent the ID last ran (its plan)
      plan=$(bash "$BIN/fleet-id.sh" reopen "$fid" 2>/dev/null) || plan=''
      ragent=$(printf '%s' "$plan" | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("agent") or "claude")
except ValueError: print("claude")')
      bash "$BIN/fleet-diskguard.sh" --gate >&2 || exit 4
      [ "$ragent" = codex ] || { bash "$BIN/fleet-quotaguard.sh" --gate >&2 || exit 4; }
      exec bash "$BIN/fleet-id.sh" reopen "$fid" --exec --rebuild ;;
    esac
    # The /fleet-history resume path: verdict first (REVIEW-ONLY ⇒ 5, nothing
    # attempted), the same disk/quota gates a start pays (4), then the headless
    # dash-restore-session.sh (2 = at capacity). A resumed session is a real
    # session: it holds a slot and spends tokens like a start.
    fleet_load_conf "$sess"
    key_repo_split "${3:-}"; rrepo=$krepo
    set -- "$1" "$2" "$kbare"
    case "${3:-}" in
      issue-*)   rkey="${3#issue-}";  target="landed:issue:$rkey" ;;
      scratch-*) rkey="$3";           target="landed:scratch:$3" ;;
      *) exit 2 ;;
    esac
    case "${rkey#scratch-}" in ''|*[!0-9]*) exit 2 ;; esac
    bash "$BIN/fleet-diskguard.sh" --gate >&2 || exit 4
    [ "${FLEET_AGENT:-claude}" = codex ] || { bash "$BIN/fleet-quotaguard.sh" --gate >&2 || exit 4; }
    # The key's own repo when it names one, else the ONE hosted repo whose ledger
    # can resume it (issue #1938: the same walk however many repos the fleet
    # hosts) — two that can is ambiguous, and is refused.
    hit=''; nhit=0
    while IFS= read -r r; do
      [ -n "$r" ] || continue
      [ -z "$rrepo" ] || [ "$r" = "$rrepo" ] || continue
      verdict=$( fleet_load_repo_conf "$sess" "$r" >/dev/null 2>&1
        bash "$BIN/fleet-history.sh" resume --repo "$r" --main "${FLEET_MAIN:-}" "$rkey" 2>/dev/null )
      case "${verdict%%$'\t'*}" in RESUME|CODEX-RESUME|FROM-PR) hit=$r; nhit=$((nhit+1)) ;; esac
    done < <(fleet_repos "$sess")
    [ "$nhit" = 1 ] || {
      if [ "$nhit" = 0 ]; then printf '%s\n' "${verdict:-no verdict}" >&2
      else printf 'resume: %s is resumable in %s repos; name it <repo>:%s\n' "$3" "$nhit" "$3" >&2; fi
      exit 5; }
    exec bash "$BIN/dash-restore-session.sh" "$target" "$sess" --repo "$hit"
    ;;
  *) printf 'unsupported control adapter action\n' >&2; exit 2 ;;
esac
