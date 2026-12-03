#!/bin/bash
# fleet-move.sh — move a LIVE (or done) fleet session to another login's fleet,
# on another machine, over ssh (issue #1067).
#
# fleet-migrate.sh is an account swap on ONE machine; fleet-transfer.sh is
# claude<->codex in ONE pane; /fleet-handoff writes a doc. None of them move a
# session's transcript + worktree to a DIFFERENT login/host. This does, driven
# entirely from the SOURCE side over ssh — it needs only ssh and the target's
# fleet install (bin/fleet-move-remote.sh, this script's other half).
#
#   fleet-move.sh <window>… --to <user>@<host> [opts]
#                           (<host> = this machine: the target half runs as
#                           <user> through passwordless sudo, no ssh — #2210)
#   fleet-move.sh <window>… --via hub --to <machine> [--dry-run]
#   fleet-move.sh --rebalance [--max N|all] [--dry-run]
#   opts: --via hub         move THROUGH the hub (issue #1426, EPIC #1419 C7):
#                           the two machines never talk — see "Through the hub"
#                           below. --to is then a machine name (mac-b), not ssh.
#         --rebalance       ask the hub where sessions should run, and move the
#                           longest-idle sessions off THIS machine while the hub
#                           says another one is the better place — at most
#                           --max (FLEET_MOVE_REBALANCE_MAX, 2); `--max all` is
#                           every one of them, which is what a machine about
#                           to go down wants (fleet-evacuate.sh, #1428).
#                           Only `done` sessions move; a session mid-turn
#                           never does. One no machine can take (REFUSED) is
#                           skipped with a `↷` line, not a stop (#1513); the
#                           summary is `moved N · skipped M · left K`.
#         --fleet <sess>    the TARGET's fleet, when that login runs more than
#                           one (legacy multi-fleet; #979/#980 makes this rare) —
#                           default: the target's one configured fleet.
#         --session <sess>  the SOURCE fleet, when run outside tmux (default:
#                           the caller's own, like fleet-migrate.sh --session)
#         --dry-run         print the plan (incl. a READ-ONLY target probe);
#                           touch nothing on either machine.
#         --keep-source     copy + resume on the target, but never stop or close
#                           the source window — see the FORK HAZARD note below.
#
# What actually happens, per window (issue #1067's verified-by-hand recipe,
# reordered so every REVERSIBLE check runs before the one step that is not):
#   1. read the window's bindings (name/@issue/@raw/@worktree/@repo/
#      @wid) and its session id — the registry (~/.claude/sessions/<pid>.json),
#      falling back to the newest transcript in the cwd's project dir;
#   2. refuse a dirty worktree, and a detached HEAD;
#   3. push the branch when it is ahead of base (idempotent; safe to run twice);
#   4. ask the TARGET to allocate a fresh worktree for this repo and land the
#      pushed (or, if it never diverged from base, merely renamed) branch onto
#      it — nothing on the source is touched yet, so a target-side failure here
#      costs nothing to undo;
#   5. (skipped under --keep-source) gracefully stop the source agent — Escape,
#      `/exit`, Enter, then wait; a session that never exits this way (the
#      `failed:no-exit` fleet-worker-stop.sh can also return, on an idle raw
#      window) gets SIGTERM instead — verified by hand to leave the transcript
#      intact — then the SAME wait again;
#   6. copy the transcript (`<sid>.jsonl` + the `<sid>/` sidecar, when one
#      exists) to the target's `~/.claude/projects/<encoded target cwd>/` over
#      a tar pipe;
#   7. ask the target to open a window in that worktree running
#      `fleet-claude.sh --resume <sid>`, carry over @issue/@raw/@repo/
#      @wid, and verify a live Claude process actually appears under the pane;
#   8. only once that verify succeeds: close the source window (`kill-window`)
#      — unless --keep-source, which leaves it running on purpose.
#
# FORK HAZARD: a session's transcript is one append-only file. Two live agents
# resuming the SAME session id — one still running on the source, one just
# launched on the target — will both append to their own copy of it from the
# moment of the copy onward, and nothing here (or in Claude Code) reconciles
# that afterwards. Step 8 exists so that never happens on a plain move.
# --keep-source is the deliberate override (inspecting the target before
# committing, a throwaway duplicate) — it is on you to make sure only one side
# keeps talking to that session id.
#
# Through the hub (--via hub, issue #1426). Same eligibility, dirty and push
# rules; the transport differs. The hub picks the target fleet on the named
# machine (it must host the repo and pass the same placement gates a new
# session does), the source checks that BEFORE stopping anything (`ccquota move
# plan`), then stops the agent, tars the transcript and hands it to `ccquota move
# send`, which uploads it, has the hub hand the issue's lease to the target and
# send it a journalled worker_move_in, and waits for the outcome. The target's
# agent downloads the bundle and runs fleet-move-remote.sh movein (provision +
# unpack + launch + verify). Only a MOVED answer closes the source window. A
# session whose @claude_state is `working` is refused (refused:busy) — a move
# never cuts a turn in half. Needs CCQUOTA_FLEET=1; the ssh path is untouched.
#
# What this script does NOT do: it never deletes the source worktree/branch —
# only the WINDOW closes. The worktree is left exactly where the ordinary
# rotation-gap/janitor policy already handles an unbound worktree (docs/
# CLEANUP.md); nothing here special-cases "moved" vs. "abandoned".
#
# Exit status is the REASON (issue #683's convention: every script picks its
# own small table and documents it here, printing the same text on stderr):
#   0   moved — every requested window moved (or, for one window, that window)
#   1   partial — 2+ windows requested, at least one moved and at least one did
#       not (see stderr for which); never used for a single window
#   2   usage error
#   3   refused:not-found     the window/handle does not resolve to a live window
#   4   refused:not-eligible  a panel/hub window, a window with no @worktree/cwd
#                             worth moving, or one whose repo cannot be resolved
#   6   refused:dirty         the worktree has uncommitted changes, or a detached
#                             HEAD — commit/stash by hand, then retry
#   7   failed:push           `git push` of the branch ahead of base failed
#   8   failed:target         the target refused/failed before the source was
#                             touched (bad ssh, no fleet install, repo not
#                             hosted, worktree alloc/land, or the transcript copy)
#   9   failed:no-exit        the source agent did not exit (graceful, then
#                             SIGTERM) within the wait — left running, as is
#  10   failed:verify         the target window opened but no Claude ever
#                             appeared under its pane — SOURCE LEFT RUNNING
#                             (never closed on an unverified target)
#  11   refused:busy          --via hub: the session is mid-turn (@claude_state
#                             working) — wait until it is idle
#  12   refused:too-large     --via hub: the transcript bundle is over what the
#                             hub takes (FLEET_MOVE_BUNDLE_MAX_MB, 64 — the node
#                             forwarder's, the ingress's and the hub's bound,
#                             issue #5789); asked BEFORE anything is stopped —
#                             move it with --to <user>@<host> (ssh) instead
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
[ -f "$BIN/../fleet.conf" ] && . "$BIN/../fleet.conf"
# shellcheck source=/dev/null
. "$BIN/fleet-lib.sh"

