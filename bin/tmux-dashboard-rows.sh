#!/bin/bash
# tmux-dashboard-rows.sh — emit rows for the interactive dash (fzf), GROUPED by
# status with aligned (display-width-correct) columns.
# Line format:  <sess:idx>US<window-id>US<colored display>
#   field1 = jump target · field2 = stable summary key (window-id) · field3 = display
# Data: @claude_state (no LLM), everything slow from collector caches.
# --rows emits wid US state US glyph US name US tree US badge US depth US detail
# US node US issue US pr US ctx (issues #1328/#1475/#1532: the pieces, so the
# view lays them out to its own width), without
# a header. It shares the live hub's ordering/folds, but never follows its
# landed-history toggle.
#
# HOT PATH (2026-07-07): this runs on every dash repaint (4×/s) — the loop is
# exec-fork-free (bash builtins only: read/expansion instead of cat/cut/sed/awk).
# Execs per render: tmux + sort + perl(sub-second clock) + one fleet_cache slug
# lookup ≈ 4. ~30ms total. (The #566 @wid backfill adds a handful of forks for a
# window that carries no handle yet — once in that window's life, not per tick.)
# THE BUDGET (2026-11-29): that «≈ 4» counted commands, never processes — every
# `$(…)`, each half of a pipeline and every `( )` is a fork too. Counted whole
# (the pid delta across one run), a --rows render at 60 windows was 68 processes
# in a one-repo fleet and 155 with six repos — 14 more a repo: fleet_repos
# sourced every conf twice in a subshell (three callers a frame), the short tags
# ran 9 a repo; and two more for every word looked up — while ⌘P's resident
# panel renders every few seconds. It is 15 now, whatever the windows and the
# repos: this shell, sourcing the lib (3), fleet_load_conf (5 — the lib's own,
# every fleet script pays them), perl, tmux, the two word lookups (ui_load), the
# issue-title awk, sort. A frame adds only what it really needs once: a broken
# chain's ledger lookup (1 with no child ledger, 6 with one: fleet_origin_map's
# own), a terminal's width (1), a person's language file (2), a @title_info
# that changed (1 each).
# bin/dash-rows-forks-selftest.sh holds the budget, the bytes and the marks.
# --time (issue #1530) appends one `#took <ms>` line: the wall time of this run,
# from before the libraries load to the last row. Two perl forks, paid only by a
# caller that asks — the sidebar's 1 s tick never does.
set -uo pipefail
TIMEIT=0; case " $* " in *" --time "*) TIMEIT=1; T0=$(perl -MTime::HiRes=time -e 'printf "%d", time*1000' 2>/dev/null) ;; esac
export LANG="${LANG:-en_US.UTF-8}" LC_ALL="${LC_ALL:-en_US.UTF-8}"   # ${#s} must count chars, not bytes
case "$0" in */*) BIN="${0%/*}" ;; *) BIN=. ;; esac   # forkless dirname (issue #888)
# absolute, with no process: there and back in this shell, not a `$(cd … && pwd)`
_rows_od=$PWD; if cd "${BIN:-/}" >/dev/null; then BIN=$PWD; cd "$_rows_od" >/dev/null 2>&1 || :; else BIN=''; fi; unset _rows_od
[ -f "$BIN/../fleet.conf" ] && . "$BIN/../fleet.conf"
. "$BIN/fleet-lib.sh"   # fleet_cache: route the caches through THIS fleet's slug'd dir
. "$BIN/fleet-ui-lang.sh"
[ -n "${FLEET_SESSION:-}" ] && fleet_load_conf "$FLEET_SESSION" 2>/dev/null || true
C="${TMPDIR:-/tmp/claude-fleet-$(id -u)}/.claude-dash"; [ -d "$C" ] || mkdir -p "$C"   # 1Hz path: no exec once it exists (#888)
G="$C/global"                       # machine-wide caches (git_/ctx_) — issue #181
# --rows (named --sidebar until issue #3732): the rows the 看台's list draws.
SIDEBAR=0; case "${1:-}" in --rows) SIDEBAR=1 ;; esac

E=$'\033['
# Colours: conf/fleet-palette.conf, the fleet's ONE colour table (issue #1534), as
# truecolour escapes — never a literal here. No palette → no colour.
. "$BIN/fleet-palette.sh"; fleet_palette_load
_rows_fg() { fleet_palette_rgb "$2"; if [ -n "$_fpr" ]; then printf -v "$1" '%s38;2;%sm' "$E" "$_fpr"; else printf -v "$1" '%s' ''; fi; }
_rows_fg CY "${PAL_CYAN:-}"; _rows_fg RD "${PAL_RED:-}"; _rows_fg GN "${PAL_GREEN:-}"
_rows_fg IN "${PAL_MAGENTA:-}"; _rows_fg GY "${PAL_DIM:-}"; _rows_fg TX "${PAL_FG:-}"
_rows_fg AM "${PAL_YELLOW:-}"   # amber — green PR that isn't land-ready (behind/blocked)
GYU=${GY/38;/4;38;}             # the header row: underlined, dim
R="${E}0m"; US=$'\x1f'

# Every word a frame can draw, looked up ONCE (2026-11-29). `$(fleet_ui_t <key>)`
# is a subshell with a second one inside it for the language: two processes a
# word, a dozen words a frame. The language is pinned here and ONE capture holds
# all of them, cut on \036 — UI_<key>, exactly the string the lookup printed.
# The five `…_fmt` words that take a count are fetched with a token where the
# count goes (each is a single `%s`) and filled by ui_fmt_v once the count is
# known; a word that no longer carries its token (its format changed under us)
# is looked up the old way, never guessed.
_UI_KEYS='repo_none_tag needs_ask needs_perm needs_auth needs_blocked needs_restore needs_failed needs_other needs_exited title_kids wait_children wait_bg wait_human wait_tool title_loop title_needs title_parent sidebar_cfg_stale sidebar_cfg_broken sidebar_cfg_renew sidebar_epic_stale sidebar_orphan_rep unknown_repo_heading no_repo empty_sidebar empty_dash'
_UI_FMTS='pin_heading_fmt ended_heading_fmt attn_summary_fmt attn_summary_dash_fmt sidebar_epic_stale_detail_fmt'
_UI_TOK='@@COUNT@@'
# (named here so a lookup that could not run leaves them empty, never unset)
UI_repo_none_tag='' UI_title_kids='' UI_wait_children='' UI_wait_bg='' UI_wait_human='' UI_wait_tool='' UI_title_loop=''
UI_title_loop_fmt='' UI_title_needs='' UI_title_parent='' UI_sidebar_cfg_stale='' UI_sidebar_cfg_broken=''
UI_sidebar_cfg_renew='' UI_sidebar_epic_stale='' UI_sidebar_orphan_rep='' UI_unknown_repo_heading='' UI_no_repo=''
UI_empty_sidebar='' UI_empty_dash=''
ui_load() {
  local raw k v i=0
  local -a rec
  fleet_ui_pin
  # shellcheck disable=SC2086  # the key lists split on purpose
  raw=$(for k in $_UI_KEYS; do fleet_ui_t "$k"; printf '\036'; done
        fleet_ui_t title_loop_fmt '%02d:%02d'; printf '\036'
        for k in $_UI_FMTS; do fleet_ui_t "$k" "$_UI_TOK"; printf '\036'; done)
  IFS=$'\036' read -r -d '' -a rec <<< "$raw" || :
  # shellcheck disable=SC2086
  for k in $_UI_KEYS title_loop_fmt $_UI_FMTS; do
    v=${rec[i]-}; i=$((i + 1))
    while :; do case "$v" in *$'\n') v=${v%$'\n'} ;; *) break ;; esac; done   # as `$(…)` cut it
    printf -v "UI_$k" '%s' "$v"
  done
}
# ui_fmt_v <…_fmt key> <count> → $ui_out, `$(fleet_ui_t <key> <count>)` with no process.
ui_fmt_v() {
  eval "ui_out=\${UI_$1-}"
  case "$ui_out" in
    *"$_UI_TOK"*) ui_out=${ui_out//"$_UI_TOK"/$2} ;;
    *) ui_out=$(fleet_ui_t "$1" "$2") ;;
  esac
}
ui_load
# slurp_v <file> → $slurp, `$(cat <file>)` with builtins: the text, its trailing
# newlines cut. Empty for a file that cannot be read.
slurp_v() {
  slurp=''
  [ -r "$1" ] || return 0
  IFS= read -r -d '' slurp < "$1" || :
  while :; do case "$slurp" in *$'\n') slurp=${slurp%$'\n'} ;; *) break ;; esac; done
}
# @pin (issue #623) is LAST on purpose: both passes below read it with `read`'s
# last-name-takes-the-rest rule, so a field appended AFTER it would arrive glued to
# the pin value. A new field goes BEFORE @pin, or pin_v's strict `1` test silently
# reads every pinned window as unpinned. @claude_needs (#640) and @expand (the
# fold bit) are the two newest such fields and sit exactly there, ahead of @pin,
# for that reason.
# Keep the column count stable. Codex's agent cell carries an exact cache suffix;
# the display loop separates it before drawing the ordinary `codex` tag.
# @repo_fold (LAST, issue #1037) is a SESSION option, not a window one: tmux
# resolves a `#{@…}` format through the window's session when the window has no
# option of that name, so the per-repo fold set rides the one list-windows call
# every frame already makes — same value on every line, no extra fork. Both
# passes name it so nothing lands glued to the empty field before it (it carried
# @sleep_since until hibernation went, T548).
# The one-session view's local shell (@solo_shell, issue #2566) prints an EMPTY
# name, so both passes drop it like a nameless line: a window of the client's
# own, never a session.
# The LAST field (issue #1750) is the window's BIRTH — @born, stamped once at
# spawn and carried by every road a session takes (move/migrate), else tmux's own
# window_created — read off this same list-windows, so the born order costs no fork.
# After it (issue #1783): @agent_cfg, the fingerprint of the configuration the
# session was launched with (#1782) — compared per row against the one expected
# NOW (fleet_cfg_state, the file read once per frame below), so 配置旧 costs no fork.
# Inside the same field (issue #1895), `/<@agent_ver>` when the window has one —
# the fleet version it runs, so 待换新 costs no field and no fork either.
# Last (issue #1902): an empty slot where a remote row carries its title
# (#1921 — a local one is looked up below), then @reap_policy.
# No session is special (issues #3119, #4341): a session from any template is
# a row like any other — no `home` name, no hidden row.
# After @reap_policy (issue #1958): @epic, `<owner/name>#<N>` on the window that
# drives a running EPIC (fleet-epic-heartbeat.sh stamps it) — the row is then the
# EPIC's: its parent issue's number + title, badged landed/members (epic_v).
# A session the TEST identity's client placed (issue #2505, @test_identity) is no
# row: its name reads empty, which every pass skips — unless FLEET_ROWS_TEST=1
# (`fleet ls`, which lists and closes them). The closing `}` is its own variable:
# bash 3.2 keeps the backslash of a `${v:+\}}` inside double quotes (issue #2601).
# Last (issue #2717): the measurement bus #2431 stamps — `left|band|ts|model|effort`,
# empty with no @ctx_pct — the sidebar's field 19, read by the client's top line.
# A remote row adds a sixth part, `|tokens`, its pool tokens today off the hub
# cache's field 29 (issue #3377); a window here has none.
# A window stamped a panel or home by its @fleet_role (issue #1844 — another
# machine's 看台 window `@mac-b`, a home the person renamed) is no session either:
# its name reads empty as well, so no pass lists it (task T1669); an unstamped
# window still falls back to the name rule (`dash|plan|backlog|home`) below.
_WTEST='#{?@test_identity,,'; _WTEND='}'
[ "${FLEET_ROWS_TEST:-0}" = 1 ] && { _WTEST=''; _WTEND=''; }
WFMT="#{session_name}${US}#{window_index}${US}#{?@solo_shell,,#{?#{||:#{==:#{@fleet_role},panel},#{==:#{@fleet_role},home}},,${_WTEST}#{window_name}${_WTEND}}}${US}#{pane_current_path}${US}#{@claude_state}${US}#{@claude_state_ts}${US}#{window_id}${US}#{@issue}${US}#{@origin}${US}#{@worktree}${US}#{?#{==:#{@cc_agent},codex},codex:#{@cc_launcher_pid}_#{@codex_session_id},#{@cc_agent}}${US}#{@wid}${US}#{?#{==:#{@claude_state},looping},#{@claude_wait},#{@claude_needs}}${US}#{@expand}${US}#{@pin}${US}#{?@degenerate_ts,degen=#{@degenerate_ts}:,}#{?@mem_killed,mem:,}#{?@claude_mem_warn,fat=#{@claude_mem_warn}:,}#{?@ctx_warn,ctxw:,}${US}#{@reap_due}${US}#{@reap_seen}${US}#{@reap_state_ts}${US}#{@repo}${US}#{@norepo}${US}${US}#{@repo_fold}${US}#{@loop}${US}#{@title_info}${US}#{?@born,#{@born},#{window_created}}${US}#{@agent_cfg}#{?@agent_ver,/#{@agent_ver},}${US}#{@task_line}${US}#{@reap_policy}${US}#{@epic}${US}#{?#{==:#{@backfill},failed},failed,}${US}${US}#{?#{==:#{@claude_state},needs},#{@claude_needs_detail},}${US}#{?#{||:#{!=:#{@ctx_pct},},#{@ctx_est}},#{?#{!=:#{@ctx_left},},#{@ctx_left},#{?@ctx_pct,#{e|-:100,#{@ctx_pct}},}}|#{?#{&&:#{@ctx_est},#{==:#{@ctx_pct},}},#{?#{!=:#{@ctx_left},},est,reset},#{@ctx_band}}|#{@ctx_ts}|#{?@model,#{@model},#{?#{==:#{@cc_agent},codex},#{@cc_model},}}|#{@effort},}${US}#{?@name_manual,#{?#{==:#{window_name},#{@name_manual}},#{@name_manual},},}${US}#{@fleet_id}${US}#{@task}${US}#{@turn_activity_at}"

# pad/truncate a plaintext string to N DISPLAY chars (locale-aware ${#}) → $fld_out
fld() { local w="$1" s="$2" n=${#2}
  if [ "$n" -gt "$w" ]; then fld_out="${s:0:$w}"
  else printf -v fld_out "%s%*s" "$s" $((w-n)) ''; fi; }

# working glyph rotates: quarter-second frames from perl HiRes (macOS date has
# no %N and /bin/bash 3.2 no EPOCHREALTIME) — one frame per 4Hz repaint. The same
# tick doubles as the fork-free NOW (epoch seconds) for the activity column:
# perl's time()*4 ÷ 4 == floor(now), so no extra `date` fork on the hot path; the
# no-perl fallback reads whole seconds from `date` (one fork, as before).
# The same perl also says the local UTC offset (TZOFF, seconds) so a Loop's next
# round renders as local HH:MM in @title_info (issue #1377) with no extra fork.
# An array, never a `${s:i:1}` slice (issue #3444): with no UTF-8 locale (an ssh
# forced command, a bare daemon) bash slices BYTES, and a lone 0xe2 on every
# working row made the readers' strict UTF-8 decode fail — `fleet ls` died on it.
SPINF=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
TICK=$(exec perl -MTime::HiRes=time -e '$t=time; @l=localtime($t); @g=gmtime($t); $d=$l[7]-$g[7]; $d=$d>1?-1:$d<-1?1:$d; printf "%d %d", $t*4, $d*86400+($l[2]-$g[2])*3600+($l[1]-$g[1])*60' 2>/dev/null)
TZOFF=${TICK#* }; TICK=${TICK%% *}
if [ -n "$TICK" ]; then NOW=$(( TICK / 4 )); else TICK=$(date +%s); NOW=$TICK; TZOFF=''; fi
FRAME=${SPINF[TICK % 10]}

# state → color/glyph/rank (set vars; no subshells)
# FIVE glyphs, one per thing the operator does about a row (issue #1328 — there
# were ten, and nobody could keep them apart):
#
#   ⠏  working — it is busy, not waiting on you
#   ↻  turn over, waiting on background work (looping)
#   !  needs YOU — every @claude_needs kind (ask / perm / blocked / restore /
#      the classifier's undifferentiated one) AND failed. WHICH kind is said in
#      words ($ndet below: the hub's act cell, the sidebar's selected-row line);
#      $2, the @claude_needs subtype (#640), is unchanged and still drives ⌃k
#   ✓  done
#   ⏏  exited — the agent left; the window waits on its recovery page (issue #1784)
#
# Every one is ONE display cell: the row's leading "${gc}${gl}${R} " slot is a
# fixed width the right-pinned act/PR/ctx block is padded against, so a 2-cell
# emoji here (🔒) would shear every red row.
state_v() { case "$1" in
  needs)   gc=$RD; gl='!'; rk=0;;
  exited)  gc=$AM; gl='⏏'; rk=1;;
  failed) gc=$RD; gl='!'; rk=0;;
  done)    gc=$GN; gl='✓';      rk=1;;
  working) gc=$CY; gl=$FRAME;   rk=2;;
  looping) gc=$IN; gl='↻';      rk=3;;
  *)       gc=$GY; gl='·';      rk=4;;
esac; }

# seg_v <rank> <index> <birth> <identity> <last completed turn> → $seg.
# Local and remote rows use the same epoch seconds, newest first by default.
# Unknown activity sorts last; birth and status retain their legacy ordering.
ORDER=${FLEET_DASH_ORDER:-active}
case "$ORDER" in born|status|active) ;; *) ORDER=active ;; esac

seg_v() {
  if [ "$ORDER" = status ]; then printf -v seg '%s:%05d' "$1" "$2"; return; fi
  local b=$3 t=$4
  if [ "$ORDER" = active ]; then
    b=${5:-0}
    case "$b" in ''|*[!0-9]*) b=0 ;; esac
    b=$((9999999999 - 10#$b))
  fi
  case "$b" in ''|*[!0-9]*) b=9999999999 ;; esac
  case "$t" in @*[0-9]) t=${t#@}; case "$t" in *[!0-9]*) ;; *) printf -v t '%08d' "$((10#$t))" ;; esac ;;
               wid:*) t=${t#wid:} ;; esac
  printf -v seg '%010d:%s' "$((10#$b))" "$t"
}

# loop_live_v <@loop> — true while the window's Loop mark (issue #1331) still holds
# a round: a wakeup not past `next + max(600, ttl/2)`, or a cron id not past its
# `until`. The same expiry bin/fleet_loop_mark.py applies, fork-free for the 4Hz
# path. (A fleet-loop.py ledger loop is stamped `looping` by the Stop hook, so the
# state already keeps it out of k; this only reads the mark.)
loop_live_v() { local v="$1" n t g e
  [ -n "$v" ] || return 1
  case "$v" in *next=*)
    n=${v#*next=}; n=${n%% *}; t=''
    case "$v" in *ttl=*) t=${v#*ttl=}; t=${t%% *} ;; esac
    case "$t" in ''|*[!0-9]*) t=0 ;; esac
    case "$n" in ''|*[!0-9]*) ;; *)
      g=$(( t / 2 )); [ "$g" -lt 600 ] && g=600
      [ $(( n + g )) -ge "$NOW" ] && return 0 ;;
    esac ;;
  esac
  case "$v" in *id=*)
    e=${v#*id=}; e=${e%% *}
    while [ -n "$e" ]; do
      t=${e%%,*}; t=${t##*@}
      case "$t" in ''|*[!0-9]*) ;; *) [ "$t" -ge "$NOW" ] && return 0 ;; esac
      case "$e" in *,*) e=${e#*,} ;; *) e='' ;; esac
    done ;;
  esac
  return 1
}

# @pin → 0/1 (issue #623). `1` is the ONLY pinned value; anything else — unset,
# 0, or a stray trailing field glued on by a future WFMT addition — is ordinary.
# Sets $pin; no subshells.
pin_v() { case "$1" in 1) pin=1 ;; *) pin=0 ;; esac; }

# @expand → 0/1 (the fold bit). A parent row's subtree is COLLAPSED BY DEFAULT, so
# the absent option must mean folded: `1` is the only expanded value and anything
# else — unset, 0, a stray field — folds. That polarity is the whole feature: a
# window that never heard of folding, and every freshly spawned parent, starts
# collapsed with no writer having to touch it. Sets $exp; no subshells.
exp_v() { case "$1" in 1) exp=1 ;; *) exp=0 ;; esac; }

# window → its OWN ledger key (issue #503): `issue-<N>` from @issue, else the
# `scratch-<N>` slug — read from @worktree FIRST and the pane cwd only as a
# fallback (issue #529). @worktree is stamped once at spawn and never moves; the
# cwd does, and a scratch whose Claude `cd`s into a subdir yields basename `docs`,
# no key, and so used to render as an un-addressable row with a blank id cell.
# That is the same @worktree-first rule fleet_origin_key already follows, so the
# two provenance readers no longer disagree about the same window.
# Same strict digits-only shape as fleet_scratch_key (both the bare `scratch-<N>`
# and the `<repo>-scratch-<N>` dir form) — inlined because $(fleet_scratch_key)
# would fork a subshell on the 4Hz hot path.
# Empty = not addressable as a spawn parent. Sets $okey; no subshells.
okey_v() { okey=''
  if [ -n "$1" ]; then okey="${okp}issue-$1"; return; fi
  local cand bn sn
  for cand in "$2" "$3"; do
    bn=${cand##*/}
    case "$bn" in
      scratch-*)   sn=${bn#scratch-} ;;
      *-scratch-*) sn=${bn##*-scratch-} ;;
      *)           continue ;;
    esac
    case "$sn" in ''|*[!0-9]*) continue;; *) okey="${okp}scratch-$sn"; return;; esac
  done
}

# the window's key PREFIX (issue #790) → $okp. Repo A's issue-12 and repo B's
# issue-12 are two different parents, so the key carries the repo:
# `<slug>:issue-<N>` — the spelling a spawn stamps into @origin (#789), in every
# fleet however many repos it hosts (issue #1939). @repo is read in the one
# list-windows format, so a stamped window costs no fork; an unstamped one falls
# back to the fleet's only repo (rslug_v, one fleet_repos a frame). Unknown (or
# @norepo) → `?:`, a key no @origin ever names: its row renders, nothing groups
# under it by guesswork.
# Takes the window's @repo + @norepo; resolution is rslug_v's (below), one rule for
# the PR cell and the grouping key.
okp=''
okp_v() { okp=''
  rslug_v "$1" "$2"                    # the window's repo slug, fork-free (#792)
  if [ -z "$rslug" ]; then
    rlist_v; [ "$RZERO" = 1 ] && return 0  # the fleet hosts NO repo: its keys stay bare
  fi
  if [ -n "$rslug" ]; then okp="$rslug:"; else okp='?:'; fi
}

# model → context window (FLEET_CTX_WINDOW; haiku 200k). The model short name was
# dropped from the row in #36, so only cwin is computed now.
model_v() {
  case "$1" in *haiku*) cwin=200000;; *) cwin=${FLEET_CTX_WINDOW:-200000};; esac; }

# The caches are per REPO, never per fleet (issues #792, #1940): identity is
# (repo, …), never a bare number — two repos can each have an `issue-3`. So every
# window reads its OWN repo's caches (fleets/<slug>/…), however many repos the
# fleet hosts. The window's repo is its @repo; `@norepo 1` has none; an unstamped
# window falls back to the fleet's ONLY repo, and in a 2+ repo fleet is unknown →
# no lookup, never a guess.
# The fleet's repo list is read ONCE a frame (rlist_v, EPIC #1935 rule 5), and
# only when some window needs it: RONLY = its only repo ('' for none / 2+),
# RZERO = 1 when it hosts none — and then RCSLUG is the collector's slug for the
# session (sessmap, builtins only), the caches such a fleet's windows read, as
# fleet_target_repo falls back to the collector's repo.
RLIST_DONE=0; RONLY=''; RZERO=0; RCSLUG=''
rlist_v() {
  [ "$RLIST_DONE" = 1 ] && return 0
  RLIST_DONE=1; fleet_repos_v "${FLEET_SESSION:-}"     # no process (fleet-lib.sh)
  # shellcheck disable=SC2154  # _frv is fleet_repos_v's answer
  RONLY=$_frv
  while :; do case "$RONLY" in *$'\n') RONLY=${RONLY%$'\n'} ;; *) break ;; esac; done
  [ -z "$RONLY" ] && { RZERO=1; RCSLUG=$(fleet_slug_cached "${FLEET_SESSION:-}"); }
  case "$RONLY" in *$'\n'*) RONLY='' ;; esac              # 2+ repos: no default
}
# window's @repo/@norepo → $rslug, its repo's cache slug ('' = no repo / unknown).
# fleet_repos (forks) runs at most once a frame, and only for an unstamped window.
rslug_v() { rslug=''
  [ "$2" = 1 ] && return
  local r=$1
  if [ -z "$r" ]; then rlist_v; r=$RONLY; fi
  [ -n "$r" ] || return
  r=${r//\//-}; rslug=${r//[^[:alnum:]._-]/}               # = fleet_slug, fork-free
}
# cslug_v <@repo> <@norepo> → $rslug, the slug whose caches (issues) the
# window's title reads: rslug_v's, else — a fleet
# hosting no repo — the collector's (RCSLUG). Keys never use it (okp_v).
cslug_v() {
  rslug_v "$1" "$2"
  [ -z "$rslug" ] && [ "$2" != 1 ] && { rlist_v; rslug=$RCSLUG; }
  return 0
}

# ONE EPIC, ONE ROW (issue #1958). The window that drives a running EPIC carries
# @epic (fleet-epic-heartbeat.sh stamps its own pane every tick): `<owner/name>#<N>`,
# `#<N>` with no repo; a row from another machine carries its node's cell
# (the inventory's `epic=`, fleet-control-read.sh), `<ref>[:<landed>/<members>]`.
# epic_ref_v <cell> → $en (the EPIC's number), $eslug (its repo's cache slug, ''
# for none); 1 when the cell names no EPIC. Fork-free (the rslug_v spelling).
epic_ref_v() { en='' eslug=''
  local ref=${1%%:*} r
  en=${ref##*#}
  case "$ref:$en" in *'#'*:[0-9]*) ;; *) en=''; return 1 ;; esac
  case "$en" in *[!0-9]*) en=''; return 1 ;; esac
  r=${ref%#*}; r=${r//\//-}; eslug=${r//[^[:alnum:]._-]/}
}
# epic_v <@epic cell> <window id> <the row's title cell> → $en, $ettl (the parent
# issue's title: a local row's off the EPIC repo's issue cache, ITTL; a remote
# one's is its node's, the title cell), $ebadge (`landed/members`: a local row's
# off THIS batch's heartbeat mark — epic-running.d/<slug>-<N>, read with builtins
# only, so the frame forks nothing — a remote one's off its cell). All empty on
# every other row, which therefore renders byte for byte as before.
epic_v() { en='' ettl='' ebadge=''
  [ -n "$1" ] || return 0
  epic_ref_v "$1" || return 0
  local f k l m _l
  case "$2" in
    wid:*) ettl=$3
           # no title from its node (one older than #2355 sent none): this
           # machine's own issue cache, when it holds the EPIC
           if [ -z "$ettl" ] && [ -n "$eslug" ]; then
             k="$eslug"$'\t#'"$en"
             case "$ITTL" in *$'\n'"$k"$'\t'*) ettl=${ITTL#*$'\n'"$k"$'\t'}; ettl=${ettl%%$'\n'*} ;; esac
           fi
           case "$1" in *:*/*) ebadge=${1#*:} ;; esac
           case "$ebadge" in *[!0-9/]*) ebadge='' ;; esac ;;
    *) if [ -n "$eslug" ]; then
         k="$eslug"$'\t#'"$en"
         case "$ITTL" in *$'\n'"$k"$'\t'*) ettl=${ITTL#*$'\n'"$k"$'\t'}; ettl=${ettl%%$'\n'*} ;; esac
       fi
       f="$FLEET_CONF_DIR/global/epic-running.d/${eslug:-_}-$en"
       if [ -f "$f" ]; then
         l='' m=''
         while IFS= read -r _l || [ -n "$_l" ]; do
           case "$_l" in 'landed: '*) l=${_l#landed: } ;; 'members: '*) m=${_l#members: } ;; esac
         done < "$f"
         case "$l:$m" in *[!0-9:]*|:*|*:) ;; *) ebadge="$l/$m" ;; esac
       fi ;;
  esac
}

# The repos this dash shows (issue #793): every hosted one, under `all` (#1034).
# RMANY=1 only in a fleet hosting 2+ repos; then RHEADS is its group headings
# (fleet_dash_repo_frame, once a frame); a fleet hosting one repo counts RMANY=0.
RMANY=0; RGRPMAP=''; RHEADS=''; RNREPO=0
fleet_dash_repo_frame "${FLEET_SESSION:-}"
# RGRP=1 iff this frame groups its rows by repo (issue #974): a 2+ repo fleet. A
# one-repo fleet never groups — its frame stays as it was, heading-free, byte
# for byte.
RGRP=$RMANY
RGCNT=()                               # rows per repo group, for the heading's (n)
NSESS=0                                # session rows this frame; 0 → the empty-state hint (#998)
ATTN=0                                 # rows on the list waiting on you (#1750)
# rgrp_v <@repo> <@norepo> → $rgrp, the window's OWN repo group (issues
# #793/#974), off its $rslug (rslug_v; keys are #790's okp_v, never re-qualified
# here): each hosted repo is its own group in fleet_repos order (RGRPMAP, one
# lookup, no fork), a window whose repo is not hosted is `?` (RNREPO), a no-repo
# session last. 0 whenever this frame does not group (RGRP=0), so a one-repo
# fleet never sees anything else — no fork, $rslug untouched.
rgrp_v() { rgrp=0
  [ "$RGRP" = 1 ] || return 0
  rslug_v "$1" "$2"
  if [ "$2" = 1 ]; then rgrp=$((RNREPO + 1))
  elif [ -n "$rslug" ]; then
    rgrp=${RGRPMAP#*$'\n'"$rslug"$'\t'}
    if [ "$rgrp" = "$RGRPMAP" ]; then rgrp=$RNREPO; else rgrp=${rgrp%%$'\n'*}; fi
  else rgrp=$RNREPO; fi
}
# RGTAG[g] — the short repo tag (issue #1031) a row wears when it renders in a
# group that is NOT its own: a cross-repo child follows its parent's group, whose
# heading then no longer names the child's repo. `⇢` + the first three characters
# of the repo's bare name (`⇢24h`, `⇢tok`); `⇢?` for an unhosted repo, `⇢none`
# for no repo. Built once a frame, only when the frame groups.
RGTAG=()
if [ "$RGRP" = 1 ]; then
  while IFS=$'\t' read -r _g _nm _; do
    [ -n "$_g" ] || continue; _nm=${_nm##*/}; RGTAG[_g]="⇢${_nm:0:3}"
  done <<< "$RHEADS"
  RGTAG[RNREPO]='⇢?'; RGTAG[RNREPO + 1]=$UI_repo_none_tag
fi


# window cwd → the collector's cache key. Keep byte-identical to cache_key() in
# tmux-dash-collect.sh; pass A and the render loop both derive it.
ckey_v() { ckey=${1//_/_u}; ckey=${ckey//\//_s}; ckey=${ckey// /_w}; }

# List width, to right-align the PR/ctx block to the edge and give the flex
# span the full remaining width. Prefer fzf's own viewport width — FZF_COLUMNS is
# exported to reload/transform child procs (fzf ≥0.53) and is the TRUE list
# width. `tput cols </dev/tty` is unreliable here (it reads the client tty, not
# the pane), so it's only a fallback for the very first pre-fzf render before
# FZF_COLUMNS exists; 120 as a last resort. Keep a 2-col gutter + 2-col right
# margin so fzf never clips the ctx% digits. Layout column widths:
#   LEFTW  = glyph1+sp + issue5+sp + tree2+sp + window26+sp = 38   (tree: #836/#1328)
#   RIGHTW = act8+sp + PR7+sp + ctx4 = 21   (act = last-activity, issue #228)
# NB: LEFTW/ACTW/RIGHTW MUST stay in step with fleet-history.sh cmd_rows so the
# live list and the landed history list render the SAME aligned columns (#228).
COLS=${FZF_COLUMNS:-}
# No terminal to ask (⌘P's resident panel, a daemon): the open fails HERE, in this
# shell, and nothing is forked for a `tput` that could never run — it was a
# subshell every render. With one: tput itself, exec'd in the capture's subshell.
case "$COLS" in ''|*[!0-9]*)
  if { true </dev/tty; } 2>/dev/null; then COLS=$(exec tput cols </dev/tty 2>/dev/null); else COLS=''; fi ;;
esac
case "$COLS" in ''|*[!0-9]*) COLS=120;; esac
LEFTW=38; ACTW=8; RIGHTW=21; USABLE=$(( COLS - 4 ))
[ "$USABLE" -lt $(( LEFTW + RIGHTW + 1 )) ] && USABLE=$(( LEFTW + RIGHTW + 1 ))