PANEL_RE='^(plan|dash|backlog|home)$'
EXIT_WAIT="${FLEET_MOVE_EXIT_WAIT:-30}"     # s to wait for a graceful `/exit`
TERM_WAIT="${FLEET_MOVE_TERM_WAIT:-10}"     # s to wait after a SIGTERM fallback
CLOSE_WAIT="${FLEET_MOVE_CLOSE_WAIT:-15}"   # s to wait for the SessionEnd hook
REMOTE_BIN_NAME=${FLEET_MOVE_REMOTE_BIN:-.claude/fleet/bin/fleet-move-remote.sh}   # relative to the target's $HOME

die() { printf 'fleet-move: %s\n' "$*" >&2; exit 2; }
say() { printf '%s\n' "$*"; }

# --- session id (byte-for-byte the fleet-migrate.sh recipe) --------------------
# bundle_kb <project dir> <sid> → the transcript bundle's size in KB: the
# .jsonl and its sidecar dir, as `du -k` counts them (an upper bound on the tar,
# whose 512-byte headers are noise at this scale). 0 when nothing is there — the
# tar step then says so.
bundle_kb() {
  local kb=0 n
  for n in "$1/$2.jsonl" "$1/$2"; do
    [ -e "$n" ] || continue
    kb=$(( kb + $(du -sk "$n" 2>/dev/null | awk 'NR == 1 { s = $1 + 0 } END { print s + 0 }') ))
  done
  printf '%s\n' "$kb"
}
project_dir_for() {  # <cwd> → the Claude Code project dir for that cwd
  printf '%s/%s' "${FLEET_CC_PROJECTS_DIR:-$HOME/.claude/projects}" "$(printf '%s' "$1" | tr '/.' '--')"
}
session_id_for() {
  local cpid="$1" cwd="$2" sid pdir f
  sid=$(fleet_cc_session_id "$cpid" 2>/dev/null)
  [ -n "$sid" ] && { printf '%s' "$sid"; return 0; }
  pdir="$(project_dir_for "$cwd")"
  [ -d "$pdir" ] || return 1
  f=$(ls -t "$pdir"/*.jsonl 2>/dev/null | head -1); [ -n "$f" ] || return 1
  f=${f##*/}; printf '%s' "${f%.jsonl}"
}

wopt() { TM display-message -p -t "$1" "$2" 2>/dev/null; }
window_closed() {
  local o; o=$(TM display-message -p -t "$1" '#{pane_pid}|#{pane_dead}' 2>/dev/null) || return 0
  case "$o" in ''|'|'*|*'|1') return 0;; esac
  return 1
}
# agent_alive <pid> — see fleet-worker-stop.sh: a zombie (tmux/Linux can lose
# SIGCHLD, issue #781) still answers `kill -0` and must read as gone.
agent_alive() {
  kill -0 "$1" 2>/dev/null || return 1
  local st; st=$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ')
  case "$st" in Z*) return 1 ;; esac
  return 0
}

move_eligible() {  # <name> <hub>
  printf '%s' "$1" | grep -qE "$PANEL_RE" && return 1
  [ "$2" = 1 ] && return 1
  return 0
}

# --- ssh plumbing ----------------------------------------------------------------
# %q escapes each word for THIS shell's own quoting rules; joined with real
# spaces, the string ssh hands the remote shell reproduces the original argv —
# nothing here relies on the remote (or this) shell's word-splitting.
remote_cmd() {
  local out='' a
  for a in "$@"; do out="${out}${out:+ }$(printf '%q' "$a")"; done
  printf '%s' "$out"
}
# Machine to machine (issue #1626): every ssh to $TO rides a five-minute hub
# certificate (fleet-peer-cert.sh), fetched once and again when it is 4 minutes
# old — a move outlasting one certificate takes the next. rc 3 = no hub here (or
# one predating #1626): plain ssh, as before. Anything else: no certificate, no
# ssh — the move stops on that step and says the hub did not let it through.
PEER=() PEER_AT=0 PEER_NA=0
peer_refresh() {
  [ -n "$LOCAL_LOGIN" ] && return 0
  [ "$PEER_NA" = 1 ] && return 0
  [ $(( $(date +%s) - PEER_AT )) -lt 240 ] && [ "${#PEER[@]}" -gt 0 ] && return 0
  local out rc o
  [ -f "$BIN/fleet-peer-cert.sh" ] || { PEER_NA=1; return 0; }
  out=$(bash "$BIN/fleet-peer-cert.sh" "$TO" move); rc=$?
  PEER=()
  case "$rc" in
    0) while IFS= read -r o; do [ -n "$o" ] && PEER+=("$o"); done <<EOF_PEER