# One tmux read, iterated twice (issue #503): pass A below builds the parent
# lookup table the grouping needs (a child can appear BEFORE its parent in window
# order); pass B renders. Herestring iteration, no extra forks.
# THE STATE SERVICE (docs/dev/STATE.md «The readers»): with FLEET_STATE_READ_PANEL=1
# the panel's read takes the window table from the snapshot the resident spinner
# keeps — a file, no tmux client, no process — when the snapshot is fresh, checked
# and not behind the signal this read was started for; anything else is today's
# read, right here. OFF by default: the three tests below are all that runs, and
# no file is opened. Only a caller that says what it needs is served
# (FLEET_STATE_READ_AFTER, set by bin/fleet-panel-server.py for its worker): a
# person's `fleet ls`, the hub list and every other --rows read stay direct.
# rows_snap_v → WLIST, the bytes `fleet_lw_v "$WFMT"` prints for the same table
# (each #{?…} of WFMT spelled in bash; bin/state-readers-selftest.sh holds the two
# together — a field added to WFMT is added here, or that test reds); rc 1 +
# $ROWS_SNAP_WHY = read tmux.
rows_snap_v() {
  local _now=$NOW _r _o='' _nm _ag _st _mk _born _cfg _ctx _left _band _pct _est _model _man _name
  ROWS_SNAP_WHY=''; ROWS_SNAP_NOW=$NOW
  case "${FLEET_STATE_READ_NOW:-}" in ''|*[!0-9]*) ;; *) [ "$FLEET_STATE_READ_NOW" -gt "$_now" ] && _now=$FLEET_STATE_READ_NOW ;; esac
  ROWS_SNAP_NOW=$_now
  # tmux prints `_` for a non-ASCII byte to a client whose locale is not UTF-8;
  # the snapshot holds the bytes themselves
  case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in *[Uu][Tt][Ff]-8*|*[Uu][Tt][Ff]8*) ;; *) ROWS_SNAP_WHY='locale'; return 1 ;; esac
  fleet_state_read_open "$FLEET_SESSION" "$_now" "${FLEET_STATE_READ_AFTER:-}" || { ROWS_SNAP_WHY=$FLEET_SNAP_STALE; return 1; }
  # pane_current_path is the snapshot's `slow` class — as old as the service's
  # last read of tmux. A row's cache key and an unstamped scratch's key are cut
  # from it, so it is taken only from a read no older than this.
  [ $((_now - FLEET_SNAP_READ)) -le 90 ] || { ROWS_SNAP_WHY=slow; return 1; }
  fleet_state_read_cols session_name window_index window_name pane_current_path window_id window_created \
    @claude_state @claude_state_ts @issue @origin @worktree @cc_agent @cc_launcher_pid @codex_session_id @wid \
    @claude_wait @claude_needs @expand @pin @degenerate_ts @mem_killed @claude_mem_warn @ctx_warn @reap_due \
    @reap_seen @reap_state_ts @repo @norepo @repo_fold @loop @title_info @born @agent_cfg @agent_ver @task_line \
    @reap_policy @epic @backfill @claude_needs_detail @ctx_pct @ctx_est @ctx_left @ctx_band @ctx_ts @model \
    @cc_model @effort @name_manual @fleet_id @task @turn_activity_at @solo_shell @test_identity @fleet_role \
    || { ROWS_SNAP_WHY=field; return 1; }
  for _r in ${FLEET_SNAP_ROWS[@]+"${FLEET_SNAP_ROWS[@]}"}; do
    fleet_state_snapshot_row "$_r"
    [ "${#FLEET_SNAP_ROW[@]}" = "${#FLEET_SNAP_FIELDS[@]}" ] || { ROWS_SNAP_WHY=torn; return 1; }
    # the transport's session is the fleet's; anything else is not this reader's table
    [ "${FLEET_SNAP_ROW[_fsc_session_name]}" = "$FLEET_SESSION" ] || { ROWS_SNAP_WHY=value; return 1; }
    _name=${FLEET_SNAP_ROW[_fsc_window_name]}; _st=${FLEET_SNAP_ROW[_fsc_claude_state]}
    _nm=$_name
    if fleet_state_true "${FLEET_SNAP_ROW[_fsc_solo_shell]}"; then _nm=''
    elif [ "${FLEET_SNAP_ROW[_fsc_fleet_role]}" = panel ] || [ "${FLEET_SNAP_ROW[_fsc_fleet_role]}" = home ]; then _nm=''
    elif [ "${FLEET_ROWS_TEST:-0}" != 1 ] && fleet_state_true "${FLEET_SNAP_ROW[_fsc_test_identity]}"; then _nm=''; fi
    _ag=${FLEET_SNAP_ROW[_fsc_cc_agent]}
    [ "$_ag" != codex ] || _ag="codex:${FLEET_SNAP_ROW[_fsc_cc_launcher_pid]}_${FLEET_SNAP_ROW[_fsc_codex_session_id]}"
    _mk=''
    ! fleet_state_true "${FLEET_SNAP_ROW[_fsc_degenerate_ts]}" || _mk+="degen=${FLEET_SNAP_ROW[_fsc_degenerate_ts]}:"
    ! fleet_state_true "${FLEET_SNAP_ROW[_fsc_mem_killed]}" || _mk+='mem:'
    ! fleet_state_true "${FLEET_SNAP_ROW[_fsc_claude_mem_warn]}" || _mk+="fat=${FLEET_SNAP_ROW[_fsc_claude_mem_warn]}:"
    ! fleet_state_true "${FLEET_SNAP_ROW[_fsc_ctx_warn]}" || _mk+='ctxw:'
    _born=${FLEET_SNAP_ROW[_fsc_born]}; fleet_state_true "$_born" || _born=${FLEET_SNAP_ROW[_fsc_window_created]}
    _cfg=${FLEET_SNAP_ROW[_fsc_agent_cfg]}
    ! fleet_state_true "${FLEET_SNAP_ROW[_fsc_agent_ver]}" || _cfg+="/${FLEET_SNAP_ROW[_fsc_agent_ver]}"
    _pct=${FLEET_SNAP_ROW[_fsc_ctx_pct]}; _est=${FLEET_SNAP_ROW[_fsc_ctx_est]}; _left=${FLEET_SNAP_ROW[_fsc_ctx_left]}
    _ctx=''
    if [ -n "$_pct" ] || fleet_state_true "$_est"; then
      if [ -z "$_left" ] && fleet_state_true "$_pct"; then
        # #{e|-:100,…}: tmux's own arithmetic — spelled here for a plain whole
        # number only; anything else is tmux's to print
        case "$_pct" in [1-9]|[1-9][0-9]|[1-9][0-9][0-9]) _left=$((100 - _pct)) ;; *) ROWS_SNAP_WHY=value; return 1 ;; esac
      fi
      if fleet_state_true "$_est" && [ -z "$_pct" ]; then
        if [ -n "${FLEET_SNAP_ROW[_fsc_ctx_left]}" ]; then _band=est; else _band=reset; fi
      else _band=${FLEET_SNAP_ROW[_fsc_ctx_band]}; fi
      _model=${FLEET_SNAP_ROW[_fsc_model]}
      if ! fleet_state_true "$_model"; then
        _model=''; [ "${FLEET_SNAP_ROW[_fsc_cc_agent]}" != codex ] || _model=${FLEET_SNAP_ROW[_fsc_cc_model]}
      fi
      _ctx="$_left|$_band|${FLEET_SNAP_ROW[_fsc_ctx_ts]}|$_model|${FLEET_SNAP_ROW[_fsc_effort]}"
    fi
    _man=''
    if fleet_state_true "${FLEET_SNAP_ROW[_fsc_name_manual]}" && [ "$_name" = "${FLEET_SNAP_ROW[_fsc_name_manual]}" ]; then
      _man=$_name
    fi
    _o+="${FLEET_SNAP_ROW[_fsc_session_name]}$US${FLEET_SNAP_ROW[_fsc_window_index]}$US$_nm$US${FLEET_SNAP_ROW[_fsc_pane_current_path]}$US$_st$US${FLEET_SNAP_ROW[_fsc_claude_state_ts]}$US${FLEET_SNAP_ROW[_fsc_window_id]}$US${FLEET_SNAP_ROW[_fsc_issue]}$US${FLEET_SNAP_ROW[_fsc_origin]}$US${FLEET_SNAP_ROW[_fsc_worktree]}$US$_ag$US${FLEET_SNAP_ROW[_fsc_wid]}$US"
    if [ "$_st" = looping ]; then _o+=${FLEET_SNAP_ROW[_fsc_claude_wait]}; else _o+=${FLEET_SNAP_ROW[_fsc_claude_needs]}; fi
    _o+="$US${FLEET_SNAP_ROW[_fsc_expand]}$US${FLEET_SNAP_ROW[_fsc_pin]}$US$_mk$US${FLEET_SNAP_ROW[_fsc_reap_due]}$US${FLEET_SNAP_ROW[_fsc_reap_seen]}$US${FLEET_SNAP_ROW[_fsc_reap_state_ts]}$US${FLEET_SNAP_ROW[_fsc_repo]}$US${FLEET_SNAP_ROW[_fsc_norepo]}$US$US${FLEET_SNAP_ROW[_fsc_repo_fold]}$US${FLEET_SNAP_ROW[_fsc_loop]}$US${FLEET_SNAP_ROW[_fsc_title_info]}$US$_born$US$_cfg$US${FLEET_SNAP_ROW[_fsc_task_line]}$US${FLEET_SNAP_ROW[_fsc_reap_policy]}$US${FLEET_SNAP_ROW[_fsc_epic]}$US"
    [ "${FLEET_SNAP_ROW[_fsc_backfill]}" != failed ] || _o+=failed
    _o+="$US$US"
    [ "$_st" != needs ] || _o+=${FLEET_SNAP_ROW[_fsc_claude_needs_detail]}
    _o+="$US$_ctx$US$_man$US${FLEET_SNAP_ROW[_fsc_fleet_id]}$US${FLEET_SNAP_ROW[_fsc_task]}$US${FLEET_SNAP_ROW[_fsc_turn_activity_at]}"$'\n'
  done
  # as `$(…)` and fleet_lw_v leave it: no trailing newline
  while :; do case "$_o" in *$'\n') _o=${_o%$'\n'} ;; *) break ;; esac; done
  WLIST=$_o
  return 0
}
_rows_snap=0
if [ "$SIDEBAR" = 1 ] && [ "${FLEET_STATE_READ_PANEL:-0}" = 1 ] && [ -n "${FLEET_STATE_READ_AFTER:-}" ] \
   && [ -n "${FLEET_SESSION:-}" ]; then
  . "$BIN/fleet-state-snapshot.sh"
  if rows_snap_v; then _rows_snap=1; ROWS_SNAP_WHY=served; fi
  fleet_state_read_count panel "$FLEET_SESSION" "$ROWS_SNAP_NOW" "$ROWS_SNAP_WHY"
fi
[ "$_rows_snap" = 1 ] || { fleet_lw_v "$WFMT"; WLIST=$FLEET_LW_OUT; }    # fleet_lw, one process instead of seven
# tmux 3.4 escapes a control separator as the literal four bytes `\037`;
# newer versions return the byte. Accept both at the serialization boundary.
WLIST=${WLIST//\\037/$US}

# --- the other machines' sessions (issue #1423, EPIC #1419 C4) -----------------
# With the cross-machine hub on (CCQUOTA_FLEET=1), fleet-hub-sessions.sh keeps
# global/remote_<sess> — your sessions on the other machines, refreshed off the
# render path. Each becomes a WLIST line of the SAME shape as a local window's, so
# the nesting, folds, counts and sort below take it with no second code path:
#   window id  `wid:<worker_id>` — no tmux target, so every action that needs a
#              window (jump, menu, reap, rename, pin, fold) finds none: a remote
#              row is read-only, and its key (below) is the worker_id itself
#   index      90001+, after this machine's windows of the same rank (the
#              `status` order; birth order reads the next one; active reads field 31)
#   born       the session's birth (cache field 15, issue #1750: @born, else its
#              window_created, as the node reported it) — the one ruler this
#              machine's rows and the other machines' are ordered by
#   @wid       the machine the row is on (`mac-a`; sidebar field 9, drawn as the
#              row's `@mac-a` mark, #1780), `mac-a!` once that machine is lost — or the
#              hub itself has been silent longer than FLEET_HUB_SESSIONS_STALE
#              (60s; global/hub_ok, #1483): the row stays, dimmed, under its
#              machine's 失联 heading
#   @expand    THIS machine's word on it (issue #1749): a remote row's fold bit
#              lives here, never on the other machine — global/remote_fold_<sess>,
#              one expanded worker_id per line (the dash's fold wrote it; gone, #4902).
#              Absent ⇒ collapsed, the local rows' polarity, so a client (where
#              EVERY row is remote) folds like a node does
# Off, or no cache: not one extra line, and no file read at all when off.
#   needs      the window's @claude_needs (cache field 10, #1475), so a remote
#              row's `!` says which — ask / perm / blocked — like a local one
# THE LIST FROM THE HUB (issue #1480, EPIC #1479 C1). The cache also carries THIS
# machine's rows (field 11 `local`=1, field 12 their live window id, #1480). With
# FLEET_SIDEBAR_SOURCE=hub the sidebar's row SET is the cache's, one source on
# every machine: a local row renders off its own tmux line — state, needs, glyph,
# fold, pin, Enter, byte for byte today's row — a local window the hub does not
# list is not a row (its own sidebar's window excepted, as the fold rule has it),
# a cached local row whose window is gone is not one either. Only WHICH rows is
# the hub's. The default, `local`, is today's path: the cache's local rows are
# skipped and this machine's rows come from tmux. Sidebar only — the hub list
# keeps its local rows; and with the hub off, or no cache, `hub` is `local`.
# THE ONE LOCAL ROW WITH NO TMUX LINE is a cold park (fleet_park_cold.py: parked,
# no window, no process — the node's inventory still lists it, so the cache does,
# local=1 with no window id). FLEET_ROWS_COLD=1 (`fleet ls`: fleet-quickopen.py
# full_rows) draws it as the `wid:` line every other machine draws for it; unset —
# the panel, whose cold rows are the hub list's — not one byte changes.
# THE HUB SILENT (issue #1483, EPIC #1479 C4): 入口通不通 is ONE word —
# global/hub_ok, written by fleet-hub-sessions.sh on every round that stood, read
# through fleet_status_hub_lost (fleet-status-lib.sh: the bar and the remote-row
# actions read the same file; a cache from before hub_ok is judged by its #ts).
# Lost ⇒ every other machine's row is 失联 (below, as before), and on the hub
# source this machine's rows come from tmux again — the local-source code, so a
# window opened or closed during the silence shows at once, and a row's state is
# its live tmux state as always: the hub's word on WHICH local rows exist is as
# old as its silence, this machine's tmux is not. The next round that stands
# rewrites hub_ok and the hub's row set is back — nothing to restart.
# The cache's header lines (#1475) feed the MACHINE STATUS LINE and the LOST
# GROUPS: `#me` this machine's label; one `#node` per other machine — label,
# online|lost, your session count there, the hub's last observation of it. A
# LOST row (its machine lost, or the whole cache stale) STAYS PUT (issue #1882):
# same group, same place, same parent — only dimmed, its `@mac-a!` mark and the
# bar's 入口连不上 / machine cell saying why. It used to move to its machine's
# own group at the foot (`─ mac-a 失联 ─`, #1475/#1770), so the list reshuffled the
# moment a network dropped and again when it came back.
HUBSRC=0; [ "$SIDEBAR" = 1 ] && [ "${FLEET_SIDEBAR_SOURCE:-local}" = hub ] && HUBSRC=1
if [ -n "${FLEET_SESSION:-}" ] && fleet_hub_on "$FLEET_SESSION" && [ -s "$G/remote_$FLEET_SESSION" ]; then
  RLIST=''; _rn=90000; _rstale=0; _rlostn=' '; _rrows=(); _lwids=' '; _cfids=''
  # the remote rows' fold bits (issue #1749): the worker_ids opened on THIS machine
  _rexpd=$'\n'; [ -s "$G/remote_fold_$FLEET_SESSION" ] && { slurp_v "$G/remote_fold_$FLEET_SESSION"; _rexpd+="$slurp"$'\n'; }
  # 失联 is decided ONCE, off global/hub_ok (#1483) — the cache's own #ts only
  # for a cache from before that file existed (fleet_status_hub_ok's fallback)
  # shellcheck disable=SC2034  # FLEET_STATUS_G is read by the lib sourced on the same line
  FLEET_STATUS_G="$G"; . "$BIN/fleet-status-lib.sh"
  fleet_status_remote_head "$FLEET_SESSION"; fleet_status_hub_ok "$FSR_TS"
  fleet_status_hub_lost "$NOW" && _rstale=1
  # `local` and `wid` (fields 11/12, #1480) are named so a new cache's needs field
  # stays its own; a cache older than #1480 leaves them empty. `via` (field 13,
  # #1488: hub | node) the same — empty reads as hub.
  while IFS=$US read -r r_wid r_node r_av r_iss r_repo r_state r_agent r_name r_orig r_needs r_local r_lwid r_via _r_busy r_born r_cfg r_ttl r_reap r_epic r_bf r_cl r_cb r_ct r_cm r_ce r_test r_akind r_atext r_tok r_pin r_activity _; do
    # field 26 (issue #2505): a test identity's session — after the five
    # measurement fields, so the sixth of the rest; hidden but for `fleet ls`
    [ "$r_test" = 1 ] && { [ "${FLEET_ROWS_TEST:-0}" = 1 ] || continue; }
    case "$r_wid" in
      '#ts'|'#me') continue ;;
      '#node') [ -n "$r_node" ] || continue
               # a machine heard over the shell's own connection (via=node — its
               # 6th field, #1488) is not lost for the hub's silence: it answered
               [ "$_rstale" = 1 ] && [ "$r_state" != node ] && r_av=lost
               [ "$r_av" = lost ] && _rlostn+="$r_node "
               continue ;;
      wid:*/*) ;;
      *) continue ;;
    esac
    if [ "$r_local" = 1 ]; then
      # this machine's own row (#1480): never a wid: line — its tmux line renders
      # it; on the hub source its window id is what keeps that line on the list
      [ "$HUBSRC" = 1 ] && [ -n "$r_lwid" ] && _lwids+="$r_lwid "
      # …but a COLD PARK (fleet_park_cold.py) has no window, so no tmux line: it
      # was on every machine's `fleet ls` except its own (BREAK-IT
      # ls-own-cold-missing). FLEET_ROWS_COLD=1 (`fleet ls`'s read only — the
      # panel's cold rows are the hub list's, fleet_view.board_apply) lists it
      # as the wid: line the other machines draw: same key, group and count. A
      # cold park is the cache's word (local, no window) AND this machine's own
      # (its cold record on disk, no live window carrying that ID — @fleet_id,
      # WFMT's field 36: a keyless window's cache row names no window either),
      # so a row the hub still lists after a wake, a close or a reap is never
      # one, and a session with a window is never two. No fork.
      [ "${FLEET_ROWS_COLD:-0}" = 1 ] && [ -z "$r_lwid" ] || continue
      _cf=${r_wid##*/}
      [ -f "${FLEET_GATE_DIR:-$FLEET_CONF_DIR/session-gate}/$_cf/cold.json" ] || continue
      if [ -z "$_cfids" ]; then
        _cfids=' '
        while IFS=$US read -r _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _cw _; do
          [ -n "$_cw" ] && _cfids+="$_cw "
        done <<< "$WLIST"
      fi
      case "$_cfids" in *" $_cf "*) continue ;; esac
    fi
    # (a local row here is a cold park of this machine: never 失联 for the hub's silence)
    [ "$_rstale" = 1 ] && [ "$r_via" != node ] && [ "$r_local" != 1 ] && r_av=lost
    case "$_rlostn" in *" $r_node "*) r_av=lost ;; esac
    if [ "$r_av" = lost ]; then
      r_node="$r_node!"
    elif [ "$r_via" = node ]; then
      # taken over the machine's direct connection while the hub is silent
      # (#1488): `mac-b~` — the view ends the row in a dim `mac-b` (#1621), nothing else
      # about the row changes (its place, its nesting, its colour)
      r_node="$r_node~"
    fi
    # fields 21-25 (issue #2431) → one `left|band|ts|model|effort` (issue #2717)
    r_ctx="$r_cl|$r_cb|$r_ct|$r_cm|$r_ce"; [ "$r_ctx" = '||||' ] && r_ctx=''
    # field 29 (issue #3377): the session's pool tokens today rides the same
    # field as a sixth part — only when the hub recorded any, so a row without
    # is byte for byte as before
    case "$r_tok" in ''|*[!0-9]*) ;; *) r_ctx="${r_ctx:-||||}|$r_tok" ;; esac
    # field 30 (issue #3517): pinned on its own machine (the node's @pin) — the
    # row's @pin, so it joins the 置顶 group here as a local pinned row does
    [ "$r_pin" = 1 ] || r_pin=''
    _rrows+=("$r_wid$US$r_node$US$r_iss$US$r_repo$US$r_state$US$r_agent$US$r_name$US$r_orig$US$r_needs$US$r_born$US$r_cfg$US$r_ttl$US$r_reap$US$r_epic$US$r_bf$US$r_akind$US$r_atext$US$r_ctx$US$r_pin$US$r_activity")
  done < "$G/remote_$FLEET_SESSION"
  for _rr in ${_rrows[@]+"${_rrows[@]}"}; do
    IFS=$US read -r r_wid r_node r_iss r_repo r_state r_agent r_name r_orig r_needs r_born r_cfg r_ttl r_reap r_epic r_bf r_akind r_atext r_ctx r_pin r_activity <<< "$_rr"
    _rn=$((_rn + 1)); _rno=''; [ -n "$r_repo" ] || _rno=1   # no repo = @norepo
    _rexp=''; case "$_rexpd" in *$'\n'"${r_wid#wid:}"$'\n'*) _rexp=1 ;; esac
    RLIST+="$FLEET_SESSION$US$_rn$US$r_name$US$US$r_state$US$US$r_wid$US$r_iss$US$r_orig$US$US$r_agent$US${r_node:-?}$US$r_needs$US$_rexp$US${r_pin:+1}$US$US$US$US$US$r_repo$US$_rno$US$US$US$US$US$r_born$US$r_cfg$US$r_ttl$US$r_reap$US$r_epic$US$r_bf$US$r_akind$US$r_atext$US$r_ctx$US$US$US$US$r_activity"$'\n'
  done
  unset _rrows _rr _rexpd _rexp _cfids _cf _cw
  WLIST="$RLIST$WLIST"
  if [ "$HUBSRC" = 1 ] && [ "$_rstale" != 1 ]; then
    # the hub source (#1480): of this fleet's own lines keep the windows the cache
    # names, the panels (they carry @repo_fold), the sidebar's own window and any
    # pinned / `@norepo` window (#1643, below); a remote line passes, another
    # session's line is pass B's to skip. Not while
    # the hub is silent (#1483): then every one of this fleet's own lines stays,
    # as on the local source — the cache cannot say which windows exist NOW.
    _hl=''
    while IFS= read -r _ln; do
      [ -n "$_ln" ] || continue
      case "$_ln" in "$FLEET_SESSION$US"*) ;; *) _hl+="$_ln"$'\n'; continue ;; esac
      # WFMT fields 3 (name), 7 (window id), 15 (@pin), 21 (@norepo)
      IFS=$US read -r _ _ _nm _ _ _ _w _ _ _ _ _ _ _ _pin _ _ _ _ _ _no _ <<< "$_ln"
      case "$_nm" in dash|plan|backlog|home) _hl+="$_ln"$'\n'; continue ;; esac
      case "$_w" in wid:*) _hl+="$_ln"$'\n'; continue ;; esac
      case "$_lwids" in *" $_w "*) _hl+="$_ln"$'\n'; continue ;; esac
      # a pinned or a no-repo window stays (issue #1643): the hub never lists one
      # — a `@norepo` session has no worker_id to report, and a pin is this
      # machine's own mark — so on the hub source the pinned guide (#1169) and
      # every `@norepo` session vanished from their own sidebar with the switch
      if [ "$_pin" = 1 ] || [ "$_no" = 1 ]; then _hl+="$_ln"$'\n'; continue; fi
      [ -n "${FLEET_SIDEBAR_CURRENT:-}" ] && [ "$_w" = "$FLEET_SIDEBAR_CURRENT" ] && _hl+="$_ln"$'\n'
    done <<< "$WLIST"
    WLIST=$_hl; unset _hl _ln _nm _w _pin _no
  fi
  unset _lwids