$out
EOF_PEER
       PEER_AT=$(date +%s) ;;
    3) PEER_NA=1 ;;
    *) printf 'fleet-move: the hub gave no certificate to reach %s — cross-machine access paused\n' "$TO" >&2; return 1 ;;
  esac
}
# Another login on THIS machine (issue #2210): the hub signs no certificate to
# the machine itself, and none is needed — the admin (passwordless sudo) runs
# the target half as that login, the same command string ssh would hand its
# shell (after any `-o` pairs, the host, then the words joined with spaces).
# Nothing leaves the machine; stdin (the transcript tar) passes straight through.
LOCAL_LOGIN=''
local_target() { # $TO is <login>@<this machine> and we may act as that login → 0
  local u=${TO%%@*} h=${TO#*@} me
  [ -n "$u" ] && [ "$u" != "$TO" ] || return 1
  me=${FLEET_MOVE_LOCAL_HOST:-$(hostname -s 2>/dev/null)}
  case "$h" in localhost|127.0.0.1|"$me"|"$(hostname 2>/dev/null)") ;; *) return 1 ;; esac
  [ "$u" != "$(id -un)" ] || return 1
  (cd / && sudo -n -u "$u" true) 2>/dev/null
}
move_ssh() {
  if [ -n "$LOCAL_LOGIN" ]; then
    while [ "${1:-}" = -o ]; do shift 2; done
    shift
    (cd / && sudo -n -u "$LOCAL_LOGIN" -H /bin/bash -c "cd \"\$HOME\" && $*")
    return
  fi
  peer_refresh || return 255; ssh -o BatchMode=yes ${PEER[@]+"${PEER[@]}"} "$@"
}
ssh_run() { move_ssh "$TO" "$(remote_cmd "$@")"; }

# fid_bundle <window> <sid> — the session's lifelong identity (issue #1646) rides
# the transcript bundle as `<sid>.fleet-id`, so the target window is stamped with
# the SAME @fleet_id (fleet-move-remote.sh launch). A file, not a flag: a target
# install or ccquota agent that predates it just leaves the file where the tar put
# it. Sets FIDTAR to the extra tar operands (`-C <dir> <sid>.fleet-id`), or empty.
# Its birth (issue #1750) rides beside it as `<sid>.born` — its own file, so a
# receiver older than it reads the identity file exactly as before — and the
# target window keeps its place on every list (@born, else window_created here).
# The model the session was fixed to for life (task J7BN: @cc_model_fixed 1, a
# DeepSeek profile) rides as `<sid>.model` — else the target's default model
# would answer the moved conversation; no fixed model ⇒ no file, as before.
FIDTAR=()
fid_bundle() {
  local f d b
  FIDTAR=()
  f=$(TM show-options -wqv -t "${1:-}" @fleet_id 2>/dev/null)
  fleet_is_fid "$f" || return 0
  d=$(mktemp -d "${TMPDIR:-/tmp}/fleet-move-fid.XXXXXX") || return 0
  printf '%s\n' "$f" > "$d/${2:-}.fleet-id" 2>/dev/null || { rm -rf "$d"; return 0; }
  FIDTAR=(-C "$d" "${2:-}.fleet-id")
  b=$(TM display-message -p -t "${1:-}" '#{?@born,#{@born},#{window_created}}' 2>/dev/null)
  case "$b" in ''|*[!0-9]*) ;; *)
    printf '%s\n' "$b" > "$d/${2:-}.born" 2>/dev/null && FIDTAR+=("${2:-}.born") ;;
  esac
  b=$(TM display-message -p -t "${1:-}" '#{@cc_model_fixed}|#{@cc_model}' 2>/dev/null)
  case "$b" in '1|deepseek'|'1|deepseek-pro')
    printf '%s\n' "${b#1|}" > "$d/${2:-}.model" 2>/dev/null && FIDTAR+=("${2:-}.model") ;;
  esac
}
fid_bundle_drop() { [ "${#FIDTAR[@]}" -ge 3 ] && rm -rf "${FIDTAR[1]}"; FIDTAR=(); return 0; }

# Sourced (fleet-move-selftest.sh pins the pure helpers above) → define only; a
# direct run dispatches. Same guard idiom as fleet-migrate.sh/fleet-account.sh.

# --- arg parsing -------------------------------------------------------------
move_main() {
  SESS='' TO='' TARGET_FLEET='' DRY=0 KEEP=0 VIA=ssh REBAL=0 RMAX="${FLEET_MOVE_REBALANCE_MAX:-2}"; WIDS=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --via) VIA="${2:-}"; shift 2 ;;
      --via=*) VIA="${1#--via=}"; shift ;;
      --rebalance) REBAL=1; shift ;;
      --max) RMAX="${2:-}"; shift 2 ;;
      --max=*) RMAX="${1#--max=}"; shift ;;
      --to) TO="${2:-}"; shift 2 ;;
      --to=*) TO="${1#--to=}"; shift ;;
      --fleet) TARGET_FLEET="${2:-}"; shift 2 ;;
      --fleet=*) TARGET_FLEET="${1#--fleet=}"; shift ;;
      --session) SESS="${2:-}"; shift 2 ;;
      --session=*) SESS="${1#--session=}"; shift ;;
      --dry-run) DRY=1; shift ;;
      --keep-source) KEEP=1; shift ;;
      -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
      --*) die "unknown option '$1'" ;;
      *) WIDS+=("$1"); shift ;;
    esac
  done
  [ "$REBAL" = 1 ] && VIA=hub
  case "$VIA" in
    ssh)
      [ "${#WIDS[@]}" -gt 0 ] || die 'no window given'
      case "$TO" in *@*) ;; *) die "--to needs <user>@<host>" ;; esac
      if local_target; then
        LOCAL_LOGIN=${TO%%@*}
        say "fleet-move: $TO is this machine — the target half runs as $LOCAL_LOGIN through sudo, no ssh"
      fi
      ;;
    hub)
      [ "${CCQUOTA_FLEET:-0}" = 1 ] || die '--via hub needs the hub module (CCQUOTA_FLEET=1)'
      [ "$KEEP" = 0 ] || die '--keep-source is ssh-only (a hub move never leaves two live copies)'
      [ -z "$TARGET_FLEET" ] || die '--fleet is ssh-only (the hub picks the target fleet)'
      case "$RMAX" in all) RMAX=1000000 ;; ''|*[!0-9]*) die '--max needs a number, or all' ;; esac
      if [ "$REBAL" = 1 ]; then
        [ "${#WIDS[@]}" -eq 0 ] || die '--rebalance picks its own windows; name none'
      else
        [ "${#WIDS[@]}" -gt 0 ] || die 'no window given'
        [ -n "$TO" ] || die '--via hub needs --to <machine>'
        case "$TO" in *@*) die '--via hub takes a machine name (mac-a), not <user>@<host>' ;; esac
      fi
      ;;
    *) die "--via must be ssh or hub, not '$VIA'" ;;
  esac

  [ -n "$SESS" ] || SESS=$(fleet_current_session)
  [ -n "$SESS" ] || die 'no tmux session (pass --session <fleet>)'
  fleet_load_conf "$SESS" 2>/dev/null || :
  SOCK=$(fleet_socket "$SESS")
  TM() { tmux -L "$SOCK" "$@"; }
  SK() { FLEET_ALLOW_SENDKEYS=1 tmux -L "$SOCK" send-keys "$@"; }

  _norm=(); for _w in ${WIDS[@]+"${WIDS[@]}"}; do
    _w=$(fleet_wid_target "$_w" "$SOCK") && [ -n "$_w" ] || die 'no live window carries that handle'
    _norm+=("$_w")
  done
  WIDS=(${_norm[@]+"${_norm[@]}"})

  # One cheap probe up front: the target's $HOME (so REMOTE_BIN is a concrete
  # path — no reliance on the remote shell expanding `~`/`$HOME` inside an
  # already-%q-escaped word, which would defeat the escaping) and that its
  # fleet-move-remote.sh half is actually installed.
  if [ "$VIA" = ssh ]; then
  peer_refresh || die "the hub gave no certificate to reach $TO — cross-machine access paused"
  REMOTE_HOME=$(move_ssh -o ConnectTimeout=10 "$TO" 'printf %s "$HOME"' 2>/dev/null)
  [ -n "$REMOTE_HOME" ] || die "cannot reach $TO over ssh"
  REMOTE_BIN="$REMOTE_HOME/$REMOTE_BIN_NAME"
  move_ssh "$TO" test -x "$REMOTE_BIN" 2>/dev/null \
    || die "$TO has no $REMOTE_BIN_NAME — update its fleet install first"
  fi

  moved=0; failed=0; total="${#WIDS[@]}"; LAST_RC=0

  move_one() {
    local wid="$1" lockdir rc
    lockdir=$(wopt "$wid" '#{@worktree}')
    if [ -n "$lockdir" ] && [ -d "$lockdir" ]; then
      fleet_transition_lock_take "$lockdir" || { say "  – $wid: another transition owns this worktree — skipped"; return 4; }
    fi
    move_one_body "$wid"; rc=$?
    [ -z "$lockdir" ] || [ ! -d "$lockdir" ] || fleet_transition_lock_drop "$lockdir"
    return "$rc"
  }

  # stop_agent <window> <pid> — Escape, `/exit`, Enter, wait; SIGTERM if that never
  # lands. rc 0 = the agent is gone, 1 = it is still running.
  stop_agent() {
    local wid="$1" cpid="$2" i alive=1
    TM set-window-option -t "$wid" @reported 1 2>/dev/null
    TM set-option -w -t "$wid" @wrap_quiet 1 2>/dev/null   # the fleet's own exit: no recovery page (#1784)
    SK -t "$wid" Escape 2>/dev/null; sleep 0.6
    SK -t "$wid" -l '/exit' 2>/dev/null; sleep 0.6; SK -t "$wid" Enter 2>/dev/null
    for ((i = 1; i <= EXIT_WAIT; i++)); do
      agent_alive "$cpid" || { alive=0; break; }
      [ "$i" = 6 ] && ! window_closed "$wid" && SK -t "$wid" Enter 2>/dev/null
      sleep 1
    done
    if [ "$alive" = 1 ]; then
      # A `/exit` that never lands (fleet-worker-stop.sh's failed:no-exit on an
      # idle raw window) still yields to SIGTERM, verified by hand to leave the
      # transcript intact.
      if fleet_pane_claude_pid "$wid" "$SOCK" 2>/dev/null | grep -qx "$cpid"; then
        kill -TERM "$cpid" 2>/dev/null || :
        for ((i = 1; i <= TERM_WAIT; i++)); do agent_alive "$cpid" || { alive=0; break; }; sleep 1; done
      fi
    fi
    [ "$alive" = 0 ]
  }

  # move_one_hub — the --via hub transport (issue #1426). Called from
  # move_one_body once eligibility, the dirty check and the session id passed;
  # reads its locals (name wid repo branch ahead ahead_msg wt cwd cpid sid state
  # raw iss hnd) — bash's dynamic scope, the same way abort_target does.
  move_one_hub() {
    local okey u swid line rc head reason pushed_flag='' tmp pdir sidecar=() m nw ncp i
    if [ "${state:-}" = working ]; then
      say "  – $name ($wid): mid-turn (working) — wait until it is idle — refused:busy"; return 11
    fi
    okey=$(fleet_window_okey "$SESS" "$wid"); u=$(fleet_uuid "$SESS" 2>/dev/null)
    [ -n "$okey" ] && [ -n "$u" ] || { say "  – $name ($wid): no worker_id here (no fleet UUID or key) — refused:not-eligible"; return 4; }
    swid="$u/$okey"
    say "  → $name ($wid): $repo @ $branch$ahead_msg → $TO (via hub)"

    # --- 3a. ask before touching anything: is $TO a place this session can go? --
    # (--rebalance asked a moment ago, with --node auto, and is passing its answer.)
    if [ -n "${PLANNED:-}" ]; then line=$PLANNED; rc=0
    else line=$(fleet_hub_move plan --node "$TO" "$repo" "$swid"); rc=$?; fi
    IFS=$'\t' read -r head reason <<<"$line"
    case "$rc:${head%% *}" in
      0:REMOTE)
        case " $head " in *" movable "*) ;; *)
          say "    ✗ ${head#REMOTE }: its agent cannot take a moved session yet (upgrade ccquota there) — failed:target"; return 8 ;;
        esac ;;
      0:LOCAL) say "    ✗ $name already runs on ${head#LOCAL } — failed:target"; return 8 ;;
      *) say "    ✗ hub: ${line:-unreachable} — failed:target"; return 8 ;;
    esac
    # --- 3a'. will the bundle fit? (issue #5789) — before anything is stopped ---
    pdir="${FLEET_CC_PROJECTS_DIR:-$HOME/.claude/projects}/$(fleet_mangle_path "$cwd")"
    [ -f "$pdir/$sid.jsonl" ] || pdir="$(project_dir_for "$cwd")"
    local bmax bkb
    bmax="${FLEET_MOVE_BUNDLE_MAX_MB:-64}"; case "$bmax" in ''|*[!0-9]*) bmax=64 ;; esac
    bkb=$(bundle_kb "$pdir" "$sid")
    if [ "$bmax" -gt 0 ] && [ "$bkb" -gt $(( bmax * 1024 )) ]; then
      say "  – $name ($wid): transcript ${sid%%-*}… is $(( (bkb + 1023) / 1024 )) MB, over the ${bmax} MB a move through the hub carries — nothing was stopped; move it over ssh (--to <user>@<host>) — refused:too-large"
      return 12
    fi
    if [ "$DRY" = 1 ]; then
      say "    ✓ hub: ${head%% movable*} — $reason"
      say "    bundle ~$(( (bkb + 1023) / 1024 )) MB (≤ ${bmax} MB)"
      [ "$ahead" -gt 0 ] 2>/dev/null && say "    would push $branch ($ahead commit(s) ahead of $base)"
      say "    would stop pid ${cpid:-<none>}, send session ${sid%%-*}… through the hub, resume on $TO, then close this window"
      return 0
    fi

    # --- 3b. push, if ahead of base (idempotent; before anything destructive) ----
    if [ "$ahead" -gt 0 ] 2>/dev/null; then
      git -C "$wt" push -u origin "$branch" >/dev/null 2>&1 \
        || { say "  ✗ $name ($wid): git push of $branch failed — failed:push"; return 7; }
      pushed_flag=--pushed
    fi
    local prior_reported; prior_reported=$(wopt "$wid" '#{@reported}')
    local ldir="$wt"; fleet_rotate_lease_take "$ldir" "move $name ($wid) → $TO via hub" 2>/dev/null || :

    # --- 5. stop the source agent ------------------------------------------------
    if [ -n "$cpid" ] && ! stop_agent "$wid" "$cpid"; then
      fleet_rotate_lease_drop "$ldir"
      [ "${prior_reported:-}" = 1 ] && TM set-window-option -t "$wid" @reported 1 2>/dev/null || TM set-window-option -t "$wid" -u @reported 2>/dev/null
      say "  ✗ $name ($wid): pid $cpid did not exit — left running — failed:no-exit"; return 9
    fi

    # --- 6. bundle the transcript (Claude Code's own project-dir spelling first) --
    [ -d "$pdir/$sid" ] && sidecar=("$sid")
    tmp=$(mktemp "${TMPDIR:-/tmp}/fleet-move.XXXXXX") || { fleet_rotate_lease_drop "$ldir"; say "  ✗ $name ($wid): no temp file — failed:target"; return 8; }
    fid_bundle "$wid" "$sid"
    if ! tar -cf "$tmp" -C "$pdir" "$sid.jsonl" ${sidecar[@]+"${sidecar[@]}"} ${FIDTAR[@]+"${FIDTAR[@]}"} 2>/dev/null; then
      fid_bundle_drop
      rm -f "$tmp"; fleet_rotate_lease_drop "$ldir"
      say "  ✗ $name ($wid): cannot read transcript $sid.jsonl — the agent here is stopped; resume it with /fleet-history — failed:target"; return 8
    fi

    fid_bundle_drop
    # --- 7. hand it to the hub; wait for the target's verdict ---------------------
    line=$(fleet_hub_move send --node "$TO" --bundle "$tmp" --branch "$branch" ${pushed_flag:+"$pushed_flag"} \
      --sid "$sid" --name "$name" --raw "${raw:-0}" ${state:+--state "$state"} \
      ${hnd:+--handle "$hnd"} "$repo" "$swid"); rc=$?
    rm -f "$tmp"; fleet_rotate_lease_drop "$ldir"
    IFS=$'\t' read -r head reason <<<"$line"
    case "$rc" in
      0)
        read -r _ m nw ncp <<<"$head"
        # --- 8. verified on the target: close the source -------------------------
        for ((i = 1; i <= CLOSE_WAIT; i++)); do window_closed "$wid" && break; sleep 1; done
        fleet_win_retire "$wid" "$SOCK"   # moved, not killed (#1840)
        TM kill-window -t "$wid" 2>/dev/null || :
        say "  ✓ $name ($wid → $m:$nw, pid $ncp): moved through the hub, session ${sid%%-*}… — now ${reason:-on $m}"
        return 0 ;;
      6)
        say "  ? $name ($wid): no verdict from $TO yet (${head#UNKNOWN }) — do NOT resume it here before checking $TO — failed:verify"
        return 10 ;;
    esac
    say "  ✗ $name ($wid): ${line:-hub unreachable} — the agent here is stopped; resume it with /fleet-history — failed:target"
    return 8
  }

  # Codex never enters the legacy Claude registry/project-directory path.
  # The target must explicitly understand the format before the source exits.
  move_one_codex() (
    [ "$VIA" = ssh ] || { say "  – $name ($wid): Codex moves require an explicit user@host target; hub transport has no Codex capability negotiation — refused:not-eligible"; return 4; }
    [ "$KEEP" = 0 ] || { say "  – $name ($wid): Codex --keep-source would fork the same history — refused:not-eligible"; return 4; }
    local record sid plan prov rfleet twt launch nw ncp home
    record=$(mktemp "${TMPDIR:-/tmp}/fleet-move-codex.XXXXXX") || return 8
    trap 'rm -f "${record:?}"' EXIT
    python3 "$BIN/fleet_move_codex.py" inspect --socket "$SOCK" --window "$wid" --worktree "$wt" > "$record" \
      || { say "  – $name ($wid): Codex identity/idle proof failed — refused:busy"; return 11; }
    sid=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["sid"])' "$record") || return 4
    plan=$(ssh_run "$REMOTE_BIN" plan --repo "$repo" --agent codex ${TARGET_FLEET:+--fleet "$TARGET_FLEET"}) \
      || { say "  – $name ($wid): target does not support a verified Codex move — failed:target"; return 8; }
    say "  → $name ($wid): $repo @ $branch → $TO (Codex $sid)"
    if [ "$DRY" = 1 ]; then
      say "    ✓ target ready: ${plan%%$'\t'*}; would preserve this UUID and verify native history before closing the source window"
      return 0
    fi
    git -C "$wt" push -u origin "$branch" >/dev/null 2>&1 \
      || { say '    failed:push — source retained'; return 7; }
    local pushed_flag=--pushed
    prov=$(ssh_run "$REMOTE_BIN" provision --repo "$repo" --branch "$branch" ${pushed_flag:+"$pushed_flag"} ${TARGET_FLEET:+--fleet "$TARGET_FLEET"}) || return 8
    IFS=$'\t' read -r rfleet twt _ <<< "$prov"
    [ -n "$rfleet" ] && [ -n "$twt" ] || return 8
    fleet_rotate_lease_held "$wt" >/dev/null && { say '    refused:busy — source already has a migration lease'; return 11; }
    fleet_rotate_lease_take "$wt" "Codex move $wid to $TO" 900 || return 11
    TM set-option -w -t "$wid" @agent_transfer_until "$(( $(date +%s) + 900 ))" || return 11
    # Keep the source window/transcript on failure. Never force-kill an unknown
    # process, and never resume two copies after an unconfirmed target launch.
    if ! python3 "$BIN/fleet_move_codex.py" stop --record "$record" --wait "$EXIT_WAIT"; then
      ssh_run "$REMOTE_BIN" discard --wt "$twt" --branch "$branch" --repo "$repo" --fleet "$rfleet" >/dev/null 2>&1 || :
      return 9
    fi
    home=$(python3 "$BIN/fleet_move_codex.py" pack --record "$record" \
      | move_ssh "$TO" "$(remote_cmd "$REMOTE_BIN" receive-codex --sid "$sid" --wt "$twt")") || {
      say "    failed:target — source window $wid and its native history retained; target was not launched"; return 8;
    }
    launch=$(ssh_run "$REMOTE_BIN" launch --agent codex --codex-home "$home" --wt "$twt" --sid "$sid" --name "$name" \
      --raw "${raw:-0}" --state "${state:-done}" --fleet "$rfleet" \
      ${hnd:+--wid "$hnd"} ${iss:+--issue "$iss"} --repo "$repo") || {
      say "    failed:verify — target returned ${launch:-no receipt}; source window/transcript retained"; return 10;
    }
    IFS=$'\t' read -r nw ncp _ <<< "$launch"
    if ! [[ "$nw" =~ ^@[0-9]+$ && "$ncp" =~ ^[1-9][0-9]*$ ]]; then
      say "    failed:verify — inspect $TO:$nw before resuming source $wid; source window/transcript retained"; return 10
    fi
    fleet_win_retire "$wid" "$SOCK"
    TM kill-window -t "$wid" 2>/dev/null || :
    fleet_rotate_lease_drop "$wt"
    say "  ✓ $name ($wid → $TO:$nw, pid $ncp): moved Codex $sid; native history verified"
  )

  move_one_body() {
    local wid="$1" name cwd state raw iss wt hnd norepo hub
    name=$(wopt "$wid" '#{window_name}')
    [ -n "$name" ] || { say "  ✗ $wid: no such window — refused:not-found"; return 3; }
    hub=$(wopt "$wid" '#{@hub}'); cwd=$(wopt "$wid" '#{pane_current_path}')
    state=$(wopt "$wid" '#{@claude_state}'); raw=$(wopt "$wid" '#{@raw}')
    iss=$(wopt "$wid" '#{@issue}'); wt=$(wopt "$wid" '#{@worktree}')
    norepo=$(wopt "$wid" '#{@norepo}')
    hnd=$(wopt "$wid" '#{@wid}')

    if ! move_eligible "$name" "$hub"; then
      say "  – $name ($wid): not eligible (panel/hub) — refused:not-eligible"; return 4
    fi
    if ! fleet_task_relocation_allowed "$(wopt "$wid" '#{@fleet_id}')" "$(wopt "$wid" '#{@task_execution}')"; then
      say "  – $name ($wid): task execution needs exit confirmation — refused:task-execution"; return 4
    fi
    if [ "$norepo" = 1 ]; then
      say "  – $name ($wid): a no-repo (\$HOME) session cannot be moved — refused:not-eligible"; return 4
    fi
    # Resolve the window's REPO before deciding whether @cwd is its own worktree
    # or the repo's read-only base checkout — fleet_window_repo re-reads the
    # window's own options, so this needs no local $wt/$FLEET_MAIN yet, and a
    # multi-repo fleet's later fleet_load_repo_conf then loads the RIGHT main.
    local repo; repo=$(fleet_window_repo "$SESS" "$wid")
    [ -n "$repo" ] || { say "  – $name ($wid): cannot resolve this window's repo — refused:not-eligible"; return 4; }
    fleet_load_repo_conf "$SESS" "$repo" >/dev/null 2>&1 || :
    local wmain="${FLEET_MAIN:-}"
    [ -n "$wt" ] || { [ -n "$cwd" ] && [ -n "$wmain" ] && [ "${cwd%/}" != "${wmain%/}" ] && wt="$cwd"; }
    [ -n "$wt" ] && [ -d "$wt" ] || { say "  – $name ($wid): no worktree to move — refused:not-eligible"; return 4; }
    wt=$(cd "$wt" && pwd -P)

    local dirty; dirty=$(git -C "$wt" status --porcelain 2>/dev/null)
    local branch; branch=$(git -C "$wt" branch --show-current 2>/dev/null)
    if [ -n "$dirty" ]; then
      say "  – $name ($wid): worktree has uncommitted changes — refused:dirty"; return 6
    fi
    if [ -z "$branch" ]; then
      say "  – $name ($wid): detached HEAD — refused:dirty"; return 6
    fi

    local base="${FLEET_BASE_BRANCH:-master}"
    local ahead; ahead=$(git -C "$wt" rev-list --count "origin/$base..HEAD" 2>/dev/null || echo 0)
    case "$ahead" in ''|*[!0-9]*) ahead=0 ;; esac

    if [ "$(wopt "$wid" '#{@cc_agent}')" = codex ]; then move_one_codex; return $?; fi

    local cpid; cpid=$(fleet_pane_claude_pid "$wid" "$SOCK" 2>/dev/null) || cpid=""
    local sid; sid=$(session_id_for "${cpid:-0}" "$cwd") || sid=""
    [ -n "$sid" ] || { say "  – $name ($wid): no session id (registry + transcript lookup failed) — refused:not-eligible"; return 4; }

    local ahead_msg='' keep_msg=''
    [ "$ahead" -gt 0 ] 2>/dev/null && ahead_msg=" (+$ahead ahead of $base)"
    if [ "$VIA" = hub ]; then move_one_hub; return $?; fi
    [ "$KEEP" = 1 ] && keep_msg=' [keep-source]'
    say "  → $name ($wid): $repo @ $branch$ahead_msg → $TO${TARGET_FLEET:+ (fleet $TARGET_FLEET)}$keep_msg"

    if [ "$DRY" = 1 ]; then
      local plan
      plan=$(ssh_run "$REMOTE_BIN" plan --repo "$repo" ${TARGET_FLEET:+--fleet "$TARGET_FLEET"})
      if [ -z "$plan" ]; then
        say "    ✗ target probe failed (reason above) — failed:target"; return 8
      fi
      say "    ✓ target ready: fleet=${plan%%$'\t'*}"
      [ "$ahead" -gt 0 ] 2>/dev/null && say "    would push $branch ($ahead commit(s) ahead of $base)"
      say "    would stop pid ${cpid:-<none>}, copy session ${sid%%-*}…, resume on $TO, then $([ "$KEEP" = 1 ] && echo 'LEAVE this window running' || echo 'close this window')"
      return 0
    fi

    # --- 3. push, if ahead of base (idempotent; before anything destructive) ----
    if [ "$ahead" -gt 0 ] 2>/dev/null; then
      git -C "$wt" push -u origin "$branch" >/dev/null 2>&1 \
        || { say "  ✗ $name ($wid): git push of $branch failed — failed:push"; return 7; }
    fi

    # --- 4. target: allocate + land the worktree (nothing on source touched) ----
    local pushed_flag=''; [ "$ahead" -gt 0 ] 2>/dev/null && pushed_flag='--pushed'
    local prov; prov=$(ssh_run "$REMOTE_BIN" provision --repo "$repo" --branch "$branch" \
      ${pushed_flag:+"$pushed_flag"} ${TARGET_FLEET:+--fleet "$TARGET_FLEET"})
    if [ -z "$prov" ]; then
      say "  ✗ $name ($wid): target could not provision a worktree for $repo — failed:target"; return 8
    fi
    local rfleet twt _tsock
    IFS=$'\t' read -r rfleet twt _tsock <<<"$prov"
    [ -n "$rfleet" ] && [ -n "$twt" ] || { say "  ✗ $name ($wid): target provision returned no worktree — failed:target"; return 8; }

    local prior_reported; prior_reported=$(wopt "$wid" '#{@reported}')
    local ldir="$wt"; fleet_rotate_lease_take "$ldir" "move $name ($wid) → $TO" 2>/dev/null || :

    # Every remaining call pins the SAME target fleet `provision` resolved — never
    # re-derive it from (possibly empty) --fleet, which could re-resolve
    # differently if the target's fleet set changed mid-move.
    abort_target() { ssh_run "$REMOTE_BIN" discard --wt "$twt" --branch "$branch" --repo "$repo" --fleet "$rfleet" >/dev/null 2>&1 || :; }

    # --- 5. stop the source agent (skipped under --keep-source) -----------------
    local i
    if [ "$KEEP" != 1 ] && [ -n "$cpid" ]; then
      if ! stop_agent "$wid" "$cpid"; then
        fleet_rotate_lease_drop "$ldir"; abort_target
        [ "${prior_reported:-}" = 1 ] && TM set-window-option -t "$wid" @reported 1 2>/dev/null || TM set-window-option -t "$wid" -u @reported 2>/dev/null
        say "  ✗ $name ($wid): pid $cpid did not exit — left running — failed:no-exit"; return 9
      fi
    fi

    # --- 6. copy the transcript over a tar pipe ----------------------------------
    local pdir; pdir="$(project_dir_for "$cwd")"
    local dest; dest="$(printf '%s' "$twt" | tr '/.' '--')"
    local sidecar=(); [ -d "$pdir/$sid" ] && sidecar=("$sid")
    fid_bundle "$wid" "$sid"
    if ! tar -cf - -C "$pdir" "$sid.jsonl" ${sidecar[@]+"${sidecar[@]}"} ${FIDTAR[@]+"${FIDTAR[@]}"} 2>/dev/null | move_ssh "$TO" "$(remote_cmd "$REMOTE_BIN" receive --dest "$dest")"; then
      fid_bundle_drop
      fleet_rotate_lease_drop "$ldir"; abort_target
      say "  ✗ $name ($wid): transcript copy to $TO failed — failed:target"; return 8
    fi

    fid_bundle_drop
    # --- 7. target: open the window, resume, verify ------------------------------
    local launch; launch=$(ssh_run "$REMOTE_BIN" launch --wt "$twt" --sid "$sid" --name "$name" \
      --raw "${raw:-0}" --state "${state:-done}" --fleet "$rfleet" \
      ${hnd:+--wid "$hnd"} ${iss:+--issue "$iss"} ${repo:+--repo "$repo"})
    local nw ncp
    IFS=$'\t' read -r nw ncp _ <<<"$launch"
    fleet_rotate_lease_drop "$ldir"
    if [ -z "$ncp" ]; then
      say "  ? $name ($wid): resumed on $TO ($nw) but no Claude appeared — SOURCE LEFT RUNNING — failed:verify"
      if [ -n "$LOCAL_LOGIN" ]; then say "    inspect by hand: sudo -u $LOCAL_LOGIN -i tmux -L $rfleet attach -t $nw"
      else say "    inspect by hand: ssh $TO tmux -L $rfleet attach -t $nw"; fi
      return 10
    fi

    # --- 8. verified: close the source (unless --keep-source) -------------------
    if [ "$KEEP" = 1 ]; then
      say "  ✓ $name ($wid → $TO:$nw, pid $ncp): resumed — SOURCE LEFT RUNNING (--keep-source): do not let both sides keep talking to session ${sid%%-*}…"
    else
      for ((i = 1; i <= CLOSE_WAIT; i++)); do window_closed "$wid" && break; sleep 1; done
      fleet_win_retire "$wid" "$SOCK"   # moved, not killed (#1840)
      TM kill-window -t "$wid" 2>/dev/null || :
      say "  ✓ $name ($wid → $TO:$nw, pid $ncp): moved, session ${sid%%-*}…"
    fi
    return 0
  }

  # --rebalance (issue #1426): the hub's placement decides. Longest-idle `done`
  # sessions first; stop at the first answer that says this machine is the best
  # place, at a hub that cannot be asked, and after --max moves. A session no
  # machine can take (REFUSED, rc 4 — NO_ELIGIBLE_NODE, …) or whose chosen
  # machine cannot take a move yet is SKIPPED, not a stop (issue #1513): the next
  # one may well have somewhere to go, and an evacuation (`--max all`) must move
  # everything that can move. Summary: `moved N · skipped M · left K`, where K is
  # the idle sessions still here (skipped + failed + never reached).
  if [ "$REBAL" = 1 ]; then
    rwins=$(TM list-windows -t "=$SESS" -F '#{@claude_state_ts}|#{window_id}|#{@claude_state}|#{@hub}|#{window_name}' 2>/dev/null \
      | awk -F'|' -v pr="$PANEL_RE" '$3 == "done" && $4 != "1" && $5 !~ pr { print ($1 == "" ? 0 : $1) "|" $2 }' \
      | sort -t'|' -k1,1n | cut -d'|' -f2)
    skipped=0; ncand=0
    for wid in $rwins; do ncand=$((ncand + 1)); done
    for wid in $rwins; do
      [ "$moved" -ge "$RMAX" ] && break
      rrepo=$(fleet_window_repo "$SESS" "$wid"); rkey=$(fleet_window_okey "$SESS" "$wid"); ru=$(fleet_uuid "$SESS" 2>/dev/null)
      [ -n "$rrepo" ] && [ -n "$rkey" ] && [ -n "$ru" ] || continue
      line=$(fleet_hub_move plan --node auto "$rrepo" "$ru/$rkey"); rc=$?
      IFS=$'\t' read -r head reason <<<"$line"
      case "$rc:${head%% *}" in
        0:LOCAL) say "rebalance: this machine is the best place for $rrepo now — ${reason:-nothing to move}"; break ;;
        0:REMOTE) ;;
        4:REFUSED)
          say "  ↷ $(wopt "$wid" '#{window_name}') ($wid): ${head#REFUSED }${reason:+ — $reason}"
          skipped=$((skipped + 1)); continue ;;
        *) say "rebalance: hub: ${line:-unreachable} — stopping"; break ;;
      esac
      case " $head " in *" movable "*) ;; *)
        say "  ↷ $(wopt "$wid" '#{window_name}') ($wid): ${head#REMOTE } cannot take a moved session yet"
        skipped=$((skipped + 1)); continue ;;
      esac
      TO=$(printf '%s' "$head" | awk '{ print $2 }')
      total=$((total + 1))
      PLANNED=$line move_one "$wid"; rc=$?
      LAST_RC=$rc
      if [ "$rc" -eq 0 ]; then moved=$((moved + 1)); else failed=$((failed + 1)); fi
    done
    failed_msg=''; [ "$failed" -gt 0 ] && failed_msg=", $failed failed"
    dry_msg=''; [ "$DRY" = 1 ] && dry_msg=' (dry-run)'
    say "fleet-move: rebalance moved $moved · skipped $skipped · left $((ncand - moved))$failed_msg$dry_msg"
    [ "$failed" -eq 0 ] && exit 0
    [ "$moved" -eq 0 ] && exit "$LAST_RC"
    exit 1
  fi

  for wid in ${WIDS[@]+"${WIDS[@]}"}; do
    move_one "$wid"; rc=$?
    LAST_RC=$rc
    if [ "$rc" -eq 0 ]; then moved=$((moved + 1)); else failed=$((failed + 1)); fi
  done

  failed_msg=''; [ "$failed" -gt 0 ] && failed_msg=", $failed failed"
  dry_msg=''; [ "$DRY" = 1 ] && dry_msg=' (dry-run)'
  say "fleet-move: $moved/$total moved$failed_msg$dry_msg"
  if [ "$total" -eq 1 ]; then exit "$LAST_RC"; fi
  [ "$failed" -eq 0 ] && exit 0
  [ "$moved" -eq 0 ] && exit "$LAST_RC"
  exit 1
}
if [ "${BASH_SOURCE[0]:-}" = "$0" ]; then move_main "$@"; exit $?; fi