fi

# pass A — KEYTAB: one `<key>\t<rk>\t<seg>\t<pin>\t<exp>\t<rgrp>\t<origin>` line
# per addressable window (<seg>: its sort-path segment, seg_v — issue #1750),
# the parent-resolution table for the spawn-provenance
# grouping (#503), the pin bit a child inherits from its parent (#623), the
# @expand fold bit its children are hidden by, the subtree progress each parent
# row reports (#624), and the repo group a cross-repo child follows its root into
# (#1031). @origin stays LAST:
# pass B peels the row with `${x#*\t}`, so only the final field may contain no tab.
# The `_` placeholders after @worktree (@cc_agent since #547, @wid since #566)
# are load-bearing: `read` gives the LAST name all remaining fields, so without
# them $wt arrived as `<path><US><agent><US><handle>` and okey_v's strict
# `scratch-<digits>` test could never match a @worktree-stamped scratch — the
# #529 blind spot, reopened in pass A only (pass B reads every field by name).
# $pin (#623) is named for the same reason: this pass needs it; so are @repo/
# @norepo (#792), which trail WFMT, with a `_` to swallow the empty field, and
# @repo_fold (#1037) last — the session's folded repo groups, one value on every
# line of this fleet, taken off the first (panels included: a fleet whose only
# windows are panels still draws its `(0)` headings, folded or not).
KEYTAB=''; RFOLD=''; UNFIN=$'\n'
# The issue titles this frame needs (issue #1921, --rows only): a local row's
# (repo, #issue) key, looked up once below in its repo's issue cache.
ITWANT=''; ISLUGS=' '; DRIVEN=' '
while IFS=$US read -r sess idx name path state _ rwid iss origin wt _ _ nsub exp pin _ _ _ _ wrepo wnorepo _ rfold wloop _ wborn _ _ _ wepic _ _ _ _ _ _ _ wactivity _; do
  [ -z "$name" ] && continue
  [ -n "${FLEET_SESSION:-}" ] && [ "$sess" != "$FLEET_SESSION" ] && continue
  RFOLD=$rfold
  case "$name" in dash|plan|backlog|home) continue;; esac
  rgrp_v "$wrepo" "$wnorepo"
  # Another machine's row too (issue #4225): its title stays the hub's, but
  # whether its issue is still open (the 已结束 rule below) is this cache's word.
  if [ "$SIDEBAR" = 1 ]; then
    case "$iss" in ''|*[!0-9]*) ;; *)
      cslug_v "$wrepo" "$wnorepo"
      [ -n "$rslug" ] && { ITWANT+="$rslug"$'\t#'"$iss"$'\n'
                           case "$ISLUGS" in *" $rslug "*) ;; *) ISLUGS+="$rslug " ;; esac; } ;;
    esac
  fi
  # A window still wearing an EPIC (issue #1916): its batch has a row of its own,
  # so no 「没人在跑」 row is drawn for it (ESTALE below).
  [ -n "$wepic" ] && DRIVEN+="${wepic%%:*} "
  # An EPIC driver's row (issue #1958) is named after its parent issue: that
  # title too, from the EPIC's own repo's cache — in the hub list as well.
  # A remote driver's too (issue #2355): its node's title cell may be empty.
  if [ -n "$wepic" ] && epic_ref_v "$wepic" && [ -n "$eslug" ]; then
    ITWANT+="$eslug"$'\t#'"$en"$'\n'
    case "$ISLUGS" in *" $eslug "*) ;; *) ISLUGS+="$eslug " ;; esac
  fi
  okp_v "$wrepo" "$wnorepo"
  okey_v "$iss" "$wt" "$path"
  # A remote row: its worker_id (#1423). The row's id is `wid:<worker_id>`, its
  # origin the parent's `<worker_id>` bare — stripping the prefix HERE is what
  # makes the two spellings meet, so the origin slot stays bare (issue #1698:
  # a `wid:` added to it would match no KEYTAB key and flatten every chain).
  case "$rwid" in wid:*) okey=${rwid#wid:} ;; esac
  [ -z "$okey" ] && continue
  state_v "$state" "$nsub"; pin_v "$pin"; exp_v "$exp"; seg_v "$rk" "$idx" "$wborn" "$rwid" "$wactivity"
  KEYTAB+="$okey"$'\t'"$rk"$'\t'"$seg"$'\t'"$pin"$'\t'"$exp"$'\t'"$rgrp"$'\t'"$origin"$'\n'
  # rank 1 is "quiet", not "finished" (issue #1331): an exited window and a
  # `done` window whose @loop still holds a pending round sort with done, but only a done window with NO Loop counts toward its parent's k/N.
  [ "$rk" = 1 ] && { [ "$state" != 'done' ] || loop_live_v "$wloop"; } && UNFIN+="$okey"$'\n'
done <<< "$WLIST"

# THE BATCHES NOBODY DRIVES (issue #1916, sidebar only). A heartbeat mark
# (epic-running.d/<slug>-<N>, fleet-epic-heartbeat.sh) gone stale while its EPIC
# is still OPEN — on the collector's open-issue list, looked up in the title
# haystack below, so a closed EPIC or an unread repo draws nothing — and no window
# wearing its @epic (DRIVEN): the loop that drove it stopped. THIS machine's marks
# are read here with builtins only (the frame forks nothing for them); another
# machine's come from its node, off the hub cache's epicstale_<sess>
# (fleet-hub-sessions.sh). Each becomes ONE grey row at the top of its repo's
# group, `#<N> <title>` badged 没人在跑, keyed `epicstale:<ref>[@<machine>]` — a tap
# asks to reopen its driver (fleet_view.py). No stale mark ⇒ not one line more.
ESTALE=''                       # ref US machine US age US slug US N, one a line
if [ "$SIDEBAR" = 1 ] && [ -d "$FLEET_CONF_DIR/global/epic-running.d" ]; then
  for _ef in "$FLEET_CONF_DIR/global/epic-running.d/"*; do
    [ -f "$_ef" ] || continue
    case "$_ef" in *.tmp.*) continue ;; esac
    _ee='' _et='' _en='' _er=''
    while IFS= read -r _l || [ -n "$_l" ]; do
      case "$_l" in 'epoch: '*) _ee=${_l#epoch: } ;; 'ttl: '*) _et=${_l#ttl: } ;;
                    'epic: '*) _en=${_l#epic: } ;; 'repo: '*) _er=${_l#repo: } ;; esac
    done < "$_ef"
    case "$_ee:$_en" in *[!0-9:]*|:*|*:) continue ;; esac   # a bare touch: a hand hold, never stale here
    case "$_et" in ''|*[!0-9]*|0) _et=${FLEET_EPIC_RUNNING_TTL:-2700} ;; esac
    case "$_er" in */*) ;; *) continue ;; esac
    case "$_er" in *[!A-Za-z0-9/._-]*) continue ;; esac
    [ $(( NOW - _ee )) -ge "$_et" ] || continue
    case "$DRIVEN" in *" $_er#$_en "*) continue ;; esac
    _es=${_ef##*/}; _es=${_es%-"$_en"}
    ESTALE+="$_er#$_en$US$US$(( NOW - _ee ))$US$_es$US$_en"$'\n'
    ITWANT+="$_es"$'\t#'"$_en"$'\n'
    case "$ISLUGS" in *" $_es "*) ;; *) ISLUGS+="$_es " ;; esac
  done
fi

# The issue-title haystack (issue #1921): one awk over each on-screen repo's
# issue cache, narrowed to the keys pass A collected, `<key>\t<title>` a line. The cache line
# is `milestone\t#num\tassignee\ttitle`. No issue row on screen ⇒ no fork.
ITTL=$'\n'; ITOK=' '
if [ -n "$ITWANT" ]; then
  ITFILES=()
  # ITOK (issue #4225): the repos whose open-issue list was read — only there
  # does «not on the list» mean the issue is closed
  for _s in $ISLUGS; do
    [ -f "$FLEET_C/fleets/$_s/issues" ] && ITOK+="$_s "
    [ -s "$FLEET_C/fleets/$_s/issues" ] && ITFILES+=("$FLEET_C/fleets/$_s/issues")
  done
  if [ "${#ITFILES[@]}" -gt 0 ]; then
    # …and per repo one `=<slug>\t<lowest #>\t<rows>` line (issue #4225): the
    # list is the newest 300 open issues, so a number missing from a FULL list
    # is closed only when it is newer than the oldest one listed
    ITTL=$'\n'$(ITWANT="$ITWANT" exec awk -F'\t' '
      BEGIN { n = split(ENVIRON["ITWANT"], a, "\n"); for (i = 1; i <= n; i++) if (a[i] != "") want[a[i]] = 1 }
      { d = FILENAME; sub(/\/issues$/, "", d); sub(/.*\//, "", d); k = d "\t" $2
        num = $2; sub(/^#/, "", num); num += 0; cnt[d]++
        if (!(d in lo) || num < lo[d]) lo[d] = num
        if (!(k in want)) next
        t = $0; sub(/^[^\t]*\t[^\t]*\t[^\t]*\t/, "", t); gsub(/[\t\r\037]/, " ", t)
        if (t != "") print k "\t" t }
      END { for (d in cnt) print "=" d "\t" lo[d] "\t" cnt[d] }' ${ITFILES[@]+"${ITFILES[@]}"} 2>/dev/null)$'\n'
  fi
fi

# chain walk (issues #503/#623/#624, real depth since #1328): walk a parent KEY up
# to the ultimate LIVE root, collecting EVERY live ancestor on the way, so a
# grandchild nests under its real parent (not beside it under the root), each
# level folds on its own, and each level counts its own subtree.
# Sets, all as globals (no subshells — this runs per row at 4Hz):
#   ANC=n     ancestors found; A{K,I,P,E,G}[0..n-1] = key/seg/@pin/@expand/
#             repo group, [0] the parent, [n-1] the topmost one found
#   $croot    the root's key (= AK[n-1]); EMPTY ⇒ the chain is broken (a window
#             in it closed and the ledger does not know its parent, or it ran
#             past CHAIN_MAX hops) — an ORPHAN, which
#             sorts under the 9:99999 sink sentinel, still nested under whatever
#             of its chain IS live
#   $crootpin the root's @pin (0 if none); its @expand / repo group are
#             AE/AG[ANC-1]
#   $cpnlvl   level (index into A*) of the NEAREST pinned ancestor; '' if none.
#             Self is not considered here — the caller checks its own @pin first,
#             so a pinned row is always its own pin root (#623's rule, unchanged).
# Factored out of the render loop in #624 so the progress count and the grouping
# can never disagree about who a row belongs to: one walker for sort, fold,
# caret, pin, badge and the repo group (#1031).
# CHAIN_MAX bounds a cycle in @origin; depth DISPLAYS at most DEPTH_MAX levels
# (the indent stops growing), but the sort key keeps the whole path, so a
# deeper subtree still stays contiguous.
# A key NOT on this dash is a reaped window (issue #1352): before calling the chain
# broken, the walk asks the child-report ledger who that key's parent was
# (fleet_origin_map) and climbs on through it, so a grandchild whose middle window
# was reaped nests under the nearest LIVE ancestor — at the depth of the live
# levels only, no label. The skipped hop adds no A* entry. Only a key the ledger
# does not know (hub-spawned, cross-fleet, never reported) still breaks the chain.
# The map is read ONCE a frame, and only when some chain actually broke — and
# only the part of it this frame can reach (issue #1530): every key that gets
# here is a window's @origin (KEYTAB's last field, which both chain_v callers
# pass) or a parent climbed to from one through the map, so one awk walks those
# seeds up the map (≤ CHAIN_MAX hops, the bare-key fallback below included) and
# keeps just the lines it touched. The lookup below is unchanged; it is the
# string it scans that shrinks. A `${OMAP#*…}` scan of the whole 715-line ledger
# took ~160 ms on bash 3.2, 35 lookups a frame — 5.7 s of a 5.8 s sidebar.
CHAIN_MAX=16; DEPTH_MAX=4
AK=(); AI=(); AP=(); AE=(); AG=()
OMAP=''; OMAP_LOADED=0
lparent_v() { lpar=''
  if [ "$OMAP_LOADED" = 0 ]; then
    OMAP_LOADED=1
    local f
    [ -n "${FLEET_SESSION:-}" ] && f=$(fleet_origin_map "$FLEET_SESSION") \
      && [ -s "$f" ] && OMAP=$'\n'$(exec awk -F '\t' -v CM="$CHAIN_MAX" '
        FILENAME == "-" { if (NF >= 7 && $7 != "") s[$7] = 1; next }
        !($1 in m) { m[$1] = $2 }
        END {
          for (k in s) for (h = 0; h < CM; h++) {
            if (k in m) j = k
            else { b = k; sub(/^[^:]*:/, "", b); if (b == k || !(b in m)) break; j = b }
            if (!(j in o)) { o[j] = 1; print j "\t" m[j] }
            k = m[j]
          }
        }' - "$f" <<< "$KEYTAB")$'\n'
  fi
  [ -n "$OMAP" ] || return 1
  local m=${OMAP#*$'\n'"$1"$'\t'}
  if [ "$m" = "$OMAP" ] && [ "${1#*:}" != "$1" ]; then m=${OMAP#*$'\n'"${1#*:}"$'\t'}; fi
  [ "$m" = "$OMAP" ] && return 1
  lpar=${m%%$'\n'*}
  [ -n "$lpar" ]
}
chain_v() { croot=''; crootpin=0; cpnlvl=''; ANC=0
  local cur="$1" t m prow prest porig hop=0
  t=$'\n'"$KEYTAB"
  while [ "$ANC" -lt "$CHAIN_MAX" ] && [ "$hop" -lt "$CHAIN_MAX" ]; do
    hop=$((hop+1))
    m=${t#*$'\n'"$cur"$'\t'}
    if [ "$m" = "$t" ]; then                                 # not on this dash:
      lparent_v "$cur" || return                             # unknown ⇒ broken
      case "$lpar" in issue-*|scratch-*|*:issue-*|*:scratch-*) cur=$lpar; continue ;; esac
      return
    fi
    prow=${m%%$'\n'*}
    AK[ANC]=$cur
    prest=${prow#*$'\t'}                                      # (the rank: KIDTAB's)
    AI[ANC]=${prest%%$'\t'*}; prest=${prest#*$'\t'}
    AP[ANC]=${prest%%$'\t'*}; prest=${prest#*$'\t'}
    AE[ANC]=${prest%%$'\t'*}; prest=${prest#*$'\t'}
    AG[ANC]=${prest%%$'\t'*}; porig=${prest#*$'\t'}
    [ "${AP[ANC]}" = 1 ] && [ -z "$cpnlvl" ] && cpnlvl=$ANC
    ANC=$((ANC+1))
    case "$porig" in
      issue-*|scratch-*|*:issue-*|*:scratch-*|*/issue-*|*/scratch-*) cur=$porig ;;   # a child too — keep climbing
      *) croot=$cur; crootpin=${AP[ANC-1]}
         return ;;                                            # hub/bridge/none: the root
    esac
  done
}

# pass A2 — KIDTAB: one `\n<ancestor-key>\t<rk>\n` record per (window, live
# ancestor) pair, so EVERY row that spawned work reports its OWN subtree's
# progress (issue #624; per level since #1328): a grandchild counts toward its
# parent AND its grandparent, so the root's badge still sums the whole tree and
# a middle row's badge describes exactly the block indented beneath it. The
# attribution is chain_v's, the same walker the nesting sorts by. A window whose
# parent closed counts toward nobody (it has no live ancestor to count toward).
# Each record carries its OWN leading AND trailing newline: the counting
# substitutions in pass B replace non-overlapping matches, so records sharing one
# separator newline would count `\nA\t1\n` twice in a row as ONE.
KIDTAB=''
while IFS=$'\t' read -r kkey krk _ _ _ _ korig; do
  case "$korig" in issue-*|scratch-*|*:issue-*|*:scratch-*|*/issue-*|*/scratch-*) ;; *) continue ;; esac
  # quiet-but-unfinished (#1331): `1L` still counts toward the total, never the k
  case "$UNFIN" in *$'\n'"$kkey"$'\n'*) krk=1L ;; esac
  chain_v "$korig"
  _i=0
  while [ "$_i" -lt "$ANC" ]; do KIDTAB+=$'\n'"${AK[_i]}"$'\t'"$krk"$'\n'; _i=$((_i+1)); done
done <<< "$KEYTAB"

# RGFOLD[g]=1 — the repo groups this frame draws FOLDED (issue #1037): @repo_fold
# is the space-separated slugs of the folded groups (a repo's fleet_slug, `none`
# for the no-repo group), set by the dash's ←/→ on a heading (gone, #4902) and
# UNSET once the last one opens — so a fleet nobody folded reads exactly as
# before. Resolved through RGRPMAP once a frame; a slug the fleet no longer
# hosts resolves to nothing and folds nothing. Only a grouping frame has
# headings to fold, so a one-repo fleet never reads it (RGRP=0).
RGFOLD=()
# The 置顶 group (issue #1170) folds through the same option, as the token `pin`
# (a repo slug is always `owner-name`, so it can never collide) — in a one-repo
# fleet too, where it is the only heading there is.
PGRP=-2; PINCNT=0; PINFOLD=0
# The 已结束 group (issue #2565): a root that is done or exited and carries no
# issue — a home / scratch session whose work is over — leaves its repo group for
# ONE group at the very FOOT, headed `已结束 (n)`. It is the one heading folded BY
# DEFAULT: the list shows what is alive, and → opens the rest. So its bit has the
# opposite polarity — the token `ended:open` (a slug never holds a `:`) in
# @repo_fold says it is OPEN; absent ⇒ folded. EGRP sorts below every repo group.
EGRP=999999; ENDCNT=0; ENDFOLD=1
case " $RFOLD " in *' pin '*) PINFOLD=1 ;; esac
case " $RFOLD " in *' ended:open '*) ENDFOLD=0 ;; esac
if [ "$RGRP" = 1 ] && [ -n "$RFOLD" ]; then
  for _s in $RFOLD; do
    if [ "$_s" = none ]; then RGFOLD[RNREPO + 1]=1
    else
      _g=${RGRPMAP#*$'\n'"$_s"$'\t'}
      [ "$_g" = "$RGRPMAP" ] || RGFOLD[${_g%%$'\n'*}]=1
    fi
  done
fi

buf=""
# 配置旧 (issue #1783): the fingerprint a fresh session would get NOW, read once a
# frame — every row below is a compare against it, no fork.
fleet_cfg_expected_load; fleet_cfg_broken_load
while IFS=$US read -r sess idx name path state state_ts wid iss origin wt agent hnd nsub exp pin qwait reap_due reap_seen reap_stamp wrepo wnorepo _ _ wloop wtitle wborn wcfg wittl wreap wepic wbf wakind wask wctx wman _ wtask wactivity _; do
  [ -z "$name" ] && continue
  # A local window's title slot is its @task_line (issue #2359): the first
  # sentence of a session bound to no issue, the title's fallback below.
  wtl=''; case "$wid" in wid:*) ;; *) wtl=$wittl; wittl='' ;; esac
  epic_v "$wepic" "$wid" "$wittl"
  # Is this session's configuration the one it would get now? A local row
  # compares its @agent_cfg (fleet_cfg_state); a row on another machine carries
  # that machine's own verdict (the hub cache's `cfg`, judged there against ITS
  # expected file). broken | stale | renew | ok | unknown — stale draws 配置旧, renew
  # 待换新 (issue #1895: the same configuration on an older fleet version), broken a
  # red 会坏·需重开 (issue #2076: its start names something the install no longer
  # has — fleet_cfg_broken_load's list, written by fleet-oldcfg-check.sh --sweep).
  case "$wid" in
    wid:*) case "$wcfg" in broken|stale|renew|ok) cfgst=$wcfg ;; *) cfgst=unknown ;; esac ;;
    *)     case "$wcfg" in */*) wver=${wcfg#*/}; wcfg=${wcfg%%/*} ;; *) wver='' ;; esac
           fleet_cfg_state "$agent" "$wcfg" "$wver" "$sess" "$wid"; cfgst=$FCFG_STATE ;;
  esac
  cfgf=''; [ "$cfgst" = unknown ] || cfgf="$US$cfgst"
  # The session's issue title (issue #1921): a row on another machine carries its
  # node's (the hub cache's `title`); a local one is looked up in ITTL above.
  # Only the sidebar emits it — field 14, after cfg (an empty field 13 when cfg is
  # unknown) — and only when there is one, so a row without is byte for byte as
  # before.
  if [ "$SIDEBAR" = 1 ]; then
    case "$wid" in
      wid:*) ;;
      *) wittl=$ettl                                  # an EPIC row: its title (#1958)
         case "$iss" in ''|*[!0-9]*) ;; *)
           _ik=''
           cslug_v "$wrepo" "$wnorepo"; [ -n "$rslug" ] && _ik="$rslug"$'\t#'"$iss"
           if [ -n "$_ik" ]; then
             case "$ITTL" in *$'\n'"$_ik"$'\t'*) wittl=${ITTL#*$'\n'"$_ik"$'\t'}; wittl=${wittl%%$'\n'*} ;; esac
           fi ;;
         esac
         # bound to nothing (issue #2359): its first sentence is what it is about
         [ -z "$wittl" ] && [ -z "$iss" ] && [ -z "$en" ] && wittl=$wtl
         # a name the person gave it (issue #3317): @name_manual, WFMT's last
         # field only while the window still wears it — it beats the issue title
         # in every list that reads this cell (the 看台's ⌘P, the top line). A
         # batch driver keeps its EPIC's title (its theme is read off it).
         [ -n "$wman" ] && [ -z "$en" ] && wittl=${wman//[[:cntrl:]]/} ;;
    esac
    [ -z "$wittl" ] || cfgf="$US${cfgf#"$US"}$US$wittl"
    # field 15 (issue #1902): the session's @reap_policy, the view words it
    # (合并后回收 · 做完就回收 · 常驻 …); fields 13/14 stay, empty, before it. No
    # policy ⇒ no field, so an old window's row is byte for byte as before.
    case "$wreap" in ''|*[!A-Za-z0-9:.+-]*) ;; *)
      _c13=''; [ "$cfgst" = unknown ] || _c13=$cfgst
      cfgf="$US$_c13$US$wittl$US$wreap" ;;
    esac
    # field 16 (issue #2235): `failed` — this session started from the warm pool
    # and its issue could not be filed / bound (an older warm start's
    # @backfill, retired with #4898); the view marks the row 「单子没建上」. Fields 13-15 stay, empty,
    # before it; no mark ⇒ no field, byte for byte as before.
    if [ "$wbf" = failed ]; then
      _c13=''; [ "$cfgst" = unknown ] || _c13=$cfgst
      _c15=$wreap; case "$_c15" in *[!A-Za-z0-9:.+-]*) _c15='' ;; esac
      cfgf="$US$_c13$US$wittl$US$_c15$US$wbf"
    fi
    # fields 17-18 (issue #2538, 「在问你」带原话): what a needs row asks — its
    # kind (permission · question · auth: a remote row's off the hub, a local
    # one's from @claude_needs) and its words (@claude_needs_detail / the hub's
    # status_msg, ≤200). The view puts the start of the words on the row and all
    # of them on the bar. Fields 13-16 stay, empty, before them; nothing asked ⇒
    # no field, byte for byte as before.
    if [ "$state" = needs ] && [ -n "$wask" ]; then
      wask=${wask//[[:cntrl:]]/ }; wask=${wask:0:200}
      case "$wakind" in
        ''|*[!A-Za-z0-9_.+-]*) case "$nsub" in perm) wakind=permission ;; ask) wakind=question ;; auth) wakind=auth ;; *) wakind='' ;; esac ;;
      esac
      _c13=''; [ "$cfgst" = unknown ] || _c13=$cfgst
      _c15=$wreap; case "$_c15" in *[!A-Za-z0-9:.+-]*) _c15='' ;; esac
      _c16=''; [ "$wbf" = failed ] && _c16=failed
      cfgf="$US$_c13$US$wittl$US$_c15$US$_c16$US$wakind$US$wask"
    fi
    # field 19 (issue #2717): the measurement bus, `left|band|ts|model|effort`
    # (#2431's @ctx_left · @ctx_band · @ctx_ts · @model · @effort; a remote row's
    # off the hub cache's fields 21-25) — the client's top line draws it right.
    # Fields 13-18 stay, empty, before it; nothing measured ⇒ no field.
    if [ -n "$wctx" ]; then
      wctx=${wctx//[[:cntrl:]]/}
      _nf=${cfgf//[!$US]/}; _nf=${#_nf}
      while [ "$_nf" -lt 6 ]; do cfgf+=$US; _nf=$((_nf + 1)); done
      cfgf+="$US$wctx"
    fi
  fi
  # strict per-fleet: only windows from the viewing dash's own tmux session.
  # FLEET_SESSION from the caller; unset ⇒ show all (single-fleet).
  [ -n "${FLEET_SESSION:-}" ] && [ "$sess" != "$FLEET_SESSION" ] && continue
  case "$name" in dash|plan|backlog|home) continue;; esac   # panels, not Claude sessions
  NSESS=$((NSESS + 1))                                 # a session row this frame (#998)
  # repo group (issues #793/#974) — the FIRST sort key: the row's OWN group here
  # (rgrp_v); a cross-repo child swaps in its root's once the chain walk below
  # has run (#1031), and the heading's count is taken there. Everything else is
  # group 0, so a one-repo fleet sorts exactly as before.
  rgrp_v "$wrepo" "$wnorepo"; ownrgrp=$rgrp
  # A row on another machine (issues #1423/#1475): @wid carries its machine
  # label — `mac-a`, `mac-a!` once that machine is lost, `mac-b~` when the row came over
  # the shell's direct connection to it (#1488). The label draws DIM at the
  # row's end; a lost row stays where it is, dimmed (issue #1882).
  rnode=''; rlost=''
  case "$wid" in wid:*)
    rnode=${hnd%[!~]}
    case "$hnd" in *!) rlost=1 ;; esac ;;
  esac
  ckey_v "$path"; key=$ckey
  ctxkey="$key"
  case "$agent" in
    codex:*) ctxkey="codex_${sess}_${wid}_${agent#codex:}"; agent=codex ;;
    codex) ctxkey="codex_unknown" ;; # older launcher: unknown, never Claude data
  esac

  state_v "$state" "$nsub"; pin_v "$pin"; exp_v "$exp"
  nmcol=$TX; { [ "$state" = idle ] || [ -z "$state" ]; } && nmcol=$GY
  [ -n "$rlost" ] && nmcol=$GY                        # a lost machine's row dims (#1475)

  # PR cell (issue #4902): the rows read no PR map any more — a session's PR is
  # its hub task record's (T<n>.pr), which ⌘P's row menu reads on demand
  # (fleet_view.py facts). The slot stays, '—', so every reader's columns hold.
  ptxt='—'; pcol=$GY
  cslug_v "$wrepo" "$wnorepo"

  # model + ctx%
  cmodel=''; ctok=''; climit=''
  [ -f "$G/ctx_$ctxkey" ] && { IFS=$'\t' read -r cmodel ctok climit < "$G/ctx_$ctxkey" || :; }
  model_v "$cmodel"
  if [ "$agent" = codex ]; then
    case "$climit" in ''|*[!0-9]*|0) ctok='' ;; *) cwin="$climit" ;; esac
  fi
  pct='·'; pcolr=$GY
  case "$ctok" in
    ''|*[!0-9]*) : ;;
    *) pct=$(( ctok * 100 / cwin ))
       if   [ "$pct" -ge 80 ]; then pcolr=$RD
       elif [ "$pct" -ge 55 ]; then pcolr=$TX; fi
       pct="${pct}%";;
  esac

  # last-activity (issue #228): friendly "time since" from @claude_state_ts (epoch
  # re-stamped by the hooks/spinner/classifier on every state change). fleet_reltime
  # is pure-bash (no fork) so it stays on the hot path; NOW was computed once above.
  # No timestamp yet (a window that never took a turn) → a muted dot.
  fleet_reltime "$state_ts" "$NOW"; act=${reltime_out:-}
  acol=$GY; [ -z "$act" ] && act='·'
  # WHICH `!` this is (issue #1328): the five needs glyphs are one red `!` now,
  # so the kind moves into words — the hub's act cell, the sidebar's selected-row
  # line. @claude_needs is unchanged; only its display moved. The words are
  # the frame's one lookup (UI_needs_<kind>, ui_load above).
  ndet=''
  case "$state" in
    needs)  case "$nsub" in ask|perm|auth|blocked|restore) _nk=$nsub ;; error) _nk=failed ;; *) _nk=other ;; esac ;;
    failed) _nk=failed ;;
    exited) _nk=exited ;;
    *)      _nk='' ;;
  esac
  [ -z "$_nk" ] || eval "ndet=\${UI_needs_$_nk-}"
  # A fresh daemon notice is tied to this exact done turn. Activity invalidates
  # it immediately; a stopped daemon cannot leave a misleading permanent marker.
  if [ "$state" = "done" ] && [ "$reap_stamp" = "$state_ts" ]; then
    case "$reap_due:$reap_seen" in
      # Held (issue #1156): the PR merged/closed but the bound issue is still
      # open, so cleanup will NOT reap — continue the task or close the issue.
      hold:*[!0-9]*|hold:) : ;;
      hold:*) if [ "$reap_seen" -le "$NOW" ] && [ "$((NOW - reap_seen))" -le 180 ]; then
                act='iss open'; acol=$AM
              fi ;;
      *[!0-9:]*|:*|*:) : ;;
      *) if [ "$reap_seen" -le "$NOW" ] && [ "$((NOW - reap_seen))" -le 180 ]; then
           remain=$(( (reap_due - NOW + 59) / 60 )); [ "$remain" -ge 0 ] || remain=0
           act="r${remain}m"; acol=$AM
         fi ;;
    esac
  fi

  # --- internal window handle (issue #566) -----------------------------------
  # Keep @wid for CLI targeting (`reap a1` / `migrate b3`); the list identifies
  # tasks by their user-supplied names. Backfilled here (the render sees every window on
  # every tick) for anything that has none — a window that predates #566, or a
  # spawn whose allocator failed open. fleet_wid_stamp is idempotent + lock-held,
  # so this costs its handful of forks ONCE per window's life, never per tick,
  # and can never hand the same handle to two windows.
  if [ -z "$hnd" ]; then hnd=$(fleet_wid_stamp "$wid" "${FLEET_SESSION:-}") || hnd=''; fi

  # --- the issue cell (issues #529/#566) --------------------------------------
  # ISSUE-ONLY since #566: `#<N>` in GREEN for an issue-bound worker, BLANK for a
  # scratch. Live scratches are identified by their task descriptions.
  # (#502's finding still holds and is still honoured in the LANDED view,
  # where a closed row has no live window and `~<N>` IS its only id — see
  # fleet-history.sh cmd_rows.) The scratch slot number stays findable: it names
  # the worktree dir and still renders in the `↳~76` provenance tag.
  okp_v "$wrepo" "$wnorepo"
  okey_v "$iss" "$wt" "$path"
  # A remote row (issue #1423) is keyed by its worker_id; its machine is $rnode
  # (above), drawn dim at the row's end (#1475).
  case "$wid" in wid:*) okey=${wid#wid:} ;; esac
  issd=''; icol=$GN
  case "$okey" in issue-*|*:issue-*|*/issue-*) issd="#${okey##*issue-}" ;; esac
  # --- spawn provenance (issue #503) -----------------------------------------
  # The hierarchy is said by POSITION alone (issue #1328): a child sorts right
  # under its real parent and indents one level per generation. The old `↳#483` /
  # `↳~12` parent tag — and the `↳autofill` / `↳bridge` source word — are gone:
  # the indent already says the first, and the second was noise on every line.
  # The parent's history is still in /fleet-history.
  #
  # $treed is the fixed 2-cell TREE COLUMN between issue and window (issue #836,
  # 2 cells since #1328): `└ ` a first-level child, ` └` a second, `┊└` third and
  # deeper; a row that owns a subtree swaps its free cell for the fold caret
  # (`▾ ` a root, `└▾`, ` ▾`, `┊▾`). The name keeps all 26 of its cells.
  dname=$name; treed=''
  if [ -n "$en" ]; then
    # An EPIC row (issue #1958) reads as its batch, not its number (issue #2355):
    # the EPIC title's theme (「EPIC: 托管节点：…」 → 托管节点), else the driver's
    # own name when it says something (`EPIC·托管节点` → 托管节点), else `#N`. The
    # number moves to the issue cell — the bar's detail line under a highlight.
    # A driver the heartbeat renamed `<简称>·批次` (issue #2544) reads as that
    # name first: the word its members wear, and the one cell that reaches every
    # machine even when the title does not.
    epic_theme=''
    case "${name##*:}" in
      ?*·批次) epic_theme=${name##*:} ;;
      *) [ -n "$ettl" ] && fleet_epic_theme_v "$ettl" ;;
    esac
    if [ -z "$epic_theme" ]; then
      case "$name" in
        scratch-[0-9]*|issue-[0-9]*|*:scratch-[0-9]*|*:issue-[0-9]*|'') ;;
        *) epic_theme=${name#EPIC·} ;;
      esac
    fi
    dname=${epic_theme:-#$en}
    issd="#$en"
  elif [ "$SIDEBAR" = 1 ]; then
    # A window named only by its number (issue #2355) — `issue-2173`, `scratch-4`
    # (a spawn whose title read missed, a bind, a resume) — shows its issue's
    # title instead: a number says nothing about the work. An unbound one's
    # title is its first sentence (@task_line, issue #2359).
    # A no-repo session (`我的会话`, or an older `norepo-N`) reads
    # `我的会话 · <first sentence>` (EPIC #2563 约定 3) — never its number.
    _nn=${name##*-}; case "$_nn" in ''|*[!0-9]*) _nn='' ;; esac
    case "${name##*:}" in
      issue-*|scratch-*) [ -n "$_nn" ] && [ -n "$wittl" ] && dname=$wittl ;;
      我的会话|norepo) dname="我的会话${wittl:+ · $wittl}" ;;
      我的会话-*|norepo-*) [ -n "$_nn" ] && dname="我的会话${wittl:+ · $wittl}" ;;
    esac
  fi
  # agent tag (issue #547): a window running a non-Claude agent (@cc_agent, stamped
  # by bin/fleet-codex.sh) shows its agent name in the flex span — a Claude window
  # carries no @cc_agent and draws nothing. ASCII only, so the ${#tagd} width math
  # below stays exact.
  agentd=''
  case "$agent" in ''|claude) : ;; *) agentd="${agent//[^A-Za-z0-9_-]/}" ;; esac
  # sort key: the row's PATH (issue #1328) — one segment per live ancestor
  # (seg_v: `<born>:<id>` by default since issue #1750, so siblings keep their
  # newest turn by default; birth order when requested; `<rk>:<idx>` for status,
  # which the rest of this note describes) — one `<rk>:<idx>` segment per live
  # ancestor, root first, then its own, `/`-joined and zero-padded so a plain
  # byte sort puts every subtree contiguously under its parent, siblings in the
  # (rank, idx) order roots have always had. A root's path is its own segment —
  # exactly the old (grk, gidx, depth, rk, idx) order for a one-level tree. A
  # broken chain (a window in it closed) is an ORPHAN: the `9:99999/` sentinel
  # sinks it below every live group, still nested under what IS live of its chain.
  #
  # PIN (issue #623) is a tier ABOVE all of that: `pinned` (0 = pinned, 1 =
  # ordinary) sorts before the path, so a pinned window outranks every unpinned one
  # whatever its status. The bit rides the SAME ancestor chain — pinning a parent
  # takes its children up with it, or the pin strands them as orphans:
  #   • the ultimate live ROOT is pinned → the whole tree is pinned and keeps its
  #     nesting — the everyday case;
  #   • otherwise the nearest pinned ancestor-or-SELF becomes the tree's top for
  #     sorting: its path starts there, so it floats with its own descendants still
  #     nested under it. A row that is its own pin root sheds the └ indent: its
  #     parent is no longer the line above, and indenting under an unrelated row is
  #     a lie.
  seg_v "$rk" "$idx" "$wborn" "$wid" "$wactivity"; gpath=$seg
  depth=0; pinned=1; ANC=0; croot=''; top=0
  if [ "$pin" = 1 ]; then pinned=0
  else
    case "$origin" in
      issue-*|scratch-*|*:issue-*|*:scratch-*|*/issue-*|*/scratch-*)   # `/`: a remote worker_id (#1423)
        chain_v "$origin"
        top=$ANC                               # levels kept above this row
        if [ "$crootpin" = 1 ]; then pinned=0
        elif [ -n "$cpnlvl" ]; then pinned=0; top=$((cpnlvl + 1)); fi
        depth=$top
        _i=0
        while [ "$_i" -lt "$top" ]; do
          gpath="${AI[_i]}/$gpath"; _i=$((_i+1))
        done
        [ "$pinned" = 1 ] && [ -z "$croot" ] && gpath="9:99999/$gpath" ;;
    esac
  fi
  # --- subtree progress (issue #624) ------------------------------------------
  # A row that SPAWNED work reports its subtree: `3/5` = 3 of its 5 descendants
  # done — at EVERY level (issue #1328), counted off KIDTAB with the fork-free
  # length-delta idiom (one substitution per figure, no subshell) so the 4Hz hot
  # path keeps its exec budget. Just the two numbers: the old trailing `✓` was
  # there on every parent whatever its state, and the loud `· 1!` is gone too — a
  # child that needs you is the red `!` on its OWN row, which no fold hides.
  # A row with no children draws NOTHING — the dash's quiet layer must not grow a
  # badge on every line.
  kidd=''; carg=''
  if [ -n "$okey" ]; then
    kn=$'\n'"$okey"$'\t'; kt=${KIDTAB//"$kn"/}
    ktot=$(( (${#KIDTAB} - ${#kt}) / ${#kn} ))
    if [ "$ktot" -gt 0 ]; then
      kn=$'\n'"$okey"$'\t1'$'\n'; kt=${KIDTAB//"$kn"/}    # rk 1 = done
      kdone=$(( (${#KIDTAB} - ${#kt}) / ${#kn} ))
      kidd="$kdone/$ktot"
      # fold caret — ONLY on a row that has a subtree, so the quiet layer still
      # doesn't grow a mark on every line. It reads this row's OWN @expand,
      # because this row is the one ←/→ toggles; every row the fold above can hide
      # renders under such a row.
      if [ "$exp" = 1 ]; then carg='▾'; else carg='▸'; fi
    fi
  fi
  [ -n "$ebadge" ] && kidd=$ebadge                    # an EPIC row: landed/members (#1958)
  # An EPIC member nested under its batch (issue #2355): its window name's
  # `<简称>·` prefix is the parent row's word already — the flat list, the window
  # name and ⌘P keep it. Only a short prefix is one of ours (4 CJK glyphs are
  # 12 bytes where the locale counts bytes, 4 where it counts characters).
  # A driver's own `<简称>·批次` (issue #2544) is its whole word, never a prefix.
  if [ "$depth" -gt 0 ] && [ "$dname" = "$name" ] && [ -z "$en" ]; then
    case "$name" in ?*·?*) _np=${name%%·*}
      [ "${#_np}" -le 12 ] && dname=${name#*·} ;; esac
  fi
  # --- @title_info: the worker pane's header line (issue #1377) --------------
  # What the sidebar's selected-row line used to say, moved to where there is
  # room: the worker pane's top border (conf/tmux-attention.conf reads
  # #{@title_info} and nothing else). Plain text, ` · `-joined, most important
  # first so a narrow pane truncates the tail: subtree k/N, why a ↻ waits, the
  # Loop's next round, which `!`, the parent. Computed HERE — before the folds —
  # so a folded row's header stays current; written only when it changed, and
  # UNSET when every segment is empty, so a lone worker's header is byte for byte
  # the old ` name #issue `. Parent = @origin as stamped (#1352's nearest-live
  # ancestor replaces it when that lands).
  tinfo=''
  [ -n "$kidd" ] && tinfo="$UI_title_kids $kidd"
  if [ "$state" = looping ]; then
    case ",$nsub," in *,children,*) tinfo="${tinfo:+$tinfo · }$UI_wait_children" ;; esac
    case ",$nsub," in *,bg,*) tinfo="${tinfo:+$tinfo · }$UI_wait_bg" ;; esac
  fi
  # …but never on a row that waits on its person (issue #2958): a question asked
  # from inside a /loop wake is the row's news, not the round after it.
  _lp=0; [ "$state" != needs ] && loop_live_v "$wloop" && _lp=1
  [ "$state" = looping ] && case ",$nsub," in *,loop,*) _lp=1 ;; esac
  if [ "$_lp" = 1 ]; then
    _ln=''
    case "$wloop" in *next=*) _ln=${wloop#*next=}; _ln=${_ln%% *} ;; esac
    case "$_ln:$TZOFF" in
      *[!0-9:-]*|:*|*:)
         tinfo="${tinfo:+$tinfo · }$UI_title_loop" ;;
      *) _ln=$(( (_ln + TZOFF) % 86400 )); [ "$_ln" -lt 0 ] && _ln=$((_ln + 86400))
         printf -v _ln "$UI_title_loop_fmt" $((_ln / 3600)) $((_ln % 3600 / 60))
         tinfo="${tinfo:+$tinfo · }$_ln" ;;
    esac
  fi
  if [ -n "$ndet" ]; then
    if [ "$_nk" = other ]; then tinfo="${tinfo:+$tinfo · }$ndet"
    else
      tinfo="${tinfo:+$tinfo · }$UI_title_needs$ndet"
    fi
  fi
  case "$origin" in
    issue-*|scratch-*|*:issue-*|*:scratch-*)
      _po=${origin##*:}; case "$_po" in issue-*) _po="#${_po#issue-}" ;; esac
      tinfo="${tinfo:+$tinfo · }$UI_title_parent $_po" ;;
  esac
  if [ "$tinfo" != "$wtitle" ] && [ -z "$rnode" ]; then
    if [ -n "$tinfo" ]; then tmux set-option -wq -t "$wid" @title_info "$tinfo" 2>/dev/null
    else tmux set-option -wqu -t "$wid" @title_info 2>/dev/null; fi
  fi
  # --- the 置顶 group: every pinned row, above every repo group (issue #1170) ---
  # A row in the pin tier (`pinned`=0 — it carries @pin, or floats with a pinned
  # ancestor) leaves its repo group for ONE group at the very top, headed
  # `置顶 (n)` and closed by a thin rule, so the tier is said by WHERE the row
  # sits, never by a mark on it. Its group key is PGRP (-2), below every repo
  # group and the empty-state hint (-1), and the only negative one a row ever
  # gets — which is why the fold test below never indexes RGFOLD with it. Its
  # rows do not count toward their repo heading: `(n)` is still the rows that
  # render under it. In a 2+ repo fleet the heading above no longer names a
  # repo, so a pinned row wears its repo tag — #1031's rule, applied as written.
  # --- repo group: a child FOLLOWS ITS PARENT (issue #1031) ---------------------
  # A nested row renders in the repo group of the top of the tree it renders in
  # — the same attribution the sort, fold, caret and badge take off chain_v — or
  # it would land in its own repo's group with a `└` under an unrelated row,
  # folded away by a caret that sits in another group. Where the group is not the
  # row's own, a short repo tag says so — the heading above no longer names its
  # repo. Counted HERE, once the group is resolved and still BEFORE the fold
  # filter, so a heading's `(n)` is the rows that render under it, a collapsed
  # parent's hidden ones too.
  # --- the 已结束 group (issue #2565) -------------------------------------------
  # A root (depth 0, unpinned) that is done or exited, with no issue and no
  # subtree of its own, renders at the foot under `已结束 (n)` — folded by
  # default. A pin wins (the 置顶 group is the operator's own word); a row with
  # children keeps its place so its subtree is never split across two groups.
  # Like a pinned row it wears its repo tag where the heading names none.
  # Only a session that is OVER (issue #3444): `exited`, or `done` with nothing
  # but the idle reaper's word on it — no policy, or `done[:dur]`. A done session
  # whose person chose another (`keep`, `at:…`, `loop-end`, `merged…`) is alive,
  # waiting on them: a no-repo home session kept with `keep` went quiet after
  # every reopen and vanished from `fleet ls` and ⌘P while it ran on.
  # And only once its idle window has run out (issue #3496): `done` is the end
  # of a TURN — a session that just answered its person is waiting on them, the
  # reaper's own clock (`done:<dur>`, else fleet_reap_policy.DONE_DEFAULT 15m)
  # has not run. Drills 35–38: a newcomer's first session went `done` after its
  # first reply and dropped out of `fleet ls` at once. No state stamp = as before.
  # A root bound to an issue is over too (issue #4225) once its issue is closed
  # (off this repo's open-issue list — ITOK: only a list that was read says so)
  # and its last state (done / exited) older
  # than the 刚落地 window (FLEET_VIEW_LANDED_SECS, 24 h) — unless its person
  # chose to keep it (keep · at:… · loop-end). The sidebar, `fleet ls` and ⌘P
  # read this one mark.
  repod=''; ended=0
  # The rows carry no PR any more (issue #4902), so the closed issue alone says it.
  if [ "$pinned" = 1 ] && [ "$depth" = 0 ] && [ -n "$iss" ] && [ -z "$carg" ] && [ "$SIDEBAR" = 1 ]; then
    case "$state:$wreap" in
      *:keep|*:at:*|*:loop-end) ;;
      done:*|exited:*)
        case "$ITOK" in *" $rslug "*)
          case "$ITTL" in *$'\n'"$rslug"$'\t#'"$iss"$'\t'*) ;; *)
            _lo=0 _cnt=0
            case "$ITTL" in *$'\n='"$rslug"$'\t'*)
              _lo=${ITTL#*$'\n='"$rslug"$'\t'}; _lo=${_lo%%$'\n'*}
              _cnt=${_lo#*$'\t'}; _lo=${_lo%%$'\t'*} ;;
            esac
            case "$_lo:$_cnt" in *[!0-9:]*|:*|*:) _lo=0 _cnt=0 ;; esac
            _ls=${FLEET_VIEW_LANDED_SECS:-86400}; case "$_ls" in ''|*[!0-9]*) _ls=86400 ;; esac
            if [ "$_cnt" -lt 300 ] || [ "$iss" -gt "$_lo" ]; then
              case "$state_ts" in ''|*[!0-9]*) ;; *)
                [ "$state_ts" -gt 0 ] && [ $(( NOW - state_ts )) -ge "$_ls" ] && ended=1 ;;
              esac
            fi ;;
          esac ;;
        esac ;;
    esac
  fi
  if [ "$pinned" = 1 ] && [ "$depth" = 0 ] && [ -z "$iss" ] && [ -z "$carg" ]; then
    case "$state" in
      exited) ended=1 ;;
      done) case "$wreap" in ''|done|done:*) ended=1 ;; esac
            if [ "$ended" = 1 ]; then
              _idle=900 _d=${wreap#done:}
              case "$wreap" in done:*)
                case "$_d" in
                  *[0-9]s|*[0-9]) _idle=${_d%s} ;;
                  *[0-9]m) _idle=$(( ${_d%m} * 60 )) ;;
                  *[0-9]h) _idle=$(( ${_d%h} * 3600 )) ;;
                  *[0-9]d) _idle=$(( ${_d%d} * 86400 )) ;;
                esac ;;
              esac
              case "$_idle:$state_ts" in *[!0-9:]*|*:|:*) ;; *)
                [ "$state_ts" -gt 0 ] && [ $(( NOW - state_ts )) -lt "$_idle" ] && ended=0 ;;
              esac
            fi ;;
    esac
  fi
  if [ "$pinned" = 0 ]; then
    rgrp=$PGRP; PINCNT=$((PINCNT + 1))
    [ "$RGRP" = 1 ] && repod=${RGTAG[ownrgrp]-}
  elif [ "$ended" = 1 ]; then
    rgrp=$EGRP; ENDCNT=$((ENDCNT + 1))
    [ "$RGRP" = 1 ] && repod=${RGTAG[ownrgrp]-}
  elif [ "$RGRP" = 1 ]; then
    [ "$depth" -gt 0 ] && rgrp=${AG[depth-1]}
    [ "$rgrp" != "$ownrgrp" ] && repod=${RGTAG[ownrgrp]-}
    RGCNT[rgrp]=$(( ${RGCNT[rgrp]:-0} + 1 ))
  fi
  # --- repo fold: a folded heading hides its whole group (issue #1037) --------
  # ←/→ on a repo heading fold and unfold the group under it — the per-repo
  # focus now that the picker is gone (#1034). The SAME two rails as the parent
  # fold below, on purpose: a `needs` row (`rk`=0) never folds away — the quiet
  # layer folds, the loud one does not — and the sidebar keeps its current
  # window on the list. Counted already (RGCNT above), so the heading's `(n)`
  # still says how many rows it is hiding; NSESS too, so a fully folded frame
  # never draws the empty-state hint. The group is the row's RENDERED one — a
  # cross-repo child folds with the parent it renders under (#1031), a pinned
  # row with the 置顶 heading (#1170), which folds in a one-repo fleet too.
  gfold=0
  if [ "$pinned" = 0 ]; then gfold=$PINFOLD
  elif [ "$ended" = 1 ]; then gfold=$ENDFOLD
  elif [ "$RGRP" = 1 ]; then gfold=${RGFOLD[rgrp]:-0}; fi
  if [ "$gfold" = 1 ] && [ "$rk" != 0 ] && [ "${FLEET_ROWS_UNFOLD:-0}" != 1 ] &&
     { [ "$SIDEBAR" = 0 ] || [ "$wid" != "${FLEET_SIDEBAR_CURRENT_ROW:-${FLEET_SIDEBAR_CURRENT:-}}" ]; }; then
    continue
  fi
  # --- fold: a collapsed holder hides its subtree, level by level --------------
  # Default-collapsed (the @expand polarity in exp_v): a nested row survives here
  # only if EVERY ancestor it renders under is expanded (issue #1328 — each level
  # folds on its own; before, only the root's bit counted). Rails that keep it
  # from hiding anything the operator needs:
  #   • only `depth>0` rows can hide — the ones drawn indented under a row above.
  #     A root, a closed parent's child and a row promoted to its own pin root all
  #     carry depth 0 and are never touched, so nothing can vanish with no visible
  #     parent to expand it back from; and every ancestor a row renders under owns
  #     a subtree, so it carries a caret to unfold from;
  #   • `rk != 0` — a row in `needs` (the red `!`) is EXEMPT and stays on the list
  #     whatever the folds say, under its real parent. The dash's whole job is
  #     surfacing the row that is waiting on you: the quiet layer folds, the loud
  #     one never does;
  #   • the sidebar's current window is never hidden from itself.
  # FLEET_ROWS_UNFOLD=1 (issue #1903) skips both fold filters: ⌘P
  # (fleet-quickopen.py) lists every session, a folded one too.
  # Hiding is a RENDER filter only: KIDTAB was counted in pass A2 over every window,
  # so a collapsed parent's `3/5` badge still describes its whole subtree — which
  # is exactly what makes the fold safe to have on by default.
  if [ "$depth" -gt 0 ] && [ "$rk" != 0 ] && [ "${FLEET_ROWS_UNFOLD:-0}" != 1 ] &&
     { [ "$SIDEBAR" = 0 ] || [ "$wid" != "${FLEET_SIDEBAR_CURRENT_ROW:-${FLEET_SIDEBAR_CURRENT:-}}" ]; }; then
    _i=0; _hid=0
    while [ "$_i" -lt "$depth" ]; do
      [ "${AE[_i]}" = 1 ] || { _hid=1; break; }; _i=$((_i+1))
    done
    [ "$_hid" = 1 ] && continue
  fi
  # a row on the list that is waiting on you (rk 0: needs / failed) — the born
  # order's summary line counts it (issue #1750) — a lost machine's row too: the
  # list keeps every line it had while a network is down (issue #1882), and the
  # question is still waiting there once the line is back
  [ "$rk" = 0 ] && ATTN=$((ATTN + 1))
  tagd="$repod"
  [ -n "$agentd" ] && tagd="${tagd:+$tagd }$agentd"
  # repo badge (issue #793): DROPPED under `all` (issue #995) — the only frame
  # that ever drew it is the grouped one (#974), where the heading above already
  # names the row's repo. A one-repo fleet never had one.
  # The quota failover's `quota:<state>` / `⚠ stuck` tags left with it (T546).
  # memguard (issue #1292) SIGKILLed a command in this window for a memory spike;
  # @mem_killed rides the same WFMT field as a `mem:` prefix, so the row says so
  # (`⚠ mem·137` — the exit code the session saw) without one more field or fork.
  # The degenerate watchdog (issue #1557) pressed Esc on this window's runaway
  # output: @degenerate_ts rides the same field as a `degen=<epoch>:` prefix, and
  # the row ends in `⟲` for FLEET_DEGENERATE_MARK_SECS (30 min) after it.
  degd=''
  case $qwait in degen=*:*)
    degv=${qwait%%:*}; degv=${degv#degen=}; qwait=${qwait#*:}
    case $degv in ''|*[!0-9]*) ;; *)
      [ $(( NOW - degv )) -lt "${FLEET_DEGENERATE_MARK_SECS:-1800}" ] 2>/dev/null && degd='⟲' ;;
    esac ;;
  esac
  [ -n "$degd" ] && tagd="${tagd:+$tagd }$degd"
  case $qwait in mem:*) qwait=${qwait#mem:}; tagd="${tagd:+$tagd }⚠ mem·137" ;; esac
  # memguard rule C (issue #1297): this window's claude/codex session itself has
  # grown past FLEET_CLAUDE_RSS_WARN_MB. `fat=<size>:` on the same field; the badge
  # names the size (`⚠ mem 4.3G`) — the notification carries the /fleet-handoff line.
  case $qwait in fat=*:*) fatv=${qwait%%:*}; qwait=${qwait#*:}; tagd="${tagd:+$tagd }⚠ mem ${fatv#fat=}" ;; esac

  # the tree cell (issues #836/#1328): 2 cells, the level said by WHERE the `└`
  # sits — left for a first-level child, right for a second, `┊└` deeper — and a
  # row that owns a subtree trades its free cell (or its `└`, from the second
  # level down) for the caret. A root with no subtree: blank.
  case "$depth" in
    0) treed=${carg:+$carg }; treed=${treed:-'  '} ;;
    1) treed="└${carg:- }" ;;
    2) treed=" ${carg:-└}" ;;
    *) treed="┊${carg:-└}" ;;
  esac
  if [ "$SIDEBAR" = 1 ]; then
    # The view lays the row out to its own width (issue #1328), so the producer
    # hands it the PIECES, never a pre-joined label: the name, the tree prefix,
    # the subtree badge, the nesting depth, and the needs detail. The view
    # right-aligns the badge and clips the NAME (with `…`) — a narrow pane gives
    # up name, never the count. Stable window IDs survive renumbering between
    # draw/click.
    #   tree   = 2 cells of indent per level past the first, then `└`, then the
    #            caret when the row owns a subtree (`└▾`); a root: its caret or blank
    #   detail = what kind of `!` this is (ask / perm / blocked / restore /
    #            failed) — the view shows it under the list for the selected row
    if [ "$depth" -gt 0 ]; then
      _d=$depth; [ "$_d" -gt "$DEPTH_MAX" ] && _d=$DEPTH_MAX
      printf -v treed '%*s└%s' $(( (_d - 1) * 2 )) '' "$carg"
    else treed=$carg; fi
    label="$dname"
    [ -n "$repod" ] && label="$label $repod"       # cross-repo child (#1031)
    [ -n "$degd" ] && label="$label $degd"           # #1557: output degenerated, Esc sent
    [ "$depth" -gt "$DEPTH_MAX" ] && depth=$DEPTH_MAX
    # WHY a ↻ row is idle-but-unfinished (issue #1370): the needs field carries
    # @claude_wait on a `looping` window (WFMT), and the selected-row line says it —
    # `等子任务 k/N` with this row's own subtree badge. Sidebar only: the hub's act
    # cell is the red `!` column, and a ↻ is not one.
    if [ -z "$ndet" ] && [ "$state" = looping ]; then
      case ",$nsub," in
        *,human,*)    ndet=$UI_wait_human ;;   # #2869
        *,children,*) ndet="$UI_wait_children${kidd:+ $kidd}" ;;
        *,bg,*)       ndet=$UI_wait_bg ;;
        *,tool,*)     ndet=$UI_wait_tool ;;   # #1880
      esac
    fi
    # field 9 (issue #1475): the machine of a row on another machine — `mac-a`,
    # `mac-a!` when lost, `mac-b~` when heard over the shell's own connection (#1488)
    # — empty for a local row. The view ends the row in it as `@mac-a` (`@本机` for
    # the client's own computer, issue #1780); `!` dims the row too.
    # fields 10-12 (issue #1532): the hub's issue · PR · ctx% cells, bare text
    # (`#1532` · `#1552✓` · `45%`; `—` / `·` when there is none). The view draws
    # them only while its info column is open (⌃i), right-aligned.
    # field 13 (issue #1783): `stale` / `renew` / `ok` / `broken` — whether the
    # session's configuration is the one it would get now; the view draws a yellow
    # 配置旧 left of the @ mark on a stale one, 待换新 on a renew one (issue #1895),
    # a red 会坏·需重开 on a broken one (issue #2076). Absent when unknown, so a login with no expected file
    # (or a session from before #1782) emits its rows byte for byte as before.
    # field 20 (issue #4225) said a merged PR's deploy was still to come; the rows
    # carry no PR since #4902, so it is never written — the slot stays for field 21.
    # Field 21 carried a launch-proof session's status proof (#4504); nothing
    # writes one since EPIC T497 C8, so it stays empty.
    # fields 22-24 (T493, the ⌘P list's ID · Agent · repo columns): the session's
    # hub task (@task, `T<n>`), its agent — `claude` / `codex`; a window here with
    # no @cc_agent is Claude (the spawners' convention), another machine's row
    # carries its node's word or nothing — and its OWN repo (`owner/name`, empty
    # for @norepo), never the heading it happens to sit under (置顶 · 已结束 name
    # none). Field 21 (the proof) stays, empty, before them. Only for a reader
    # that asks (FLEET_ROWS_COLS=1, ⌘P's produce): every other one reads its rows
    # byte for byte as before. Field 25 (EPIC T644 C7): `1` when the row drives an
    # EPIC (its @epic — another machine's off the hub's `epic=`), so the view hangs
    # a batch under its driver whichever machine the driver runs on; else no field.
    if [ "${FLEET_ROWS_COLS:-0}" = 1 ]; then
      case "$wtask" in T[0-9]*) case "$wtask" in *[!T0-9]*) wtask='' ;; esac ;; *) wtask='' ;; esac
      _agw=${agent%%:*}
      case "$_agw" in claude|codex) ;; '') case "$wid" in wid:*) ;; *) _agw=claude ;; esac ;; *) _agw='' ;; esac
      _nf=${cfgf//[!$US]/}; _nf=${#_nf}
      while [ "$_nf" -lt 9 ]; do cfgf+=$US; _nf=$((_nf + 1)); done
      _rw=$wrepo; [ "$wnorepo" = 1 ] && _rw=''
      case "$_rw" in */*) _rw=${_rw//[[:cntrl:]]/} ;; *) _rw='' ;; esac
      # The task list reads raw native plan/wait facts, never the overloaded
      # `looping` state as evidence of a repeating plan. Fields 26/27 follow
      # the retained legacy EPIC field, even when its value is empty.
      cfgf+="$US$wtask$US$_agw$US$_rw$US${wepic:+1}$US$wloop$US$nsub$US$wactivity"
    fi
    buf+="$rgrp	$pinned	$gpath	$wid$US$state$US$gl$US$label$US${treed:- }$US$kidd$US$depth$US$ndet$US${rnode:+$hnd}$US$issd$US$ptxt$US$pct$cfgf"$'\n'
    continue
  fi
  # full row: glyph1·issue5·tree2·window26·⟨flex: tags, badge⟩·act8·PR7·ctx4
  # the tree cell carries the hierarchy, so the window column holds the NAME and
  # nothing else and every name starts at the same column. act/PR/ctx right-align
  # to the edge, the flex gap between them absorbing the width so the metadata
  # block stays pinned right. The flex span used to carry the LLM one-liner
  # (summary column, retired in issue #535); the agent/repo/mem tags and the
  # #624 subtree-progress badge live there now.
  fld 5  "$issd"; f_iss=$fld_out
  # window column (issue #534): pad/clip by DISPLAY width, not code points. A CJK
  # name is the everyday case now that the prompt line NAMES a scratch, and a CJK
  # glyph is 2 cols — fld()'s ${#} pad gave `修复仪表盘` (10 cols) 17 spaces and
  # shoved the right-pinned act/PR/ctx block over. ASCII stays on fld()'s
  # fork-free path; only a non-ASCII name pays the one perl/wcwidth fork.
  case "$dname" in
    *[![:ascii:]]*) fleet_clip_display 26 "$dname"
                    printf -v f_name '%s%*s' "${clip_out:-}" $(( 26 - ${clip_w:-0} )) '' ;;
    *)              fld 26 "$dname"; f_name=$fld_out ;;
  esac
  # the act cell of a `!` row names WHICH `!` it is (issue #1328: the five needs
  # glyphs are one now). Its text is CJK in zh — padded by display width, which
  # for these all-wide-or-all-ASCII words is ${#} plus one per non-ASCII char.
  if [ -n "$ndet" ]; then
    _a=${ndet//[![:ascii:]]/}; _w=$(( ${#ndet} * 2 - ${#_a} ))
    [ "$_w" -le "$ACTW" ] && { printf -v f_act '%s%*s' "$ndet" $(( ACTW - _w )) ''; acol=$RD; } \
      || { fld "$ACTW" "$act"; f_act=$fld_out; }
  else fld "$ACTW" "$act"; f_act=$fld_out; fi
  fld 7  "$ptxt"; f_pr=$fld_out
  fld 4  "$pct";  f_pct=$fld_out
  # the flex span draws the tags (#547/#1031/#1292), then the #624 progress
  # badge; the tags are ASCII and the badge digits, so ${#} is the display width
  # of both and the pad keeps act/PR/ctx pinned right.
  # (fld() shares the same ${#}=chars assumption; its remaining inputs — issue/PR/
  #  ctx — are ASCII. The window column, where CJK names are ordinary since #534,
  #  takes the width-aware path above.)
  tagpfx=''; dwidth=0
  [ -n "$tagd" ] && { tagpfx="${IN}${tagd}${R}"; dwidth=${#tagd}; }
  [ -n "$kidd" ] && { [ -n "$tagpfx" ] && { tagpfx+=' '; dwidth=$((dwidth+1)); }
                      tagpfx+="${GY}${kidd}${R}"; dwidth=$(( dwidth + ${#kidd} )); }
  # 配置旧 (issue #1783), amber, just before the @ mark: the session runs an older
  # configuration than a fresh one would get (fleet_cfg_state above).
  # 待换新 (issue #1895) the same way: same configuration, older fleet version.
  # 会坏·需重开 (issue #2076) in RED: its start names something the install no
  # longer has — it will fail, not merely lack a feature.
  if [ "$cfgst" = stale ] || [ "$cfgst" = renew ] || [ "$cfgst" = broken ]; then
    _cc=$AM
    if [ "$cfgst" = stale ]; then
      _ct=$UI_sidebar_cfg_stale
    elif [ "$cfgst" = broken ]; then
      _ct=$UI_sidebar_cfg_broken; _cc=$RD
    else
      _ct=$UI_sidebar_cfg_renew
    fi
    _a=${_ct//[![:ascii:]]/}
    [ -n "$tagpfx" ] && { tagpfx+=' '; dwidth=$((dwidth+1)); }
    tagpfx+="${_cc}${_ct}${R}"; dwidth=$(( dwidth + ${#_ct} * 2 - ${#_a} ))
  fi
  # A row on another machine ends its tags in that machine's `@mac-a` (issue #1780,
  # the sidebar's mark): `@mac-a!` once it is lost (the row dims too), `@mac-b~` heard
  # over the shell's own connection. This machine's own rows carry none.
  if [ -n "$rnode" ]; then
    [ -n "$tagpfx" ] && { tagpfx+=' '; dwidth=$((dwidth+1)); }
    tagpfx+="${GY}@${hnd}${R}"; dwidth=$(( dwidth + 1 + ${#hnd} ))
  fi
  pad=$(( USABLE - LEFTW - dwidth - RIGHTW )); [ "$pad" -lt 1 ] && pad=1
  printf -v gap '%*s' "$pad" ''
  # tree cell: exactly two cells of source text. Like the old caret it is a
  # CONSTANT width, not a ${#} count: `└`/`▸`/`▾`/`┊` are East-Asian AMBIGUOUS,
  # so a CJK-wide terminal may draw them 2 cells; folding the cell into the fixed
  # LEFTW keeps the right-pinned act/PR/ctx block put whatever the terminal measures.
  disp="${gc}${gl}${R} ${icol}${f_iss}${R} ${GY}${treed}${R} ${nmcol}${f_name}${R} ${tagpfx}${gap}${acol}${f_act}${R} ${pcol}${f_pr}${R} ${pcolr}${f_pct}${R}"

  buf+="$rgrp	$pinned	$gpath	$sess:$idx$US$wid$US$disp"$'\n'
done <<< "$WLIST"

# column header — pinned at top of the list by fzf --header-lines=1. Same
# right-aligned layout as the rows: leading "  " fills the glyph(1)+space slot, the
# blank tree cell (#836) adds two more spaces after the issue column, the flex span
# is blank, act/PR/ctx pinned right. Underlined muted-grey to read as a rule.
if [ "$SIDEBAR" = 0 ]; then
fld 5  "issue";  h_i=$fld_out
fld 26 "window"; h_n=$fld_out
fld "$ACTW" "act"; h_a=$fld_out
fld 7  "PR";     h_p=$fld_out
fld 4  "ctx";    h_c=$fld_out
h_pad=$(( USABLE - LEFTW - RIGHTW )); [ "$h_pad" -lt 1 ] && h_pad=1
printf -v h_gap '%*s' "$h_pad" ''
printf '%s\n' "hdr${US}hdr${US}${GYU}  ${h_i}    ${h_n} ${h_gap}${h_a} ${h_p} ${h_c}${R}"
fi

# The batches nobody drives (issue #1916, ESTALE above): this machine's when its
# EPIC's title is in the open-issue haystack (= still open), then each other
# machine's off the hub cache (`<ref> US <machine> US <online|lost> US <age> US
# <title> US <local>`; local rows are the marks read above). One per EPIC.
if [ "$SIDEBAR" = 1 ]; then
  _eseen=' '; _erows=''
  while IFS=$US read -r _ref _ _eage _es _en; do
    [ -n "$_ref" ] || continue
    _k="$_es"$'\t#'"$_en"
    case "$ITTL" in *$'\n'"$_k"$'\t'*) _et=${ITTL#*$'\n'"$_k"$'\t'}; _et=${_et%%$'\n'*} ;; *) continue ;; esac
    _eseen+="$_ref "
    _erows+="$_ref$US$US$_eage$US$_et"$'\n'
  done <<< "$ESTALE"
  if [ -n "${FLEET_SESSION:-}" ] && [ -s "$G/epicstale_$FLEET_SESSION" ] && fleet_hub_on "$FLEET_SESSION"; then
    while IFS=$US read -r _ref _enode _eav _eage _et _eloc; do
      case "$_ref" in */*'#'[1-9]*) ;; *) continue ;; esac
      [ "$_eloc" = 1 ] && continue
      case "$_eseen$DRIVEN" in *" $_ref "*) continue ;; esac
      case "$_eage" in ''|*[!0-9]*) _eage=0 ;; esac
      [ "$_eav" = lost ] || { [ "${_rstale:-0}" = 1 ] && _eav=lost; }
      [ "$_eav" = lost ] && _enode="$_enode!"
      _eseen+="$_ref "
      _erows+="$_ref$US$_enode$US$_eage$US$_et"$'\n'
    done < "$G/epicstale_$FLEET_SESSION"
  fi
  if [ -n "$_erows" ]; then
    ES_BADGE=$UI_sidebar_epic_stale
    while IFS=$US read -r _ref _enode _eage _et; do
      [ -n "$_ref" ] || continue
      _er=${_ref%#*}; _en=${_ref##*#}
      rgrp_v "$_er" ''
      ui_fmt_v sidebar_epic_stale_detail_fmt "$(( _eage / 60 ))"; _ed=$ui_out
      buf+="$rgrp	1	0	epicstale:$_ref${_enode:+@${_enode%!}}${US}epicstale${US}○${US}#$_en${_et:+ $_et}${US} ${US}$ES_BADGE${US}0${US}$_ed${US}$_enode${US}#$_en"$'\n'
    done <<< "$_erows"
  fi
  unset _eseen _erows _ref _enode _eav _eage _et _eloc _er _en _es _k _ed
fi

# The results nobody took (issue #3369): a child session's report whose spawner
# was gone, filed for the person (global/orphan-reports.ndjson, fleet-report-parent.sh)
# and not read yet. THIS machine's off bin/fleet-orphan-reports.py (one fork, only
# when the file exists — the shell reads none here), each other machine's off the
# hub cache's orphanrep_<sess> (`<id> US <machine> US <online|lost> US <ts> US <repo>
# US <child> US <state> US <pr> US <summary> US <local>`), minus what this computer
# already read (orphanrep_read, `<machine>/<id>` a line — the sidebar writes it).
# Each becomes ONE row under its repo's heading, `<child> <STATE> PR #n` badged
# 结果给你, keyed `orphanrep:<id>[@<machine>]`; a second tap shows the result and
# asks to mark it read (fleet_view.py). None ⇒ not one line more.
if [ "$SIDEBAR" = 1 ]; then
  _orows=''
  if [ -s "$FLEET_CONF_DIR/global/orphan-reports.ndjson" ]; then
    # 0x1f, never a tab (T493): `read` folds runs of IFS white space, so an empty
    # repo cell took the child key's place and every field after it slid
    while IFS=$US read -r _oid _ots _orepo _ochild _ost _opr _osum _; do
      [ -n "$_oid" ] || continue
      _orows+="$_oid$US$US$_orepo$US$_ochild$US$_ost$US$_opr$US$_osum"$'\n'
    done < <(python3 "$BIN/fleet-orphan-reports.py" list --us 2>/dev/null)
  fi
  if [ -n "${FLEET_SESSION:-}" ] && [ -s "$G/orphanrep_$FLEET_SESSION" ] && fleet_hub_on "$FLEET_SESSION"; then
    _oread=$'\n'; [ -s "$G/orphanrep_read" ] && { slurp_v "$G/orphanrep_read"; _oread+=$slurp$'\n'; }
    while IFS=$US read -r _oid _onode _oav _ots _orepo _ochild _ost _opr _osum _oloc; do
      [ -n "$_oid" ] && [ -n "$_onode" ] || continue
      [ "$_oloc" = 1 ] && continue
      case "$_oread" in *$'\n'"$_onode/$_oid"$'\n'*) continue ;; esac
      [ "$_oav" = lost ] && _onode="$_onode!"
      _orows+="$_oid$US$_onode$US$_orepo$US$_ochild$US$_ost$US$_opr$US$_osum"$'\n'
    done < "$G/orphanrep_$FLEET_SESSION"
  fi
  if [ -n "$_orows" ]; then
    OR_BADGE=$UI_sidebar_orphan_rep
    while IFS=$US read -r _oid _onode _orepo _ochild _ost _opr _osum; do
      [ -n "$_oid" ] || continue
      if [ -n "$_orepo" ]; then rgrp_v "$_orepo" ''; else rgrp_v '' 1; fi
      _oiss=${_ochild##*issue-}; case "$_oiss" in ''|*[!0-9]*) _oiss='' ;; *) _oiss="#$_oiss" ;; esac
      buf+="$rgrp	1	0	orphanrep:$_oid${_onode:+@${_onode%!}}${US}orphanrep${US}✉${US}$_ochild $_ost${_opr:+ PR #$_opr}${US} ${US}$OR_BADGE${US}0${US}$_osum${US}$_onode${US}$_oiss"$'\n'
    done <<< "$_orows"
  fi
  unset _orows _oread _oid _onode _oav _ots _orepo _ochild _ost _opr _osum _oloc _oiss
fi

# the 置顶 group's frame (issue #1170): a `置顶 (n)` heading above the pinned rows
# and ONE thin rule below them, the pin tier's only mark — no row carries one.
# Both exist only while a row is pinned, so a fleet with no pin renders byte for
# byte as before; a one-repo fleet gets them too (it has no other heading). The
# heading is drawn the way a repo heading is (the sidebar's dim bold hdr row,
# the hub's IN purple) and its fold target is `pin` — the sidebar's `hdr:pin`
# key, the hub's 4th field — so ←/→ fold it like one (#1037); `pin` names no
# repo, so a new session started from it keeps the fleet's default. The rule is
# an inert hdr row with BOTH key fields `hdr` (the sidebar's state field empty):
# no count, no cursor stop, no fold, no bind. It is #998's one deliberate
# exception — headings still draw no `──` of their own; this line closes the
# pinned block, where the tier would otherwise run straight into the list. The
# sidebar's rule is longer than any pane and the view clips it to its width;
# the hub's is the list's own width, in the column header's grey.
if [ "$PINCNT" -gt 0 ]; then
  ui_fmt_v pin_heading_fmt "$PINCNT"; t=$ui_out; [ "$PINFOLD" = 1 ] && t="▸ $t"
  printf -v rule '%*s' $(( USABLE > 200 ? USABLE : 200 )) ''; rule=${rule// /─}
  if [ "$SIDEBAR" = 1 ]; then
    buf+="$PGRP	-1	0	hdr${US}pin$US$US$t$US "$'\n'
    buf+="$PGRP	2	0	hdr$US$US$US$rule$US "$'\n'
  else
    buf+="$PGRP	-1	0	hdr${US}hdr${US}${IN}${t}${R}${US}pin"$'\n'
    buf+="$PGRP	2	0	hdr${US}hdr${US}${GY}${rule:0:USABLE}${R}"$'\n'
  fi
fi

# the 已结束 group's heading (issue #2565): `已结束 (n)` at the foot, `▸` while
# folded (the default). Drawn only while a row is in it, so a list with nothing
# ended renders byte for byte as before. Its fold target is `ended` — the
# sidebar's `hdr:ended` key, the hub's 4th field; like `pin` it names no repo.
if [ "$ENDCNT" -gt 0 ]; then
  ui_fmt_v ended_heading_fmt "$ENDCNT"; t=$ui_out; [ "$ENDFOLD" = 1 ] && t="▸ $t"
  if [ "$SIDEBAR" = 1 ]; then
    buf+="$EGRP	-1	0	hdr${US}ended$US$US$t$US "$'\n'
  else
    buf+="$EGRP	-1	0	hdr${US}hdr${US}${IN}${t}${R}${US}ended"$'\n'
  fi
fi

# group headings (issue #974): under `all` in a 2+ repo fleet, one INERT row opens
# each repo group — `tokenledger (1)`: the repo's bare name
# (owner/name only for two hosted repos sharing one, fleet_repo_name; issue
# #995 — the sidebar is 30 columns and the old `to · owner/name` never fit). Every
# HOSTED repo gets its heading even with nothing running — `tokenledger (0)`
# (issue #998), so an idle repo still has a place to start work in; the `?` and
# `no repo` groups exist only while a window is in them, so theirs hide at 0. Its
# sort key is (group, -1): above every row of its group whatever their pin tier.
# Both of its key fields read `hdr`, the marker every dash bind target (enter, ⌃x,
# ⌃p, ⌃o, fold, pin, rename, answer, migrate) and the sidebar already treat as
# not-a-row, so no key acts on it. Both surfaces draw it bare, no `── ` rule
# (issue #998, operator call: the purple / dim-bold paint already sets it apart).
# Each heading carries its spawn target — owner/name, `none` for `no repo`, ''
# for `?` — the one thing the new-session path may read (EPIC #994, issue #997):
# the sidebar in its otherwise-unused state field, the hub in a 4th field fzf
# never shows (--with-nth=3) and only its ⌃s/⌃n/Enter binds pass on, as
# `{2}:{4}` — field 2 is a session row's window id (`@12`) and a heading's `hdr`;
# field 1 is the `sess:idx` jump target, which the resolver does not read (#1010).
# Both key fields stay `hdr`, so every other bind still ignores it — except ←/→
# (issue #1037): the dash's fold (gone, #4902) read that same 4th field (the sidebar its
# `hdr:<target>` key) and folds the group, and a FOLDED heading wears the
# parent rows' `▸` — `▸ tokenledger (2)`, its count still the rows it hides. An
# open one is drawn exactly as before. One pass over the repos —
# the per-window cost is the RGCNT increment above, and #662's per-frame bound
# holds.
if [ "$RGRP" = 1 ]; then
  hd_v() { local n=${RGCNT[$1]:-0} t tg=${4-$3}
    [ "$n" -gt 0 ] || [ -n "$3" ] || return 0
    t="$2 ($n)"
    [ "${RGFOLD[$1]:-0}" = 1 ] && t="▸ $t"
    if [ "$SIDEBAR" = 1 ]; then
      buf+="$1	-1	0	hdr$US$tg$US$US$t$US "$'\n'
    else
      buf+="$1	-1	0	hdr${US}hdr${US}${IN}${t}${R}${tg:+$US$tg}"$'\n'
    fi
  }
  while IFS=$'\t' read -r g nm rp; do
    [ -n "$g" ] && hd_v "$g" "$nm" "$rp"
  done <<< "$RHEADS"
  hd_v "$RNREPO" "$UI_unknown_repo_heading" ''
  hd_v "$((RNREPO + 1))" "$UI_no_repo" '' none
fi

# --- the other machines (issues #1475, #1882) -------------------------------
# No heading of their own: a lost machine's rows stay in their own groups,
# dimmed (above) — a `─ mac-a 失联 ─` group at the foot made the whole list move
# when a network dropped (issue #1882). Which machine is lost, or that the hub
# is unreachable, is the bar's machine cell and each row's `@mac-a!` mark.

# 要你处理 (issue #1750): in the born order a `needs` / `failed` row no longer
# rises to the top — it stays where it was born, red — so ONE summary line above
# everything (the 置顶 group included) says how many there are, `! 2 个在问你 ·
# 点这里跳过去 ⌃K`; a tap on it, the sidebar's ⌃k (on an empty input line) and
# prefix k (issue #1771) walk onto them in list order, and the view follows. No
# such row, no line: it never takes a row of its own for nothing. A `hdr` row,
# never a cursor stop; the sidebar paints it red off its glyph field `!` and
# knows it by that (is_attn_summary). The `status`
# order has no line — the rows themselves still rise — so it stays byte for byte.
if [ "$ORDER" != status ] && [ "$ATTN" -gt 0 ]; then
  if [ "$SIDEBAR" = 1 ]; then
    ui_fmt_v attn_summary_fmt "$ATTN"; t=$ui_out
    buf+="-3	-1	0	hdr$US$US!$US$t$US "$'\n'
  else
    ui_fmt_v attn_summary_dash_fmt "$ATTN"; t=$ui_out
    buf+="-3	-1	0	hdr${US}hdr${US}${RD}${t}${R}"$'\n'
  fi
fi

# the empty state (issue #998): a frame with no session row says so, and how to
# start one, in ONE inert `hdr` row at the top — never a blank list under the
# column header (⌘P's ⚡ row opens one, issue #4902 — the dash's keys are gone).
if [ "$NSESS" = 0 ]; then
  if [ "$SIDEBAR" = 1 ]; then
    t=$UI_empty_sidebar
    buf+="-1	-1	0	hdr$US$US$US$t$US "$'\n'
  else
    t=$UI_empty_dash
    buf+="-1	-1	0	hdr${US}hdr${US}${GY}  ${t}${R}"$'\n'
  fi
fi

# emit by repo group first (issues #793/#974: each hosted repo's rows in their own
# group under `all`, no-repo sessions at the foot; everything else is group 0, so
# a one-repo fleet sorts exactly as before; the 置顶 group, PGRP, heads them all —
# issue #1170), then pinned-first (issue #623), then grouped by spawn provenance (issue #503):
# pinned windows (and the subtrees that float with them) take the whole top of the
# list whatever their status; below them, roots (hub/bridge spawns) keep
# the status-rank order they always had; each root's children sort directly below
# it, each child's own children directly below IT (the path key, issue #1328 —
# a byte sort, hence LC_ALL=C); orphans — children whose parent window closed —
# sink below every live group. Pins sort AMONG themselves by the same path, so
# the pinned block is the ordinary list in miniature.
# ONE process, sort itself (exec'd in the capture's subshell, the rows on a
# here-string): the `printf | sort | while` pipeline was three — both of its
# other halves a fork of this whole shell. A line whose row is empty (the
# here-string's own last newline) is skipped, as it was.
out=''
while IFS='	' read -r _ _ _ line; do
  [ -z "$line" ] && continue
  out+="$line"$'\n'
done <<< "$(LC_ALL=C exec sort -t'	' -k1,1n -k2,2n -k3,3 <<< "$buf")"
printf '%s' "$out"
if [ "$TIMEIT" = 1 ] && [ -n "${T0:-}" ]; then
  printf '#took %d\n' "$(( $(perl -MTime::HiRes=time -e 'printf "%d", time*1000' 2>/dev/null) - T0 ))"
fi
