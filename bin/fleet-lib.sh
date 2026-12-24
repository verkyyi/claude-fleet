#!/bin/bash
# fleet-lib.sh — shared helpers for the multi-fleet model (a fleet ≡ a tmux
# session ≡ one repo). Sourced by the collector (write side) and the read-side
# producers (dashboard/backlog). See docs/dev/ARCHITECTURE.md.
#
# The collector does the EXPENSIVE session→repo resolution once per cycle and
# records it in $C/sessmap (session<TAB>slug<TAB>repo). Read-side producers use
# the CHEAP cached lookups below (no git/tmux forks), and fall back to the flat
# prmap/issues names when nothing resolves — so a single-fleet install behaves
# exactly as before.
#
# Shell-options policy (see CONTRIBUTING.md): this file is SOURCED, so it must
# NOT `set -u`/`set -o pipefail` — those would leak into every caller's shell and
# change behaviour far from here. Instead it is written to be safe under a `set -u`
# caller: every optional expansion is defaulted (`${VAR:-}`) and every helper
# returns cleanly.

# ---- the client's half (issue #4825, EPIC #4823 C2) ------------------------------
# What a client-only computer runs needs only a small part of this file, so that
# part is bin/fleet-client-core.sh — the dash cache dir ($FLEET_C), FLEET_CONF_DIR,
# the fleet confs and sockets, the node.env reads, the tool search — sourced here
# FIRST and defined nowhere else. It sits beside this file; a sandbox that links
# this file alone finds it beside the link's target.
# _flib_here — THIS file's directory, resolved once per source and shared by the
# blocks below. `${p%/*}` rather than `dirname` (issue #888): fleet-lib.sh is
# sourced by nearly every fleet script, so each `dirname` here was an exec on every
# dash repaint, every status render and every daemon tick. Inside the $(…) on
# purpose: `${BASH_SOURCE[0]}` is a "Bad substitution" under dash, and there it
# must kill only this subshell (→ empty, the blocks no-op), never the source.
# bash, sourced by an absolute plain path — how every daemon, hook and tick spells
# it — asks nobody: `cd <dir> && pwd` prints <dir> itself when <dir> is absolute,
# has no `.` / `..` / empty component and can be entered, and the shell is not
# `set -P`. Any other spelling (relative, `..`, a doubled slash, a directory that
# is gone), and zsh / sh, take the subshell as before. The eval keeps
# `${BASH_SOURCE[0]}` away from a POSIX sh's parser.
_flib_here=''
if [ -n "${BASH_VERSION:-}" ]; then
  eval '_flib_here=${BASH_SOURCE[0]:-}'
  _flib_here=${_flib_here%/*}
  case "$_flib_here/" in
    */./*|*/../*|*//*|*"
"*) _flib_here='' ;;
    /*) { [ -d "$_flib_here" ] && [ -x "$_flib_here" ]; } || _flib_here='' ;;
    *) _flib_here='' ;;
  esac
  case "$-" in *P*) _flib_here='' ;; esac
fi
[ -n "$_flib_here" ] || _flib_here="$(_s="${BASH_SOURCE[0]:-$0}"; [ "${_s#*/}" = "$_s" ] && _s="./$_s"
  cd "${_s%/*}/" 2>/dev/null && pwd)" 2>/dev/null
if [ -f "$_flib_here/fleet-client-core.sh" ]; then
  _FLEET_CORE_DIR=$_flib_here
else
  _FLEET_CORE_DIR="$(_s="${BASH_SOURCE[0]:-$0}"
    while [ -L "$_s" ]; do _l=$(readlink "$_s"); if [ "${_l#/}" != "$_l" ]; then _s=$_l; else _s=${_s%/*}/$_l; fi; done
    cd "${_s%/*}/" 2>/dev/null && pwd)" 2>/dev/null
fi
# a POSIX sh (dash) knows no BASH_SOURCE: there the sourcing script's own
# directory ($0 — e.g. `sh bin/hub-zoom.sh`) is where both files are
[ -f "$_FLEET_CORE_DIR/fleet-client-core.sh" ] || _FLEET_CORE_DIR="$(cd "${0%/*}/" 2>/dev/null && pwd)"
if [ -f "$_FLEET_CORE_DIR/fleet-client-core.sh" ]; then
  # shellcheck source=fleet-client-core.sh
  . "$_FLEET_CORE_DIR/fleet-client-core.sh"
else
  printf 'fleet-lib: fleet-client-core.sh not found beside %s\n' "${_flib_here:-?}" >&2
fi
# The agent adapter table (T620, EPIC T580 C4): what really differs between the
# agents a session runs — every reader asks it, never an agent's name. Generated
# from bin/fleet_agent_adapter.py; beside this file, else beside its link's target.
_flib_ad="$_flib_here/fleet-agent-adapter.sh"
[ -f "$_flib_ad" ] || _flib_ad="$(_s="${BASH_SOURCE[0]:-$0}"
  while [ -L "$_s" ]; do _l=$(readlink "$_s"); if [ "${_l#/}" != "$_l" ]; then _s=$_l; else _s=${_s%/*}/$_l; fi; done
  cd "${_s%/*}/" 2>/dev/null && pwd)/fleet-agent-adapter.sh" 2>/dev/null
# shellcheck source=fleet-agent-adapter.sh
[ -f "$_flib_ad" ] && . "$_flib_ad"
unset _flib_ad
# The coding agent a spawn falls back to when none was asked for (T1381): the
# asking session's own ($FLEET_ORIGIN_AGENT, fleet-mcp.py's spawn road stamps it
# from the caller's @cc_agent), else the fleet's FLEET_AGENT. The same order as
# bin/fleet_dispatch.py's resolve — that one decides; this only reads ahead of it.
fleet_dispatch_default() {
  case "${FLEET_ORIGIN_AGENT:-}" in
    claude|codex) printf '%s' "$FLEET_ORIGIN_AGENT" ;;
    *) printf '%s' "${FLEET_AGENT:-}" ;;
  esac
}

# GLOBAL-ONLY FLEET_* keys (issue #237): read machine-wide — one daemon serving
# EVERY fleet (collector, spinner, diskguard) or the SYSTEM-WIDE
# session cap — so a per-fleet value is a silent no-op at best, and for the caps
# actively wrong (one fleet raising the machine-wide ceiling for its own spawns).
# fleet_load_conf strips these from the per-fleet overlay so GLOBAL always wins.
# Keep this list in step with the @scope=global tags in conf/fleet.conf.reference —
# conf-surface-selftest.sh cross-checks the two so they can't drift.
_FLEET_GLOBAL_ONLY="FLEET_SESSION_WAKE_SLOTS FLEET_WAKE_SLOT_DIR FLEET_GLOBAL_MAX_SESSIONS FLEET_GH_TTL FLEET_STUCK_WORKING_SECS FLEET_STATE_IDLE_SECS FLEET_DEGENERATE_SECS FLEET_DEGENERATE_LINES FLEET_DEGENERATE_COOLDOWN_SECS FLEET_DEGENERATE_MARK_SECS FLEET_ACCOUNTS FLEET_ACCOUNT_LIMIT_TTL FLEET_ACCOUNT_CEILING FLEET_ACCOUNT_WARN_PCT FLEET_ACCOUNT_PAUSED FLEET_ACCOUNT_QUOTA_TTL FLEET_ACCOUNT_QUOTA_STALE FLEET_QUOTA_STALE_OK FLEET_ACCOUNT_VERDICT_REFETCH FLEET_ACCOUNT_PICK FLEET_ACCOUNT_PACE_LEAD FLEET_ACCOUNT_PACE_HOLD FLEET_ACCOUNT_PACE_MARGIN FLEET_ACCOUNT_PHASE FLEET_COLLECT_DEADLINE FLEET_COLLECT_GIT_BUDGET FLEET_COLLECT_GIT_SLOW FLEET_COLLECT_TICK_BUDGET FLEET_COLLECT_SOCKETS_BUDGET FLEET_COLLECT_SESSMAP_BUDGET FLEET_COLLECT_ISSUES_BUDGET FLEET_COLLECT_CTX_BUDGET FLEET_COLLECT_USAGE_BUDGET FLEET_COLLECT_SCRAPE_BUDGET FLEET_COLLECT_BANNER_BUDGET FLEET_COLLECT_BANNER_PER_WINDOW_MS FLEET_COLLECT_ESCALATE_BUDGET FLEET_COLLECT_AGENTCFG_BUDGET FLEET_COLLECT_SNAPSHOT_BUDGET FLEET_COLLECT_HUBSESS_BUDGET FLEET_COLLECT_VIEWS_BUDGET FLEET_NODE_ALIASES FLEET_COLLECT_STALE FLEET_COLLECT_KICK FLEET_COLLECT_KICK_COOLDOWN FLEET_COLLECT_KICK_TRACE FLEET_DAEMON_STALE_MULT FLEET_DAEMON_STALE_FLOOR FLEET_DAEMON_KICK FLEET_DAEMON_KICK_COOLDOWN FLEET_DAEMON_KICK_COOLDOWN_MULT FLEET_DAEMON_KICK_COOLDOWN_FLOOR FLEET_DAEMON_KICK_TRACE FLEET_DAEMON_RELOAD_AFTER FLEET_DAEMON_RELOAD_COOLDOWN FLEET_RESIDENT_WATCH FLEET_DAEMON_RESIDENT_GRACE FLEET_DAEMON_RESIDENT_COOLDOWN FLEET_DAEMON_DOMAIN_MIN FLEET_DAEMON_DOMAIN_KICK_WINDOW FLEET_DAEMON_IDLE_AFTER FLEET_LAUNCHD_PROBE FLEET_LAUNCHD_PROBE_WINDOW FLEET_LAUNCHD_PROBE_INTERVAL FLEET_LAUNCHD_PROBE_TTL FLEET_MODEL_FALLBACK FLEET_MODEL_LIMIT_TTL FLEET_MODEL_CAP_PCT FLEET_CLOSE_ON_EXIT FLEET_NOTIFY_CMD FLEET_ESCALATE_AFTER FLEET_ESCALATE_PERSON_ONLY FLEET_DISK_FLOOR_GB FLEET_DISK_WARN_GB FLEET_QUOTA_GATE FLEET_QUOTA_CEILING FLEET_QUOTA_ACCOUNT FLEET_QUOTA_BIN FLEET_RUNAWAY_CPU_PCT FLEET_RUNAWAY_CPU_SECS FLEET_RUNAWAY_CPU_ACTION FLEET_ORPHAN_CPU_PCT FLEET_ORPHAN_CPU_SECS FLEET_ORPHAN_CPU_ACTION FLEET_ORPHAN_EXTRA_RE FLEET_ORPHAN_LISTEN_SECS FLEET_ORPHAN_LISTEN_ACTION FLEET_ORPHAN_LISTEN_EVERY FLEET_ORPHAN_TREE_SECS FLEET_ORPHAN_TREE_EVERY FLEET_SELFTEST_REAP FLEET_SELFTEST_PROC_SECS FLEET_SELFTEST_PROC_GLOBS FLEET_DOCTOR_TESTTMUX_LIVE FLEET_DOCTOR_TESTTMUX_DEAD FLEET_ID_RECONCILE FLEET_DOCTOR_IDS_SLACK FLEET_LISTEN_EXEMPT_RE FLEET_LOAD_WARN_PER_CORE FLEET_FSEVENTSD_WARN_MB FLEET_FSEVENTSD_WATCHDOG FLEET_FSEVENTSD_RESTART_MB FLEET_FSEVENTSD_SWAP_MB FLEET_FSEVENTSD_COOLDOWN FLEET_DOCTOR_SPOTLIGHT FLEET_CODEX_VERSION_CHECK FLEET_DOCTOR_SLEEP FLEET_DOCTOR_SIRI FLEET_DOCTOR_ICLOUD FLEET_DOCTOR_NETWORK FLEET_DOCTOR_MCP FLEET_LOADGEN_MAX_PROCS FLEET_LOADGEN_MAX_SECS FLEET_LOADGEN_LOAD_PER_CORE FLEET_LOADGEN_CORE_PCT FLEET_USAGE_WARN_PCT FLEET_USAGE_CRIT_PCT FLEET_RATELIMIT_TTL FLEET_OPEN_LAPTOP FLEET_REAP_KEPT_PROCS FLEET_REAP_KEPT_MINAGE FLEET_ROTATE_LEASE_TTL FLEET_HELPER_NO_MCP FLEET_INFLIGHT_TTL FLEET_INSTALL_SYNC FLEET_INSTALL_SYNC_TIMEOUT FLEET_INSTALL_LOOP_MARGIN_SECS FLEET_KEEP_AGENTS_KEY FLEET_POOL_LAUNCH FLEET_POOL_SSH FLEET_DIRECT_SESSIONS FLEET_INSTALL_FOLLOW_STUCK_SECS FLEET_INSTALL_VERSIONS_KEEP_SECS FLEET_NODE_FOLLOW FLEET_NODE_FOLLOW_RETRY_SECS FLEET_ONBOARD FLEET_GUIDE_WAIT_SECS FLEET_GUIDE_COOLDOWN FLEET_GUIDE_SPEAK_SECS FLEET_GUIDE_MAX_TRIES FLEET_GUIDE_STUCK_SECS FLEET_GUIDE_OPEN_SECS FLEET_EXIT_CLOSE_SECS FLEET_AUTO_RESUME_SECS FLEET_CRED_REPORT_SECS FLEET_REPO_FOLLOW FLEET_REPO_FOLLOW_SECS FLEET_HOME_SYNC FLEET_HOME_SYNC_SECS FLEET_COLLECT_GUIDE_BUDGET FLEET_SSH_PUBLIC_HOST FLEET_SSH_PUBLIC_PORT FLEET_HEAVY FLEET_HEAVY_SLOTS FLEET_HEAVY_WAIT FLEET_HEAVY_RE FLEET_HEAVY_LIGHT_RE FLEET_MEMGUARD FLEET_MEM_SPIKE_GROW_MB FLEET_MEM_SPIKE_WINDOW FLEET_MEM_SPIKE_ACTION FLEET_MEM_PROC_HARD_PCT FLEET_MEM_EXEMPT_RE FLEET_MEM_ORPHAN_MB FLEET_MEM_ORPHAN_SECS FLEET_MEM_ORPHAN_ACTION FLEET_CRED_PROXY FLEET_CRED_MINT_WAIT FLEET_CRED_RELAY_URL FLEET_CRED_CENTRAL_URL FLEET_CRED_BUDGET FLEET_CRED_BUDGET_SECS FLEET_CRED_SEPARATE FLEET_CLAUDE_RSS_WARN_MB FLEET_ADMIT FLEET_ADMIT_MEM_FREE_PCT FLEET_ADMIT_PRESSURE FLEET_ADMIT_LOAD_PER_CORE FLEET_ADMIT_CPU_BUSY FLEET_ADMIT_LOAD_HARD_PER_CORE FLEET_ADMIT_RESERVE_MB FLEET_ADMIT_HYST_MB FLEET_ADMIT_SESSION_MB FLEET_ADMIT_SESSION_MB_MIN FLEET_ADMIT_SESSION_GROWTH FLEET_ADMIT_SETTLE_SECS FLEET_ADMIT_MAKE_ROOM FLEET_ADMIT_MAKE_ROOM_IDLE_SECS FLEET_ADMIT_MAKE_ROOM_MB FLEET_ADMIT_MAKE_ROOM_SECS FLEET_ADMIT_MAKE_ROOM_SETTLE FLEET_ADMIT_GUIDE_PASS FLEET_ADMIT_ROOM FLEET_ADMIT_CPU_SHARE FLEET_ADMIT_CPU_THROTTLE FLEET_ADMIT_CPU_SAMPLE_SECS FLEET_ADMIT_CPU_WINDOW_SECS FLEET_ADMIT_POD_CPU FLEET_FILES_WARN_PCT FLEET_PTY_WARN_PCT FLEET_MEM_NOTIFY_COOLDOWN FLEET_TRANSCRIPT_KEEP_DAYS FLEET_TRANSCRIPT_HELPER_KEEP_HOURS FLEET_TRANSCRIPT_ARCHIVE FLEET_TRANSCRIPT_ARCHIVE_EVERY FLEET_TRANSCRIPT_ARCHIVE_BUDGET FLEET_DISK_CACHE_RECLAIM FLEET_TMP_SWEEP FLEET_TMP_SWEEP_DAYS FLEET_GOCACHE_CAP FLEET_GOCACHE_MAX_AGE_HOURS FLEET_GOCACHE_MAX_GB FLEET_DISK_TIERS FLEET_DISK_STRIP_GB FLEET_DISK_RELEASE_GB FLEET_DISK_STRIP_IDLE FLEET_DISK_STRIP_EVERY FLEET_DISK_STRIP_BUDGET FLEET_DISK_RELEASE_EVERY FLEET_DISK_RELEASE_MAX FLEET_WORKTREE_UNLOCK_STALE FLEET_WORKTREE_LOCK_IDLE FLEET_NATIVE_WORKTREE_IDLE FLEET_BREW_PERMS FLEET_BREW_PERMS_EVERY FLEET_MACHINE_MAX_SESSIONS FLEET_MACHINE_SESSIONS_STALE FLEET_MOD FLEET_STATUS_7501 FLEET_STATUS_REPLAY_DEPTH FLEET_AGENT_YIELD FLEET_TOOL_YIELD FLEET_STREAM_RESUME FLEET_STREAM_RESUME_SECS FLEET_STREAM_RESUME_MAX FLEET_STREAM_RESUME_WINDOW FLEET_CODEX_TURN_RETRY FLEET_CODEX_TURN_RETRY_SECS FLEET_CODEX_TURN_RETRY_MAX FLEET_CODEX_TURN_RETRY_WINDOW FLEET_STALE_WORKING_SECS FLEET_AGENT_CFG FLEET_AGENT_LOCK FLEET_CFG_RESTART FLEET_CFG_RESTART_IDLE FLEET_CFG_RESTART_MAX FLEET_CFG_RESTART_DAY FLEET_NOTIFY FLEET_NOTIFY_JUMP_SECS FLEET_NOTIFY_DONE FLEET_NOTIFY_QUIET FLEET_CLIENT_PASTE FLEET_KEYS_PARITY FLEET_DASH_ORDER FLEET_KEY_PANEL FLEET_KEYS_EXTRA FLEET_KEY_PHONE FLEET_KEYS_PHONE_EXTRA FLEET_VIEW_CLOSED_HOURS FLEET_VIEW_LAND FLEET_VIEW_LANDED_SECS FLEET_TASK_AUTHORITY FLEET_TMUX_BACKGROUND"

# Source the GLOBAL fleet.conf on load + EXPORT the global-only keys (issue #399).
# ---------------------------------------------------------------------------------
# The $_FLEET_GLOBAL_ONLY keys — headline: the SYSTEM-WIDE cap FLEET_GLOBAL_MAX_SESSIONS
# — live in the install's global fleet.conf, a SIBLING of this bin/ dir. Historically
# a reader saw them only where a script explicitly `. "$BIN/../fleet.conf"`, and even
# then the assignments were NOT exported, so any value re-evaluated in a child the
# parent spawned via tmux (run-shell) fell back to the `:-8` default. Net (issue #399):
# an operator's FLEET_GLOBAL_MAX_SESSIONS=20 rendered as `/8` in the slots chip and
# gated at 8 in some spawn paths. fleet-lib.sh is the ONE choke point ~every reader
# sources (slots chip, spawn gate, daemons), so sourcing the global conf HERE — and
# EXPORTING the global-only keys so children/subshells inherit them — fixes every
# consumer at once. The per-fleet overlay (fleet_load_conf) still STRIPS these keys,
# so GLOBAL still wins over any per-fleet value (issue #237). Guarded against
# double-source; the conf is resolved relative to THIS file (via BASH_SOURCE, $0 under
# zsh), so a dev checkout / test bin with NO sibling fleet.conf is a clean no-op.
# FLEET_SKIP_GLOBAL_CONF=1 opts a hermetic caller out of both the source and the export
# (run-selftests.sh sets it so the gate stays install-independent).
# _flib_here (THIS file's directory) is resolved once, at the top.
if [ -z "${_FLEET_GLOBAL_CONF_SOURCED:-}" ] && [ -z "${FLEET_SKIP_GLOBAL_CONF:-}" ]; then
  _FLEET_GLOBAL_CONF_SOURCED=1
  _flib_dir="$_flib_here"
  # The team's defaults from the hub (issue #1722), FIRST so every file below
  # wins: written only by fleet-client-update.sh, each line fills a gap only.
  [ -f "$FLEET_CONF_DIR/hub-defaults.conf" ] && . "$FLEET_CONF_DIR/hub-defaults.conf"
  # The pool's settings from the hub (issue #2029) — FLEET_ACCOUNT_CEILING —
  # same rule: written only by fleet-hub-pool.sh, a gap filler. A file an older
  # release wrote still says FLEET_FAILOVER='1' (pool.move_when_full, retired by
  # T543): that line is read as never written, so the hub never turns it on.
  if [ -z "${FLEET_SKIP_HUB_POOL:-}" ] && [ -f "$FLEET_CONF_DIR/hub-pool.env" ]; then
    _flib_fo_set=${FLEET_FAILOVER+x}; _flib_fo=${FLEET_FAILOVER:-}
    . "$FLEET_CONF_DIR/hub-pool.env"
    if [ -n "$_flib_fo_set" ]; then FLEET_FAILOVER=$_flib_fo; else unset FLEET_FAILOVER; fi
    unset _flib_fo_set _flib_fo
  fi
  if [ -n "$_flib_dir" ] && [ -f "$_flib_dir/../fleet.conf" ]; then
    . "$_flib_dir/../fleet.conf"
  fi
  # ONE settings file per login (issue #979): $FLEET_CONF_DIR/fleet.settings, read
  # AFTER the install's fleet.conf so it wins. The install file stays a dual-read
  # fallback, so a setup that was never merged (fleet-settings.sh merge) loads
  # byte for byte as before. Not a `*.conf` on purpose: fleet_each_conf reads every
  # legacy $FLEET_CONF_DIR/*.conf as a fleet, and `fleet.conf` there would be read
  # as a fleet named `fleet` — the new default session name.
  [ -f "$FLEET_CONF_DIR/fleet.settings" ] && . "$FLEET_CONF_DIR/fleet.settings"
  # The machine's ONE config file (issue #1623), read last so it wins: once
  # fleet-conf.sh migrate has folded the files above into it (each kept as .bak),
  # it is the only one there. Its [node] section sits in a FLEET_SHELL guard, so
  # the shell reads [common] + [client] from the same file, with no mirror.
  [ -f "$FLEET_CONF_DIR/fleet.conf" ] && . "$FLEET_CONF_DIR/fleet.conf"
  # eval so the space-separated NAME list re-tokenizes under zsh too (an unquoted
  # $var is NOT word-split there); export of a name the conf left unset is harmless.
  eval "export $_FLEET_GLOBAL_ONLY"
  unset _flib_dir
fi

# The language-preservation rules (issue #620) — FLEET_LANG_RULE_RESUME / _SEED /
# _NOTICE, the sentences every fleet-injected English text ends with so a Chinese
# (or any non-English) session is not dragged back to English by the fleet's own
# automation. Kept in their own POSIX file because bin/set-claude-state.sh is
# `sh`-wired and cannot source this bash-only lib; sourcing it here means every
# bash consumer that already sources fleet-lib.sh has the rules for free. Resolved
# relative to THIS file (BASH_SOURCE, $0 under zsh) like the global conf above; a
# bin/ without it is a clean no-op, and the ${VAR:-} defaults at every call site
# keep a missing file from breaking an injection.
if [ -z "${FLEET_LANG_RULE_SEED:-}" ]; then
  _flang_dir="$_flib_here"
  # shellcheck source=/dev/null
  [ -n "$_flang_dir" ] && [ -r "$_flang_dir/fleet-lang.sh" ] && . "$_flang_dir/fleet-lang.sh"
  unset _flang_dir
fi
# Kept past the source for fleet_identity_triplet, which re-reads the global conf
# from a clean slate (issue #1498).
_FLEET_LIB_DIR="$_flib_here"
# Machine-wide, numeric-UID snapshot; an unavailable read never spawns a fallback ps.
fleet_ps() { python3 "$_FLEET_LIB_DIR/fleet_ps.py" "$@"; }
# fleet_ps_settled <fields> — fleet_ps for a reader whose answer gets WRITTEN DOWN
# (a window's wait reasons). The snapshot is unreadable for a moment of every
# refresh — older than its 5 s, or the publisher mid-write: on a managed machine
# about one read in seven — and that moment is no fact about any window. So a
# failed read is asked again, five reads half a second apart, never past the
# caller's deadline _FLEET_PS_SETTLE_BY (in $SECONDS; a pass sets one for all its
# windows). The table is left in _FLEET_PS_TABLE — no subshell of its own, so a
# readable snapshot costs what one fleet_ps did; rc 1, it empty: still unreadable.
# (Its readers hand it to awk as a here-document: no process, and POSIX — this
# file is parsed by sh and dash too.)
fleet_ps_settled() {
  local n=0
  while :; do
    _FLEET_PS_TABLE=$(fleet_ps "$@" 2>/dev/null) && [ -n "$_FLEET_PS_TABLE" ] && return 0
    _FLEET_PS_TABLE=''
    n=$((n + 1))
    [ "$n" -lt "${_FLEET_PS_SETTLE_TRIES:-5}" ] || return 1
    [ -z "${_FLEET_PS_SETTLE_BY:-}" ] || [ "$SECONDS" -lt "$_FLEET_PS_SETTLE_BY" ] || return 1
    sleep 0.5
  done
}
# The wait probes' read (fleet_window_bg_busy · _tool_busy · _human), into
# _FLEET_PS_TABLE. Asked by
# fleet_window_wait (_FLEET_PROBE_TRI set) it is the settled read, and a table that
# stays unreadable is its own answer, rc 3 «cannot tell» (_fleet_probe_blind) —
# never a yes or a no. Asked by anyone else: one read, and the probe's old answer
# (<default>), byte for byte.
_fleet_ps_probe() {
  if [ -n "${_FLEET_PROBE_TRI:-}" ]; then fleet_ps_settled "$@"; else _FLEET_PS_TABLE=$(fleet_ps "$@" 2>/dev/null); fi
}
_fleet_probe_blind() { [ -z "${_FLEET_PROBE_TRI:-}" ] || return 3; return "$1"; }

# shellcheck source=/dev/null
[ ! -f "$_FLEET_LIB_DIR/fleet-idle-activity.sh" ] || . "$_FLEET_LIB_DIR/fleet-idle-activity.sh"
unset _flib_here
# The versions lib (fleet.versions/<sha> housekeeping) — POSIX, sourced by the
# client and the installer too. One release line (issue #4671): no lane reader.
# shellcheck source=fleet-versions-lib.sh
[ -f "$_FLEET_LIB_DIR/fleet-versions-lib.sh" ] && . "$_FLEET_LIB_DIR/fleet-versions-lib.sh"

# ----------------------------------------------------------------- layout (#181)
# ONE DIRECTORY PER FLEET. A fleet's DURABLE state is keyed by its tmux SESSION
# name and lives under $FLEET_CONF_DIR/fleets/<sess>/ (conf, restore.map,
# bridge/{seen,since}, watch/{keys,needs}, sweep.due). Its RUNTIME cache is keyed
# by repo SLUG and lives under $FLEET_C/fleets/<slug>/ (issues, prmap, labels, …).
# Machine-wide state (sessmap, account.*, git_*/ctx_* window caches,
# usage, collapsed) lives under $FLEET_C/global/. Truly global durable state
# (accounts/, diskguard/, restore/{autorestore.on,restore.log}) is unchanged.
#
# These helpers are the SINGLE source of the on-disk layout — no call site should
# hand-build a slug/session-suffixed path. For a transition window (land→migrate)
# the READ-side helpers accept BOTH the new layout and the legacy flat one, so a
# running fleet keeps working until bin/fleet-migrate-layout.sh moves its state.

# The login's ONE settings file (issue #979) — machine-wide keys and the fleet's
# settings together. Sourced at the top of this lib after the install fleet.conf.
# Once the machine has its ONE config file (issue #1623) that file is the login's
# settings file — a write lands there, never in a fleet.settings it replaced.
fleet_settings_file() {
  if [ -f "$FLEET_CONF_DIR/fleet.conf" ]; then printf '%s/fleet.conf' "$FLEET_CONF_DIR"
  else printf '%s/fleet.settings' "$FLEET_CONF_DIR"; fi
}
# The machine's ONE config file (issue #1623) — may not exist yet (fleet-conf.sh).
fleet_machine_conf_file() { printf '%s/fleet.conf' "$FLEET_CONF_DIR"; }

# Durable per-fleet state dir for <sess> (created on demand). WRITERS use this.
fleet_state_dir() {
  local d="$FLEET_CONF_DIR/fleets/${1:-_}"
  [ -d "$d" ] || mkdir -p "$d" 2>/dev/null   # test first: no exec once it exists (#888)
  printf '%s' "$d"
}

# --- «an EPIC batch is running on this login» (issue #953; one mark PER BATCH, #2062) --
# /fleet-epic-run stamps $FLEET_CONF_DIR/global/epic-running.d/<repo slug>-<N> as
# the first command of every tick (bin/fleet-epic-heartbeat.sh) — one file per
# batch, so two loops on one login never overwrite each other's and a loop's
# --clear <N> takes only its own (issue #2062: #1935 and #1982 shared one file;
# whichever wrote last was the only batch anyone could see, and the first to end
# cleared both). bin/fleet-install-sync.sh defers the whole version switch while
# ANY mark is fresh, so the live install is never moved under a running batch —
# the loop's pane and its workers are idle between ticks, so the busy-window gate
# alone cannot see the batch. A LEASE, not a lock: fresh for its own `ttl:` (default
# 2700 s) counted from its `epoch:`, else from the file's mtime (a bare `touch` is a
# hand override). No gh, no tmux: the daemon that reads it has neither.
fleet_epic_running_dir() { printf '%s/global/epic-running.d' "$FLEET_CONF_DIR"; }
# fleet_epic_mark_file <repo|-> <N> — the mark ONE batch writes.
fleet_epic_mark_file() {
  local slug
  case "${1:-}" in ''|-) slug=_ ;; *) slug=$(fleet_slug "$1") ;; esac
  printf '%s/%s-%s' "$(fleet_epic_running_dir)" "$slug" "${2:-}"
}
# fleet_epic_running_marks — every mark on this login, one path per line (the
# directory's files); nothing when there is none.
# find, not a glob: zsh (a skill sourcing this lib, #1633) errors on an empty one.
fleet_epic_running_marks() {
  local d
  d=$(fleet_epic_running_dir)
  [ -d "$d" ] && find "$d" -maxdepth 1 -type f ! -name '*.tmp.*' 2>/dev/null | sort   # *.tmp.*: an atomic write in flight
  return 0
}
# fleet_epic_running_fresh — the ONE read install-sync, apply and the doctor make:
# 0 when ANY mark is fresh — prints every fresh one, youngest first, `; `-joined
# (`epic=<N> session=<sess> tick=<n> age=<s>s ttl=<s>s`) — 1 when every mark is
# stale (prints the youngest), 2 when there is none.
fleet_epic_running_fresh() {
  local f out rc age fresh='' stale='' stale_age=''
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    out=$(fleet_epic_running "$f"); rc=$?
    age=${out##*age=}; age=${age%%s*}
    case "$rc" in
      0) fresh="$fresh$age	$out
" ;;
      1) if [ -z "$stale" ] || [ "$age" -lt "$stale_age" ]; then stale="$out"; stale_age="$age"; fi ;;
    esac
  done <<EOF_MARKS
$(fleet_epic_running_marks)
EOF_MARKS
  if [ -n "$fresh" ]; then
    printf '%s' "$fresh" | sort -n | cut -f2- | awk 'NR > 1 { printf "; " } { printf "%s", $0 }'
    return 0
  fi
  if [ -n "$stale" ]; then printf '%s' "$stale"; return 1; fi
  return 2
}
# fleet_epic_running [<file>] — ONE mark: 0 fresh / 1 stale / 2 no mark; prints
#   epic=<N> session=<sess> tick=<n> age=<s>s ttl=<s>s[ live=<n> inflight=<n>]
# (the last two only when the mark carries them — issue #2247)
# With no <file> it is every mark on the login (fleet_epic_running_fresh), so an
# older caller that read "the" mark now sees every batch.
fleet_epic_running() {
  local f="${1:-}" epoch ttl age epic sess tick live inflight
  [ -n "$f" ] || { fleet_epic_running_fresh; return; }
  [ -f "$f" ] || return 2
  epoch=$(sed -n 's/^epoch: //p' "$f" | head -1)
  case "$epoch" in ''|*[!0-9]*)
    # GNU stat FIRST: `stat -f %m` on GNU means "filesystem status" and exits 0
    # with non-mtime output, so it must not win (fleet_inflight_count, same trap).
    epoch=$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null || echo 0) ;;
  esac
  case "$epoch" in ''|*[!0-9]*) epoch=0 ;; esac
  ttl=$(sed -n 's/^ttl: //p' "$f" | head -1)
  case "$ttl" in ''|*[!0-9]*|0) ttl="${FLEET_EPIC_RUNNING_TTL:-2700}" ;; esac
  epic=$(sed -n 's/^epic: //p' "$f" | head -1)
  sess=$(sed -n 's/^session: //p' "$f" | head -1)
  tick=$(sed -n 's/^tick: //p' "$f" | head -1)
  live=$(sed -n 's/^live: //p' "$f" | head -1); inflight=$(sed -n 's/^inflight: //p' "$f" | head -1)
  case "$live$inflight" in *[!0-9]*) live='' ;; esac
  [ -n "$inflight" ] || live=''
  age=$(( $(date +%s) - epoch )); [ "$age" -lt 0 ] && age=0
  printf 'epic=%s session=%s tick=%s age=%ss ttl=%ss' "${epic:--}" "${sess:--}" "${tick:--}" "$age" "$ttl"
  [ -z "$live" ] || printf ' live=%s inflight=%s' "$live" "$inflight"   # #2247: only when stamped
  [ "$age" -lt "$ttl" ]
}
# fleet_epic_holding — which fresh batches HOLD the install (issue #2247). One
# line per fresh mark, youngest first:
#   <active|idle>\t<mark file>\t<fleet_epic_running's line>
# `idle` = the mark says live 0 AND inflight 0 (no member session running, no
# member PR in flight — the loop only waits on the operator); anything else is
# `active`, and a mark with no live/inflight reading (an older loop, a bare
# `touch`) is `active` — the conservative reading, what every fresh mark was
# before. rc 0 when any line is `active`, 1 when every fresh mark is idle, 2 when
# no mark is fresh. install-sync defers only on `active` (and caps that hold).
fleet_epic_holding() {
  local f out age kind rows='' act=1
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    out=$(fleet_epic_running "$f") || continue
    age=${out##*age=}; age=${age%%s*}
    case "$out" in *' live=0 inflight=0') kind=idle ;; *) kind=active; act=0 ;; esac
    rows="$rows$age	$kind	$f	$out
"
  done <<EOF_HOLD
$(fleet_epic_running_marks)
EOF_HOLD
  [ -n "$rows" ] || return 2
  printf '%s' "$rows" | sort -n | cut -f2-
  return "$act"
}
# fleet_epic_stale_list [<driven refs>] — the batches NOBODY is driving (issue
# #1916): a mark gone stale whose EPIC is still OPEN, one line each,
#   <owner/name>\t<N>\t<age seconds>\t<the EPIC's title>
# «Open» is the collector's open-issue list (fleets/<slug>/issues — no gh here):
# no list, or the EPIC not on it ⇒ not open, not listed (a closed EPIC's leftover
# mark is history; an unread repo is never guessed). A mark with no repo (`-`) is
# never listed either. <driven refs> — `<owner/name>#<N>` words, the @epic of the
# windows still open — are skipped: that window's own row already says how it is.
fleet_epic_stale_list() {
  local driven=" ${1:-} " f out rc age n r t cache
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    out=$(fleet_epic_running "$f"); rc=$?
    [ "$rc" = 1 ] || continue
    n=${out#epic=}; n=${n%% *}
    case "$n" in ''|*[!0-9]*) continue ;; esac
    r=$(sed -n 's/^repo: //p' "$f" 2>/dev/null | head -1)
    case "$r" in ''|-|*[!A-Za-z0-9/._-]*) continue ;; */*) ;; *) continue ;; esac
    case "$driven" in *" $r#$n "*) continue ;; esac
    age=${out##*age=}; age=${age%%s*}
    cache="$FLEET_C/fleets/$(fleet_slug "$r")/issues"
    [ -s "$cache" ] || continue
    t=$(awk -F'\t' -v k="#$n" '$2 == k { t = $0; sub(/^[^\t]*\t[^\t]*\t[^\t]*\t/, "", t)
                                          gsub(/[\t\r\037]/, " ", t); print t; f = 1; exit }
                               END { exit !f }' "$cache" 2>/dev/null) || continue
    printf '%s\t%s\t%s\t%s\n' "$r" "$n" "$age" "$t"
  done <<EOF_STALE
$(fleet_epic_running_marks)
EOF_STALE
  return 0
}

# fleet_conf_reserved · fleet_each_conf · fleet_login_fleet: bin/fleet-client-core.sh (#4825).

# A session's conf path for READING, dual-layout: the new fleets/<sess>/conf if it
# exists, else the legacy flat <sess>.conf, else the NEW path (so passing this to a
# create still lands in the new layout). Never creates directories.
# _fleet_conf_file_v <sess> → the same path in $_fcf, nothing printed: fleet_load_conf
# and fleet_load_repo_conf ask through it, so finding the conf costs no process.
fleet_conf_file() { _fleet_conf_file_v "${1:-}"; printf '%s' "$_fcf"; }
_fleet_conf_file_v() {
  local sess="${1:-}" new old
  new="$FLEET_CONF_DIR/fleets/$sess/conf"; old="$FLEET_CONF_DIR/$sess.conf"
  # $FLEET_CONF_DIR/fleet.conf is the MACHINE's config (issue #1623), never the
  # legacy flat conf of a fleet named `fleet` — the default session name.
  fleet_conf_reserved "$sess" && old=''     # …nor the shell's shell.conf, nor the hub's defaults (#1722)
  if   [ -f "$new" ]; then _fcf=$new
  elif [ -n "$old" ] && [ -f "$old" ]; then _fcf=$old
  else                     _fcf=$new; fi
}

# repo (owner/name or any remote URL) → the tmux SESSION name of the configured
# fleet whose FLEET_REPO matches, or empty if none. Lets the repo-native daemons
# (watch) resolve which fleets/<sess>/ dir owns their state. Compares
# on normalized owner/name so URL vs slug forms match.
fleet_sess_for_repo() {
  local want sess conf rp tab
  tab=$(printf '\t')                                 # POSIX tab (ANSI-C quoting is a bashism dash ignores)
  want=$(fleet_norm_repo "${1:-}"); [ -n "$want" ] || return 0
  while IFS="$tab" read -r sess conf; do
    [ -n "$sess" ] || continue
    rp=$(fleet_repo_first "$sess")    # the conf's own repo, wherever it is put (#1937)
    [ "$(fleet_norm_repo "$rp")" = "$want" ] && { printf '%s' "$sess"; return 0; }
  done <<EOF
$(fleet_each_conf)
EOF
  return 0
}

# Per-fleet RUNTIME cache dir for <slug> (created on demand). The single source of
# the runtime layout: callers do "$(fleet_cache_dir "$slug")/issues" instead of
# hand-building "$FLEET_C/issues_$slug".
fleet_cache_dir() {
  local d="$FLEET_C/fleets/${1:-_}"
  [ -d "$d" ] || mkdir -p "$d" 2>/dev/null   # test first: no exec once it exists (#888)
  printf '%s' "$d"
}

# Machine-wide (non-fleet) runtime cache dir — sessmap, account.*, git_*/ctx_*
# window caches, usage, ratelimit, collapsed, config scratch. Created on demand.
fleet_cache_global() {
  local d="$FLEET_C/global"
  [ -d "$d" ] || mkdir -p "$d" 2>/dev/null   # test first: no exec once it exists (#888)
  printf '%s' "$d"
}

# fleet_model_limited_until <ledger-file> <account> <lowercase-model> <now>
# → fleet_model_until (0 = not capped). Shared by the account CLI and the modelcap
# sweep so alias/full-id matching, account isolation and latest-reset selection
# cannot drift. The writer stores lowercase models and integer epoch seconds.
# Builtins only: modelcap calls this in its parent shell, once per distinct pair,
# instead of starting fleet-account.sh (and its libraries) for every window (#674).
# The caller supplies its clock and lowercases the query before calling.
fleet_model_limited_until() {
  local file="${1:-}" account="${2:-}" model="${3:-}" now="${4:-0}"
  local row rest label stored until
  fleet_model_until=0
  [ -n "$model" ] && [ -r "$file" ] || return 0
  while IFS= read -r row || [ -n "$row" ]; do
    # Split explicitly: tab is IFS whitespace, so `read a m u` would collapse an
    # empty field and mistake the banner for a timestamp. Ignore incomplete rows.
    case "$row" in *$'\t'*$'\t'*) ;; *) continue ;; esac
    label=${row%%$'\t'*}; rest=${row#*$'\t'}
    [ "$label" = "$account" ] || continue
    stored=${rest%%$'\t'*}; rest=${rest#*$'\t'}; until=${rest%%$'\t'*}
    case "$until" in ''|*[!0-9]*) continue ;; esac
    [ "$until" -gt "$now" ] 2>/dev/null && [ "$until" -gt "$fleet_model_until" ] 2>/dev/null || continue
    if [[ "$model" == *"$stored"* || "$stored" == *"$model"* ]]; then
      fleet_model_until="$until"
    fi
  done < "$file"
  return 0
}

# --- helper `claude -p` auth (#497; T550, EPIC T542 C4) --------------------------
# A fleet helper `claude -p` (none calls it since the sleep digest left, T548) runs on
# the session credential it INHERITED when there is one — the Stop-hook path is a
# child of a worker's claude, which already talks to this login's credential proxy
# (ANTHROPIC_BASE_URL + CLAUDE_CODE_OAUTH_TOKEN), and the pool picks behind it —
# else on this login's own Claude login. It never picks among this login's
# accounts any more (the pick left with T550), so all that is left is to keep what
# was inherited. Sourced-library rules apply: no `set`, always returns 0.
fleet_helper_claude_auth() {
  return 0
}

# fleet_claude_export_auth <token-file-line> — export the credential a claude for
# one pool account runs on. A plain token (`claude setup-token`) goes in
# CLAUDE_CODE_OAUTH_TOKEN, as it always has. The marker `hub:<label>` (issue
# #1415) means the account is hub-managed: the ccquota agent keeps a SHORT-LIVED
# token in <accounts>/<label>.hub/.credentials.json and renews it before expiry.
# Claude Code re-reads that file on every request only when pointed at it through
# CLAUDE_SECURESTORAGE_CONFIG_DIR — the env var is read ONCE, at launch, so a
# session started on it would die when the token expires (measured, #1415).
# Sourced-library rules: no `set`, every expansion defaulted, always returns 0.
fleet_claude_export_auth() {
  case "${1:-}" in
    '') ;;
    hub:*)
      unset CLAUDE_CODE_OAUTH_TOKEN
      export CLAUDE_SECURESTORAGE_CONFIG_DIR="${FLEET_ACCOUNTS_DIR:-${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/accounts}/${1#hub:}.hub" ;;
    *)
      unset CLAUDE_SECURESTORAGE_CONFIG_DIR
      export CLAUDE_CODE_OAUTH_TOKEN="$1" ;;
  esac
  return 0
}

# Path to the sessmap for READING, dual-layout: the new global/sessmap if present,
# else the legacy flat one (cold start / pre-#181). Writers always write the new
# global/ path via fleet_cache_global.
fleet_sessmap_file() {
  local new="$FLEET_C/global/sessmap"
  [ -f "$new" ] && { printf '%s' "$new"; return; }
  printf '%s' "$FLEET_C/sessmap"
}

# fleet_origin_url <dir> — <dir>'s origin as WRITTEN (issue #4153). `git remote
# get-url` applies url.*.insteadOf, so on a machine with a git mirror (a personal
# pod's FLEET_GIT_MIRRORS) it answers the mirror's address and an identity check
# reads "not a checkout of owner/name". Read the config; get-url only when the
# config has none (an origin defined some other way). Same rc as get-url.
fleet_origin_url() {
  git -C "${1:-.}" config --get remote.origin.url 2>/dev/null \
    || git -C "${1:-.}" remote get-url origin 2>/dev/null
}

# git remote URL (or owner/name) → owner/name. Empty if it isn't GitHub-ish.
# Forkless (issue #888) — the same four edits, in the same order, as the
#   sed -E 's#^git@[^:]*:##; s#^https?://[^/]*/##; s#\.git$##; s#/+$##'
# it replaces: a daemon normalizes every queued repo on every tick. A value
# with a newline in it keeps the sed, whose edits are per LINE.
fleet_norm_repo() {
  local r="${1:-}"
  case "$r" in *"
"*) printf '%s' "$r" | sed -E 's#^git@[^:]*:##; s#^https?://[^/]*/##; s#\.git$##; s#/+$##'; return ;; esac
  case "$r" in git@*:*) r="${r#*:}" ;; esac
  case "$r" in http://*/*|https://*/*) r="${r#*://}"; r="${r#*/}" ;; esac
  r="${r%.git}"
  while :; do case "$r" in */) r="${r%/}" ;; *) break ;; esac; done
  printf '%s' "$r"
}

# ---- view sessions (issue #1489) ----------------------------------------------
# A shell or proxy client of this machine's fleet (fleet-remote-view.sh attach)
# gets a GROUPED session of its own, `<fleet>@view-<id>`: the fleet's windows,
# its own current window — so two people looking at one machine each see the row
# they picked. tmux then holds every window under two session names, and asked
# which session a window, pane or client is in (a bare session_name from a
# `-t @w` / `-t %p` / `$TMUX_PANE` context, or with no -t at all) it answers with
# the MOST RECENTLY ACTIVE of them — a shell typing on mac-a would make every hook
# in every worker pane resolve to its view session. Two rails:
#   • FLEET_SESSION_FMT — the fleet's own name from any context: a grouped
#     session's group is named after the fleet session it was grouped onto, so the
#     group name is the fleet's, and an ungrouped fleet has none. Every
#     display-message that resolves a window / pane / client to its fleet goes
#     through it (fleet-view-session-selftest.sh lints the bare session_name
#     form). fleet_session_canon does the same to a name already in hand.
#   • fleet_lw (below fleet_sockets) — `list-windows -a` prints every window once
#     PER SESSION that holds it; fleet_lw drops the view sessions' rows, so a
#     fleet script sees each window exactly once, under the fleet's name — the
#     pre-#1489 output byte for byte while no view session exists.
# A view session is never a fleet: fleet_sockets keys on the conf, and the
# list-sessions walkers (fleet-restore, the collector) skip it by name.
FLEET_SESSION_FMT='#{?#{session_group},#{session_group},#{session_name}}'
# fleet_session_canon <name> — the fleet session a session name belongs to.
fleet_session_canon() { printf '%s' "${1%%@view-*}"; }
# fleet_is_view_session <name> — a `<fleet>@view-<id>` session (never a fleet).
fleet_is_view_session() { case "${1:-}" in *@view-*) return 0 ;; esac; return 1; }

# fleet_pane_fmt <fmt> — <fmt> expanded for the CALLER'S OWN pane ($TMUX_PANE), or
# nothing + rc 1 when $TMUX_PANE is unset (issue #1537 ④). Never `-t ""`: tmux
# reads an empty target as "the current pane", which from a hook or a subshell
# that lost TMUX_PANE is whichever pane the operator happens to be looking at — a
# sender's @issue / @worktree read off someone else's window. Every read of the
# caller's own binding (fleet_seat, fleet-brief.sh, the report road) goes through
# here.
fleet_pane_fmt() {
  [ -n "${TMUX_PANE:-}" ] || return 1
  tmux display-message -p -t "$TMUX_PANE" "$1" 2>/dev/null
}
# fleet_pane_lost — 0 when the caller is INSIDE tmux ($TMUX set) yet has no
# $TMUX_PANE: the one state where a pane-identity read would silently fall back to
# the operator's current pane. A daemon (no $TMUX at all) is not this.
fleet_pane_lost() { [ -n "${TMUX:-}" ] && [ -z "${TMUX_PANE:-}" ]; }

# --- the `agent:<name>` address (EPIC #4333 C8, issue #4341) -----------------------
# fleet_win_for_agent <name> [<sock>] → the live window started from the agent file
# <name> (@agent_def, issue #3122) on this fleet's server. rc 0 + the id · rc 1 none
# · rc 2 several (one stderr line — two sessions from one template is allowed, and
# then the address is ambiguous, never a pick).
fleet_win_for_agent() {
  local name="${1:-}" sock="${2:-}" rows hits n
  case "$name" in ''|*[!A-Za-z0-9._:-]*) return 1 ;; esac
  if [ -n "$sock" ]; then
    rows=$(fleet_lw '#{window_id}|#{@agent_def}' tmux -L "$sock")
  else
    rows=$(fleet_lw '#{window_id}|#{@agent_def}')
  fi
  hits=$(printf '%s\n' "$rows" | awk -F'|' -v r="$name" '
    $2 == r { print $1 }
  ' | awk '!seen[$0]++')
  n=$(printf '%s' "$hits" | grep -c .)
  case "$n" in
    0) return 1 ;;
    1) printf '%s' "$hits"; return 0 ;;
  esac
  printf 'fleet: agent:%s is ambiguous — %s sessions run it\n' "$name" "$n" >&2
  return 2
}

# fleet_claude_has_agent_flag <claude binary> — rc 0 when that Claude Code knows
# `--agent` (issue #3122): asked once per binary (path + mtime), the answer kept
# under $FLEET_CONF_DIR/agents/. A binary that cannot be asked counts as knowing
# it (the launch is then exactly what the agent file says).
fleet_claude_has_agent_flag() {
  local bin="${1:-claude}" pth mt key dir
  pth=$(command -v "$bin" 2>/dev/null) || return 0
  mt=$(stat -c %Y "$pth" 2>/dev/null || stat -f %m "$pth" 2>/dev/null) || mt=0
  key=$(printf '%s %s' "$pth" "$mt" | cksum | awk '{print $1}')
  dir="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/agents"
  [ -f "$dir/agent-flag.$key.yes" ] && return 0
  [ -f "$dir/agent-flag.$key.no" ] && return 1
  # at most ~5 s: a binary that hangs on --help must not hang the launch with it
  local help hf hp i=0
  mkdir -p "$dir" 2>/dev/null || return 0
  hf="$dir/agent-flag.$key.$$"
  "$pth" --help > "$hf" 2>/dev/null &
  hp=$!
  while kill -0 "$hp" 2>/dev/null; do
    [ "$i" -ge 10 ] && { kill "$hp" 2>/dev/null; rm -f "$hf"; return 0; }
    sleep 0.5; i=$((i + 1))
  done
  help=$(cat "$hf" 2>/dev/null); rm -f "$hf"
  case "$help" in
    *"--agent <"*) : > "$dir/agent-flag.$key.yes" 2>/dev/null; return 0 ;;
    *) : > "$dir/agent-flag.$key.no" 2>/dev/null; return 1 ;;
  esac
}

# The tmux session the caller is running in (pane-targeted, client fallback).
fleet_current_session() {
  local s
  s=$(tmux display-message -p -t "${TMUX_PANE:-}" "$FLEET_SESSION_FMT" 2>/dev/null)
  [ -z "$s" ] && s=$(tmux display-message -p "$FLEET_SESSION_FMT" 2>/dev/null)
  printf '%s' "$s"
}

# _fleet_conf_sans_global <conf> → the conf's text minus every line assigning a
# $_FLEET_GLOBAL_ONLY key (`[export ]KEY=`), for the callers to eval. ONE awk that
# takes the space-separated list as it is (issue #1530): the `grep -Ev` it replaces
# needed the list joined with `|`, and `${_FLEET_GLOBAL_ONLY// /|}` — a pattern
# substitution over ~3.7 KB — cost ~95 ms per call on macOS's bash 3.2 under a
# UTF-8 locale (13 ms under C), on every conf load of every hot path.
_fleet_conf_sans_global() {
  awk -v g=" $_FLEET_GLOBAL_ONLY " '{
    k = $0; sub(/^[ \t]*/, "", k)
    if (k ~ /^export[ \t]/) sub(/^export[ \t]+/, "", k)
    if (match(k, /^[A-Za-z0-9_]+=/) && index(g, " " substr(k, 1, RLENGTH - 1) " ")) next
    print
  }' "$1"
}

# _fleet_conf_sans_global_v <conf> → the very same text in $_fcsg, read with
# builtins (bash; rc 1 = not read, the caller runs the awk): the line rule above,
# spelled out — leading blanks and one `export` aside, a line whose text up to its
# first `=` is a $_FLEET_GLOBAL_ONLY name is dropped, every other line is kept as
# it is — and the trailing newlines a `$(…)` would strip are stripped. A conf load
# was a subshell and an awk for this on every tick of every daemon; the text the
# caller evals is byte for byte the awk's, so what a conf DOES is untouched
# (bin/lib-core-forks-selftest.sh holds the two together over a corpus). The
# caller EMPTIES $_fcsg as it takes the text: a conf's lines left in a global
# would answer every `set | grep '^FLEET_'` a second time.
# Declined (rc 1, the awk answers as it always did) wherever the two could part,
# or the awk is the faster one:
#   · a NUL byte — bash 5's `$(…)` says so on stderr, a `read` does not;
#   · a byte ≥ 0x80 that is not well-formed UTF-8 — macOS awk stops at it under a
#     UTF-8 locale («towc: multibyte conversion failure», the conf is not loaded
#     from that line on), and well-formed UTF-8 under a locale that is neither
#     UTF-8 nor C — whatever that awk makes of it;
#   · a file that cannot be read;
#   · a conf over 1 KB (the ones on the machines are 0.2–0.8 KB): bash 3.2 reads
#     a file a byte at a time and looks each name up in a 3.7 KB list — about
#     50 µs a line — so past ~50 lines one awk is as quick as this loop.
# The loop runs in the C locale: bash 3.2 turns both sides of every match into
# wide characters under UTF-8, which made even a 30-line conf slower than the awk
# (the #1530 trap); bytes are what the rule is about anyway. The locale is the
# function's own (`local`) — bash 3.2 and 5 put the caller's back on return (the
# selftest checks); a bash 4, where nobody has checked, keeps its locale and reads
# only an all-ASCII conf.
_fleet_conf_sans_global_v() {
  _fcsg=''
  { [ -n "${BASH_VERSION:-}" ] && [ -f "$1" ] && [ -r "$1" ]; } || return 1
  local _t _l _k _n _o='' _hi=0 _nl='
' _b=' 	' _g=" $_FLEET_GLOBAL_ONLY "
  for _l in "${LC_ALL-}" "${LC_CTYPE-}" "${LANG-}"; do
    case "$_l" in ''|C|POSIX|*.UTF-8|*.utf8|*.UTF8|*.utf-8) ;; *) _hi=2 ;; esac
  done
  case "$BASH_VERSION" in
    3.*|[5-9].*|[1-9][0-9].*) local LC_ALL=C 2>/dev/null || return 1 ;;
    *) _hi=2 ;;
  esac
  # the whole file in ONE read: it ends at a NUL (rc 0), at 1025 bytes (rc 0), or
  # at the end of the file (rc 1) — only the last is a conf this road takes
  if IFS= read -r -d '' -n 1025 _t < "$1"; then return 1; fi
  [ "${#_t}" -le 1024 ] || return 1
  case "$_t" in *[!$'\x01'-$'\x7f']*) [ "$_hi" = 0 ] || return 1; _hi=1 ;; esac
  while [ -n "$_t" ]; do
    case "$_t" in *"$_nl"*) _l=${_t%%"$_nl"*}; _t=${_t#*"$_nl"} ;; *) _l=$_t; _t='' ;; esac
    if [ "$_hi" = 1 ]; then
      case "$_l" in *[!$'\x01'-$'\x7f']*) _fleet_utf8_ok "$_l" || return 1 ;; esac
    fi
    _k=$_l
    case "$_k" in [$_b]*) _k=${_k#"${_k%%[!$_b]*}"} ;; esac
    case "$_k" in "export "*|"export	"*) _k=${_k#export}; _k=${_k#"${_k%%[!$_b]*}"} ;; esac
    case "$_k" in
      *=*) _n=${_k%%=*}
           case "$_n" in ''|*" "*) ;; *) case "$_g" in *" $_n "*) continue ;; esac ;; esac ;;
    esac
    _o="$_o$_l$_nl"
  done
  while :; do case "$_o" in *"$_nl") _o=${_o%"$_nl"} ;; *) break ;; esac; done
  _fcsg=$_o
  return 0
}
# _fleet_utf8_ok <text> → 0 iff every byte ≥ 0x80 in it belongs to a well-formed
# UTF-8 sequence (RFC 3629: no overlong form, no surrogate, nothing past U+10FFFF).
# Bytes, so the caller has LC_ALL=C in force (_fleet_conf_sans_global_v's own).
_fleet_utf8_ok() {
  local _s=$1 _c=$'[\x80-\xbf]'
  while :; do
    _s=${_s#"${_s%%[!$'\x01'-$'\x7f']*}"}
    case "$_s" in
      '') return 0 ;;
      [$'\xc2'-$'\xdf']$_c*) _s=${_s:2} ;;
      $'\xe0'[$'\xa0'-$'\xbf']$_c*|[$'\xe1'-$'\xec']$_c$_c*|$'\xed'[$'\x80'-$'\x9f']$_c*|[$'\xee'-$'\xef']$_c$_c*) _s=${_s:3} ;;
      $'\xf0'[$'\x90'-$'\xbf']$_c$_c*|[$'\xf1'-$'\xf3']$_c$_c$_c*|$'\xf4'[$'\x80'-$'\x8f']$_c$_c*) _s=${_s:4} ;;
      *) return 1 ;;
    esac
  done
}

# Overlay a fleet's per-session conf ON TOP of the already-sourced global
# fleet.conf, so FLEET_REPO/FLEET_MAIN/FLEET_BASE_BRANCH/... target THIS fleet.
# Sources into the caller's shell (call it non-subshelled). No-op if absent.
#
# GLOBAL-ONLY keys ($_FLEET_GLOBAL_ONLY) are STRIPPED from the overlay before it is
# sourced (issue #237): they are read machine-wide, so a per-fleet value is a no-op
# at best and, for the SYSTEM-WIDE session cap, actively wrong — a per-fleet
# FLEET_GLOBAL_MAX_SESSIONS would otherwise raise the shared ceiling for THIS
# fleet's spawns (every spawn path + the dispatch/watch daemons load the overlay,
# then read that cap). Filtering here makes GLOBAL win, matching the modal's
# write-side, and everything else — comments, `source` includes, per-fleet keys —
# passes through verbatim.
fleet_load_conf() {
  # no argument at all: the capture as it was — under a caller's `set -u` the
  # unbound `$1` ends that subshell (a no-op load), not the caller's shell
  local conf
  if [ "$#" -gt 0 ]; then _fleet_conf_file_v "$1"; conf=$_fcf
  else conf=$(fleet_conf_file "$1"); fi
  [ -f "$conf" ] || return 0
  # eval the conf with global-only lines filtered out (rather than `. <(grep …)`:
  # process substitution is unreliable when this function runs inside a command
  # substitution, as the dispatch/watch subshell-capture paths do). Confs are
  # trusted assignments-only content, so eval-ing the filtered text is exactly what
  # sourcing would do, minus the stripped keys.
  local _flc_txt
  if _fleet_conf_sans_global_v "$conf"; then _flc_txt=$_fcsg; _fcsg=''
  else _flc_txt=$(_fleet_conf_sans_global "$conf"); fi
  eval "$_flc_txt"
  # The hub switch is per fleet (issue #1539): a conf that spells CCQUOTA_FLEET
  # hands ITS value to whatever this shell spawns (the claude in a pane, its hooks),
  # not just to this shell. A conf that does not spell it touches nothing.
  case "
$_flc_txt" in *"
CCQUOTA_FLEET="*|*"
export CCQUOTA_FLEET="*) export CCQUOTA_FLEET ;; esac
  # Every repo lives in repos/<slug>.conf (issue #1937): a fleet conf describes the
  # fleet only, so a repo key it spells — or the caller's environment or the global
  # conf carries, in a fleet that has a repos/ dir — is not this fleet's: dropped
  # before any overlay. No repos/ dir and no repo in the conf: untouched, as it
  # always was. (The old layout's conf-named repo was read until #4806; moving it
  # is fleet_conf_repo_migrate's.)
  if _fleet_conf_txt_names_repo "$_flc_txt" || [ -d "$FLEET_CONF_DIR/fleets/${1:-_}/repos" ]; then
    eval "unset $_FLEET_REPO_SCOPED"
  fi
  [ -d "$FLEET_CONF_DIR/fleets/${1:-_}/repos" ] || return 0
  local _wr
  if [ -n "${TMUX:-}" ] && [ -n "${TMUX_PANE:-}" ] \
     && [ "$(tmux display-message -p -t "$TMUX_PANE" "$FLEET_SESSION_FMT" 2>/dev/null)" = "$1" ]; then
    _wr=$(fleet_window_repo "$1" "$TMUX_PANE")
    [ -n "$_wr" ] && _fleet_repo_overlay "$1" "$_wr" && return 0
  fi
  _fleet_repo_overlay_first "$1"
  return 0
}

# _fleet_conf_txt_names_repo <conf text> → 0 iff the text assigns FLEET_REPO,
# FLEET_MAIN or FLEET_BASE_BRANCH: the old layout, where the fleet conf held its
# first repo (issue #1937) — none of it is read any more (#4806). Builtins only.
_fleet_conf_txt_names_repo() {
  case "
${1:-}" in *"
FLEET_REPO="*|*"
export FLEET_REPO="*|*"
FLEET_MAIN="*|*"
export FLEET_MAIN="*|*"
FLEET_BASE_BRANCH="*|*"
export FLEET_BASE_BRANCH="*) return 0 ;; esac
  return 1
}

# ---- repos a fleet hosts (issue #788) ---------------------------------------
# A fleet may host any number of repos — none included — all equal, and every one
# put the same way (issue #1937): an overlay at
#   $FLEET_CONF_DIR/fleets/<sess>/repos/<slug>.conf
# carrying FLEET_REPO / FLEET_MAIN / FLEET_BASE_BRANCH plus any per-repo override
# (FLEET_MODEL, FLEET_AGENT, FLEET_MCP_CONFIG, FLEET_DEPLOY_*, FLEET_SEED). The
# fleet conf holds only fleet-wide settings an overlay may override. Their order is
# repos/.order (one slug a line; fleet_repo_order_put), then any overlay it does
# not list. The OLD layout — the fleet conf naming its first repo — is not read
# (#4806); fleet_conf_repo_migrate moves it out. A
# window names its repo with the window option @repo=<owner/name>; `@norepo 1` marks
# a session that deliberately belongs to none. Every consumer resolves through the
# helpers below — never an ad-hoc `git remote` parse.

# Keys that describe ONE repo, so they must not leak into another repo's view when
# its overlay is applied: identity, where it deploys, and whether it is the login's
# seed repo (FLEET_SEED, issue #1167). They live only in a repo's overlay.
# Where it lives and how it lands (issue #3600) are its own too: FLEET_REMOTE ·
# FLEET_FORGE · FLEET_LAND (fleet_repo_forge).
_FLEET_REPO_SCOPED="FLEET_REPO FLEET_MAIN FLEET_BASE_BRANCH FLEET_DEPLOY_REF FLEET_DEPLOY_CHECK FLEET_REPO_SHORT FLEET_SEED FLEET_REMOTE FLEET_FORGE FLEET_LAND"

# _fleet_repo_first_file <sess> — sets _FLEET_FIRST_F to the fleet's first overlay
# (repos/.order, else the first repos/*.conf); rc 1 (empty) when it has none. A
# variable, not stdout: fleet_load_conf calls it on every load, without a fork.
_fleet_repo_first_file() {
  local d="$FLEET_CONF_DIR/fleets/${1:-_}/repos" s f
  [ -n "${ZSH_VERSION:-}" ] && setopt local_options null_glob
  _FLEET_FIRST_F=''
  if [ -f "$d/.order" ]; then
    while IFS= read -r s || [ -n "$s" ]; do
      [ -n "$s" ] && [ -f "$d/$s.conf" ] && { _FLEET_FIRST_F="$d/$s.conf"; return 0; }
    done < "$d/.order"
  fi
  for f in "$d"/*.conf; do
    [ -f "$f" ] && { _FLEET_FIRST_F="$f"; return 0; }
  done
  return 1
}

# _fleet_repo_overlay_first <sess> — apply the fleet's first repo's overlay (in the
# caller's shell): what a new-layout fleet conf loaded with no window resolves to,
# the repo the conf itself used to name. No repo ⇒ nothing, rc 1.
_fleet_repo_overlay_first() {
  _fleet_repo_first_file "${1:-}" || return 1
  eval "unset $_FLEET_REPO_SCOPED"
  # `_fcsg=;` first: the text is nobody's variable while it runs, as it was not
  # when it came out of a `$(…)` — a `set | grep ^FLEET_` must not find it twice
  if _fleet_conf_sans_global_v "$_FLEET_FIRST_F"; then eval "_fcsg=; $_fcsg"
  else eval "$(_fleet_conf_sans_global "$_FLEET_FIRST_F")"; fi
  return 0
}

# fleet_repo_order_put <sess> <repo> [first] — record <repo> in repos/.order: at the
# end (a repo added later), or first (the repo a fleet conf used to name). Moves it
# when listed already. fleet_repo_order_drop <sess> <repo> — take it out.
# The file is rewritten from the fleet's WHOLE current order (fleet_repos), so a
# repo it never listed keeps its place ahead of the one put last.
fleet_repo_order_put() {
  local d="$FLEET_CONF_DIR/fleets/${1:-_}/repos" s tmp r
  s=$(fleet_slug "$(fleet_norm_repo "${2:-}")"); [ -n "$s" ] || return 2
  mkdir -p "$d" 2>/dev/null || return 1
  tmp="$d/.order.tmp.$$"
  { if [ "${3:-}" = first ]; then printf '%s\n' "$s"; fi
    fleet_repos "${1:-}" | while IFS= read -r r; do
      r=$(fleet_slug "$r"); [ -n "$r" ] && [ "$r" != "$s" ] && printf '%s\n' "$r"
    done
    if [ "${3:-}" != first ]; then printf '%s\n' "$s"; fi
  } > "$tmp" 2>/dev/null
  mv -f "$tmp" "$d/.order" 2>/dev/null || { rm -f "$tmp"; return 1; }
}
fleet_repo_order_drop() {
  local d="$FLEET_CONF_DIR/fleets/${1:-_}/repos" s tmp
  s=$(fleet_slug "$(fleet_norm_repo "${2:-}")"); [ -n "$s" ] || return 2
  [ -f "$d/.order" ] || return 0
  tmp="$d/.order.tmp.$$"
  { grep -vxF -- "$s" "$d/.order" | grep . || true; } > "$tmp"
  if [ -s "$tmp" ]; then mv -f "$tmp" "$d/.order"; else rm -f "$tmp" "$d/.order"; fi
}

# fleet_conf_repo_migrate <sess> — move the OLD layout's repo out of the fleet conf
# (issue #1937): its repo-scoped lines (_FLEET_REPO_SCOPED) go into
# repos/<slug>.conf — ahead of whatever overlay that repo already had, which was
# always applied on top and so still wins — the repo goes first in repos/.order (so
# fleet_repos lists exactly what it did), and then the lines leave the conf. Both
# files are kept as .bak first. The fleet's identity is frozen BEFORE anything
# moves (fleet_uuid, issue #1936): the UUID was computed from these very lines.
# Idempotent: a conf that names no FLEET_REPO is left alone (rc 0, prints nothing —
# one with only a FLEET_MAIN stays the old layout, there is no slug to move it to);
# one that moved prints `moved <repo>`. rc 1 = could not (nothing half-moved: the
# conf is touched last), rc 2 = its FLEET_REPO is not owner/name (left as is).
fleet_conf_repo_migrate() {
  local sess="${1:-}" conf repo f tmp re
  conf=$(fleet_conf_file "$sess")
  [ -f "$conf" ] || return 0
  grep -Eq '^[[:space:]]*(export[[:space:]]+)?FLEET_REPO[[:space:]]*=' "$conf" || return 0
  repo=$(fleet_norm_repo "$( unset FLEET_REPO; . "$conf" >/dev/null 2>&1; printf '%s' "${FLEET_REPO:-}" )")
  case "$repo" in */*/*|/*|*/) return 2 ;; ?*/?*) ;; *) return 2 ;; esac
  fleet_uuid "$sess" >/dev/null 2>&1
  f=$(fleet_repo_conf_file "$sess" "$repo")
  mkdir -p "${f%/*}" 2>/dev/null || return 1
  re="^[[:space:]]*(export[[:space:]]+)?($(printf '%s' "$_FLEET_REPO_SCOPED" | tr ' ' '|'))[[:space:]]*="
  tmp="$f.tmp.$$"
  {
    printf "# claude-fleet: repo '%s' hosted by fleet '%s' — moved out of the fleet conf %s\n" \
      "$repo" "$sess" "$(date '+%Y-%m-%d %H:%M:%S')"
    printf '# Overlays the fleet conf for this repo'\''s windows. Optional overrides:\n'
    printf '# FLEET_MODEL, FLEET_AGENT, FLEET_MCP_CONFIG, FLEET_DEPLOY_*.\n'
    grep -E "$re" "$conf"
    if [ -f "$f" ]; then
      printf '# ---- the overlay this repo already had (it wins) ----\n'
      grep -Ev '^# (claude-fleet: repo |Overlays the fleet conf|FLEET_MODEL, FLEET_AGENT)' "$f"
    fi
  } > "$tmp" 2>/dev/null && sh -n "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  if [ -f "$f" ]; then cp -p "$f" "$(_fleet_bak_path "$f")" 2>/dev/null || { rm -f "$tmp"; return 1; }; fi
  mv -f "$tmp" "$f" || { rm -f "$tmp"; return 1; }
  fleet_repo_order_put "$sess" "$repo" first || return 1
  cp -p "$conf" "$(_fleet_bak_path "$conf")" 2>/dev/null || return 1
  # shellcheck disable=SC2086  # the key list splits on purpose
  fleet_conf_unset "$conf" $_FLEET_REPO_SCOPED || return 1
  printf 'moved %s\n' "$repo"
}

# _fleet_bak_path <file> → <file>.bak, or <file>.bak.<time> when that is taken.
_fleet_bak_path() {
  if [ -e "$1.bak" ]; then printf '%s.bak.%s' "$1" "$(date +%Y%m%d%H%M%S)"; else printf '%s.bak' "$1"; fi
}

# fleet_repo_conf_file <sess> <repo> → the overlay path for <repo> (may not exist).
# _fleet_repo_conf_file_v <sess> <repo> → the same path in $_frcf, nothing printed.
fleet_repo_conf_file() { _fleet_repo_conf_file_v "${1:-}" "${2:-}"; printf '%s' "$_frcf"; }
_fleet_repo_conf_file_v() {
  _fleet_norm_repo_v "${2:-}"; _fleet_slug_v "$_fnr"
  _frcf="$FLEET_CONF_DIR/fleets/${1:-_}/repos/$_fslug.conf"
}

# fleet_repos <sess> → every repo the fleet hosts, owner/name, one per line, in
# order: repos/.order, then any other repos/*.conf, deduplicated. Nothing for a
# fleet with no repo. The caller's env is untouched: a conf that is nothing but
# literal assignments is READ (_fleet_conf_lit_v, no process); any other is
# sourced in a subshell, as every one used to be.
# fleet_repos_v <sess> → the same list in $_frv (each repo ends in a newline),
# nothing printed: the frame renderers ask through it, so a fleet of plain confs
# costs them no process (the row producer ran 8 subshells a repo, every render).
# POSIX sh, like fleet_repos before it: dash and zsh read the list too
# (fleet_sess_for_repo; portability-selftest.sh runs it under each).
fleet_repos() { fleet_repos_v "${1:-}"; printf '%s' "$_frv"; }
fleet_repos_v() {
  local sess="${1:-}" d f s _fr_seen=' ' _fr_files _fr_nl
  _fr_nl='
'
  _fr_files=$_fr_nl; _frv=''
  [ -n "$sess" ] || return 0
  [ -n "${ZSH_VERSION:-}" ] && setopt local_options null_glob
  d="$FLEET_CONF_DIR/fleets/$sess/repos"
  if [ -f "$d/.order" ]; then
    while IFS= read -r s || [ -n "$s" ]; do
      [ -n "$s" ] && _fleet_repos_one "$d/$s.conf"
    done < "$d/.order"
  fi
  for f in "$d"/*.conf; do _fleet_repos_one "$f"; done
  return 0
}
# _fleet_repos_one <file> — fleet_repos_v's step: add <file>'s FLEET_REPO to $_frv
# unless already seen (the caller's _fr_seen). A file .order already named is
# not read a second time by the glob (the caller's _fr_files): its repo is seen.
_fleet_repos_one() {
  local r
  [ -f "$1" ] || return 0
  case "$_fr_files" in *"$_fr_nl$1$_fr_nl"*) return 0 ;; esac
  _fr_files="$_fr_files$1$_fr_nl"
  if _fleet_conf_lit_v "$1" FLEET_REPO; then r=$_fcl
  else r=$( unset FLEET_REPO; . "$1" >/dev/null 2>&1; printf '%s' "${FLEET_REPO:-}" ); fi
  _fleet_norm_repo_v "$r"; r=$_fnr
  case "$r" in ?*/?*) ;; *) return 0 ;; esac
  case "$_fr_seen" in *" $r "*) return 0 ;; esac
  _fr_seen="$_fr_seen$r "
  _frv="$_frv$r$_fr_nl"
}
# _fleet_norm_repo_v <url|owner/name> → $_fnr, fleet_norm_repo without the
# subshell its caller would capture it in (a value with a newline keeps it).
_fleet_norm_repo_v() {
  _fnr="${1:-}"
  case "$_fnr" in *"
"*) _fnr=$(fleet_norm_repo "$_fnr"); return 0 ;; esac
  case "$_fnr" in git@*:*) _fnr="${_fnr#*:}" ;; esac
  case "$_fnr" in http://*/*|https://*/*) _fnr="${_fnr#*://}"; _fnr="${_fnr#*/}" ;; esac
  _fnr="${_fnr%.git}"
  while :; do case "$_fnr" in */) _fnr="${_fnr%/}" ;; *) break ;; esac; done
  return 0
}
# _fleet_conf_lit_v <file> <KEY> → $_fcl = what KEY holds after `unset KEY; .
# <file>`, read with builtins — rc 0 only for a file sourcing could not read any
# other way: every line blank, a `#` comment, or ONE literal assignment
# `[export ]NAME=value` whose value is empty, a bare word of [A-Za-z0-9_./:@%+,-],
# '…' or "…" (no $ ` \ inside), with nothing after it but blanks or a comment.
# Anything else — an expansion, a command, a continuation, a carriage return, a
# name bash keeps read-only — is rc 1 and the caller sources the file as before.
# bash only (zsh and sh take rc 1). Letters are spelled out: a range collates.
_fleet_conf_lit_v() {
  _fcl=''
  [ -n "${BASH_VERSION:-}" ] && [ -r "$1" ] || return 1
  local _l _n _v _rest _b=$' \t' _al=abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ _dg=0123456789
  while IFS= read -r _l || [ -n "$_l" ]; do
    _l=${_l#"${_l%%[!$_b]*}"}
    case "$_l" in ''|'#'*) continue ;; esac
    case "$_l" in "export "*|"export	"*) _l=${_l#export}; _l=${_l#"${_l%%[!$_b]*}"} ;; esac
    _n=${_l%%=*}
    [ "$_n" != "$_l" ] || return 1
    case "$_n" in ''|[!${_al}_]*|*[!${_al}${_dg}_]*) return 1 ;; esac
    case "$_n" in BASHOPTS|BASH_VERSINFO|EUID|PPID|SHELLOPTS|UID) return 1 ;; esac
    _v=${_l#*=}
    case "$_v" in
      '"'*) _v=${_v#\"}; _rest=${_v#*\"}; [ "$_rest" != "$_v" ] || return 1; _v=${_v%%\"*}
            case "$_v" in *[\$\`\\]*) return 1 ;; esac ;;
      "'"*) _v=${_v#\'}; _rest=${_v#*\'}; [ "$_rest" != "$_v" ] || return 1; _v=${_v%%\'*} ;;
      *)    _rest=${_v#"${_v%%[!${_al}${_dg}_./:@%+,-]*}"}; _v=${_v%"$_rest"} ;;
    esac
    case "$_rest" in
      '') ;;
      [$_b]*) _rest=${_rest#"${_rest%%[!$_b]*}"}; case "$_rest" in ''|'#'*) ;; *) return 1 ;; esac ;;
      *) return 1 ;;
    esac
    [ "$_n" = "$2" ] && _fcl=$_v
  done < "$1"
  return 0
}

# fleet_repo_first <sess> → the fleet's FIRST repo (owner/name), or nothing for a
# fleet with none: what "the fleet conf's own repo" meant before every repo moved
# into repos/ (issue #1937) — a migrated fleet answers exactly the repo its conf
# named, so a store keyed on it (the bridge's bridge/, the collector's sessmap,
# restore's FLEET row) stays where it was.
fleet_repo_first() {
  local r; r=$(fleet_repos "${1:-}")
  printf '%s' "${r%%
*}"
}

# fleet_repo_hosted <sess> <repo> → 0 iff the fleet hosts <repo>.
fleet_repo_hosted() {
  local want all; want=$(fleet_norm_repo "${2:-}")
  [ -n "$want" ] || return 1
  # Captured, not piped into `grep -q`: grep quits on the first match, and under a
  # caller's `set -o pipefail` fleet_repos' SIGPIPE'd printf then fails the whole
  # pipeline — so the FIRST hosted repo read as not hosted (issue #793).
  all=$(fleet_repos "${1:-}")
  printf '%s\n' "$all" | grep -qxF "$want"
}

# fleet_repo_mains <sess> → each hosted repo's base checkout (FLEET_MAIN), one per
# line — what the base-readonly guard protects. Degenerate: the fleet conf's one.
fleet_repo_mains() {
  local r
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    ( fleet_load_repo_conf "$1" "$r" >/dev/null 2>&1 && [ -n "${FLEET_MAIN:-}" ] \
        && printf '%s\n' "$FLEET_MAIN" )
  done <<EOF
$(fleet_repos "${1:-}")
EOF
  return 0
}

# fleet_window_loop <sess> <window-target> → `active <reason>` | `none <reason>`
# (issue #1331), exit 0 iff active. "This window has a Loop pending": its @loop mark
# (ScheduleWakeup / CronCreate, written by the PostToolUse hook, expiry judged here
# by the reader) or a fleet-loop.py ledger that will still deliver. The ONE answer —
# bin/fleet_loop_mark.py is the implementation, Python readers import it directly.
# A window with neither option set answers `none unset` with one tmux read.
fleet_window_loop() {
  local sess="${1:-}" t="${2:-}" raw bin
  [ -n "$t" ] || { echo 'none no-target'; return 1; }
  raw=$(_fleet_tmux "$sess" display-message -p -t "$t" '#{@loop}#{@handoff_manifest}' 2>/dev/null)
  [ -n "$raw" ] || { echo 'none unset'; return 1; }
  bin="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"
  if [ -n "${TMUX:-}" ]; then python3 "$bin/fleet_loop_mark.py" window "$t"
  else python3 "$bin/fleet_loop_mark.py" window "$t" --socket-name "$(fleet_socket "$sess")"; fi
}

# fleet_window_repo <sess> <window-target> → the window's repo (owner/name), or
# NOTHING when unknown — the caller then skips the window, it never guesses:
#   1. @repo, when stamped;
#   2. @norepo=1 → deliberately none (empty);
#   3. derived ONCE from @worktree's git origin, and stamped as @repo;
#   4. the fleet's only repo, when it hosts exactly one (not stamped: it is a
#      default, not a fact about the window);
#   5. else unknown.
# Works inside a pane (bare tmux) and from a daemon (the fleet's own -L socket).
fleet_window_repo() {
  local sess="${1:-}" t="${2:-}" raw r norepo wt n
  [ -n "$t" ] || return 0
  # One read, '|'-separated: a printable sentinel (tmux <=3.4 vis-escapes control
  # bytes in formats), @worktree LAST so a path containing '|' stays intact.
  raw=$(_fleet_tmux "$sess" display-message -p -t "$t" '#{@repo}|#{@norepo}|#{@worktree}' 2>/dev/null)
  r=${raw%%|*}; raw=${raw#*|}; norepo=${raw%%|*}; wt=${raw#*|}
  [ -n "$r" ] && { printf '%s' "$r"; return 0; }
  [ "$norepo" = 1 ] && return 0
  if [ -n "$wt" ] && [ -d "$wt" ]; then
    r=$(fleet_norm_repo "$(fleet_origin_url "$wt")")
    case "$r" in
      ?*/?*) _fleet_tmux "$sess" set-option -w -t "$t" @repo "$r" 2>/dev/null
             printf '%s' "$r"; return 0 ;;
    esac
  fi
  [ -n "$sess" ] || sess=$(_fleet_tmux '' display-message -p -t "$t" "$FLEET_SESSION_FMT" 2>/dev/null)
  r=$(fleet_repos "$sess")
  n=$(printf '%s' "$r" | grep -c .)
  [ "$n" = 1 ] && printf '%s' "$r"
  return 0
}

# _fleet_repo_overlay <sess> <repo> — apply <repo>'s overlay on top of the ALREADY
# loaded fleet conf, in the caller's shell; the scoped keys any other repo left are
# dropped first so they cannot leak across. Returns 1 (env untouched) when <repo>
# is not hosted — has no overlay.
_fleet_repo_overlay() {
  local want f
  _fleet_norm_repo_v "${2:-}"; want=$_fnr; [ -n "$want" ] || return 1
  _fleet_repo_conf_file_v "$1" "$want"; f=$_frcf
  [ -f "$f" ] || return 1
  eval "unset $_FLEET_REPO_SCOPED"
  if _fleet_conf_sans_global_v "$f"; then eval "_fcsg=; $_fcsg"
  else eval "$(_fleet_conf_sans_global "$f")"; fi
  return 0
}

# fleet_load_repo_conf <sess> <repo> — like fleet_load_conf, but for a NAMED repo
# rather than the caller's window: the fleet conf, then <repo>'s overlay. Returns 1
# when the fleet does not host <repo> (the fleet conf is still loaded).
fleet_load_repo_conf() {
  local conf; _fleet_conf_file_v "${1:-}"; conf=$_fcf
  # First the per-repo keys go back to what they were before ANY conf was loaded
  # (issue #978): else, in a shell that already applied repo B's overlay (a pane of
  # B spawning for A), a key A's overlay leaves unset would keep B's value instead
  # of falling back to the fleet's.
  _fleet_repo_keys_reset
  local _flr_txt=''
  if [ -f "$conf" ]; then
    if _fleet_conf_sans_global_v "$conf"; then _flr_txt=$_fcsg; _fcsg=''
    else _flr_txt=$(_fleet_conf_sans_global "$conf"); fi
    eval "$_flr_txt"
  fi
  # A fleet conf names no repo (issue #1937): one that still does is not read
  # (#4806), and <repo>'s overlay is required.
  ! _fleet_conf_txt_names_repo "$_flr_txt" || eval "unset $_FLEET_REPO_SCOPED"
  _fleet_repo_overlay "${1:-}" "${2:-}"
}

# ---- per-repo settings (issue #978) -----------------------------------------
# Every key a repo overlay sets wins for THAT repo, falling back to the fleet
# conf's value when the overlay leaves it unset (then the global fleet.conf's, then
# the reader's own default). The keys readers DOCUMENTEDLY resolve per repo — keep
# in step with the "per-repo settings" block in conf/fleet.conf.reference:
#   identity/deploy (_FLEET_REPO_SCOPED)  FLEET_REPO FLEET_MAIN FLEET_BASE_BRANCH
#                                         FLEET_DEPLOY_REF FLEET_DEPLOY_CHECK FLEET_REPO_SHORT
#   launch                                FLEET_MODEL FLEET_AGENT FLEET_MCP_CONFIG
#   setup + switches (#978)                    $_FLEET_REPO_OVERRIDABLE
# An in-pane reader gets its window's repo for free (fleet_load_conf is window-
# aware); a reader OUTSIDE the window (daemon, spawner, sleep/failover) resolves the
# repo first — fleet_window_repo / fleet_worktree_repo — then asks
# fleet_repo_conf_get, or loads fleet_load_repo_conf itself. A fleet with no
# repos/ overlay answers with the fleet conf's value, byte for byte.
_FLEET_REPO_OVERRIDABLE="FLEET_WORKTREE_SETUP FLEET_WORKTREE_SETUP_TIMEOUT FLEET_BASE_DEPS FLEET_SLEEP_MCP_RESTARTABLE FLEET_CLEANUP FLEET_CHECK_CMD FLEET_CHECK_TIMEOUT FLEET_CHECK_REQUIRED"

# fleet_task_authority [<sess> <repo>] → who runs this LOGIN's tasks (issue #4901):
# legacy | frozen | hub as its fleet.conf [node] says — the hub answers it per
# person (#4896) and the authority sync writes the line (fleet_repo_authority.py
# --sync); empty = never selected. A global-only key: a fleet conf or a repo
# overlay cannot set it (fleet-conf.sh migrate comments an old overlay line out),
# so <sess> <repo> change nothing.
fleet_task_authority() {
  printf '%s' "${FLEET_TASK_AUTHORITY:-}"
}

# A worktree remembers the hub task record it was opened for (issue #4897, EPIC
# #4895 批 0): `fleet-task` in its own git dir (`.git/worktrees/<name>/`, never the
# tree — no file shows as dirty), so the reapers can ask the RECORD whether the
# work is over after its window is gone. Written by the spawners when a session
# carries --task; none ⇒ every reader is byte for byte what it was.
#   fleet_worktree_task_mark <dir> <T<n>>   (best effort, rc 1 on a bad ref / dir)
#   fleet_worktree_task <dir>               → T<n> on stdout, rc 1 when none
fleet_worktree_task_mark() {
  local gd
  case "${2:-}" in T[1-9]*) case "${2#T}" in *[!0-9]*) return 1 ;; esac ;; *) return 1 ;; esac
  gd=$(git -C "${1:-/nonexistent}" rev-parse --absolute-git-dir 2>/dev/null) || return 1
  case "$gd" in /*) [ -d "$gd" ] || return 1 ;; *) return 1 ;; esac
  printf '%s\n' "$2" > "$gd/fleet-task" 2>/dev/null
}
fleet_worktree_task() {
  local gd t
  gd=$(git -C "${1:-/nonexistent}" rev-parse --absolute-git-dir 2>/dev/null) || return 1
  case "$gd" in /*) ;; *) return 1 ;; esac
  [ -f "$gd/fleet-task" ] || return 1
  t=$(head -n 1 "$gd/fleet-task" 2>/dev/null)
  case "$t" in T[1-9]*) case "${t#T}" in *[!0-9]*) return 1 ;; esac ;; *) return 1 ;; esac
  printf '%s\n' "$t"
}
# …and its window's ID beside it (EPIC T497 C4: `fleet-id` in the same git dir) —
# the identity a worktree's reader joins on once the window is gone; the T record
# above is still written (双写) until the switch.
#   fleet_worktree_id_mark <dir> <ID>   (best effort, rc 1 on a bad ID / dir)
#   fleet_worktree_id <dir>             → the ID on stdout, rc 1 when none
fleet_worktree_id_mark() {
  local gd
  fleet_is_fid "${2:-}" || return 1
  gd=$(git -C "${1:-/nonexistent}" rev-parse --absolute-git-dir 2>/dev/null) || return 1
  case "$gd" in /*) [ -d "$gd" ] || return 1 ;; *) return 1 ;; esac
  printf '%s\n' "$2" > "$gd/fleet-id" 2>/dev/null
}
fleet_worktree_id() {
  local gd t
  gd=$(git -C "${1:-/nonexistent}" rev-parse --absolute-git-dir 2>/dev/null) || return 1
  case "$gd" in /*) ;; *) return 1 ;; esac
  [ -f "$gd/fleet-id" ] || return 1
  t=$(head -n 1 "$gd/fleet-id" 2>/dev/null)
  fleet_is_fid "$t" || return 1
  printf '%s\n' "$t"
}
# A task's sessions go by the task's own ID (EPIC T644 C2): the hub mints it with
# the record (C1, the record's `fid`), and the first window opened for the task
# takes it as its @fleet_id; a redo here is the same ID's next attempt.
#   fleet_task_fid <T<n>>   → the record's ID: $FLEET_TASK_FID when it says
#                             `T<n>=<ID>` (the dispatch that just wrote the record),
#                             else the hub's record (`fleet-task-record.sh get`); rc 1
#                             none (no hub, a hub before `task_ids`, a record not
#                             backfilled)
#   fleet_task_take <T<n>>  → `<ID>\t<here|first>` rc 0: the window may carry it
#                             (fleet_id.py take); `<ID>\telsewhere` rc 2: another
#                             machine holds it, or the hub could not say — the
#                             window takes a new ID whose prev is the task's; rc 1
#                             the record has no ID (the old road, byte for byte)
fleet_task_fid() {
  local t="${1:-}" f='' out
  case "$t" in T[1-9]*) case "${t#T}" in *[!0-9]*) return 1 ;; esac ;; *) return 1 ;; esac
  case "${FLEET_TASK_FID:-}" in "$t="*) f=${FLEET_TASK_FID#"$t="} ;; esac
  if ! fleet_is_fid "$f"; then
    out=$(FLEET_HUB_TIMEOUT="${FLEET_TASK_FID_TIMEOUT:-5}" bash "$_FLEET_LIB_DIR/fleet-task-record.sh" get "$t" 2>/dev/null) || return 1
    f=$(printf '%s' "$out" | python3 -c 'import json,sys
try:
    d = json.load(sys.stdin)
except ValueError:
    d = {}
t = d.get("task") if isinstance(d, dict) else None
print((t or {}).get("fid", "") if isinstance(t, dict) else "")' 2>/dev/null)
  fi
  fleet_is_fid "$f" || return 1
  printf '%s' "$f"
}
fleet_task_take() {
  local f how
  f=$(fleet_task_fid "${1:-}") || return 1
  how=$(FLEET_HUB_TIMEOUT="${FLEET_TASK_FID_TIMEOUT:-5}" python3 "$_FLEET_LIB_DIR/fleet_id.py" take "$f" 2>/dev/null)
  case "$how" in here|first) printf '%s\t%s' "$f" "$how"; return 0 ;; esac
  printf '%s\telsewhere' "$f"
  return 2
}
# fleet_task_closed <T<n>> — is the record closed (收口)? rc 0 closed (its verdict
# — SUCCEEDED / FAILED / CANCELLED / REFUSED — on stdout), 1 still open, 3 unknown
# (no hub, no answer). Unknown never reads as closed: a reaper keeps on 3.
# --worktree keeps controlled Task environments independently of old results.
# FLEET_TASK_CLOSED_CMD is the seam (a selftest's answer, same contract).
fleet_task_closed() {
  local out rc
  case "${1:-}" in T[1-9]*) case "${1#T}" in *[!0-9]*) return 3 ;; esac ;; *) return 3 ;; esac
  if [ -n "${FLEET_TASK_CLOSED_CMD:-}" ]; then out=$("$FLEET_TASK_CLOSED_CMD" "$@" 2>/dev/null); rc=$?
  else out=$(python3 "$_FLEET_LIB_DIR/fleet_task_control.py" closed --task "$1" "${@:2}" 2>/dev/null); rc=$?; fi
  case "$rc" in 0|1) ;; *) return 3 ;; esac
  printf '%s\n' "$out" | head -n 1
  return "$rc"
}

# A capable node checks the hub immediately before new dispatch, including a
# local scratch without a lease. Hub outage is unknown, never legacy fallback.
# No hub and no explicit selection remains byte-for-byte the legacy path. The
# hub answers for this login's PERSON (issue #4901); the repo only names the
# start's worktree. fleet_repo_authority_guard <repo> [--gate|--finish] [<sess>].
fleet_repo_authority_guard() {
  local repo="${1:-}" phase="${2:---gate}" sess="${3:-${FLEET_SESSION:-}}" selected result
  FLEET_AUTHORITY_RESULT=''; FLEET_AUTHORITY_ERROR=''
  [ -n "$repo" ] || return 0
  selected=$(fleet_task_authority "$sess" "$repo")
  if [ "${CCQUOTA_FLEET:-0}" != 1 ] && [ -z "$selected" ]; then return 0; fi
  # the token: fleet_hub_rest reads it in-process (T992, fleet_node_http) — the
  # shell road (_fleet_hub_env: a Python to ask the proxy) only for a seam or
  # FLEET_NODE_HTTP=0
  result=$( { if [ -n "${FLEET_HUB_AUTHORITY_CMD:-}" ] || [ "${FLEET_NODE_HTTP:-1}" = 0 ] || [ -n "${FLEET_HUB_CURL:-}" ]; then
      _fleet_hub_env; fi
    if [ -n "${FLEET_HUB_AUTHORITY_CMD:-}" ]; then "$FLEET_HUB_AUTHORITY_CMD" "$repo" "$phase"
    else python3 "$_FLEET_LIB_DIR/fleet_repo_authority.py" "$repo" "$phase"; fi; } 2>&1 ) || {
      FLEET_AUTHORITY_ERROR=${result:-'repo authority: check failed without a diagnostic; check node/Hub availability'}
      printf '%s\n' "$FLEET_AUTHORITY_ERROR" >&2
      return 1
    }
  FLEET_AUTHORITY_RESULT=$result
  # A start reserves nothing (EPIC T497 C8): the window's ID admits it.
  if [ "$phase" = --finish ]; then
    printf '%s' "$result" | python3 -c 'import json,sys; json.load(sys.stdin)' 2>/dev/null || {
      FLEET_AUTHORITY_ERROR='repo authority: invalid Hub response; expected JSON'
      return 1
    }
  fi
  printf '%s\n' "$FLEET_AUTHORITY_RESULT"
}

# The per-repo keys as they stood when this lib was sourced (global fleet.conf +
# the caller's environment): the baseline _fleet_repo_keys_reset restores. A key set
# then is re-ASSIGNED (keeps its export flag); one unset then is unset again.
_fleet_repo_keys_snapshot() {
  local _k
  for _k in $(printf '%s' "$_FLEET_REPO_OVERRIDABLE"); do
    if eval "[ -n \"\${$_k+x}\" ]"; then
      eval "printf '%s=%q\n' \"\$_k\" \"\${$_k}\""
    else
      printf 'unset %s\n' "$_k"
    fi
  done
}
# _fleet_repo_keys_snapshot_v → the same text in $_fleet_repo_keys_base, built with
# `printf -v` (bash): every script that sources this file took the snapshot through
# a `$(…)` with a `$(printf …)` inside it — two processes a source, for a value
# most callers never read. zsh and sh still capture it.
_fleet_repo_keys_snapshot_v() {
  local _k _o='' _l
  for _k in $_FLEET_REPO_OVERRIDABLE; do
    if eval "[ -n \"\${$_k+x}\" ]"; then
      eval "printf -v _l '%s=%q' \"\$_k\" \"\${$_k}\""
      _o="$_o$_l
"
    else
      _o="${_o}unset $_k
"
    fi
  done
  _fleet_repo_keys_base=${_o%
}
}
if [ -n "${BASH_VERSION:-}" ]; then _fleet_repo_keys_snapshot_v
else _fleet_repo_keys_base=$(_fleet_repo_keys_snapshot); fi
_fleet_repo_keys_reset() { eval "$_fleet_repo_keys_base"; }

# fleet_repo_conf_get <sess> <repo> <KEY> → KEY's value as a reader loading <repo>'s
# conf sees it (overlay, else fleet conf, else inherited); empty when unset — the
# caller applies its own default. rc 1 (nothing printed) when the fleet does not
# host <repo>; rc 2 on a malformed KEY. Subshelled: the caller's env is untouched.
fleet_repo_conf_get() {
  case "${3:-}" in ''|[!A-Z_]*|*[!A-Za-z0-9_]*) return 2 ;; esac
  ( fleet_load_repo_conf "${1:-}" "${2:-}" >/dev/null 2>&1 || exit 1
    eval "printf '%s' \"\${$3:-}\"" )
}

# ---- where a person reads an issue (issue #3596) -----------------------------
# fleet_ticket_url <repo> <N> → issue N's GitHub page — the ONE spelling the
# sidebar, the top bar, the batch row and the pane menu read (python:
# bin/fleet_ticket_url.py). The hub ticket pages left with issue #4898; rc 2 on a
# bad <repo> / <N>.
fleet_ticket_url() {
  local repo="${1:-}" n="${2:-}"
  case "$repo" in */*) ;; *) return 2 ;; esac
  case "$n" in ''|0*|*[!0-9]*) return 2 ;; esac
  printf 'https://github.com/%s/issues/%s\n' "$repo" "$n"
}

# fleet_ticket_state <repo> <N> → `STATE<TAB>REASON<TAB>label,label`, read fresh —
# GitHub's words (OPEN / CLOSED, REOPENED / COMPLETED / …), the very `gh` read the
# reapers always made. Nothing printed = it could not be read (no gh, no such issue).
fleet_ticket_state() {
  local repo="${1:-}" n="${2:-}"
  command -v gh >/dev/null 2>&1 || return 0
  gh -R "$repo" issue view "$n" --json state,stateReason,labels \
    -q '"\(.state)\t\(.stateReason // "")\t\([.labels[].name] | join(","))"' 2>/dev/null
}

# ---- the seed repo (issue #1167) --------------------------------------------
# A new login's fleet comes up on claude-fleet itself (`fleet-up.sh --seed`) only so
# the fleet works from its first minute; the login has no write access there, and
# the operator's own fleet watches the same backlog. So the seed repo only LOOKS:
# FLEET_SEED=1 in the fleet conf marks the conf's OWN repo (it is repo-scoped above,
# so a repo added later never inherits it). The one marker every consumer
# reads — the onboarding wizard included — through fleet_repo_is_seed.

# fleet_repo_is_seed <sess> <repo> → 0 iff <repo> is <sess>'s seed repo.
fleet_repo_is_seed() {
  [ "$(fleet_repo_conf_get "${1:-}" "${2:-}" FLEET_SEED)" = 1 ]
}

# fleet_conf_set <conf> <KEY> <value> — set one assignment in a conf file: every
# existing KEY= line (optionally `export`ed) is dropped and ONE `KEY="value"` line
# appended; everything else is kept verbatim. Atomic (temp + mv). rc 2 on a bad KEY.
fleet_conf_set() {
  local conf="${1:-}" key="${2:-}" val="${3:-}" tmp
  case "$key" in ''|[!A-Z_]*|*[!A-Za-z0-9_]*) return 2 ;; esac
  [ -n "$conf" ] || return 2
  tmp="$conf.tmp.$$"
  {
    [ -f "$conf" ] && grep -Ev "^[[:space:]]*(export[[:space:]]+)?${key}[[:space:]]*=" "$conf"
    printf '%s="%s"\n' "$key" "$val"
  } > "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$conf" || { rm -f "$tmp"; return 1; }
}

# fleet_conf_unset <conf> <KEY>... — drop every assignment of each KEY (optionally
# `export`ed) from a conf file; everything else is kept verbatim. Atomic (temp +
# mv). A KEY that is not there is a no-op; rc 2 on a bad KEY.
fleet_conf_unset() {
  local conf="${1:-}" key re='' tmp
  [ -n "$conf" ] || return 2
  shift
  for key in "$@"; do
    case "$key" in ''|[!A-Z_]*|*[!A-Za-z0-9_]*) return 2 ;; esac
    re="$re${re:+|}$key"
  done
  [ -n "$re" ] && [ -f "$conf" ] || return 0
  tmp="$conf.tmp.$$"
  # `|| true`: grep exits 1 when NOTHING is left, which is a legal (empty) conf.
  { grep -Ev "^[[:space:]]*(export[[:space:]]+)?(${re})[[:space:]]*=" "$conf" || true; } > "$tmp" \
    || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$conf" || { rm -f "$tmp"; return 1; }
}

# fleet_repo_conf_file_for <sess> <repo> → where <repo>'s own value of a key lives:
# its overlay when one exists, else the fleet conf (the conf repo without an
# overlay). What a "set KEY=… in <file>" hint should name.
fleet_repo_conf_file_for() {
  local f; f=$(fleet_repo_conf_file "${1:-}" "${2:-}")
  [ -f "$f" ] || f=$(fleet_conf_file "${1:-}")
  printf '%s' "$f"
}

# ---- reapers stay inside their own repo (issue #791) ------------------------
# Every automatic reaper (cleanup daemon, idle close, SessionEnd, the worktree
# janitor) and every mover that decides "is this worktree ours" resolves its repo
# from the WINDOW it acts on, never from the fleet conf alone, and joins windows on
# (repo, issue) — never a bare issue number. A window whose repo is unknown or
# deliberately none (@norepo) is never reaped automatically — however many repos
# the fleet hosts (issue #1943).

# fleet_load_window_conf <sess> <window> — for a caller acting ON <window> (a
# reaper, not the window's own pane): the fleet conf with THAT window's repo
# overlay on top. Returns 1 when the window's repo is unknown, none (@norepo) or no
# longer hosted — with FLEET_REPO/FLEET_MAIN/FLEET_BASE_BRANCH UNSET, so a caller
# that ignores the status still cannot reach any repo's worktrees.
fleet_load_window_conf() {
  local sess="${1:-}" r
  fleet_load_conf "$sess"
  r=$(fleet_window_repo "$sess" "${2:-}")
  if [ -z "$r" ] || ! fleet_load_repo_conf "$sess" "$r"; then
    eval "unset $_FLEET_REPO_SCOPED"
    return 1
  fi
  return 0
}

# fleet_resolved_repo <sess> — the repo a reaper acts on, read AFTER a
# fleet_load_*conf: the loaded FLEET_REPO. Never the collector's sessmap, which
# holds ONE repo per session and would drag every window back to the conf's own
# (issue #1943).
fleet_resolved_repo() {
  printf '%s' "${FLEET_REPO:-}"
}

# fleet_issue_windows <sess> <repo> <issue> → the window ids bound to (repo,
# issue), one per line. A window matches only when its own repo
# (fleet_window_repo) IS <repo> — an unknown/@norepo window never matches, so
# repo B's #12 is invisible to repo A's cleanup.
fleet_issue_windows() {
  local sess="${1:-}" want i w wi
  want=$(fleet_norm_repo "${2:-}"); i="${3:-}"
  [ -n "$i" ] && [ -n "$want" ] || return 0
  _fleet_tmux "$sess" list-windows -t "$sess" -F '#{window_id} #{@issue}' 2>/dev/null |
  while read -r w wi; do
    [ "$wi" = "$i" ] || continue
    [ "$(fleet_norm_repo "$(fleet_window_repo "$sess" "$w")")" = "$want" ] || continue
    printf '%s\n' "$w"
  done
  return 0
}

# fleet_worktree_repo <sess> <worktree> → "<repo><TAB><main>" of the hosted repo
# whose base checkout registers <worktree> as a linked worktree (physical paths
# compared); nothing when no hosted repo does. "Registered to this fleet" means
# registered to ANY repo it hosts.
fleet_worktree_repo() {
  local sess="${1:-}" wt r m
  wt=$(cd "${2:-/nonexistent}" 2>/dev/null && pwd -P) || return 0
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    m=$( fleet_load_repo_conf "$sess" "$r" >/dev/null 2>&1 || exit 0
         cd "${FLEET_MAIN:-/nonexistent}" 2>/dev/null && pwd -P )
    [ -n "$m" ] && [ "$m" != "$wt" ] || continue
    # grep reads to the end (no -q): under a caller's pipefail an early exit
    # SIGPIPEs git on a long list and the pipeline fails though it matched (T983).
    git -C "$m" worktree list --porcelain 2>/dev/null | grep -Fx "worktree $wt" >/dev/null || continue
    printf '%s\t%s' "$r" "$m"; return 0
  done <<EOF
$(fleet_repos "$sess")
EOF
  return 0
}

# There is no CURRENT repo (issue #1034): the grouped `all` list is the only view,
# and a repo heading (or the highlighted row) picks where a new session goes. The
# footer picker that used to narrow it (#793) and the `fleet_current_repo` that
# answered `all` for its readers (#1038) are both gone; the picker's stale state
# file on disk is read by nothing and deleted by fleet-up.sh.

# fleet_selection_repo <sess> <row-id> → where a session started FROM the highlighted
# row goes (issues #1009/#997) — however many repos the fleet hosts (#1938). <row-id> is a
# window (`@12` — its repo via fleet_window_repo, never a guess; `none` for a
# deliberate `@norepo 1` window) or a repo heading, `hdr:<owner/name>` (a hosted
# repo) or `hdr:none` (the `no repo` group). A trailing `:<anything>` after a window
# id is ignored, so a caller may always send `<id>:<heading-repo>` (the hub's id is
# fzf field 2 — field 1 is the `sess:idx` jump target, issue #1010). Prints the repo,
# `none` (start in $HOME, --no-repo), or NOTHING — an unknown window, the `?`
# heading, a landed row — and the caller keeps today's behavior.
# The one resolver the sidebar and hub share.
fleet_selection_repo() {
  local sess="${1:-}" id="${2:-}" r
  [ -n "$id" ] || return 0
  case "$id" in
    hdr:none) r=none ;;
    hdr:?*/?*) r=$(fleet_norm_repo "${id#hdr:}"); fleet_repo_hosted "$sess" "$r" || r='' ;;
    @[0-9]*)
      id=${id%%:*}
      r=$(fleet_window_repo "$sess" "$id")
      if [ -n "$r" ]; then fleet_repo_hosted "$sess" "$r" || r=''
      elif [ "$(_fleet_tmux "$sess" display-message -p -t "$id" '#{@norepo}' 2>/dev/null)" = 1 ]; then r=none; fi ;;
    *) r='' ;;
  esac
  [ -n "$r" ] && printf '%s\n' "$r"
  return 0
}

# ---- a repo's names on screen (issue #793) ----------------------------------
# fleet_repo_short <owner/name> [<override>] → the short tag a repo wears on the
# dash badge (window names no longer carry it — issue #1023): <override> when given
# (FLEET_REPO_SHORT in the repo's conf/overlay), else the initials of the name's
# -/_/. words when it has 2+ (claude-fleet → cf), else its first two characters
# (tokenledger → to). Lowercase ASCII; never empty for a real name.
fleet_repo_short() {
  if [ -n "${2:-}" ]; then printf '%s' "$2"; return 0; fi
  printf '%s\n' "${1##*/}" | awk '{
    s = tolower($0); gsub(/[^a-z0-9]+/, " ", s); k = split(s, w, " "); o = ""
    if (k >= 2) { for (i = 1; i <= k && length(o) < 3; i++) o = o substr(w[i], 1, 1) }
    else o = substr(w[1], 1, 2)
    printf "%s", o }'
}

# fleet_repo_shorts <sess> → "<repo>\t<slug>\t<short>" per hosted repo, in
# fleet_repos order. A short two repos share falls back to each one's full name,
# so a badge never names the wrong repo.
# fleet_repo_shorts_v <sess> → the same rows in $_frs, with no process — rc 1
# (nothing set) for whatever the builtins below do not cover exactly: a shell
# that is not bash, a repo name outside [A-Za-z0-9._-], a conf that is not plain
# literal assignments, an override holding a tab, a newline or a backslash, two
# shorts that are each shared. The caller then
# takes _fleet_repo_shorts_slow, the pipelines this was until the row producer
# paid them 9 processes a repo on every render; fleet_repo_shorts does both.
fleet_repo_shorts() {
  if fleet_repo_shorts_v "${1:-}"; then printf '%s' "$_frs"; else _fleet_repo_shorts_slow "${1:-}"; fi
}
fleet_repo_shorts_v() {
  [ -n "${BASH_VERSION:-}" ] || return 1
  local sess="${1:-}" r f o sl sh dup=$'\n' seen=$'\n' rows='' out='' ndup=0
  local _ok=abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789
  fleet_repos_v "$sess"
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    case "$r" in *[!${_ok}._/-]*) return 1 ;; esac
    _fleet_norm_repo_v "$r"; [ "$_fnr" = "$r" ] || return 1
    f="$FLEET_CONF_DIR/fleets/${sess:-_}/repos/${r//\//-}.conf"   # = fleet_repo_conf_file (a slug-clean name)
    [ -f "$f" ] && _fleet_conf_lit_v "$f" FLEET_REPO_SHORT || return 1
    o=$_fcl
    case "$o" in *[$'\t\n\\']*) return 1 ;; esac
    _fleet_repo_short_v "$r" "$o" || return 1
    sl=${r//\//-}; sh=$_frsh
    rows+="$r"$'\t'"$sl"$'\t'"$sh"$'\n'
    if [ -n "$sh" ]; then
      case "$seen" in
        *$'\n'"$sh"$'\n'*) case "$dup" in *$'\n'"$sh"$'\n'*) ;; *) dup+="$sh"$'\n'; ndup=$((ndup + 1)) ;; esac ;;
        *) seen+="$sh"$'\n' ;;
      esac
    fi
  done <<EOF
$_frv
EOF
  # two shorts each shared: the slow path hands awk a newline in `-v dup=` — its
  # answer there (BSD awk refuses the program) stays the slow path's to give
  [ "$ndup" -le 1 ] || return 1
  while IFS=$'\t' read -r r sl sh; do
    [ -n "$r" ] || continue
    case "$dup" in *$'\n'"$sh"$'\n'*) [ -z "$sh" ] || sh=${r##*/} ;; esac
    out+="$r"$'\t'"$sl"$'\t'"$sh"$'\n'
  done <<EOF
$rows
EOF
  _frs=$out
  return 0
}
# _fleet_repo_short_v <owner/name> [<override>] → $_frsh, fleet_repo_short with
# builtins: the override, else the initials of the bare name's -/_/. words (up
# to three) when it has 2+, else its first two characters, lowercase. rc 1 for
# a bare name outside [A-Za-z0-9._-] — the caller keeps fleet_repo_short's awk.
_fleet_repo_short_v() {
  if [ -n "${2:-}" ]; then _frsh=$2; return 0; fi
  local s=${1##*/} c w o=''
  case "$s" in *[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-]*) return 1 ;; esac
  case "$s" in *[ABCDEFGHIJKLMNOPQRSTUVWXYZ]*)
    s=${s//A/a}; s=${s//B/b}; s=${s//C/c}; s=${s//D/d}; s=${s//E/e}; s=${s//F/f}; s=${s//G/g}
    s=${s//H/h}; s=${s//I/i}; s=${s//J/j}; s=${s//K/k}; s=${s//L/l}; s=${s//M/m}; s=${s//N/n}
    s=${s//O/o}; s=${s//P/p}; s=${s//Q/q}; s=${s//R/r}; s=${s//S/s}; s=${s//T/t}; s=${s//U/u}
    s=${s//V/v}; s=${s//W/w}; s=${s//X/x}; s=${s//Y/y}; s=${s//Z/z} ;;
  esac
  s=${s//[._-]/ }
  local IFS=' '
  # shellcheck disable=SC2086  # the words split on purpose; no glob character is left
  set -- $s
  if [ $# -ge 2 ]; then
    for w in "$@"; do [ ${#o} -lt 3 ] || break; o+=${w:0:1}; done
  else c=${1:-}; o=${c:0:2}; fi
  _frsh=$o
  return 0
}
_fleet_repo_shorts_slow() {
  local sess="${1:-}" r f o rows='' dup
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    f=$(fleet_repo_conf_file "$sess" "$r")
    [ -f "$f" ] || f=$(fleet_conf_file "$sess")
    o=$( unset FLEET_REPO_SHORT; . "$f" >/dev/null 2>&1; printf '%s' "${FLEET_REPO_SHORT:-}" )
    rows="$rows$r"$'\t'"$(fleet_slug "$r")"$'\t'"$(fleet_repo_short "$r" "$o")"$'\n'
  done <<EOF
$(fleet_repos "$sess")
EOF
  dup=$(printf '%s' "$rows" | awk -F'\t' 'NF { n[$3]++ } END { for (s in n) if (n[s] > 1) print s }')
  printf '%s' "$rows" | awk -F'\t' -v dup="$dup" '
    BEGIN { m = split(dup, d, "\n"); for (i = 1; i <= m; i++) if (d[i] != "") x[d[i]] = 1 }
    NF { s = $3; if (s in x) { s = $1; sub(/.*\//, "", s) } print $1 "\t" $2 "\t" s }'
}

# fleet_repo_short_of <sess> <repo> → that hosted repo's short tag ('' if not hosted).
fleet_repo_short_of() {
  local want; want=$(fleet_norm_repo "${2:-}")
  fleet_repo_shorts "${1:-}" | awk -F'\t' -v r="$want" '$1 == r && !f { print $3; f = 1 }'
}

# fleet_repo_name <sess> <repo> → how the dash NAMES a hosted repo (issue #995):
# its bare name (`tokenledger`), or `owner/name` when another hosted repo shares
# that bare name — for those repos only, so a name never points at the wrong
# repo. The group headings wear it; '' when <repo> is not hosted.
# fleet_repo_names <sess> → "<repo>\t<name>" per hosted repo, in fleet_repos order.
fleet_repo_names() {
  local list all='' r
  list=$(fleet_repos "${1:-}")
  while IFS= read -r r; do [ -n "$r" ] && all+=$'\t'"${r##*/}"$'\t'; done <<EOF
$list
EOF
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    _fleet_repo_name_v "$all" "$r"; printf '%s\t%s\n' "$r" "$_frn"
  done <<EOF
$list
EOF
}
fleet_repo_name() {
  local want; want=$(fleet_norm_repo "${2:-}")
  fleet_repo_names "${1:-}" | awk -F'\t' -v r="$want" '$1 == r && !f { print $2; f = 1 }'
}
# _fleet_repo_name_v <all> <repo> → $_frn, fork-free: <all> is every hosted
# repo's bare name wrapped as TAB<name>TAB; 2+ copies of <repo>'s = a collision.
_fleet_repo_name_v() {
  local p=$'\t'"${2##*/}"$'\t' t
  t=${1//"$p"/}
  if [ $(( (${#1} - ${#t}) / ${#p} )) -gt 1 ]; then _frn=$2; else _frn=${2##*/}; fi
}

# fleet_dash_repo_frame <sess> — once per dash frame, for the row renderers (the
# dash, the sidebar, the fold toggle). Sets globals, no output:
#   RMANY     1 iff the fleet hosts 2+ repos; 0 = a one-repo fleet, and then the
#             others stay empty and every renderer takes today's path;
#   RSHORTMAP $'\n'<slug>\t<short>$'\n'… — the badge per repo;
#   RGRPMAP   $'\n'<slug>\t<i>$'\n'… — the repo's group under `all` (issue #974):
#             its 0-based place in fleet_repos order, so the heading rows sort
#             the way the repos are registered;
#   RHEADS    <i>\t<name>\t<owner/name>$'\n'… — each group heading names its repo
#             by fleet_repo_name (bare, owner/name on a collision; issue #995);
#   RNREPO    how many repos are hosted (the unknown/no-repo groups sort after).
# A fleet with no repos/ dir costs nothing: the directory test returns first.
# shellcheck disable=SC2034  # RMANY/RSHORTMAP/RGRPMAP/RHEADS/RNREPO are caller-facing OUTPUT globals
fleet_dash_repo_frame() {
  local sess="${1:-}" shorts r s sh all=''
  RMANY=0; RSHORTMAP=$'\n'; RGRPMAP=$'\n'; RHEADS=''; RNREPO=0
  [ -d "$FLEET_CONF_DIR/fleets/${sess:-_}/repos" ] || return 0
  if fleet_repo_shorts_v "$sess"; then                       # no process (plain confs)
    shorts=$_frs
    while :; do case "$shorts" in *$'\n') shorts=${shorts%$'\n'} ;; *) break ;; esac; done
  else shorts=$(_fleet_repo_shorts_slow "$sess"); fi
  case "$shorts" in
    *$'\n'*) ;;
    *) return 0 ;;                                            # one repo: nothing to filter
  esac
  RMANY=1
  while IFS=$'\t' read -r r s sh; do [ -n "$r" ] && all+=$'\t'"${r##*/}"$'\t'; done <<EOF
$shorts
EOF
  while IFS=$'\t' read -r r s sh; do
    [ -n "$r" ] || continue
    RSHORTMAP+="$s"$'\t'"$sh"$'\n'
    RGRPMAP+="$s"$'\t'"$RNREPO"$'\n'
    _fleet_repo_name_v "$all" "$r"
    RHEADS+="$RNREPO"$'\t'"$_frn"$'\t'"$r"$'\n'
    RNREPO=$((RNREPO + 1))
  done <<EOF
$shorts
EOF
}

# ---- (repo, issue) identity (issue #790) -------------------------------------
# Two repos in one fleet can both have an issue #12, so nothing that finds a
# session by its issue number may join on the bare number there. The join key is
# (repo, N), spelled `<owner/name>#<N>`. A ONE-repo fleet keeps the bare N it has
# always used — the degenerate case, byte-for-byte — so every existing cache,
# snapshot and ledger row still matches. (The dash's grouping keys are a
# different spelling of the same idea, `<slug>:issue-<N>`, because they must equal
# what a spawn stamps into @origin — see fleet_okey_prefix.)

# fleet_target_repo <sess> [<repo>] → the ONE repo a repo-wide command (the EPIC
# trio, the PR wrappers;
# issues #803, #1938) acts on — ONE rule, however many repos the fleet hosts:
#   1. <repo>, when given — it must be hosted (exit 1 otherwise);
#   2. the caller pane's own window repo (a worker, a scratch bound to a repo);
#   3. the fleet's only repo, when fleet_repos counts exactly one;
#   4. else exit 4 — AMBIGUOUS: the caller ASKS (fleet_repos lists the choices),
#      never guesses. Exit 1 = <repo> not hosted / nothing resolvable.
fleet_target_repo() {
  local sess="${1:-}" want r all
  want=$(fleet_norm_repo "${2:-}")
  all=$(fleet_repos "$sess")
  if [ -n "$want" ]; then
    # GitHub casing is identity-equivalent, but local overlay/worktree names
    # keep their registered spelling. Several matching registrations refuse.
    r=$(printf '%s\n' "$all" | awk -v want="$want" 'tolower($0) == tolower(want) {print}')
    [ "$(printf '%s\n' "$r" | grep -c .)" = 1 ] || return 1
    printf '%s\n' "$r"; return 0
  fi
  if [ -n "${TMUX:-}" ] && [ -n "${TMUX_PANE:-}" ] \
     && [ "$(tmux display-message -p -t "$TMUX_PANE" "$FLEET_SESSION_FMT" 2>/dev/null)" = "$sess" ]; then
    r=$(fleet_norm_repo "$(fleet_window_repo "$sess" "$TMUX_PANE")")
    if [ -n "$r" ] && printf '%s\n' "$all" | grep -qxF "$r"; then printf '%s\n' "$r"; return 0; fi
  fi
  [ -n "$all" ] || return 1
  [ "$(printf '%s\n' "$all" | grep -c .)" = 1 ] || return 4
  printf '%s\n' "$all"; return 0
}

# fleet_issue_key <sess> <repo> <N> → the join key for issue N of <repo>:
# `<owner/name>#<N>`, however many repos the fleet hosts (issue #1939).
fleet_issue_key() {
  printf '%s#%s' "$(fleet_norm_repo "${2:-}")" "${3:-}"
}

# ---- an EPIC's members may live in other repos (issue #1942, EPIC #1935 C7) ---
# The parent sits in one repo; a member is filed in ITS repo and linked as a
# GitHub sub-issue across repos. Numbers repeat across repos, so a member is
# always the pair (repo, N) — a reader that keeps only `.number` reads B's #1 as
# A's #1. These two are the only spelling of that pair for the EPIC trio.

# fleet_sub_issues <repo> <N> → one `<owner/name>\t<num>\t<state>` line per
# sub-issue of <repo>#<N>, each with the repo it lives in. rc ≠ 0 = gh failed.
fleet_sub_issues() {
  gh api "repos/${1:-}/issues/${2:-}/sub_issues" --paginate \
    --jq '.[] | "\(.repository_url | sub("^.*/repos/"; ""))\t\(.number)\t\(.state)"' 2>/dev/null
}

# fleet_member_ref <epic-repo> <ref> → `<owner/name>\t<N>` for one member of an
# EPIC charter line: `owner/name#N` names its own repo; a bare `#N` / `N` is the
# EPIC's (<epic-repo>), the form every one-repo charter has always written.
# rc 1 = not a member reference.
fleet_member_ref() {
  local r="${2:-}" repo n
  r="${r#\#}"
  case "$r" in
    ?*/?*#[0-9]*) repo="${r%%#*}"; n="${r##*#}" ;;
    [0-9]*)       repo="${1:-}"; n="$r" ;;
    *) return 1 ;;
  esac
  case "$n" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\t%s\n' "$(fleet_norm_repo "$repo")" "$n"
}

# fleet_window_key <sess> <window-target> → the window's join key, the same
# spelling fleet_issue_key gives its (repo, N): nothing for a window with no
# @issue; `#<N>` for a window whose repo is unknown (see below).
fleet_window_key() {
  local n
  n=$(_fleet_tmux "${1:-}" display-message -p -t "${2:-}" '#{@issue}' 2>/dev/null)
  [ -n "$n" ] || return 0
  printf '%s#%s' "$(fleet_window_repo "$1" "$2")" "$n"
}

# fleet_repo_for_slug <sess> <repo|slug|name> → the hosted owner/name it names,
# or nothing (1) when it names none or more than one. Lets an operator-typed
# `<slug>#12` / `<slug>:issue-12` resolve without spelling the owner.
fleet_repo_for_slug() {
  local want="${2:-}" r hit='' n=0
  [ -n "$want" ] || return 1
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    case "$want" in "$r"|"$(fleet_slug "$r")"|"${r#*/}") hit=$r; n=$((n+1)) ;; esac
  done <<EOF
$(fleet_repos "${1:-}")
EOF
  [ "$n" = 1 ] || return 1
  printf '%s' "$hit"
}

# fleet_okey_prefix <sess> <repo> → `<slug>:`: what goes in front of `issue-<N>` /
# `scratch-<N>` in a dash grouping key, so a key built here equals the @origin a
# spawn stamps (issue #789) — in every fleet, however many repos (issue #1939).
# No repo ⇒ nothing.
fleet_okey_prefix() {
  local r; r=$(fleet_norm_repo "${2:-}")
  [ -n "$r" ] || return 0
  printf '%s:' "$(fleet_slug "$r")"
}

# ---- one spelling of a session key (issue #1939, EPIC #1935 C4) ---------------
# A key is ALWAYS written `<slug>:issue-<N>` / `<slug>:scratch-<N>`, whether the
# fleet hosts one repo or five: before this a one-repo fleet wrote `issue-921` and
# the same session became `<slug>:issue-921` the moment a second repo was added —
# one parent's ledger split into two books, and a child counted twice (#982). A
# BARE key is read for ONE version as an alias of the fleet's only repo — never
# written again. These two helpers are the alias rule; nothing else spells it.

# fleet_key_qualify <sess> <key> → <key> in its canonical spelling: a bare
# `issue-<N>` / `scratch-<N>` takes the slug of the fleet's ONE repo; anything
# else — a qualified key, a bare key in a fleet of 2+ repos (it names no one
# repo; fleet_win_for_key refuses it) or of NO repo (bare is its only spelling:
# nothing to qualify with), a non-key — comes back as it went in.
fleet_key_qualify() {
  local k="${2:-}" r
  case "$k" in issue-[0-9]*|scratch-[0-9]*) ;; *) printf '%s' "$k"; return 0 ;; esac
  r=$(fleet_repos "${1:-}")
  case "$r" in ?*/?*) [ "$(printf '%s\n' "$r" | grep -c .)" = 1 ] && k="$(fleet_slug "$r"):$k" ;; esac
  printf '%s' "$k"
}

# fleet_key_alias <sess> <key> → the bare key a qualified <key> was spelled as
# before issue #1939 — printed only while <key>'s repo is the fleet's ONE repo
# (bare keys were only ever written in a one-repo fleet, so in a 2+ repo fleet a
# bare book could be any repo's); nothing otherwise. Readers merge its book.
fleet_key_alias() {
  local k="${2:-}" r
  case "$k" in ?*:issue-[0-9]*|?*:scratch-[0-9]*) ;; *) return 0 ;; esac
  r=$(fleet_repos "${1:-}")
  case "$r" in ?*/?*) ;; *) return 0 ;; esac
  [ "$(printf '%s\n' "$r" | grep -c .)" = 1 ] || return 0
  [ "$(fleet_slug "$r")" = "${k%%:*}" ] || return 0
  printf '%s' "${k#*:}"
}

# fleet_bound_windows <sess> → one `<key>\t<window_id>\t<window_name>` line per
# window of the fleet bound to an issue — by @issue, else by a bare `issue-<N>`
# window NAME (a window whose binding was cleared is still that issue's session).
# <key> is fleet_issue_key's spelling; a window whose repo is unknown
# gets `#<N>` — equal to no real key, so a join never picks it by guesswork (a
# caller that must be conservative, e.g. spawn dedup, matches `#<N>` on purpose).
# (fleet_issue_windows, #791, answers the narrower question: the ids bound to ONE
# given (repo, issue).)
fleet_bound_windows() {
  local sess="${1:-}" wid iss name r n
  while IFS='|' read -r wid iss name; do
    [ -n "$wid" ] || continue
    n=$iss
    if [ -z "$n" ]; then
      case "$name" in issue-*) n=${name#issue-} ;; *) continue ;; esac
    fi
    case "$n" in ''|*[!0-9]*) continue ;; esac
    r=$(fleet_window_repo "$sess" "$wid")
    printf '%s#%s\t%s\t%s\n' "$r" "$n" "$wid" "$name"
  done <<EOF
$(_fleet_tmux "$sess" list-windows -t "$sess" -F '#{window_id}|#{@issue}|#{window_name}' 2>/dev/null)
EOF
  return 0
}

# Resolve the operator-facing implementation directive of a worker (issue #234):
# bin/fleet-brief.sh prints it under the flow, which is structural. Only this
# directive is operator-customizable per fleet. Resolution (highest precedence
# first), from the ALREADY-SOURCED conf env (per-fleet ▸ global ▸ default — the
# caller runs fleet_load_conf first):
#   1. FLEET_WORKER_PROMPT_FILE — the RETIRED twin of the @path form below (issue
#      #1101), still read so an old conf is unchanged.
#   2. FLEET_WORKER_PROMPT — an inline body string, or "@<path>": a file whose
#      contents are the body (for a long/multi-line template the single-line config
#      modal can't hold). A path's leading ~/ is expanded; set-but-unreadable ⇒
#      warn on stderr and fall through to the default.
#   3. the built-in default.
# {issue}/{repo} placeholders are substituted (plain parameter expansion, no eval).
# The result is trimmed and a single trailing sentence-ender (. ! ?) removed, so
# the returned fragment flows into the tail (which supplies its own leading '. '/
# ', ' punctuation) — which keeps the DEFAULT body's seed byte-identical to the
# historic hardcoded string. Args: $1=issue number  $2=repo (owner/name).
fleet_worker_prompt_body() {
  local num="${1:-}" repo="${2:-}" body="" f
  local def='Implement and verify per the repo conventions'
  f="${FLEET_WORKER_PROMPT_FILE:-}"
  case "$f:${FLEET_WORKER_PROMPT:-}" in :@?*) f="${FLEET_WORKER_PROMPT#@}" ;; esac
  if [ -n "$f" ]; then
    # A leading ~/ from the conf/modal is a LITERAL tilde (the shell never
    # expanded it in a quoted assignment), so match it literally and expand by
    # hand — the "~/" here is a case PATTERN, not an attempted expansion.
    # shellcheck disable=SC2088
    case "$f" in "~/"*) f="$HOME/${f#\~/}" ;; esac
    if [ -r "$f" ]; then
      body=$(cat "$f")
    else
      printf 'fleet: worker prompt file not readable (%s) — using inline/default\n' "$f" >&2
    fi
  fi
  case "${FLEET_WORKER_PROMPT:-}" in @?*) : ;; *) [ -n "$body" ] || body="${FLEET_WORKER_PROMPT:-}" ;; esac
  body="${body//\{issue\}/$num}"
  body="${body//\{repo\}/$repo}"
  # trim leading + trailing whitespace, then one trailing sentence-ender, then any
  # whitespace that ender was hiding — leaving a clean clause for the tail seam.
  body="${body#"${body%%[![:space:]]*}"}"
  body="${body%"${body##*[![:space:]]}"}"
  body="${body%[.!?]}"
  body="${body%"${body##*[![:space:]]}"}"
  [ -n "$body" ] || body="$def"
  printf '%s' "$body"
}

# The merge strategy this fleet lands with (issues #283, #441). A worker's
# pr_merge runs `gh pr merge --<method> --delete-branch` once
# bin/fleet-pr-verdict.sh reads READY. Reads FLEET_MERGE_METHOD from the
# already-sourced conf env (fleet_load_conf first).
# squash (default) | merge | rebase — an unset/typo'd value falls back to squash
# so landing never breaks on a bad key.
fleet_merge_method() {
  case "${FLEET_MERGE_METHOD:-}" in
    squash|merge|rebase) printf '%s' "$FLEET_MERGE_METHOD" ;;
    *)                    printf 'squash' ;;
  esac
}

# ---- base branch: the repo's TRUNK, never "the branch you happened to be on" --
# (issue #603) FLEET_BASE_BRANCH is what every worker branches from and opens its
# PR against, so getting it wrong fails in the worst possible way: NOTHING looks
# broken. Workers claim, branch, push, CI goes green, PRs merge — onto a branch
# nobody ships from. The trunk just silently never moves.
#   2026-09-12: fleet-ccquota was written with FLEET_BASE_BRANCH="dashboard-redesign"
#   while the ccquota repo's default branch was `main`. A full round of correct work
#   landed five commits behind main, where no user would ever see it. ccquota's own
#   PR #11 was the same mistake in a push trigger. Pointing at "the branch that
#   happened to be checked out" instead of the repo's real trunk has now bitten twice.
#
# So: the ONE authoritative answer is the repo's GitHub default branch, and every
# other answer is a GUESS that must announce itself. Resolution order:
#   flag         an explicit --base — the operator's deliberate override
#   default      `gh repo view --json defaultBranchRef` — authoritative
#   origin-head  refs/remotes/origin/HEAD — the default branch as of the last clone
#                / `git remote set-head`; right unless it has moved since
#   checkout     the branch $dir is standing on — a real guess, and precisely the
#                one that bit us, so it sits LAST-but-one, never first
#   fallback     'main' — nothing else was knowable
#
# The gh lookup runs even when --base was passed: knowing the authoritative answer
# is what lets the caller SAY that an explicit base disagrees with it (the silent
# disagreement is the whole bug). Costs one API call on a path taken once per fleet.
#
# Args: $1=owner/repo  $2=checkout dir  $3=explicit --base ('' when not given)
# Prints ONE tab-separated line: <branch> <TAB> <source> <TAB> <authoritative-default>
# where <source> is one of the five tags above and <authoritative-default> is '' when
# gh could not answer (missing / unauthed / offline). A 4th arg other than `github`
# (FLEET_FORGE, issue #3600) asks the checkout's origin instead (`git ls-remote
# --symref`) and never runs gh; the tags are the same. Branch names cannot contain a
# tab, so the caller can split on it:
#   IFS=$'\t' read -r base src default < <(fleet_resolve_base_branch "$repo" "$dir" "$flag")
# This function NEVER warns or prompts — that is the caller's job (fleet-up.sh), the
# only place that knows whether a human is watching.
fleet_resolve_base_branch() {
  local repo="${1:-}" dir="${2:-}" flag="${3:-}" forge="${4:-github}" default='' b=''
  if [ "$forge" != github ]; then
    # Not on GitHub (issue #3600): the remote itself says which branch HEAD
    # points at — `ls-remote --symref`, never gh.
    default=$(git -C "$dir" ls-remote --symref origin HEAD 2>/dev/null \
                | sed -n 's#^ref: refs/heads/\(.*\)[[:space:]]HEAD$#\1#p' | head -n 1)
  elif command -v gh >/dev/null 2>&1; then
    default=$(gh repo view "$repo" --json defaultBranchRef \
                -q .defaultBranchRef.name 2>/dev/null) || default=''
  fi
  if [ -n "$flag" ]; then
    printf '%s\t%s\t%s\n' "$flag" flag "$default"; return 0
  fi
  if [ -n "$default" ]; then
    printf '%s\t%s\t%s\n' "$default" default "$default"; return 0
  fi
  b=$(git -C "$dir" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##')
  if [ -n "$b" ]; then printf '%s\t%s\t%s\n' "$b" origin-head "$default"; return 0; fi
  b=$(git -C "$dir" branch --show-current 2>/dev/null)
  if [ -n "$b" ]; then printf '%s\t%s\t%s\n' "$b" checkout "$default"; return 0; fi
  printf '%s\t%s\t%s\n' main fallback "$default"
}

# Write a fleet's per-session conf, PRESERVING everything the operator added
# (issue #170). fleet-up.sh regenerates this conf on every restore; a naive
# truncating `cat >` silently drops FLEET_CLEANUP /
# FLEET_MAX_SESSIONS / … — anything outside
# the derived three. Here we rewrite ONLY the three derived keys (repo/main/base)
# and re-emit every OTHER line from the existing conf verbatim — not just custom
# FLEET_* keys but comments, `source` includes, and plain vars too (dropping any
# of those is the same silent-content-loss class this fix exists to kill). The one
# thing we strip is OUR OWN regenerated header, so repeated rewrites don't stack
# stale headers. Atomic (temp + mv in the same dir) so an interrupted or failed
# write never leaves a truncated conf. Args:
#   $1=conf path  $2=session name  $3=repo  $4=main  $5=base  $6=timestamp string
fleet_write_conf() {
  local conf="$1" name="$2" repo="$3" main="$4" base="$5" stamp="$6"
  local tmp preserved=""
  # The three derived assignment lines we re-derive canonically (optional leading
  # whitespace / `export`), and our own 3-line auto-generated header (matched by
  # its fixed phrasing, timestamp-independent) — both are re-emitted below.
  local derived='^[[:space:]]*(export[[:space:]]+)?FLEET_(REPO|MAIN|BASE_BRANCH)='
  local ourhdr='^# (claude-fleet: fleet .* written by fleet-up\.sh|Overlays the global fleet\.conf|FLEET_\* keys \(see fleet\.conf\.example\))'
  if [ -f "$conf" ]; then
    preserved=$(grep -Ev "$derived" "$conf" 2>/dev/null | grep -Ev "$ourhdr")
  fi
  tmp="$conf.tmp.$$"
  {
    printf "# claude-fleet: fleet '%s' — written by fleet-up.sh %s\n" "$name" "$stamp"
    printf '# Overlays the global fleet.conf for this fleet'\''s tmux session. Add any other\n'
    printf '# FLEET_* keys (see conf/fleet.conf.reference) — e.g. FLEET_CTX_WINDOW, FLEET_PROTECTED_RE.\n'
    # No repo (issue #1937): the fleet conf holds the fleet only — every repo
    # lives in repos/<slug>.conf (fleet_repo_register).
    if [ -n "$repo" ]; then
      printf 'FLEET_REPO="%s"\n' "$repo"
      printf 'FLEET_MAIN="%s"\n' "$main"
      printf 'FLEET_BASE_BRANCH="%s"\n' "$base"
    fi
    # `if` (not `&&`) so an empty $preserved doesn't make the group exit non-zero.
    if [ -n "$preserved" ]; then printf '%s\n' "$preserved"; fi
  } > "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$conf" || { rm -f "$tmp"; return 1; }
}

# ---- a repo is any git address (issue #3600) ----------------------------------
# A repo is named `ns/name` everywhere (keys, slugs, @repo, the ledgers), whatever
# hosts it; WHERE it lives is its conf's FLEET_REMOTE (the address as given) and
# whether GitHub is involved its FLEET_FORGE (github · none). These two readers run
# only when a repo is added — fleet_norm_repo, the hot path's normalizer of names,
# is unchanged (forkless-hotpath-selftest pins it to the sed).
#
# _fleet_addr_split <addr> — sets _FA_HOST (no user, no port; '' for a local path),
# _FA_PATH (no leading or trailing `/`, no `.git`) and _FA_LOCAL (1 for file:// or
# a path). rc 1 when <addr> is not an address (a bare `ns/name`, or nothing).
_fleet_addr_split() {
  local a="${1:-}"
  _FA_HOST='' _FA_PATH='' _FA_LOCAL=0
  case "$a" in
    *"
"*|'') return 1 ;;
    file://*) _FA_PATH="${a#file://}"; _FA_LOCAL=1 ;;
    /*) _FA_PATH="$a"; _FA_LOCAL=1 ;;
    [A-Za-z]*://*) a="${a#*://}"; _FA_HOST="${a%%/*}"
                   case "$a" in */*) _FA_PATH="${a#*/}" ;; esac ;;
    *@*:*) _FA_HOST="${a%%:*}"; _FA_PATH="${a#*:}" ;;
    *:*) _FA_HOST="${a%%:*}"
         case "$_FA_HOST" in */*) return 1 ;; esac
         _FA_PATH="${a#*:}" ;;
    *) return 1 ;;
  esac
  _FA_HOST="${_FA_HOST##*@}"; _FA_HOST="${_FA_HOST%%:*}"
  while :; do case "$_FA_PATH" in */) _FA_PATH="${_FA_PATH%/}" ;; *) break ;; esac; done
  _FA_PATH="${_FA_PATH%.git}"
  while :; do case "$_FA_PATH" in /*) _FA_PATH="${_FA_PATH#/}" ;; *) break ;; esac; done
  return 0
}

# fleet_forge_of <addr|ns/name> → github · none. A bare `ns/name` and any address
# on github.com is GitHub's; every other host, an ssh bare repo, a local path is not.
fleet_forge_of() {
  _fleet_addr_split "${1:-}" || { echo github; return 0; }
  case "$_FA_HOST" in github.com|www.github.com) echo github ;; *) echo none ;; esac
}

# fleet_repo_name_of <addr|ns/name> → the repo's two-part name: GitHub's own
# owner/name; elsewhere the path's last two parts (`gitlab.com/g/sub/p` → `sub/p`).
# A path of one part — or a home path (`~`), whose folders name no owner — takes
# the host's first label as its namespace (`ssh://mac-c/~/repos/demo.git` →
# `mac-c/demo`), `local` for a local path. A bare name passes through
# fleet_norm_repo. Nothing printed when there is no name to take.
fleet_repo_name_of() {
  local p n ns q
  _fleet_addr_split "${1:-}" || { fleet_norm_repo "${1:-}"; return 0; }
  p="$_FA_PATH"
  case "$_FA_HOST" in github.com|www.github.com)
    ns="${p%%/*}"; q="${p#*/}"; n="${q%%/*}"
    [ "$ns" != "$p" ] && [ -n "$ns" ] && [ -n "$n" ] && printf '%s/%s' "$ns" "$n"
    return 0 ;;
  esac
  n="${p##*/}"
  [ -n "$n" ] || return 0
  ns="${_FA_HOST%%.*}"; [ "$_FA_LOCAL" = 1 ] && ns=local
  case "/$p/" in
    */\~*) ;;
    *?/?*) q="${p%/*}"; ns="${q##*/}" ;;
  esac
  [ -n "$ns" ] && printf '%s/%s' "$ns" "$n"
}

# _fleet_conf_q <value> — <value> as a conf line's right-hand side: "…" when that
# reads back literally, else %q.
_fleet_conf_q() {
  case "${1:-}" in *[\"\$\`\\]*) printf '%q' "$1" ;; *) printf '"%s"' "${1:-}" ;; esac
}

# fleet_repo_forge <repo> [<sess>] → github · none, as <repo>'s conf says
# (FLEET_FORGE; unset = github, every repo before #3600). <sess> defaults to the
# fleet this runs in, else the fleet hosting <repo>. The one reader: a step that
# would call gh for a repo asks here first.
fleet_repo_forge() {
  local repo="${1:-}" sess="${2:-${FLEET_SESSION:-}}" f v slug
  [ -n "$repo" ] || { echo github; return 0; }
  slug=$(fleet_slug "$(fleet_norm_repo "$repo")")
  f=''
  [ -n "$sess" ] && f="$FLEET_CONF_DIR/fleets/$sess/repos/$slug.conf"
  if [ -z "$f" ] || [ ! -f "$f" ]; then
    for f in "$FLEET_CONF_DIR"/fleets/*/repos/"$slug".conf; do [ -f "$f" ] && break; done
  fi
  v=''
  [ -f "$f" ] && v=$( unset FLEET_FORGE; . "$f" >/dev/null 2>&1; printf '%s' "${FLEET_FORGE:-}" )
  case "$v" in none) echo none ;; *) echo github ;; esac
}

# fleet_repo_land <repo> [<sess>] → pr · fleet: who lands <repo>'s work (issue
# #3602, EPIC #3570 C9). FLEET_LAND=fleet, or a repo with no GitHub
# (FLEET_FORGE=none), is landed by bin/fleet-land.sh — rebase, the repo's own
# FLEET_CHECK_CMD, a fast-forward push; anything else (unset = every repo before
# #3600) through a pull request. The one reader the merge-gate scripts ask.
fleet_repo_land() {
  local repo="${1:-}" sess="${2:-${FLEET_SESSION:-}}" f v slug
  [ -n "$repo" ] || { echo pr; return 0; }
  slug=$(fleet_slug "$(fleet_norm_repo "$repo")")
  f=''
  [ -n "$sess" ] && f="$FLEET_CONF_DIR/fleets/$sess/repos/$slug.conf"
  if [ -z "$f" ] || [ ! -f "$f" ]; then
    for f in "$FLEET_CONF_DIR"/fleets/*/repos/"$slug".conf; do [ -f "$f" ] && break; done
  fi
  v=''
  [ -f "$f" ] && v=$( unset FLEET_FORGE FLEET_LAND; . "$f" >/dev/null 2>&1
                      [ "${FLEET_FORGE:-}" = none ] && echo fleet || printf '%s' "${FLEET_LAND:-}" )
  case "$v" in fleet) echo fleet ;; *) echo pr ;; esac
}

# ---- adding a repo: the ONE implementation (issue #1104) ---------------------
# fleet-up.sh (a fleet's first repo) and fleet-repo.sh add (every further one) used
# to hand-write the checkout step twice, and only fleet-up followed it through: the
# trust warning, the daemon wake, the collector kick. A repo added later got none of
# them — its first worker could park on "trust this folder?", and the daemons could
# sleep a whole idle cycle before looking at it. Both now go through the pieces below.

# fleet_repo_checkout <repo> <dir> [tag] — reuse <dir> when it already IS <repo>'s
# checkout, else clone it there. Progress on stdout, the reason on stderr as
# "<tag>: …". rc 0 ok · 3 <dir> is another repo's checkout · 4 <dir> exists but is
# not a checkout · 5 the clone failed.
#
# fleet_repo_checkout <repo> <dir> [tag] [<remote> <forge>] — with a <forge> other
# than github (issue #3600) the checkout is <remote>'s: reused when its origin IS
# <remote> (or names <repo>), else `git clone <remote>` — never gh.
fleet_repo_checkout() {
  local repo="${1:-}" dir="${2:-}" tag="${3:-fleet}" remote="${4:-}" forge="${5:-github}" have url
  if [ "$forge" != github ] && [ -n "$remote" ]; then
    if [ -d "$dir/.git" ]; then
      url=$(git -C "$dir" config --get remote.origin.url 2>/dev/null)   # as written (fleet_origin_url)
      if [ "$url" != "$remote" ] && [ "$(fleet_repo_name_of "$url")" != "$repo" ]; then
        echo "$tag: $dir is a checkout of '${url:-no origin}', not '$remote'" >&2; return 3
      fi
      echo "$tag: reusing existing checkout $dir"
    elif [ -e "$dir" ]; then
      echo "$tag: $dir exists but is not a git checkout" >&2; return 4
    else
      echo "$tag: cloning $remote → $dir"
      mkdir -p "$(dirname "$dir")"
      git clone "$remote" "$dir" || { echo "$tag: clone failed" >&2; return 5; }
    fi
    return 0
  fi
  if [ -d "$dir/.git" ]; then
    have=$(fleet_norm_repo "$(fleet_origin_url "$dir")")
    [ "$have" = "$repo" ] || { echo "$tag: $dir is a checkout of '$have', not '$repo'" >&2; return 3; }
    echo "$tag: reusing existing checkout $dir"
  elif [ -e "$dir" ]; then
    echo "$tag: $dir exists but is not a git checkout" >&2; return 4
  else
    echo "$tag: cloning $repo → $dir"
    mkdir -p "$(dirname "$dir")"
    # An address given (issue #3600) is cloned as itself when gh cannot (missing,
    # or no GitHub login): an ssh key reaches a GitHub repo without gh.
    if [ -n "$remote" ] && [ "$remote" != "$repo" ]; then
      { command -v gh >/dev/null 2>&1 && gh repo clone "$repo" "$dir" 2>/dev/null; } \
        || { rm -rf "$dir"; git clone "$remote" "$dir"; } || { echo "$tag: clone failed" >&2; return 5; }
    elif command -v gh >/dev/null 2>&1; then gh repo clone "$repo" "$dir" || { echo "$tag: clone failed" >&2; return 5; }
    else git clone "https://github.com/$repo.git" "$dir" || { echo "$tag: clone failed" >&2; return 5; }; fi  # dist-ok: the session's own business repo, not the fleet
  fi
  return 0
}

# fleet_repo_trust_warn <dir> [tag] — say it loudly (stderr) when Claude Code has
# not trusted <dir> (issue #563): it keys trust on a worktree's MAIN checkout, so an
# untrusted one parks every worker a pre-#563 launcher spawns on the trust dialog.
# Silent when trusted, unknown, or fleet-trust.sh is absent. Always returns 0.
fleet_repo_trust_warn() {
  local dir="${1:-}" tag="${2:-fleet}" bin pad
  bin="${_FLEET_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)}"
  [ -n "$bin" ] && [ -f "$bin/fleet-trust.sh" ] || return 0
  case "$(sh "$bin/fleet-trust.sh" check "$dir" 2>/dev/null)" in
    untrusted)
      pad=$(printf '%*s' "$(( ${#tag} + 2 ))" '')
      echo "$tag: WARNING — $dir is not trusted in $(sh "$bin/fleet-trust.sh" file):" >&2
      echo "${pad}workers spawned by a pre-#563 launcher hang at Claude Code's \"trust this folder?\" dialog." >&2
      echo "${pad}fix now:  sh $bin/fleet-trust.sh grant --main '$dir'" >&2 ;;
  esac
  return 0
}

# fleet_repo_register <sess> <owner/name> [<dir>] [--base <branch>] [--seed] — add a
# repo to a fleet, ANY repo, the first one included (issue #1937: fleet-up.sh and
# fleet-repo.sh add both come here): validate, clone-or-reuse (<dir> defaults to
# ~/projects/<name>), resolve the base branch (#603), write repos/<slug>.conf
# atomically (--seed marks it the login's starter in the same write, #1167) and list
# it last in repos/.order, then the follow-through — the trust warning, a daemon
# wake (#1077) and a collector kick, so the daemons look at it within their next
# tick instead of an idle cycle later. (No label seed: doctor's labels row names a
# repo that lacks them.)
# stdout is ONE result token — the contract the dash's add-repo popup reads (#1103),
# the same shape as dash-reap.sh's; everything human goes to stderr:
#   added:<slug>              0  overlay written, daemons woken
#   refused:invalid-repo      1  not owner/name
#   refused:hosted            1  the fleet already hosts it
#   refused:origin-mismatch   1  <dir> is a checkout of another repo
#   refused:not-a-checkout    1  <dir> exists and is not a git checkout
#   failed:clone              1  the clone failed
#   failed:write              1  the overlay could not be written
# Nothing is written unless the token is added:*.
# Who runs its tasks is not the repo's (issue #4901): it is this login's person's,
# fleet.conf [node]'s FLEET_TASK_AUTHORITY (fleet_task_authority) — a new repo
# writes no line and asks the hub nothing.
fleet_repo_register() {
  local sess="" repo="" dir="" base="" base_src="" base_default="" tab f bin rc seed=0
  local as="" remote="" forge=github had
  while [ $# -gt 0 ]; do
    case "$1" in
      --base) base="${2:-}"; shift; [ $# -gt 0 ] && shift ;;
      --as) as="${2:-}"; shift; [ $# -gt 0 ] && shift ;;
      --seed) seed=1; shift ;;
      *) if [ -z "$sess" ]; then sess="$1"; elif [ -z "$repo" ]; then repo="$1"
         elif [ -z "$dir" ]; then dir="$1"; fi; shift ;;
    esac
  done
  # Any git address (issue #3600): the name is taken from it (or --as), the
  # address kept as FLEET_REMOTE when the repo is not GitHub's. A bare owner/name
  # is GitHub's, exactly as before.
  if _fleet_addr_split "$repo"; then
    remote="$repo"; forge=$(fleet_forge_of "$remote")
    repo=$(fleet_repo_name_of "$remote")
  fi
  [ -n "$as" ] && repo="$as"
  repo=$(fleet_norm_repo "$repo")
  case "$repo" in
    *[!A-Za-z0-9_./-]* | */*/* | /* | */) repo="" ;;
    ?*/?*) : ;;
    *) repo="" ;;
  esac
  if [ -z "$repo" ]; then
    echo "fleet-repo: invalid repo — expected owner/repo" >&2; echo "refused:invalid-repo"; return 1
  fi
  if fleet_repo_hosted "$sess" "$repo"; then
    had=$(fleet_repo_conf_get "$sess" "$repo" FLEET_REMOTE)
    if [ -n "$remote" ] && [ "$forge" != github ] && [ "$had" != "$remote" ]; then
      echo "fleet-repo: the name $repo is taken in $sess (by ${had:-a GitHub repo}) — add $remote under another name: --as <ns/name>" >&2
    else
      echo "fleet-repo: $sess already hosts $repo" >&2
    fi
    echo "refused:hosted"; return 1
  fi
  dir="${dir:-$HOME/projects/$(basename "$repo")}"
  fleet_repo_checkout "$repo" "$dir" fleet-repo "$remote" "$forge" >&2; rc=$?
  case "$rc" in
    0) : ;;
    3) echo "refused:origin-mismatch"; return 1 ;;
    4) echo "refused:not-a-checkout"; return 1 ;;
    *) echo "failed:clone"; return 1 ;;
  esac
  dir=$(cd "$dir" && pwd)
  # Split base<TAB>source<TAB>default by hand: this file must stay POSIX-sh parseable,
  # so no `read … < <(…)` here.
  tab=$(printf '\t')
  base=$(fleet_resolve_base_branch "$repo" "$dir" "$base" "$forge")
  base_default=${base#*"$tab"}; base=${base%%"$tab"*}
  base_src=${base_default%%"$tab"*}; base_default=${base_default#*"$tab"}
  case "$base_src" in
    default) : ;;
    flag) if [ -n "$base_default" ] && [ "$base" != "$base_default" ]; then
            echo "fleet-repo: WARNING — --base '$base' is NOT $repo's default branch ('$base_default')." >&2
          fi ;;
    *) if [ "$forge" = github ]; then
         echo "fleet-repo: WARNING — could not read $repo's default branch from GitHub; using '$base' ($base_src) — verify it is the trunk." >&2
       else
         echo "fleet-repo: WARNING — could not read $repo's default branch from $remote; using '$base' ($base_src) — verify it is the trunk." >&2
       fi ;;
  esac
  f=$(fleet_repo_conf_file "$sess" "$repo")
  if ! mkdir -p "$(dirname "$f")" 2>/dev/null || ! {
      printf "# claude-fleet: repo '%s' hosted by fleet '%s' — written by fleet-repo.sh %s\n" \
        "$repo" "$sess" "$(date '+%Y-%m-%d %H:%M:%S')"
      printf '# Overlays the fleet conf for this repo'\''s windows. Optional overrides:\n'
      printf '# FLEET_MODEL, FLEET_AGENT, FLEET_MCP_CONFIG, FLEET_DEPLOY_*.\n'
      printf 'FLEET_REPO="%s"\n' "$repo"
      printf 'FLEET_MAIN="%s"\n' "$dir"
      printf 'FLEET_BASE_BRANCH="%s"\n' "$base"
      # Not GitHub's (issue #3600): where it lives, and no gh step ever — it lands
      # by the fleet (FLEET_LAND, C9). A GitHub repo writes none of these (unset =
      # github · pr), so its conf is byte for byte what it was.
      if [ "$forge" != github ]; then
        printf 'FLEET_REMOTE=%s\n' "$(_fleet_conf_q "$remote")"
        printf 'FLEET_FORGE="none"\nFLEET_LAND="fleet"\n'
      fi
      # The seed only looks (issue #1167): marked in the same write, so no daemon
      # tick ever reads it unmarked; its switches are its own, never the fleet's.
      if [ "$seed" = 1 ]; then
        printf 'FLEET_SEED="1"\n'
      fi
    } > "$f.tmp.$$" || ! mv -f "$f.tmp.$$" "$f"; then
    rm -f "$f.tmp.$$"; echo "fleet-repo: failed to write $f" >&2; echo "failed:write"; return 1
  fi
  fleet_repo_order_put "$sess" "$repo" \
    || echo "fleet-repo: WARNING — could not record $repo in $(dirname "$f")/.order (it lists after the others)" >&2
  echo "fleet-repo: $sess now hosts $repo (main=$dir base=$base$( [ "$forge" = github ] || printf ' remote=%s forge=%s' "$remote" "$forge" )) — $f" >&2
  [ "$seed" = 1 ] && echo "fleet-repo: $repo is this fleet's seed repo (FLEET_SEED=1)" >&2
  # --- the follow-through ---
  fleet_repo_trust_warn "$dir" fleet-repo
  bin="${_FLEET_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)}"
  [ -f "$bin/fleet-daemon-lib.sh" ] && ( . "$bin/fleet-daemon-lib.sh" && fleet_daemon_wake "$bin/.." ) 2>/dev/null
  # The collector walks fleet_repos per live fleet, so this tick already fetches the
  # new repo's backlog — no need to wait out its 60s interval (or an idle cycle).
  # _FLEET_REGISTER_NO_KICK=1 skips it for `fleet-repo.sh fold`: the tick's restore
  # snapshot would rewrite <from>'s restore maps while fold is archiving them.
  [ "${_FLEET_REGISTER_NO_KICK:-0}" = 1 ] || [ ! -f "$bin/tmux-dash-collect.sh" ] \
    || ( GH_TTL=0 bash "$bin/tmux-dash-collect.sh" >/dev/null 2>&1 & )
  echo "added:$(fleet_slug "$repo")"
  return 0
}

# ---- per-fleet tmux socket (issue #159) -------------------------------------
# fleet_socket and the rule it carries (a fleet's own `-L` socket): bin/fleet-client-core.sh (#4825).

# ---- a wedged socket: a dying server that drops every client (issue #1729) ----
# A tmux server told to exit (kill-server, SIGTERM, its last session gone) stays
# alive until every connected client disconnects — and meanwhile accepts each NEW
# connection and closes it at once. One client that never answers (an attach from
# an ssh whose network froze, a hung control client) pins it there for good, and
# every `tmux -L <label> …` — ls, has-session, new-session, fleet-up's — prints
# `server exited unexpectedly` and fails. tmux never replaces a socket it can
# connect to, so nothing recovers until the file is removed (2026-10-05, mac-a). A
# socket NOBODY listens on is not this: tmux unlinks that one itself.
#
# fleet_socket_path <label> — the -L socket's path, as tmux builds it.
fleet_socket_path() {
  local tdir="${TMUX_TMPDIR:-/tmp}"
  printf '%s/tmux-%s/%s' "${tdir%/}" "$(id -u)" "$1"
}
# fleet_socket_wedged <label> → rc 0 when the socket file is there and the server
# on it drops every client (the condition above), 1 otherwise. One tmux call.
fleet_socket_wedged() {
  [ -S "$(fleet_socket_path "$1")" ] || return 1
  case "$(tmux -L "$1" list-sessions 2>&1 >/dev/null)" in
    *'server exited unexpectedly'*) return 0 ;;
  esac
  return 1
}
# fleet_server_down <sess> → rc 0 + ONE line saying why when the fleet's tmux
# server is not running there (no socket, nothing listening, a wedged server) or
# runs without the fleet's session; rc 1 when it answers, or fails some other way
# (issue #2477: a start into a fleet whose server is gone opened nothing and came
# back UNKNOWN — the node's start asks first and declines, so the hub tries the
# next candidate). One tmux call.
fleet_server_down() {
  local out
  out=$(tmux -L "$(fleet_socket "$1")" has-session -t "=$1" 2>&1) && return 1
  case "$out" in
    *'no server running'*|*'No such file or directory'*|*'error connecting'*)
      printf "fleet %s has no running tmux server\n" "$1" ;;
    *'server exited unexpectedly'*)
      printf "fleet %s's tmux server is wedged (server exited unexpectedly)\n" "$1" ;;
    *"can't find session"*)
      printf "fleet %s's tmux server has no session %s\n" "$1" "$1" ;;
    # no tmux at all on this PATH (a non-login ssh: /usr/bin:/bin, the brew one
    # not on it) — say THAT, never a silent «up»
    *'command not found'*|*tmux*'not found'*)
      printf 'tmux not found on PATH (%s)\n' "$PATH" ;;
    *) return 1 ;;
  esac
}
# fleet_tmux_said <file> → the last line a failed tmux call wrote to stderr, one
# line, bash's «<script>: line N: » prefix taken off (`tmux: command not found`);
# nothing when it said nothing. A refusal carries it, so its words say why.
fleet_tmux_said() {
  local l
  l=$(grep -v '^[[:space:]]*$' "$1" 2>/dev/null | tail -n 1 | tr '\t\r' '  ')
  case "$l" in *': line '[0-9]*': '*) l=${l#*: line [0-9]*: } ;; esac
  printf '%s' "$l"
}
# fleet_socket_heal <label> → when wedged, remove the socket so the next tmux call
# starts a fresh server, print ONE line saying so (the caller routes it: stderr or
# its log) and append it to $FLEET_CONF_DIR/socket-heal.log (fleet-doctor's
# `socket` row); rc 0. Not wedged → silent, rc 1. Never silent when it removes
# anything: the operator needs to know this machine's fleet just died. The old
# server is left alone — it has no sessions, it exits when its stuck client goes,
# and that exit does not touch the new server's socket.
fleet_socket_heal() {
  local sp mt line
  fleet_socket_wedged "$1" || return 1
  sp=$(fleet_socket_path "$1")
  mt=$(stat -f %m "$sp" 2>/dev/null || stat -c %Y "$sp" 2>/dev/null)
  mt=$(date -r "$mt" '+%Y-%m-%d %H:%M' 2>/dev/null || date -d "@$mt" '+%Y-%m-%d %H:%M' 2>/dev/null)
  rm -f "$sp" 2>/dev/null
  if [ -e "$sp" ]; then
    line="fleet: socket $sp is stale (its server is exiting and drops every client — tmux says \"server exited unexpectedly\") and could NOT be removed; rm it by hand"
  else
    line="fleet: cleared stale socket $sp (socket from ${mt:-?}; its server was exiting and dropped every client — tmux said \"server exited unexpectedly\"). This fleet's tmux server died; a fresh one starts now"
  fi
  printf '%s\n' "$line"
  [ -n "${FLEET_CONF_DIR:-}" ] && [ -d "$FLEET_CONF_DIR" ] \
    && printf '%s\t%s\t%s\n' "$(date +%s)" "$1" "$line" >> "$FLEET_CONF_DIR/socket-heal.log" 2>/dev/null
  return 0
}
# fleet_wedged_note → when no fleet answers, why: " — WEDGED: <label> (…)" for
# each configured fleet whose socket is wedged, nothing otherwise. A daemon's
# «no fleet sessions found» appends it, so «nobody is using it» and «it cannot
# start» stop reading the same.
fleet_wedged_note() {
  local sess conf tab w=''
  [ -d "${FLEET_CONF_DIR:-}" ] || return 0
  tab=$(printf '\t')
  while IFS="$tab" read -r sess conf; do
    [ -n "$sess" ] || continue
    fleet_socket_wedged "$sess" && w="$w $sess"
  done <<EOF
$(fleet_each_conf)
EOF
  [ -n "$w" ] || return 0
  printf ' — WEDGED:%s (socket left by a dying tmux server; every client gets "server exited unexpectedly" — fleet-up.sh or the next fleet-restore --auto clears it)' "$w"
}

# ---- the execution region (task J7BN P1, FQAR) --------------------------------
# A mainland pod (extras/managed-node/render.py exec_region cn) reaches no
# Anthropic or OpenAI endpoint: only a DeepSeek profile starts there. The pod's
# env carries FLEET_EXEC_REGION=cn and fleet-node-linux.py writes it into
# /etc/fleet-devnet.env, which every shell exports — a daemon started outside a
# login shell reads it from that file. The ONE reader of the rule: fleet-claude.sh
# and fleet-codex.sh refuse by it, and what the fleet opens on its own (the
# first-login guide) asks it which model to open on.
#   fleet_exec_region   → cn, cn-codex, or nothing
#   fleet_region_model  → the model profile a Claude session must start on here
#                         (deepseek on cn); rc 1 = no restriction
#   fleet_agent_refused_here <agent>
#                       → rc 0 + why: this machine's launcher starts no session
#                         of that agent — cn-codex (a mainland pod whose Codex goes
#                         through the central route) starts no Claude at all, on
#                         any model. rc 1 = it may start here. The spawners ask it
#                         before a window, the launcher refuses by it.
fleet_exec_region() {
  local r="${FLEET_EXEC_REGION:-}" f="${FLEET_DEVNET_ENV:-/etc/fleet-devnet.env}"
  if [ -z "$r" ] && [ -r "$f" ]; then
    r=$(sed -n 's/^FLEET_EXEC_REGION=//p' "$f" 2>/dev/null | head -n 1)   # tolerant by design: no line = no region
  fi
  case "$r" in cn|cn-codex) printf '%s' "$r" ;; esac
  return 0
}
fleet_agent_refused_here() {   # <agent> (empty = FLEET_AGENT, else claude)
  local a="${1:-${FLEET_AGENT:-claude}}"
  case "$(fleet_exec_region):$a" in
    cn-codex:claude)
      printf 'this machine runs Codex only (FLEET_EXEC_REGION=cn-codex) — no Claude session starts here'
      return 0 ;;
  esac
  return 1
}
fleet_region_model() {
  [ "$(fleet_exec_region)" = cn ] || return 1
  printf deepseek
}

# ---- the first-login guide (issues #1169 / #1204 / #1215) --------------------
# The guide is a pinned scratch window running /fleet-onboard. Two halves decide
# whether it is ALIVE, and both must hold:
#   • RUNNING — the pinned `guide` window exists and its pane holds a non-shell
#     process (a failed agent leaves the window at a bare shell, so the window's
#     existence alone is not a success).
#   • SPOKE — the wizard actually reached its step 0 on this login:
#     `fleet-onboard.sh brief` writes $FLEET_CONF_DIR/global/guide.spoke the first
#     time it runs. A claude that came up but only printed
#     `Unknown command: /fleet-onboard` (the commands never got installed, #1210
#     defect ③) is RUNNING and never SPOKE — before #1215 that counted as alive and
#     `onboarded` was written over a guide that never said a word.
# The marker is written by fleet-onboard.sh ONLY; everything here reads it. It is
# global, like onboarded: a login has exactly one fleet (EPIC #977).
fleet_guide_spoke_file() { printf '%s/global/guide.spoke' "$FLEET_CONF_DIR"; }
fleet_guide_spoke() { [ -e "$(fleet_guide_spoke_file)" ]; }

fleet_guide_agent_child() {
  local parent="$1" depth="${2:-0}" child cmd
  [ "$depth" -lt 3 ] || return 1
  for child in $(pgrep -P "$parent" 2>/dev/null); do
    cmd=$(ps -o comm= -p "$child" 2>/dev/null)
    case "${cmd##*/}" in sh|bash|zsh|dash|fish|ksh|csh|tcsh|'')
      fleet_guide_agent_child "$child" "$((depth + 1))" && return 0 ;;
      *) return 0 ;;
    esac
  done
  return 1
}

# fleet_guide_running <session> — the RUNNING half: a pinned guide window whose
# pane holds an agent process, spoken or not.
fleet_guide_running() {
  # tmux on Linux escapes control bytes in -F output; keep the separator printable.
  local sess="$1" name pin cmd pid sep='|'
  while IFS="$sep" read -r name pin cmd pid; do
    [ "$name" = guide ] && [ "$pin" = 1 ] || continue
    case "${cmd##*/}" in
      sh|bash|zsh|dash|fish|ksh|csh|tcsh) fleet_guide_agent_child "$pid" && return 0 ;;
      '') ;;
      *) return 0 ;;
    esac
  done <<EOF
$(tmux -L "$sess" list-windows -t "$sess" -F "#{window_name}${sep}#{@pin}${sep}#{pane_current_command}${sep}#{pane_pid}" 2>/dev/null)
EOF
  return 1
}

# fleet_guide_alive <session> — SPOKE and RUNNING. This is what `onboarded`
# (fleet-up's first-fleet wait, the collector's confirm) and fleet-doctor's
# onboard row read. An agent that exited, a window left at a bare shell, or a
# running claude that never reached the brief are all NOT alive.
fleet_guide_alive() { fleet_guide_spoke && fleet_guide_running "$1"; }

# fleet_guide_respawn <session> — restart the original command in the existing
# pinned guide window (kills whatever is in it), or create a seeded pinned
# scratch when there is none. Respawning reuses the worktree instead of leaking
# one on every failed attempt. A guide window that is NOT pinned is someone's
# own scratch that happens to be called guide — refused, never killed.
# A no-repo guide (@norepo_sid) is NOT respawned (issue #2424): its command
# carries `--session-id <uuid>`, and rerunning it hands Claude an id whose
# conversation already exists — `Session ID … is already in use`, exit 1, every
# time. It has no worktree to keep, so it is retired and opened anew, which mints
# a fresh id (the recovery page's `r`). The try is counted by the caller
# (fleet_guide_open after an open that took, the tick at launch — issue #3320);
# the tick stops at FLEET_GUIDE_MAX_TRIES.
# A new guide opens with NO repo (issue #3320): it is a conversation — the
# wizard reads no checkout and its writes go through fleet-repo.sh / the filer —
# and a scratch worktree of the fleet's (starter) repo cost a `git fetch` + a
# whole checkout before the agent even started: on a loaded Linux node that alone
# outlasted the collector's 30 s guide phase, which killed the open every tick.
# On a machine whose region allows only one model profile (fleet_region_model —
# a mainland pod: DeepSeek, FQAR) the guide opens on it: opened on the fleet's
# default it was refused at every start and reopened every three minutes. A
# guide window running another model is retired and opened anew, not respawned
# (its command would be refused the same). On a machine that starts no Claude
# (fleet_agent_refused_here — a Codex-only pod) it opens as Codex.
fleet_guide_respawn() {
  local sess="$1" bin name wid pin nsid wmodel gm ga='' sep='|'
  bin="${_FLEET_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
  gm=$(fleet_region_model) || gm=''
  fleet_agent_refused_here claude >/dev/null && ga=codex
  while IFS="$sep" read -r name wid pin nsid wmodel; do
    [ "$name" = guide ] || continue
    [ "$pin" = 1 ] || return 1
    if [ -n "$nsid" ] || { [ -n "$gm" ] && [ "$wmodel" != "$gm" ]; }; then
      rm -f "$FLEET_CONF_DIR/global/onboard.shown"   # our own reopen, no one's close (#4852)
      fleet_win_retire "$wid" "$sess" closed
      tmux -L "$sess" kill-window -t "$wid" >/dev/null 2>&1 || return 1
      TMUX='' bash "$bin/dash-raw-session.sh" --name guide --prompt /fleet-onboard --pin --no-repo ${gm:+--model "$gm"} ${ga:+--agent "$ga"} "$sess" || return 1
    else
      tmux -L "$sess" respawn-window -k -t "$wid" >/dev/null 2>&1 || return 1
    fi
    return 0
  done <<EOF
$(tmux -L "$sess" list-windows -t "$sess" -F "#{window_name}${sep}#{window_id}${sep}#{@pin}${sep}#{@norepo_sid}${sep}#{?@cc_model_fixed,#{@cc_model},}" 2>/dev/null)
EOF
  TMUX='' bash "$bin/dash-raw-session.sh" --name guide --prompt /fleet-onboard --pin --no-repo ${gm:+--model "$gm"} ${ga:+--agent "$ga"} "$sess" || return 1
}

# ---- the guide's retry budget (issue #2424) ----------------------------------
# global/onboard.tries     opens since the pending marker was set (fleet-up's
#                          first open is 1); FLEET_GUIDE_MAX_TRIES (3) is the budget.
# global/onboard.stuck     ONE line: why the guide stopped (fleet_guide_why) · how
#                          many tries · when. While it exists the tick reopens
#                          nothing; the doctor's onboard row prints it and the
#                          guide window wears it as its needs question (the
#                          lists' `detail=`). A person's `fleet guide` clears it.
#                          A stop is not forever (issue #3320): after
#                          FLEET_GUIDE_STUCK_SECS (1800; 0 = never) from
#                          onboard.stuck.ts the tick lifts it with a fresh budget
#                          — a load spike or an admission refusal passes.
# global/onboard.stuck.refused  the launcher REFUSED the guide's start
#                          (@launch_refused on its pane — the region, the
#                          DeepSeek road, a credential, an account; FQAR): the
#                          tick stops at once, not after the budget, and a
#                          policy refusal (region / deepseek) is not lifted by
#                          FLEET_GUIDE_STUCK_SECS — waiting changes nothing; a
#                          person's `fleet guide` clears it.
# global/onboard.dismissed the person closed the pinned guide window — a clear
#                          «not now». The pending marker goes with it; nothing
#                          reopens it until they ask (`fleet guide`).
# global/onboard.opening   «<pid> <epoch>» of the tick's detached open in flight
#                          (issue #3320); the tick waits for it, at most
#                          FLEET_GUIDE_OPEN_SECS (300).
# global/onboard.openfail  ONE line: the last open that failed and its last
#                          output line (global/onboard.open.log holds it all). A
#                          failed open is no window the person closed.
fleet_guide_tries() {
  local n
  n=$(cat "$FLEET_CONF_DIR/global/onboard.tries" 2>/dev/null || true)
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  printf '%s' "$n"
}
fleet_guide_tried() {
  [ -d "$FLEET_CONF_DIR/global" ] || return 0
  printf '%s\n' "$(( $(fleet_guide_tries) + 1 ))" > "$FLEET_CONF_DIR/global/onboard.tries" 2>/dev/null
  return 0
}
# fleet_guide_rearm — a new fleet opens the guide, or a person asks for it: a
# fresh budget, no stop, no dismissal — and pending again unless onboarded.
fleet_guide_rearm() {
  local g="$FLEET_CONF_DIR/global"
  [ -d "$g" ] || mkdir -p "$g" 2>/dev/null || return 0
  rm -f "$g/onboard.stuck" "$g/onboard.stuck.ts" "$g/onboard.stuck.refused" "$g/onboard.dismissed" "$g/onboard.openfail" "$g/onboard.shown"
  printf '0\n' > "$g/onboard.tries"
  if [ ! -e "$g/onboarded" ] && [ "${FLEET_ONBOARD:-1}" != 0 ]; then
    : > "$g/onboard.pending"
    date +%s > "$g/onboard.retry"
  fi
  return 0
}

# fleet_guide_wanted — rc 0 while the guide is still the fleet's to open: on,
# pending, not onboarded, not dismissed. Otherwise a pinned guide window is
# nobody's to bring back — fleet-restore.sh does not resurrect it (FQAR).
fleet_guide_wanted() {
  local g="$FLEET_CONF_DIR/global"
  [ "${FLEET_ONBOARD:-1}" != 0 ] && [ -f "$g/onboard.pending" ] \
    && [ ! -e "$g/onboarded" ] && [ ! -e "$g/onboard.dismissed" ]
}

# ---- a person, not a login (issue #4852) -------------------------------------
# global/onboard.person   «<when> <via>»: a PERSON has reached this login — the
#                         first client attach (fleet-remote-view.sh attach /
#                         attach --thin, the entry door and a browser terminal go
#                         through them), `fleet guide`, a fleet-up a person ran on
#                         a terminal, or the tick seeing a terminal client on the
#                         fleet's server. Written once, never removed.
# Every login is bootstrapped with a fleet (fleet-login-bootstrap.sh runs fleet-up
# --no-attach) — a spare waiting to be handed out, a service login that only
# coordinates, a drill account — and none of them has anyone to guide. So the
# guide is pending from the first fleet, but it OPENS only once this marker is
# there; until then the tick opens nothing and closes a pinned guide an older
# version left open (the residue a spare carried, issue #4852).
# global/onboard.shown    the tick saw the pinned guide window up. A guide that
#                         was shown and is gone (closed by the person, a q on
#                         its page, fleet-worker-stop) is onboard.dismissed — on
#                         its own, whatever the try count (a stop's lift resets
#                         it to 0 and the closed guide used to come back).
fleet_guide_person_file() { printf '%s/global/onboard.person' "$FLEET_CONF_DIR"; }
fleet_guide_person_seen() { [ -e "$(fleet_guide_person_file)" ]; }
fleet_guide_person_mark() {
  local f; f=$(fleet_guide_person_file)
  [ -e "$f" ] && return 0
  mkdir -p "${f%/*}" 2>/dev/null || return 0
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${1:-?}" > "$f" 2>/dev/null
  return 0
}
# fleet_guide_terminal_client <socket> — a person's terminal is attached to this
# fleet's server: a client with a tty that is not control mode.
fleet_guide_terminal_client() {
  tmux -L "$1" list-clients -F '#{client_control} #{client_tty}' 2>/dev/null \
    | awk '$1 == "0" && $2 != "" { ok = 1 } END { exit !ok }'
}
# fleet_guide_arrive <session> [<via>] — a person reached this login: mark it and,
# when a guide is pending and none is up or on its way, open it now (detached, the
# tick's open) rather than at the next tick. Cheap once marked and nothing pends:
# the attach roads call it on every connection.
fleet_guide_arrive() {
  local sess="$1" g="$FLEET_CONF_DIR/global" first=0
  fleet_guide_person_seen || first=1
  fleet_guide_person_mark "${2:-?}"
  [ "$first" = 1 ] || return 0
  [ "${FLEET_ONBOARD:-1}" != 0 ] || return 0
  [ -f "$g/onboard.pending" ] && [ ! -e "$g/onboarded" ] && [ ! -e "$g/onboard.dismissed" ] || return 0
  [ ! -s "$g/onboard.stuck" ] && [ ! -s "$g/onboard.opening" ] || return 0
  [ -n "$sess" ] || return 0
  fleet_guide_running "$sess" && return 0
  date +%s > "$g/onboard.retry"
  fleet_guide_tried
  fleet_guide_open_detached "$sess"
}

# fleet_guide_wid <session> → the pinned guide window's id (rc 1: none).
fleet_guide_wid() {
  local name wid pin sep='|'
  while IFS="$sep" read -r name wid pin; do
    [ "$name" = guide ] && [ "$pin" = 1 ] && { printf '%s' "$wid"; return 0; }
  done <<EOF
$(tmux -L "$1" list-windows -t "$1" -F "#{window_name}${sep}#{window_id}${sep}#{@pin}" 2>/dev/null)
EOF
  return 1
}

# fleet_guide_refused <session> → the @launch_refused word on the pinned guide's
# pane (fleet-launch-lib.sh's fleet_launch_refused: region, deepseek, cred, …);
# rc 1 when its launcher refused nothing.
fleet_guide_refused() {
  local wid r
  wid=$(fleet_guide_wid "$1") || return 1
  r=$(tmux -L "$1" show-options -pqv -t "$wid" @launch_refused 2>/dev/null)
  [ -n "$r" ] || return 1
  printf '%s' "$r"
}
# fleet_guide_refusal_holds — the stop on file is a policy refusal (region /
# deepseek) that no wait lifts.
fleet_guide_refusal_holds() {
  case "$(cat "$FLEET_CONF_DIR/global/onboard.stuck.refused" 2>/dev/null)" in
    region|deepseek) return 0 ;;
  esac
  return 1
}

# fleet_guide_why <session> → one short line: why the guide has not spoken, read
# off its pane — the two 2026-10-08 ways first (an id already in use, a spent
# account), then a missing command, a lapsed login — else the state it is in.
fleet_guide_why() {
  local sess="$1" wid txt esc last
  if ! wid=$(fleet_guide_wid "$sess"); then
    if [ -s "$FLEET_CONF_DIR/global/onboard.openfail" ]; then head -n 1 "$FLEET_CONF_DIR/global/onboard.openfail" | sed 's/ · [^·]*$//'
    else printf '引导窗口不在了'; fi
    return 0
  fi
  esc=$(printf '\033')
  txt=$(tmux -L "$sess" capture-pane -p -J -t "$wid" -S -200 2>/dev/null | sed "s/$esc\[[0-9;?]*[A-Za-z]//g" | grep -v '^[[:space:]]*$')
  if printf '%s' "$txt" | grep -qi 'already in use'; then
    printf '会话编号被占用（Session ID already in use）'
  elif printf '%s' "$txt" | grep -qiE '(hit|reached) your( [a-z]+)? limit|usage limit|limit reached|wait for (the )?limit to reset|out of (extra )?usage|rate[ _-]?limit'; then
    printf '账号额度用尽（usage limit）'
  elif printf '%s' "$txt" | grep -qi 'unknown command'; then
    printf '/fleet-onboard 命令没装上（Unknown command）'
  elif printf '%s' "$txt" | grep -qiE 'not logged in|please run /login|invalid api key|unauthori[sz]ed|authentication'; then
    printf '账号没登录或认证失效'
  elif fleet_guide_running "$sess"; then
    printf '起来了但一直没开口'
  else
    last=$(printf '%s\n' "$txt" | tail -n 1 | tr '\t' ' ' | cut -c1-120)
    printf '启动失败%s' "${last:+：$last}"
  fi
}

# fleet_guide_stuck_mark <session> — the stop reason on the guide window as its
# needs question, so every list says it (fleet-control-read.sh column 19).
fleet_guide_stuck_mark() {
  local wid why
  wid=$(fleet_guide_wid "$1") || return 0
  why=$(head -n 1 "$FLEET_CONF_DIR/global/onboard.stuck" 2>/dev/null)
  [ -n "$why" ] || return 0
  tmux -L "$1" set-option -w -t "$wid" @claude_needs_detail "引导停了：${why%% · *}（fleet guide 重试）" 2>/dev/null
  tmux -L "$1" set-option -w -t "$wid" @claude_state needs 2>/dev/null
  return 0
}

# fleet_guide_open <session> — make sure a guide agent is up: reuse a RUNNING
# one (spoken or still starting — `cf --guide` five seconds after fleet-up must
# not kill a claude that is still loading), else respawn / create. Killing a
# running-but-silent guide is the collector tick's call, on its own clock.
fleet_guide_open() {
  fleet_guide_running "$1" && return 0
  fleet_guide_respawn "$1" || return 1
  fleet_guide_tried
  rm -f "$FLEET_CONF_DIR/global/onboard.openfail"
}

# fleet_guide_open_detached <session> — the tick's open (issue #3320), off the
# collector's clock, in its own process group: fleet_timebox kills the PHASE's
# group at FLEET_COLLECT_GUIDE_BUDGET (30 s), and a cold open — claude's start on
# a busy node — can take longer. A killed open left no window, no try counted and
# no stop written: the same kill every tick, a bare shell for good (linux-a,
# 2026-10-11). Its output goes to global/onboard.open.log; a failure leaves
# global/onboard.openfail for the next tick (fleet_guide_why), never a stop —
# the budget decides when to stop.
fleet_guide_open_detached() {
  local sess="$1" lib g="$FLEET_CONF_DIR/global" mflag=0 pid
  lib="${_FLEET_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}/fleet-lib.sh"
  case "$-" in *m*) mflag=1 ;; esac
  set -m
  (
    . "$lib" || exit 1
    if fleet_guide_respawn "$sess"; then
      rm -f "$g/onboard.openfail"
    else
      _last=$(grep -v '^[[:space:]]*$' "$g/onboard.open.log" 2>/dev/null | tail -n 1 | tr '\t' ' ' | cut -c1-120)
      printf '引导窗口没能打开%s · %s\n' "${_last:+：$_last}" "$(date '+%Y-%m-%d %H:%M')" > "$g/onboard.openfail"
      printf 'fleet-guide: could not reopen onboarding guide in %s\n' "$sess"
    fi
    rm -f "$g/onboard.opening"
  ) </dev/null >"$g/onboard.open.log" 2>&1 9>&- &
  pid=$!
  [ "$mflag" = 1 ] || set +m
  # it may be gone already: a dead pid here is cleared by the next tick
  printf '%s %s\n' "$pid" "$(date +%s)" > "$g/onboard.opening"
  return 0
}

# A live guide has to survive a second look before onboarded is durable.
fleet_guide_confirmed() {
  fleet_guide_alive "$1" || return 1
  sleep 1
  fleet_guide_alive "$1"
}

fleet_guide_wait() {
  local sess="$1" limit="${2:-30}" deadline
  case "$limit" in ''|*[!0-9]*) limit=30 ;; esac
  deadline=$(( $(date +%s) + limit ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    fleet_guide_confirmed "$sess" && return 0
    sleep 1
  done
  return 1
}

# Called once per collector tick. The pending marker is created ONLY by a new
# fleet's first guide attempt; missing onboarded alone never opts old fleets in.
# Two clocks, both measured from the last open (global/onboard.retry):
#   FLEET_GUIDE_COOLDOWN   (60s)  a guide that is DEAD — agent exited, window at a
#                                 bare shell, no window — is reopened after this.
#   FLEET_GUIDE_SPEAK_SECS (180s) a guide that is RUNNING but has not spoken is
#                                 given this long to reach its brief before it is
#                                 killed and restarted. A real claude gets there in
#                                 well under a minute; the one this exists for
#                                 (`Unknown command: /fleet-onboard`, #1215) never
#                                 will, and restarting a claude that is merely
#                                 slow would only restart its clock.
# And a budget (issue #2424): after FLEET_GUIDE_MAX_TRIES opens that never spoke
# the tick writes onboard.stuck (the reason) and stops; a guide window the person
# closed is onboard.dismissed — before #2424 both came back every minute, forever.
fleet_guide_tick() {
  local sockets="$1" sock retry cooldown stamp tries max life since opid ots g="$FLEET_CONF_DIR/global"
  [ "${FLEET_ONBOARD:-1}" != 0 ] || return 0
  [ -f "$g/onboard.pending" ] || return 0
  [ ! -e "$g/onboarded" ] || return 0
  [ -n "$sockets" ] || return 0
  # No person yet (issue #4852): a terminal on the server is one; otherwise the
  # guide waits, and a pinned guide left open on this login is closed — a spare,
  # a service login, a drill account has nobody to walk through it.
  if ! fleet_guide_person_seen; then
    for sock in $sockets; do
      fleet_guide_terminal_client "$sock" && { fleet_guide_person_mark tick-client; break; }
    done
  fi
  if ! fleet_guide_person_seen; then
    local wid
    for sock in $sockets; do
      wid=$(fleet_guide_wid "$sock") || continue
      fleet_win_retire "$wid" "$sock" closed
      tmux -L "$sock" kill-window -t "$wid" >/dev/null 2>&1
    done
    rm -f "$g/onboard.shown" "$g/onboard.stuck" "$g/onboard.stuck.ts" "$g/onboard.stuck.refused" "$g/onboard.openfail"
    printf '0\n' > "$g/onboard.tries"
    return 0
  fi
  for sock in $sockets; do
    if fleet_guide_confirmed "$sock"; then
      date '+%Y-%m-%d %H:%M:%S' > "$g/onboarded"
      rm -f "$g/onboard.pending" "$g/onboard.stuck" "$g/onboard.stuck.refused" "$g/onboard.tries" "$g/onboard.shown"
      return 0
    fi
  done
  sock=${sockets%%$'\n'*}
  stamp=$(date +%s)
  # Refused by its launcher (FQAR): the start will be refused the same at every
  # open — a mainland pod refusing an Anthropic model reopened it every three
  # minutes, forever. Stop now, saying the word, with no budget spent on it.
  local refused
  if [ ! -s "$g/onboard.stuck" ] && refused=$(fleet_guide_refused "$sock"); then
    printf '启动被拒（%s）· 第 %s 次 · %s\n' "$refused" "$(fleet_guide_tries)" "$(date '+%Y-%m-%d %H:%M')" > "$g/onboard.stuck"
    printf '%s\n' "$refused" > "$g/onboard.stuck.refused"
    printf '%s\n' "$stamp" > "$g/onboard.stuck.ts"
    fleet_guide_stuck_mark "$sock"
    local ab; ab="${_FLEET_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}/fleet-alerts.sh"
    [ -f "$ab" ] && bash "$ab" event onboard-stuck "新手引导没开：$(head -n 1 "$g/onboard.stuck" 2>/dev/null)（fleet guide 重试）" >/dev/null 2>&1
    return 0
  fi
  # Stopped: keep the reason on the window, reopen nothing — until the stop is
  # FLEET_GUIDE_STUCK_SECS old (issue #3320): then a fresh budget, because what
  # stopped it (a loaded machine, an admission refusal, a lapsed login) passes.
  if [ -s "$g/onboard.stuck" ]; then
    life="${FLEET_GUIDE_STUCK_SECS:-1800}"
    case "$life" in ''|*[!0-9]*) life=1800 ;; esac
    since=$(cat "$g/onboard.stuck.ts" 2>/dev/null || true)
    case "$since" in ''|*[!0-9]*) since=$stamp; printf '%s\n' "$stamp" > "$g/onboard.stuck.ts" ;; esac
    if [ "$life" = 0 ] || [ $((stamp - since)) -lt "$life" ] || fleet_guide_refusal_holds; then
      fleet_guide_stuck_mark "$sock"; return 0
    fi
    rm -f "$g/onboard.stuck" "$g/onboard.stuck.ts" "$g/onboard.stuck.refused"
    printf '0\n' > "$g/onboard.tries"
    printf '0\n' > "$g/onboard.retry"
  fi
  # An open still in flight (fleet_guide_open_detached): wait for it.
  if [ -s "$g/onboard.opening" ]; then
    read -r opid ots < "$g/onboard.opening" 2>/dev/null || true
    case "$opid" in ''|*[!0-9]*) opid=0 ;; esac
    case "$ots" in ''|*[!0-9]*) ots=0 ;; esac
    if [ "$opid" -gt 0 ] && kill -0 "$opid" 2>/dev/null \
       && [ $((stamp - ots)) -lt "${FLEET_GUIDE_OPEN_SECS:-300}" ]; then
      return 0
    fi
    rm -f "$g/onboard.opening"
  fi
  tries=$(fleet_guide_tries)
  # Shown and gone (issue #4852): the person — or a stop the fleet ran for them —
  # closed it. That is the «no», whatever the try count says.
  if fleet_guide_wid "$sock" >/dev/null; then
    : > "$g/onboard.shown"
  elif [ -e "$g/onboard.shown" ] && tmux -L "$sock" has-session -t "$sock" 2>/dev/null; then
    date '+%Y-%m-%d %H:%M:%S' > "$g/onboard.dismissed"
    rm -f "$g/onboard.pending" "$g/onboard.tries" "$g/onboard.shown"
    return 0
  fi
  # The person closed the guide we opened (q on its page, a kill-window): that is
  # a «no», not a failure — stop asking. An open that FAILED left no window
  # either, and that is no «no» (onboard.openfail, issue #3320).
  if [ "$tries" -ge 1 ] && [ ! -s "$g/onboard.openfail" ] && tmux -L "$sock" has-session -t "$sock" 2>/dev/null \
     && ! tmux -L "$sock" list-windows -t "$sock" -F '#{window_name}' 2>/dev/null | grep -qx guide; then
    date '+%Y-%m-%d %H:%M:%S' > "$g/onboard.dismissed"
    rm -f "$g/onboard.pending" "$g/onboard.tries"
    return 0
  fi
  retry=$(cat "$g/onboard.retry" 2>/dev/null || true)
  case "$retry" in ''|*[!0-9]*) retry=0 ;; esac
  if fleet_guide_running "$sock"; then cooldown="${FLEET_GUIDE_SPEAK_SECS:-180}"
  else cooldown="${FLEET_GUIDE_COOLDOWN:-60}"; fi
  case "$cooldown" in ''|*[!0-9]*) cooldown=60 ;; esac
  [ $((stamp - retry)) -ge "$cooldown" ] || return 0
  max="${FLEET_GUIDE_MAX_TRIES:-3}"
  case "$max" in ''|*[!0-9]*) max=3 ;; esac
  if [ "$tries" -ge "$max" ]; then
    printf '%s · 连续 %s 次没开口 · %s\n' "$(fleet_guide_why "$sock")" "$tries" "$(date '+%Y-%m-%d %H:%M')" > "$g/onboard.stuck"
    printf '%s\n' "$stamp" > "$g/onboard.stuck.ts"
    fleet_guide_stuck_mark "$sock"
    # and said, not only filed (issue #3472): a refused open leaves no window to
    # wear the reason, so it goes out through the one exit for background news
    local ab; ab="${_FLEET_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}/fleet-alerts.sh"
    [ -f "$ab" ] && bash "$ab" event onboard-stuck "新手引导没开：$(head -n 1 "$g/onboard.stuck" 2>/dev/null)（fleet guide 重试）" >/dev/null 2>&1
    return 0
  fi
  printf '%s\n' "$stamp" > "$g/onboard.retry"
  # The try counts at launch: an open that dies half-way still spends one.
  fleet_guide_tried
  fleet_guide_open_detached "$sock"
}

# ~/.local/bin on the PATH a fleet's tmux server runs under (issue #1191). Claude
# Code is a per-login NATIVE install — ~/.local/bin/claude, nothing system-wide.
# Where a new pane's PATH comes from (tmux 3.6, measured): a pane spawned BY A
# CLIENT (`tmux new-window` from a shell, a daemon) gets THAT CLIENT's PATH — the
# zshrc line and the launchd plists' PATH cover those; a pane spawned SERVER-SIDE
# (a dash bind's run-shell, a hook, anything the server itself runs) gets the
# server's GLOBAL environment, which is the PATH of the process that started the
# server, for the server's whole life. A server started from a login whose PATH
# lacked the dir never found claude on that path again (#1183: the guide window
# died at spawn with `exec: claude: not found`). Two halves, both exact no-ops
# when the dir is already there:
#   fleet_local_bin_path        — this process: PATH with $HOME/.local/bin in
#                                 front (export it BEFORE the server forks, and
#                                 before this process spawns any window)
#   fleet_server_local_bin <s>  — a server already running on socket <s>: stamp
#                                 it onto the global environment, for every
#                                 server-side spawn from now on (an older
#                                 fleet-up, a daemon's PATH); open panes keep theirs
fleet_local_bin_path() {
  case ":$PATH:" in
    *":$HOME/.local/bin:"*) printf '%s' "$PATH" ;;
    *) printf '%s' "$HOME/.local/bin:$PATH" ;;
  esac
}
fleet_server_local_bin() {
  local sock="$1" cur
  cur=$(tmux -L "$sock" show-environment -g PATH 2>/dev/null) || cur=''
  case "$cur" in PATH=*) cur=${cur#PATH=} ;; *) cur=$PATH ;; esac
  case ":$cur:" in *":$HOME/.local/bin:"*) return 0 ;; esac
  tmux -L "$sock" set-environment -g PATH "$HOME/.local/bin:$cur" 2>/dev/null
}

# fleet_server_tmpdir <socket> — a fleet's tmux server carries THIS login's TMPDIR
# in its global environment (issue #2442), so a window it spawns server-side (a
# bind, a hook, run-shell) reads the dash cache the daemons do. A server started
# by a `sudo -u` half had none, and every pane in it fell back to a shared /tmp.
# A no-op when the server already has one, or this process has none to give.
fleet_server_tmpdir() {
  [ -n "${TMPDIR:-}" ] || return 0
  case "$(tmux -L "$1" show-environment -g TMPDIR 2>/dev/null)" in TMPDIR=?*) return 0 ;; esac
  tmux -L "$1" set-environment -g TMPDIR "$TMPDIR" 2>/dev/null
}

# FLEET_TOOL_DIRS · fleet_path_fill · fleet_find_tool: bin/fleet-client-core.sh (#4825).

# ---- a window's ROLE: home | panel | worker (issue #1844, EPIC #1851 C5) --------
# A window NAME is the person's to change (`prefix ,`): renaming home, or naming a
# worker `home`, made every name-keyed reader — home's heal, "is this a fleet", the
# session caps — pick the wrong window. So the fleet stamps what a window IS as
# @fleet_role when it opens one (fleet-up/hub-session: home and the plan panel;
# dash-issue-session / dash-raw-session / fleet-restore: worker) and reads it back
# through FLEET_ROLE_FMT / fleet_win_role, never the name. A window with no stamp
# (opened by an older version) falls back to the old name rule — so a fleet with
# no stamps reads byte for byte as before.
# The format prints `=<role>` for a stamped window and the bare NAME otherwise;
# FLEET_ROLE_AWK's frole() turns either into the role — one rule, in one place,
# and a reader handed plain names (an older server, a test's canned rows) sees
# exactly the old name rule. A window name may hold spaces: the format goes LAST
# on a row that has to stay split on spaces, or the caller cuts it off itself.
FLEET_ROLE_FMT='#{?@fleet_role,=#{@fleet_role},#{window_name}}'
FLEET_ROLE_AWK='function frole(t) { if (t ~ /^=/) return substr(t, 2); if (t == "home") return "home"; if (t == "plan" || t == "dash" || t == "backlog") return "panel"; return "worker" }'
# _fleet_role_v <FLEET_ROLE_FMT's text> → $_frole: frole() above in builtins, KEPT IN
# SYNC with it, for a loop that would otherwise pay an awk a window.
_fleet_role_v() {
  case "${1:-}" in
    =*) _frole=${1#=} ;;
    home) _frole=home ;;
    plan|dash|backlog) _frole=panel ;;
    *) _frole=worker ;;
  esac
}

# fleet_win_role <window> [socket] → home | panel | worker (rc 1: no such window)
fleet_win_role() {
  local r
  if [ -n "${2:-}" ]; then r=$(tmux -L "$2" display-message -p -t "$1" "$FLEET_ROLE_FMT" 2>/dev/null)
  else r=$(tmux display-message -p -t "$1" "$FLEET_ROLE_FMT" 2>/dev/null); fi
  [ -n "$r" ] || return 1
  printf '%s\n' "$r" | awk "$FLEET_ROLE_AWK"' { print frole($0) }'
}

# fleet_win_role_stamp <window> <home|panel|worker> [socket] — the one writer.
fleet_win_role_stamp() {
  if [ -n "${3:-}" ]; then tmux -L "$3" set-option -w -t "$1" @fleet_role "$2" 2>/dev/null
  else tmux set-option -w -t "$1" @fleet_role "$2" 2>/dev/null; fi
  return 0
}

# fleet_server_resident <socket> [session] — a fleet's server outlives its last session
# (issue #1784): `exit-empty off`, so the last window closing never takes the
# server — and with it every client view of this machine — down.
fleet_server_resident() {
  tmux -L "$1" set-option -s exit-empty off 2>/dev/null
  [ -n "${2:-}" ] && fleet_home_resident "$1" "$2"
  return 0
}

# fleet_server_conf — the file a fleet's tmux server starts from (issue #1845):
# conf/tmux-fleet-server.conf loads the fleet layer first, then the person's own
# tmux conf with -q, so an error in theirs skips only theirs.
fleet_server_conf() { printf '%s\n' "${_FLEET_LIB_DIR%/}/../conf/tmux-fleet-server.conf"; }

# fleet_server_new_session <socket> <new-session args…> — `new-session` on a fleet's
# socket, starting the server from fleet_server_conf when it is not running yet
# (`-f` is read only at server start; a live server ignores it). No such file (a
# partial install) → tmux's default config, as before.
fleet_server_new_session() {
  local sock="$1" cf; shift
  cf=$(fleet_server_conf)
  if [ "$(uname -s)" = Darwin ]; then
    # The launchd job carries the server's own nofile limit (fleet-launchd-tmux.py);
    # with no gui/<uid> it refuses, or with FLEET_TMUX_BACKGROUND=1 starts the server
    # in Background itself (same conf, same limit).
    python3 "${_FLEET_LIB_DIR}/fleet-launchd-tmux.py" "$sock" "$cf" || return 1
    # -N forbids a client-side default-conf start if the server exits here.
    tmux -L "$sock" -N new-session "$@"
    return $?
  fi
  # A server started here inherits this shell's limits: raise them in a subshell
  # first, so the caller's own shell keeps what it had.
  ( fleet_nofile_raise
    if [ -f "$cf" ]; then tmux -L "$sock" -f "$cf" new-session "$@"
    else tmux -L "$sock" new-session "$@"; fi )
}

# FLEET_TMUX_NOFILE — the open-file limit a fleet tmux server starts with (T: the
# "'… fleet-window-reap.sh …' returned 1" popups). macOS hands a process 256; a
# server with ~300 windows holds ~160 fds, and every hook's `run-shell -b` job
# needs a few more (its pipe, /dev/null, the exec) — past the limit tmux's forked
# child `_exit(1)`s before the command runs, so `|| :` cannot help and tmux paints
# "returned 1" over the pane. Same number the fleet's daemons run with.
FLEET_TMUX_NOFILE=65536

# fleet_nofile_raise — raise THIS shell's soft open-file limit to FLEET_TMUX_NOFILE
# (never past the hard limit, never lowered). Call it in the subshell that starts a
# tmux server; rc 0 always.
fleet_nofile_raise() {
  local want="$FLEET_TMUX_NOFILE" hard soft mx
  soft=$(ulimit -Sn 2>/dev/null); hard=$(ulimit -Hn 2>/dev/null)
  case "$soft" in unlimited|''|*[!0-9]*) return 0 ;; esac
  case "$hard" in unlimited) ;; ''|*[!0-9]*) return 0 ;; *) [ "$hard" -lt "$want" ] && want=$hard ;; esac
  [ "$soft" -lt "$want" ] || return 0
  ulimit -Sn "$want" 2>/dev/null && return 0
  # macOS refuses a soft limit past kern.maxfilesperproc
  mx=$(sysctl -n kern.maxfilesperproc 2>/dev/null)
  case "$mx" in ''|*[!0-9]*) return 0 ;; esac
  [ "$mx" -lt "$want" ] && [ "$soft" -lt "$mx" ] && ulimit -Sn "$mx" 2>/dev/null
  return 0
}

# fleet_tmuxconf_check <socket> — is the fleet layer live on that server? One line:
#   ok <marker>                     — the marker matches conf/tmux-attention.conf's,
#                                     the reap hook and the rename guard are on
#   stale <live> (want <marker>)    — rules on, from an older conf (rc 2)
#   missing <what…>                 — the layer is not on that server (rc 1)
# `fleet doctor`'s tmuxconf row (issue #1845).
fleet_tmuxconf_check() {
  local want live miss=''
  want=$(sed -n 's/^set -g @fleet_conf_loaded "\([^"]*\)".*/\1/p' "${_FLEET_LIB_DIR%/}/../conf/tmux-attention.conf" 2>/dev/null | tail -1)
  live=$(tmux -L "$1" show-options -gqv @fleet_conf_loaded 2>/dev/null)
  [ -n "$live" ] || miss="$miss @fleet_conf_loaded"
  tmux -L "$1" show-hooks -g window-unlinked 2>/dev/null | grep -q 'fleet-window-reap\.sh' || miss="$miss 回收hook"
  [ "$(tmux -L "$1" show-options -gv allow-rename 2>/dev/null)" = off ] || miss="$miss 改名保护"
  if [ -n "$miss" ]; then printf 'missing%s\n' "$miss"; return 1; fi
  if [ -n "$want" ] && [ "$live" != "$want" ]; then printf 'stale %s (want %s)\n' "$live" "$want"; return 2; fi
  printf 'ok %s\n' "$live"
}

# fleet_home_resident <socket> <session> [window] — the fleet's `home` window never closes
# (issue #1784): its shell exiting (a stray Ctrl+D, `exit`) leaves the pane in
# place (`remain-on-exit`) and a window `pane-died` hook starts a fresh shell in
# it, so the session always keeps one window however many tasks end. No home
# window → nothing.
fleet_home_resident() {
  local sock="$1" sess="$2" win="${3:-}"
  [ -n "$win" ] || win=$(tmux -L "$sock" list-windows -t "$sess" -F "#{window_id} $FLEET_ROLE_FMT" 2>/dev/null \
                         | awk "$FLEET_ROLE_AWK"' { t=$0; sub(/^[^ ]* /, "", t) } frole(t)=="home" {print $1; exit}')
  [ -n "$win" ] || return 0
  fleet_win_role_stamp "$win" home "$sock"       # found by name once; by role from now on (#1844)
  tmux -L "$sock" set-option -w -t "$win" remain-on-exit on 2>/dev/null
  tmux -L "$sock" set-hook -w -t "$win" pane-died 'respawn-pane -k' 2>/dev/null
  return 0
}

# fleet_home_heal <socket> <session> — the tick's backstop for fleet_home_resident
# (issue #1801). tmux 3.3/3.4 on a busy box can miss the SIGCHLD of home's exited
# shell: the pane reads dead, the shell stays a zombie, and `pane-died` never fires
# until some other child of that server exits — on a quiet node, never. A home
# pane found dead is respawned here. Prints `healed <window id>` when it did; rc 0.
fleet_home_heal() {
  local win
  win=$(tmux -L "$1" list-windows -t "$2" -F "#{window_id} #{pane_dead} $FLEET_ROLE_FMT" 2>/dev/null \
        | awk "$FLEET_ROLE_AWK"' { t=$0; sub(/^[^ ]* [^ ]* /, "", t) } $2==1 && frole(t)=="home" {print $1; exit}')
  [ -n "$win" ] || return 0
  tmux -L "$1" respawn-pane -k -t "$win" 2>/dev/null && printf 'healed %s\n' "$win"
  return 0
}

# fleet_bg [-L <socket>] <shell-command> — the shared "background this bind body"
# helper (issue #304). Dispatch <shell-command> as a DETACHED, server-side
# background job (via `tmux run-shell -b`) so the interactive fzf bind / popup that
# invoked it returns INSTANTLY instead of freezing the dash on a slow gh (network)
# or `git worktree` op. This is the ONE place the fleet's non-blocking-bind
# convention lives; the fix pattern is: keep the CHEAP/authoritative checks +
# optimistic UI synchronous on the bind, hand ONLY the slow tail to fleet_bg.
#
# SILENCING IS THIS FUNCTION'S JOB (issue #575). `tmux run-shell` captures its
# command's stdout and, when non-empty, opens a full-pane view-mode OVERLAY on the
# attached client that the operator must dismiss with Esc/q — so a backgrounded
# job that prints ANYTHING hijacks whatever window they were in. The rule used to
# live in this comment as a contract each call site had to honour, and call sites
# duly missed it (quotawatch/collector/usage-modal all redirected the OUTER tmux's
# stderr — `2>/dev/null` outside the quotes — and handed the inner script's stdout
# straight to tmux). So the wrap now happens HERE, once: the command is run as
#     ( <shell-command>
#     ) >/dev/null 2>&1 || :
# which no caller can forget. An inner redirect a caller already has is harmless —
# it just wins inside the group. Two details of that one line are load-bearing:
#   • the closing paren sits on its OWN line, so a command ending in `&`, `;` or a
#     trailing `#comment` still closes;
#   • it is a SUBSHELL, not a `{ … }` brace group, because the `|| :` has to catch
#     an `exit <n>` from the command — inside braces that exits the whole `sh -c`
#     and the `|| :` never runs.
#
# The trailing `|| :` closes the SECOND route to the same overlay: tmux opens the
# view on a NONZERO EXIT too, even when the job printed nothing (verified on tmux
# 3.7 — it appends its own "did not exit successfully" line). dash-zoom.sh and
# hub-zoom.sh each end in a hand-written `exit 0` for exactly this reason; a
# backgrounded job has no such tail to add one to, so fleet_bg swallows the status
# here. Nothing reads it anyway — `-b` is fire-and-forget.
#
# Contract for <shell-command> (it runs LATER, decoupled from the now-gone caller):
#   • self-contained — it runs under `sh -c` with NO cwd/unexported-env guarantee,
#     so use absolute paths (a self re-exec `bash "$0" … --bg` is the usual shape);
#   • reports its OWN outcome — the caller has already returned AND its output is
#     discarded, so both a result and a failure must surface via
#     `tmux display-message` (the `--toast` flag the fleet scripts carry), never
#     via stdout or an exit status nobody reads.
#
# Socket: run from INSIDE a fleet pane/popup, where $TMUX names THIS fleet's
# server, bare `fleet_bg` is correct and the backgrounded job inherits the same
# $TMUX (its nested `tmux` calls stay on this fleet's socket). A HEADLESS caller
# with no $TMUX (a daemon fanning out over fleet_sockets, a selftest) names the
# target socket with `-L <label>` — or, for a whole script, FLEET_BG_SOCK; the
# explicit flag wins. Safe under a `set -u` caller.
fleet_bg() {
  local _sock="${FLEET_BG_SOCK:-}" _body
  if [ "${1:-}" = "-L" ]; then _sock="${2:-}"; shift 2; fi
  # Newline before the paren: a command ending in `&`/`;`/`#…` must still close.
  # Subshell + `|| :`: a nonzero exit opens the same view-mode overlay as output
  # does, and only a subshell lets `|| :` catch an `exit` from the command.
  _body="( ${1:-:}
) >/dev/null 2>&1 || :"
  if [ -n "$_sock" ]; then
    tmux -L "$_sock" run-shell -b "$_body" 198<&- 2>/dev/null
  else
    tmux run-shell -b "$_body" 198<&- 2>/dev/null
  fi
}

# fleet_sockets: bin/fleet-client-core.sh (#4825).

# fleet_server_cwds — print the PROCESS working directory of every live fleet
# tmux server, one per line (deduped upstream by the caller if needed).
#
# Why this exists (issue #509): a tmux server chdir's ITSELF into the panes it
# spawns with `-c <dir>`, so over a fleet's life the server's own cwd drifts into
# whatever worktree was last spawned — cross-fleet, since the drift follows pane
# creation regardless of which repo the worktree belongs to. If a reaper then
# removes the worktree the server is sitting in, the server is stranded on a
# deleted inode and getcwd() fails for good: EVERY window it spawns afterwards —
# even one launched with an explicit, valid `-c` — is born in that dead cwd,
# because tmux resolves the new pane's directory against the server's own broken
# cwd and falls back to `.`. Claude Code then aborts at launch with
#   "The current working directory was deleted, so that command didn't work."
# and the whole fleet can no longer open a usable scratch/worker window until its
# server is restarted. The janitor consults this so a worktree a server is cwd'd
# into is treated as LIVE and never reaped — closing the hole at the reaper.
#
# Cross-platform: readlink /proc/<pid>/cwd on Linux (strip a trailing
# " (deleted)"), lsof -Fn on macOS/BSD. The server pid is the `#{pid}` format,
# read via list-sessions so it resolves in a headless daemon (no attached client).
fleet_server_cwds() {
  local label pid cwd
  while IFS= read -r label; do
    [ -n "$label" ] || continue
    pid=$(tmux -L "$label" list-sessions -F '#{pid}' 2>/dev/null | head -1)
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    if [ -r "/proc/$pid/cwd" ]; then
      cwd=$(readlink "/proc/$pid/cwd" 2>/dev/null); cwd=${cwd% (deleted)}
    else
      cwd=$(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -1)
    fi
    [ -n "$cwd" ] && printf '%s\n' "$cwd"
  done <<EOF
$(fleet_sockets)
EOF
}

# ---- fleet_lw: `list-windows -a`, every window ONCE (issue #1489) -----------
# A view session (`<fleet>@view-<id>`, see FLEET_SESSION_FMT) shares the fleet's
# windows, and `list-windows -a` lists a window once per session holding it — so
# a bare scan counted a worker twice and fleet-peer-send called it AMBIGUOUS
# (why #1424 first settled for a plain client). fleet_lw is the one scan every
# fleet script uses; fleet-view-session-selftest.sh lints the bare form.
#
# fleet_lw_fmt <fmt> — the format fleet_lw asks tmux for: `@wid:$sid:<session> `
# in front of the caller's, split off again by fleet_lw_filter. The shape is
# unmistakable — a session name never holds `:`, so the three colon-joined fields
# then a SPACE (a fleet session name carries none, fleet-up sanitizes; a view id
# is [A-Za-z0-9-]) cannot be a row of anyone else's, and a row without it (a
# selftest's fake tmux printing canned lines) passes through untouched. No
# control byte: tmux ≤3.4 prints one as the literal `\037`.
fleet_lw_fmt() { printf '#{window_id}:#{session_id}:#{session_name} %s' "$1"; }
# fleet_lw_filter — stdin: fleet_lw_fmt rows; stdout: the caller's rows, one per
# WINDOW — a view session's rows dropped, a window seen twice printed once, a row
# that is not fleet_lw_fmt's left as it is.
fleet_lw_filter() {
  awk '{ if ($0 !~ /^@[0-9]+:\$[0-9]+:[^ ]+ /) { print; next }    # not a fleet_lw_fmt row (a test shim: canned rows): untouched
         i = index($0, " "); pre = substr($0, 1, i - 1); id = pre; sub(/:.*/, "", id)
         s = pre; sub(/^[^:]*:[^:]*:/, "", s)
         if (index(s, "@view-") || (id in seen)) next
         seen[id] = 1; print substr($0, i + 1) }'
}
# fleet_lw <fmt> [tmux-cmd…] — `<tmux-cmd> list-windows -a -F <fmt>`, every window
# once. The command defaults to bare `tmux` (a pane's own server); pass
# `tmux -L <sock>`, a `tm` array or a wrapper function for another. tmux's exit
# status is the result's, so a dead server still reads as the failure it is.
fleet_lw() {
  local fmt="$1" out; shift
  [ $# -gt 0 ] || set -- tmux
  out=$("$@" list-windows -a -F "$(fleet_lw_fmt "$fmt")" 2>/dev/null) || return $?
  [ -n "$out" ] || return 0
  # a here-document, not `printf | …`: the same lines, one process fewer a scan
  fleet_lw_filter <<EOF_LW
$out
EOF_LW
}

# fleet_lw_v <fmt> [tmux-cmd…] — fleet_lw into $FLEET_LW_OUT, for a caller on a
# render path: ONE process (tmux itself — a command on PATH is exec'd in the
# capture's own subshell) where `$(fleet_lw …)` is seven (the capture, the format,
# tmux, the pipeline's two halves, awk). The filter is fleet_lw_filter's rule in
# builtins, KEPT IN SYNC with it (fleet-view-session-selftest.sh B/D compare the
# two): a row that is not fleet_lw_fmt's passes untouched, a view session's row
# is dropped, a window is listed once. tmux's exit status is the result's.
# shellcheck disable=SC2034  # FLEET_LW_OUT is the caller-facing result
fleet_lw_v() {
  local fmt="$1" out l pre id rest s seen=' ' res=''
  shift; FLEET_LW_OUT=''
  [ $# -gt 0 ] || set -- tmux
  if ! declare -F -- "$1" >/dev/null 2>&1 && type -P -- "$1" >/dev/null 2>&1; then
    out=$(exec "$@" list-windows -a -F "#{window_id}:#{session_id}:#{session_name} $fmt" 2>/dev/null) || return $?
  else
    out=$("$@" list-windows -a -F "#{window_id}:#{session_id}:#{session_name} $fmt" 2>/dev/null) || return $?
  fi
  [ -n "$out" ] || return 0
  while IFS= read -r l; do
    pre=${l%% *}; id=${pre%%:*}; rest=${pre#*:}; s=${rest#*:}
    # fleet_lw_fmt's shape: `@<digits>:$<digits>:<session> ` — else untouched
    case "$l" in *' '*) ;; *) res+="$l"$'\n'; continue ;; esac
    case "$pre" in *:*:?*) ;; *) res+="$l"$'\n'; continue ;; esac
    rest=${rest%%:*}
    case "$id" in @[0-9]*) ;; *) res+="$l"$'\n'; continue ;; esac
    case "${id#@}" in *[!0-9]*) res+="$l"$'\n'; continue ;; esac
    case "$rest" in '$'[0-9]*) ;; *) res+="$l"$'\n'; continue ;; esac
    case "${rest#\$}" in *[!0-9]*) res+="$l"$'\n'; continue ;; esac
    case "$s" in *@view-*) continue ;; esac
    case "$seen" in *" $id "*) continue ;; esac
    seen+="$id "; res+="${l#* }"$'\n'
  done <<EOF
$out
EOF
  while :; do case "$res" in *$'\n') res=${res%$'\n'} ;; *) break ;; esac; done
  FLEET_LW_OUT=$res
  return 0
}

# Emulate the old server-wide `tmux list-windows -a -F <fmt>` across EVERY live
# fleet socket, so a read-side daemon that relied on one estate-wide scan keeps
# its whole-fleet view. Each emitted line is the tmux -F expansion (no socket
# prefix — session_name is globally unique across fleets, so read-side keys don't
# collide). A daemon that must WRITE per window should loop fleet_sockets ITSELF
# so it holds the `-L` label to target the write. Safe under `set -u`.
fleet_list_windows_all() {
  local fmt="$1" label
  while IFS= read -r label; do
    [ -n "$label" ] || continue
    fleet_lw "$fmt" tmux -L "$label"
  done <<EOF
$(fleet_sockets)
EOF
}

# A Claude session's transcript lives at
# `~/.claude/projects/<encoded-cwd>/<session-id>.jsonl`. Claude Code encodes a
# cwd into that project-dir name by replacing EVERY non-alphanumeric byte with
# '-' (verified on-disk: '/', '.', '_' and spaces all collapse to '-'), not just
# '/'. LC_ALL=C so tr's class is byte-wise ASCII — matches the CLI's per-char rule
# for the (near-universal) ASCII path case. Honours CLAUDE_PROJECTS_DIR so a test
# can point the whole lookup at a temp tree.
# Shared by bin/fleet-history.sh (resolve a REAPED worker's surviving transcript)
# and bin/fleet-context.sh (resolve the CALLER's own live one, issue #464) — one
# copy of the encoding rule, so the two can't drift.
fleet_transcript_dir() {
  local wt="${1:-}"; [ -z "$wt" ] && return 0
  local enc; enc=$(printf '%s' "$wt" | LC_ALL=C tr -c 'A-Za-z0-9' '-')
  printf '%s/%s' "${CLAUDE_PROJECTS_DIR:-$HOME/.claude/projects}" "$enc"
}

# A no-repo session's directory (issue #5716, EPIC #5715): the login's home base
# `~/home` when it is a directory — a router CLAUDE.md, memory/, inbox/, … made by
# bin/fleet-home-base.sh — else `$HOME`, as every no-repo session ran before it.
# Printed physical, the form Claude Code keys its project dir by. A repo session
# never runs under it, so its CLAUDE.md is no repo session's ancestor file.
fleet_norepo_home() {
  local hb
  if hb=$(cd "$HOME/home" 2>/dev/null && pwd -P) && [ -n "$hb" ] && [ "$hb" != / ]; then
    printf '%s' "$hb"
  else
    printf '%s' "$HOME"
  fi
}

# Where an EXISTING no-repo conversation lives, so it resumes where it ran:
#   Claude — the project dir of the cwd it ran in holds its transcript, so one
#     opened in $HOME before the home base existed comes back in $HOME;
#   Codex — its rollout's session_meta names the cwd it ran in (a resume there
#     keeps the native identity and the pane on one directory: #5757, a Codex
#     resumed into the home base kept its thread's $HOME and the busy check, the
#     park gate and the pod roll all refused it).
# <native sid> [<codex home>] → $HOME or the home base; no sid, nothing found, or
# a recorded cwd that is neither → fleet_norepo_home.
fleet_norepo_cwd() {   # [<native sid>] [<codex home>]
  local sid="${1:-}" hb r d home
  hb=$(fleet_norepo_home)
  if [ -z "$sid" ] || [ "$hb" = "$HOME" ]; then printf '%s' "$hb"; return 0; fi
  if [ -f "$(fleet_transcript_dir "$hb")/$sid.jsonl" ]; then printf '%s' "$hb"; return 0; fi
  if [ -f "$(fleet_transcript_dir "$HOME")/$sid.jsonl" ]; then printf '%s' "$HOME"; return 0; fi
  for home in "${2:-}" "${FLEET_CODEX_HOME:-}" "${CODEX_HOME:-}" "$HOME/.codex"; do
    [ -n "$home" ] && [ -d "$home" ] || continue
    r=$(python3 "$_FLEET_LIB_DIR/fleet-codex-session.py" locate --session "$sid" --home "$home" 2>/dev/null) || continue
    [ -f "$r" ] || continue
    d=$(python3 -c 'import json,sys
with open(sys.argv[1], encoding="utf-8") as f:
    m = json.loads(f.readline() or "{}")
print(((m.get("payload") or {}) if m.get("type") == "session_meta" else {}).get("cwd") or "")' "$r" 2>/dev/null)
    d=$(cd "$d" 2>/dev/null && pwd -P) || d=''
    if [ -n "$d" ] && [ "$d" = "$(cd "$HOME" && pwd -P)" ]; then printf '%s' "$HOME"; return 0; fi
    if [ -n "$d" ] && [ "$d" = "$hb" ]; then printf '%s' "$hb"; return 0; fi
    break
  done
  printf '%s' "$hb"
}

# Is <dir> a directory a no-repo session may run in: $HOME, or the home base?
fleet_is_norepo_dir() {   # <dir>
  local d; d=$(cd "${1:-/nonexistent}" 2>/dev/null && pwd -P) || return 1
  [ "$d" = "$(cd "$HOME" 2>/dev/null && pwd -P)" ] || [ "$d" = "$(fleet_norepo_home)" ]
}

# Both spawners resume only the requested agent's surviving conversation (T965).
# A same-named Claude project transcript is not evidence of a Codex rollout.
fleet_resume_transcript_exists() {   # <agent> <cwd> <native sid>
  local agent sid="${3:-}"
  agent=$(fleet_agent_or_default "${1:-}")
  [ -n "$sid" ] && [ "$(fleet_agent_get "$agent" park_resume)" = 1 ] || return 1
  case "$(fleet_agent_get "$agent" transcript)" in
    project) [ -f "$(fleet_transcript_dir "${2:-}")/$sid.jsonl" ] ;;
    home) python3 "$_FLEET_LIB_DIR/fleet-codex-session.py" locate --session "$sid" \
      --home "${FLEET_CODEX_HOME:-${CODEX_HOME:-$HOME/.codex}}" >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

# Is this transcript one of the FLEET'S OWN helper `claude -p` calls, not a session
# a human ran? The status classifier (until issue #2543) and the dashboard
# summarizer (until #535) ran from INSIDE a window's worktree, so their transcripts
# land in the SAME project dir as the session they describe — and the classifier
# ran on every Stop, so they are often the NEWEST file there. Recognise them by
# their own rubric text: both scripts are gone, but their transcripts outlive them
# on disk, so the rubrics stay in the list below (fleet-history-selftest.sh pins
# each prefix).
# Canonical copy — bin/fleet-history.sh (indexing) and bin/worktree-autoclean.sh
# (the conversation-scratch keep gate) both key off it.
#
# Read into a variable, then match — `head -c … | grep -q` would exit 141 under
# pipefail when grep closes the pipe early.
fleet_internal_transcript() {   # $1=jsonl path → 0 = fleet-internal, 1 = a real session
  local head_bytes; head_bytes=$(head -c 16384 "${1:-}" 2>/dev/null)
  case "$head_bytes" in
    *"You are a status classifier for a Claude Code"*)          return 0 ;;
    *"You are a status classifier for a coding-agent"*)         return 0 ;;
    *"You are labeling a Claude Code session for a dashboard"*) return 0 ;;
  esac
  return 1
}

# Is this transcript one a crash-restore must NOT resume (issue #1296)? Stricter
# than fleet_internal_transcript, which history/autoclean key off and which stays
# as it is. On 2026-10-03 a restore reopened four windows — the memory-system
# owner's among them — on classifier transcripts: the newest file in a worktree's
# project dir was the fleet's own `claude -p`, not the session that lived there.
# Two kinds, and FLEET_HELPER_REASON says which matched:
#   marker  a known helper prompt in the head (the classifier rubrics, the
#           retired summarizer's, the sleep digest's) — never a real session
#   thin    under 50 lines with no tool call — a helper with an unknown prompt, or
#           a session that never did anything. A picker MAY still fall back to a
#           thin one when nothing substantive exists (fleet_newest_resumable_session).
# Canonical copy; bin/.fleet-restore-resolve.py mirrors it (helper_reason),
# and fleet-restore-helper-selftest.sh holds the two on the same fixtures.
FLEET_HELPER_REASON=''
fleet_is_helper_transcript() {   # $1=jsonl path → 0 = helper (see FLEET_HELPER_REASON), 1 = resumable
  local f="${1:-}" head_bytes n
  FLEET_HELPER_REASON=''
  [ -f "$f" ] || return 1
  if fleet_internal_transcript "$f"; then FLEET_HELPER_REASON=marker; return 0; fi
  head_bytes=$(head -c 16384 "$f" 2>/dev/null)
  case "$head_bytes" in
    *"You write the status card of a paused coding assistant"*) FLEET_HELPER_REASON=marker; return 0 ;;
  esac
  n=$(wc -l < "$f" 2>/dev/null | tr -d ' ')
  case "$n" in ''|*[!0-9]*) return 1 ;; esac
  if [ "$n" -lt 50 ] && ! grep -q '"type":"tool_use"' "$f" 2>/dev/null; then
    FLEET_HELPER_REASON=thin; return 0
  fi
  return 1
}

# Newest RESUMABLE session id in a transcript dir, or empty (issue #1296): skip
# every helper; when only `thin` ones remain, the newest thin one beats nothing —
# a short real chat is still that window's conversation. Each skip is printed to
# stderr as `skip <id> <reason>` for the caller's log. Same no-`| head` rule as
# fleet_newest_human_session below.
fleet_newest_resumable_session() {
  local dir="${1:-}" list f n=0 thin=''
  [ -d "$dir" ] || return 0
  list=$(ls -t "$dir"/*.jsonl 2>/dev/null)
  [ -n "$list" ] || return 0
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    n=$((n + 1)); [ "$n" -gt 200 ] && break
    if fleet_is_helper_transcript "$f"; then
      printf 'skip %s %s\n' "$(basename "$f" .jsonl)" "$FLEET_HELPER_REASON" >&2
      [ "$FLEET_HELPER_REASON" = thin ] && [ -z "$thin" ] && thin=$(basename "$f" .jsonl)
      continue
    fi
    basename "$f" .jsonl
    return 0
  done <<EOF
$list
EOF
  [ -n "$thin" ] && printf '%s\n' "$thin"
  return 0
}

# newest HUMAN *.jsonl session id in a transcript dir (basename sans .jsonl), or
# empty when the dir holds nothing but the fleet's own helper transcripts (a warm
# scratch-pool worktree is exactly that — all 21 transcripts in one such dir were
# classifier/summarizer runs — the latter before #535).
#
# NO `| head` here, deliberately. With `set -o pipefail` an early-closing consumer
# makes `ls` die of SIGPIPE and the substitution reports 141 — which silently
# dropped exactly the BUSIEST transcript dirs (331 sessions → skipped, 3 → fine).
fleet_newest_human_session() {
  local dir="${1:-}" list f n=0
  [ -d "$dir" ] || return 0
  list=$(ls -t "$dir"/*.jsonl 2>/dev/null)
  [ -n "$list" ] || return 0
  # Newest first, skipping the fleet's own helper transcripts. Bounded: a dir where
  # the classifier has been busy for days should not cost an unbounded scan.
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    n=$((n + 1)); [ "$n" -gt 200 ] && break
    fleet_internal_transcript "$f" && continue
    basename "$f" .jsonl
    return 0
  done <<EOF
$list
EOF
  return 0
}

# WHEN did the human session in this transcript dir last speak? — mtime (epoch
# seconds) of the newest NON-fleet-internal *.jsonl, or empty when the dir holds
# no real session. This is the "is anybody still working here" clock the
# closed-unmerged reap gate reads (issue #544): a PR going CLOSED says nothing
# about whether its worker is still typing — #534's worker spent four minutes
# resolving a conflict AFTER GitHub auto-closed its PR, and got SIGKILLed for it.
#
# Same two hazards as fleet_newest_human_session, handled the same way: skip the
# fleet's OWN classifier transcripts (they land in the same dir and are usually
# the newest file there), and no `| head` — an early-closing consumer under
# pipefail makes `ls` die of SIGPIPE and reports 141 for the busiest dirs.
fleet_newest_human_mtime() {
  local dir="${1:-}" list f n=0 m
  [ -d "$dir" ] || return 0
  list=$(ls -t "$dir"/*.jsonl 2>/dev/null)
  [ -n "$list" ] || return 0
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    n=$((n + 1)); [ "$n" -gt 200 ] && break
    fleet_internal_transcript "$f" && continue
    # GNU stat FIRST: `stat -f %m` on GNU means "filesystem status" and exits 0
    # with non-mtime output, so it must not win (fleet_inflight_count, same trap).
    m=$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null || echo '')
    case "$m" in ''|*[!0-9]*) return 0;; esac
    printf '%s\n' "$m"
    return 0
  done <<EOF
$list
EOF
  return 0
}

# CHEAP: which SEAT is the caller running in? (see commands/README.md — the
# fleet-skill role-guard.) Prints:
#   worker  — the current tmux window has @issue set AND cwd is inside the
#             worktree it is bound to (a session bound to one issue)
#   ""      — not a worker (the operator's hub pane, a panel, or a stray shell)
# Since issue #439 the fleet has ONE seat: `worker`. The hub pane is the
# operator's own Claude session, not a fleet role — it is identified by the @hub
# pane marker / FLEET_HUB env (see fleet_hub_pane), never by a seat.
#
# TWO worktree shapes count, because a worker can be born either way:
#   * SPAWNED  — dash-issue-session.sh puts it in an `issue-<N>` directory, which
#                the cwd glob below recognises on its own.
#   * BOUND IN PLACE — an older bind (issue #520, gone with #4898) promoted a SCRATCH: it renamed
#                the branch to `issue-<N>` but deliberately leaves the DIRECTORY
#                named `<repo>-scratch-<K>` (moving it would strand a running
#                Claude's cwd), so the glob cannot see it. That window carries
#                both @issue and @worktree, so "cwd is inside my own @worktree"
#                is the identity — and it is strictly narrower than the glob: a
#                plain scratch has @worktree but no @issue, and stays seatless.
# Pure tmux + shell builtins, no git/gh forks.
fleet_seat() {
  local o issue wt cwd
  # The caller's OWN pane only (fleet_pane_fmt): no TMUX_PANE ⇒ no binding ⇒ no
  # seat — never the current pane's (issue #1537 ④).
  o=$(fleet_pane_fmt '#{@issue}|#{@worktree}')
  issue=${o%%|*}; wt=${o#*|}
  [ "$wt" = "$o" ] && wt=""            # no separator came back ⇒ no @worktree
  [ -n "$issue" ] || return 0          # the binding is required in BOTH shapes
  cwd=$(pwd -P 2>/dev/null)
  # Match both the bare `issue-<N>` worktree name and the `<repo>-issue-<N>`
  # form every creator names it (fleet_worktree_dir: `<main-basename>-<slug>`), where
  # `issue-<N>` is preceded by `-`, not `/`. `*/*issue-[0-9]*` still requires a
  # path separator (a real nested path) but tolerates the `<repo>-` prefix.
  case "$cwd" in
    */*issue-[0-9]*) printf 'worker'; return ;;
  esac
  # Bound-in-place worker: cwd is the bound window's own @worktree, or under it.
  case "$wt" in
    /*)
      case "$cwd" in
        "$wt"|"$wt"/*) printf 'worker'; return ;;
      esac
      # The conf-derived @worktree may be unresolved where cwd is not (/tmp vs
      # /private/tmp on macOS), so pay for one subshell resolve only on a miss.
      local rwt; rwt=$(cd "$wt" 2>/dev/null && pwd -P 2>/dev/null)
      case "$cwd" in
        "$rwt"|"$rwt"/*) [ -n "$rwt" ] && { printf 'worker'; return; } ;;
      esac ;;
  esac
  return 0
}

# Mark a pane with exactly ONE of the mutually-exclusive fleet pane markers —
# @dash (the mission-control dashboard) or @hub (the operator's Claude pane).
# Both dash-/hub-zoom key off these, so a pane must never carry both at once (it
# would read as both a dash to respawn and a hub pane).
# This sets the chosen role to 1 and UNSETS the other, on the pane the caller
# names — defaulting to the caller's OWN pane ($TMUX_PANE), NEVER the active
# pane. tmux's `set-option -p` alone targets the *active* pane, which is wrong
# when the dash relaunches while another pane is focused (issue #135): the marker
# would land on whatever pane happens to be active. Passing `-t <pane>` pins it.
# Args: <dash|hub> [pane-id]   (pane-id defaults to $TMUX_PANE)
fleet_mark_role() {
  local role="${1:-}" pane="${2:-${TMUX_PANE:-}}" on off
  [ -n "$pane" ] || return 0
  case "$role" in
    dash) on='@dash'; off='@hub'  ;;
    hub)  on='@hub';  off='@dash' ;;
    *) return 1 ;;
  esac
  tmux set-option -p -t "$pane" "$on" 1  2>/dev/null || true
  tmux set-option -u -p -t "$pane" "$off" 2>/dev/null || true
}

# CHEAP: the @hub=1 pane_id in <session> (a pane the OPERATOR marked by hand), or
# empty if the session has none. Since the hub went dash-only nothing SETS @hub
# automatically — hub-session.sh no longer splits a Claude pane in — so this
# normally returns empty. It is kept because the marker still confers
# the session-end-hook bail on any pane an
# operator marks deliberately (`tmux set-option -p @hub 1`). Scoped with -s so it
# never leaks a pane from another fleet. Pure tmux + awk, no git/gh forks.
fleet_hub_pane() {
  [ -n "${1:-}" ] || return 0
  # -L "$(fleet_socket "$1")": each fleet is its own tmux server (issue #159); the
  # session arg IS the socket label, so this resolves correctly whether the caller
  # is in-session (via $TMUX → same socket) or out-of-session (from fleet-up,
  # which has no $TMUX for this fleet's server).
  tmux -L "$(fleet_socket "$1")" list-panes -s -t "$1" -F '#{pane_id} #{@hub}' 2>/dev/null \
    | awk '$2=="1"{print $1; exit}'
}

# The "clean + merged?" gate shared by the worktree janitor (worktree-autoclean.sh)
# and the dash reaper (dash-reap.sh) — ONE source for identical guarantees. Given a
# worktree, decides whether it is safe to auto-remove. Prints a reason token on
# stdout and sets the return code:
#   live        (rc 1) — active bound window or unreadable liveness/Git metadata
#   merged-pr   (rc 0) — clean AND a MERGED PR exists for the branch
#   ancestor    (rc 0) — clean AND the tip is a STRICT ancestor of the base ref
#   dirty       (rc 1) — has uncommitted/untracked changes (untracked counts)
#   landed      (rc 0) — clean AND git says the work is on the base all the same:
#                        a squash / rebase merge, or a booked landing (issue #3601)
#   unmerged    (rc 1) — clean but no merged PR, strict ancestry or landing (includes tip == base)
# Args: <worktree-dir> <repo-root> <branch> <head-sha> <base-ref> <merged-branches>
# <merged-branches> is a newline-separated list of merged PR head-ref names (the
# caller's `gh pr list --state merged` output). A line may carry the PR's head sha
# after its name (`<branch><TAB|space>…<40-hex sha>`, issue #1842): when ANY line for
# the branch does, a merged PR counts only if the branch is still AT (or behind) one
# of those heads, or its tip is already on the base — a commit made after the merge
# would otherwise be reaped with the worktree. A bare name is the pre-#1842 answer.
# A caller that only wants the two safe outcomes can just test the return code.
# Safe under a `set -u` caller.
fleet_reap_ok() {
  local wtdir="${1:-}" root="${2:-}" branch="${3:-}" head="${4:-}" base="${5:-}" merged="${6:-}"
  # $7 (optional, issue #1542): the merged PR's epoch — the probe waives the
  # young-agent / `looping` gates for an agent alive at that merge (#1329, #1356).
  # $8 (optional, issue #3352): the window being reaped, which its caller has
  # checked itself — its own panes are not «another live window». The live
  # window the probe found, and why, goes to stderr as `reap: in use: …`.
  local merged_at="${7:-}" self_win="${8:-}"
  case "$merged_at" in ''|0|*[!0-9]*) merged_at="" ;; esac
  case "$self_win" in @[0-9]*) ;; *) self_win="" ;; esac
  # Liveness precedes Git eligibility (#565). Scan the registered fleet sockets
  # using bound worktrees and every pane cwd; a failed probe is never permission
  # to remove data. Callers retain their additional identity/rotation guards.
  local _reap_sockets _reap_bin _reap_why
  if [ -n "$wtdir" ]; then
    _reap_sockets=$(fleet_sockets)
    if [ -n "$_reap_sockets" ]; then
      _reap_bin="${_FLEET_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)}"
      if ! _reap_why=$(FLEET_REAP_MIN_AGE="${FLEET_REAP_MIN_AGE:-300}" \
        python3 "$_reap_bin/fleet-reap-live.py" --worktree "$wtdir" \
          --socket-names "$_reap_sockets" ${merged_at:+--merged-at "$merged_at"} \
          ${self_win:+--exclude-window "$self_win"} 2>/dev/null); then
        printf 'reap: in use: %s\n' "${_reap_why:-probe unavailable}" >&2
        printf 'live'; return 1
      fi
    fi
  fi
  local _reap_status
  if [ -n "$wtdir" ] && [ -e "$wtdir" ]; then
    if ! _reap_status=$(git -C "$wtdir" status --porcelain 2>/dev/null); then
      printf 'live'; return 1
    fi
    if [ -n "$_reap_status" ]; then printf 'dirty'; return 1; fi
  fi
  if [ -n "$branch" ] && fleet_reap_merged_at_head "$root" "$branch" "$head" "$base" "$merged"; then
    printf 'merged-pr'; return 0
  fi
  # Equality also satisfies --is-ancestor, but a just-created branch has exactly
  # that shape (#565). Resolve refs to commits before comparing: base may be a
  # branch/ref rather than a SHA. Missing refs fail closed through unmerged.
  # A merged PR above remains independent evidence, even when tip == base.
  local head_commit base_commit
  if [ -n "$head" ] && [ -n "$base" ] \
     && head_commit=$(git -C "$root" rev-parse --verify "$head^{commit}" 2>/dev/null) \
     && base_commit=$(git -C "$root" rev-parse --verify "$base^{commit}" 2>/dev/null) \
     && [ "$head_commit" != "$base_commit" ] \
     && git -C "$root" merge-base --is-ancestor "$head_commit" "$base_commit" 2>/dev/null; then
    printf 'ancestor'; return 0
  fi
  # No merged PR said so and the tip is not on the base — git's own word (issue
  # #3601): a squash / rebase merge, or a landing this machine booked. A repo with
  # no GitHub, or a GitHub answer that never came, still reaps a landed branch.
  if [ -n "$head" ] && [ -n "$base" ] && fleet_land_check "$root" "$head" "$base" >/dev/null; then
    printf 'landed'; return 0
  fi
  printf 'unmerged'; return 1
}

# fleet_reap_ok's merged-PR evidence (issue #1842). rc 0 = <branch> has a merged PR
# AND nothing on the branch post-dates it: the tip IS (or is behind) a merged PR's
# head sha, or is already on <base>. Lines with no sha (an older caller) keep the
# old name-only answer; a sha the repo does not hold fails closed (kept).
# Args: <repo-root> <branch> <head> <base> <merged-lines>
fleet_reap_merged_at_head() {
  local root="${1:-}" branch="${2:-}" head="${3:-}" base="${4:-}" merged="${5:-}"
  local line tok shas="" named=0 tip
  while IFS= read -r line; do
    line=$(printf '%s' "$line" | tr '\t' ' ')
    [ "${line%% *}" = "$branch" ] || continue
    named=1
    for tok in ${line#"$branch"}; do
      case "$tok" in *[!0-9a-f]*) ;; *) [ "${#tok}" = 40 ] && shas="$shas $tok" ;; esac
    done
  done <<EOF
$merged
EOF
  [ "$named" = 1 ] || return 1
  [ -n "$shas" ] || return 0                         # name only: the pre-#1842 answer
  [ -n "$head" ] && [ -n "$root" ] || return 1
  tip=$(git -C "$root" rev-parse --verify -q "$head^{commit}" 2>/dev/null) || return 1
  for tok in $shas; do
    [ "$tip" = "$tok" ] && return 0
    git -C "$root" merge-base --is-ancestor "$tip" "$tok" 2>/dev/null && return 0
  done
  [ -n "$base" ] && git -C "$root" merge-base --is-ancestor "$tip" "$base" 2>/dev/null && return 0
  return 1
}

# ---- did the work land? git says (issue #3601, EPIC #3570 C8) ----------------
# The ONE answer to "is this branch's work on the base branch", from git alone —
# so a repo with no GitHub (FLEET_FORGE=none), or a GitHub one under a spent API
# budget, still reaps, records and reports a landed session. Three ways it lands:
#   ① the tip is an ancestor of the base (fast-forward, merge commit, a branch
#     rebased then merged) — the landing commit is the tip itself when it sits on
#     the base's first-parent line, else the first-parent commit that brought it in;
#   ② the branch's WHOLE change since its fork point has the same patch-id as one
#     commit on the base after the fork (a squash merge) — or every commit of the
#     branch has its twin there (GitHub's «rebase and merge», commits rewritten);
#   ③ this machine wrote it down when it merged it (fleet_landed_note; C9's own merge).
# A branch changed again after that landing is `open` (its whole change no longer
# matches) — when in doubt, keep it. Tip == the base's head is `open` too: a branch
# just cut from the base has exactly that shape (#565); ③ covers a fresh ff landing.

# fleet_land_check <checkout> <tip> <base-ref> → `landed <sha> <epoch>` (rc 0) or
# `open` (rc 1). Local refs only: no fetch, no cache, no gh — the reap gate's half.
fleet_land_check() {
  local root="${1:-}" tip="${2:-}" base="${3:-}" t b mb c pid ct ids own l
  [ -n "$root" ] && [ -n "$tip" ] && [ -n "$base" ] || { echo open; return 1; }
  t=$(git -C "$root" rev-parse --verify -q "$tip^{commit}" 2>/dev/null) || { echo open; return 1; }
  l=$(_fleet_landed_noted "$t") && { printf 'landed %s\n' "$l"; return 0; }
  b=$(git -C "$root" rev-parse --verify -q "$base^{commit}" 2>/dev/null) || { echo open; return 1; }
  [ "$t" != "$b" ] || { echo open; return 1; }
  if git -C "$root" merge-base --is-ancestor "$t" "$b" 2>/dev/null; then
    c=$(git -C "$root" rev-list --first-parent --ancestry-path "$t..$b" 2>/dev/null | tail -n 1)
    # ff: the oldest first-parent descendant's first parent IS the tip
    if [ -z "$c" ] || [ "$(git -C "$root" rev-parse -q --verify "$c^1" 2>/dev/null)" = "$t" ]; then c=$t; fi
    printf 'landed %s %s\n' "$c" "$(git -C "$root" log -1 --format=%ct "$c" 2>/dev/null)"
    return 0
  fi
  mb=$(git -C "$root" merge-base "$t" "$b" 2>/dev/null) || { echo open; return 1; }
  pid=$(git -C "$root" diff --no-color --no-ext-diff --no-renames "$mb" "$t" 2>/dev/null \
    | git -C "$root" patch-id --stable 2>/dev/null | cut -d' ' -f1)
  [ -n "$pid" ] || { echo open; return 1; }            # no net change: nothing to land
  # The base's commits since the fork, from a day before the tip was committed (a
  # squash or a rebase-merge is committed after it), as `<patch-id> <commit>`.
  ct=$(git -C "$root" log -1 --format=%ct "$t" 2>/dev/null)
  case "$ct" in ''|*[!0-9]*) ct=0 ;; esac
  ids=$(git -C "$root" log --first-parent --no-merges --no-color --no-ext-diff --no-renames \
    --since="@$((ct > 86400 ? ct - 86400 : 0))" -p "$mb..$b" 2>/dev/null \
    | git -C "$root" patch-id --stable 2>/dev/null)
  [ -n "$ids" ] || { echo open; return 1; }
  c=$(printf '%s\n' "$ids" | awk -v p="$pid" '$1==p{print $2; exit}')
  if [ -z "$c" ]; then
    # every own commit has its twin on the base (newest first: the tip's twin lands it)
    own=$(git -C "$root" log --no-merges --no-color --no-ext-diff --no-renames -p "$mb..$t" 2>/dev/null \
      | git -C "$root" patch-id --stable 2>/dev/null | cut -d' ' -f1)
    # awk, not a `for f in $own`: zsh (a skill's sourced lib) never splits a $var
    c=$(printf '%s\n--\n%s\n' "$ids" "$own" | awk '
      $0=="--"{own=1; next}
      !own{if(!($1 in at))at[$1]=$2; next}
      $1==""{next}
      {n++; if(!($1 in at)){miss=1; exit} if(n==1)c=at[$1]}
      END{if(!miss && n>0)print c}')
  fi
  [ -n "$c" ] || { echo open; return 1; }
  printf 'landed %s %s\n' "$c" "$(git -C "$root" log -1 --format=%ct "$c" 2>/dev/null)"
}

# ③ the local landing book: one `<repo>\t<branch>\t<tip>\t<sha>\t<epoch>` row per
# landing this machine made itself (fleet_landed_note — C9's merge writes it).
_fleet_landed_book() { printf '%s/landed.tsv' "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}"; }
# _fleet_landed_noted <tip-sha> → `<sha> <epoch>` from the book, rc 1 when absent.
_fleet_landed_noted() {
  local bk; bk=$(_fleet_landed_book)
  [ -f "$bk" ] || return 1
  awk -F'\t' -v t="${1:-}" '$3==t{r=$4" "$5} END{if(r=="")exit 1; print r}' "$bk"
}
# fleet_landed_note <repo> <branch> <tip> <landed-sha> [<epoch>] — book a landing.
fleet_landed_note() {
  local bk; bk=$(_fleet_landed_book)
  [ -n "${3:-}" ] && [ -n "${4:-}" ] || return 1
  mkdir -p "$(dirname "$bk")" 2>/dev/null
  printf '%s\t%s\t%s\t%s\t%s\n' "${1:-}" "${2:-}" "$3" "$4" "${5:-$(date +%s)}" >> "$bk"
}

# fleet_landed <repo> <branch|sha> [<checkout> [<base-branch>]] → `landed <sha>
# <epoch>` (rc 0) · `open` (rc 1) · nothing, rc 2 = the remote base could not be
# fetched. Fetches origin/<base> (at most once per FLEET_LANDED_FETCH_SECS, 60;
# FLEET_LANDED_FETCH=0 reads the local ref as it stands) and caches the verdict
# per (repo, tip): a landing for good, an `open` until the base moves. The
# checkout and base default to the repo's FLEET_MAIN / FLEET_BASE_BRANCH in the
# fleet ($FLEET_SESSION, else the first configured fleet hosting <repo>).
fleet_landed() {
  local repo="${1:-}" ref="${2:-}" root="${3:-}" base="${4:-}" s t b slug cdir hit st now v
  [ -n "$repo" ] && [ -n "$ref" ] || { echo open; return 1; }
  if [ -z "$root" ] || [ -z "$base" ]; then
    for s in ${FLEET_SESSION:-} $(fleet_each_conf | cut -f1); do
      fleet_repo_hosted "$s" "$repo" || continue
      [ -n "$root" ] || root=$(fleet_repo_conf_get "$s" "$repo" FLEET_MAIN)
      [ -n "$base" ] || base=$(fleet_repo_conf_get "$s" "$repo" FLEET_BASE_BRANCH)
      break
    done
  fi
  base="${base:-main}"
  [ -n "$root" ] && git -C "$root" rev-parse --git-dir >/dev/null 2>&1 || return 2
  slug=$(fleet_slug "$(fleet_norm_repo "$repo")"); cdir=$(fleet_cache_global)
  if [ "${FLEET_LANDED_FETCH:-1}" != 0 ]; then
    st="$cdir/landed-$slug.fetch"; now=$(date +%s)
    v=$(cat "$st" 2>/dev/null); case "$v" in ''|*[!0-9]*) v=0 ;; esac
    if [ $((now - v)) -ge "${FLEET_LANDED_FETCH_SECS:-60}" ]; then
      GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -o BatchMode=yes -o ConnectTimeout=10}" \
        git -C "$root" -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=15 \
        fetch -q origin "+refs/heads/$base:refs/remotes/origin/$base" >/dev/null 2>&1 || return 2
      printf '%s\n' "$now" > "$st" 2>/dev/null
    fi
  fi
  b=$(git -C "$root" rev-parse --verify -q "origin/$base^{commit}" 2>/dev/null) || return 2
  t=$(git -C "$root" rev-parse --verify -q "refs/heads/$ref^{commit}" 2>/dev/null \
    || git -C "$root" rev-parse --verify -q "origin/$ref^{commit}" 2>/dev/null \
    || git -C "$root" rev-parse --verify -q "$ref^{commit}" 2>/dev/null) || { echo open; return 1; }
  hit=$(awk -F'\t' -v t="$t" -v b="$b" '$1==t && ($3 ~ /^landed / || $2==b){r=$3} END{print r}' \
    "$cdir/landed-$slug.tsv" 2>/dev/null)
  if [ -z "$hit" ]; then
    hit=$(fleet_land_check "$root" "$t" "$b")
    case "$hit" in landed\ ?*|open)
      printf '%s\t%s\t%s\n' "$t" "$b" "$hit" >> "$cdir/landed-$slug.tsv" 2>/dev/null ;; esac
  fi
  printf '%s\n' "$hit"
  case "$hit" in landed\ *) return 0 ;; esac
  return 1
}

# Locate the worktree checked out on <branch> in <repo-root>. Prints
# "<worktree-dir>\t<HEAD-sha>" (tab-separated) or nothing if the branch has no
# worktree. Used by dash-reap.sh; the janitor keeps its own full-scan loop since
# it iterates EVERY worktree per cycle, not one branch. Safe under `set -u`.
fleet_worktree_head() {
  local root="${1:-}" branch="${2:-}" line d="" h=""
  [ -n "$root" ] && [ -n "$branch" ] || return 0
  while IFS= read -r line; do
    case "$line" in
      "worktree "*) d="${line#worktree }" ;;
      "HEAD "*)     h="${line#HEAD }" ;;
      "branch refs/heads/$branch") printf '%s\t%s' "$d" "$h"; return 0 ;;
    esac
  done <<EOF
$(git -C "$root" worktree list --porcelain 2>/dev/null)
EOF
  return 0
}

# tmux for a NAMED fleet from either side of the #159 dividing line: inside a pane
# $TMUX already carries this fleet's socket (bare `tmux` is correct); outside one a
# daemon must name the fleet's OWN socket by label. Private to fleet_wt_window —
# every other caller in the tree spells its own two-line `ftmux()` inline.
_fleet_tmux() {
  local sess="${1:-}"; shift
  if [ -n "${TMUX:-}" ]; then tmux "$@"
  else tmux -L "$(fleet_socket "$sess")" "$@"; fi
}

# --- the fleet mod (issue #1335, EPIC #1334) ------------------------------------
# mod/fleet/ is a Claude Code plugin every fleet-launched Claude session loads
# (bin/fleet-claude.sh adds `--plugin-dir`). It writes three window options and
# nothing else of its own: @mod_state (`on` | `off:version`), @mod_ver (the mod's
# version) and @mod_alive (epoch seconds, rewritten every 15s while it lives).
# FLEET_MOD (global, default 1) switches the whole thing; 0 = byte for byte the
# launch of before the mod existed, and every fleet_mod_alive reads false.
#
# fleet_mod_on — is the mod switched on for this login? (the default lives HERE)
fleet_mod_on() { [ "${FLEET_MOD:-1}" != 0 ]; }

# fleet_mod_dir — the plugin folder beside this lib's bin/ (the live install's
# ~/.claude/fleet/mod/fleet), printed only when it holds a manifest; else exit 1.
# Its PHYSICAL path (issue #4669): a managed login's ~/.claude/fleet is a link to
# <root>/current, and Claude Code refuses a plugin file whose real path is not
# under --plugin-dir — so a session loads, and reloads, the one release it started on.
fleet_mod_dir() {
  local d
  d="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." 2>/dev/null && pwd -P)/mod/fleet"
  [ -f "$d/.claude-plugin/plugin.json" ] || return 1
  printf '%s\n' "$d"
}

# fleet_mod_alive <win> [session] — exit 0 when <win>'s mod heartbeat is fresh
# (@mod_alive within FLEET_MOD_ALIVE_SECS, default 45 = three missed beats), so
# the caller takes the mod's path; 1 when stale, missing, non-numeric or
# FLEET_MOD=0 — take today's path, which is never removed (EPIC #1334 rule 2).
# Every EPIC member decides new-path-vs-old with THIS, never its own read.
# Inside a pane bare tmux is right; outside one, [session] picks the socket.
fleet_mod_alive() {
  local win="${1:-}" sess="${2:-}" at now max="${FLEET_MOD_ALIVE_SECS:-45}"
  [ -n "$win" ] || return 1
  fleet_mod_on || return 1
  if [ -n "${TMUX:-}" ] || [ -z "$sess" ]; then
    at=$(tmux display-message -p -t "$win" '#{@mod_alive}' 2>/dev/null)
  else
    at=$(_fleet_tmux "$sess" display-message -p -t "$win" '#{@mod_alive}' 2>/dev/null)
  fi
  case "$at" in ''|*[!0-9]*) return 1 ;; esac
  case "$max" in ''|*[!0-9]*) max=45 ;; esac
  now=$(date +%s)
  # A beat a few seconds in the future (clock skew between writer and reader) is fresh.
  [ $((now - at)) -le "$max" ]
}

# --- one primary state source (issue #2537, EPIC #2535 C2) ----------------------
# @claude_state has three writers, ranked: the agent's own OSC 7501 report
# (bin/fleet-status-7501.py) > the hooks (and the mod) > the guessers (the screen
# classifier, the spinner's demotes, the native reconcile). @claude_state_src
# names the one that wrote the value on the window (7501 | hook | classifier |
# carried | wrapper). A lower writer leaves the value alone while the primary is
# PRESENT: @agent_status_ts within FLEET_STATE_PRIMARY_SECS (120; 0 = never) and
# the agent's last word not the relay's `exited`.
#
# fleet_primary_fresh <win> [session] — exit 0 while the primary is present.
# bin/set-claude-state.sh and bin/tmux-spinner.sh are `sh` and carry inline
# copies — KEEP IN SYNC.
fleet_primary_fresh() {
  local win="${1:-}" sess="${2:-}" v ts now max="${FLEET_STATE_PRIMARY_SECS:-120}"
  [ -n "$win" ] || return 1
  case "$max" in ''|*[!0-9]*) max=120 ;; esac
  [ "$max" -gt 0 ] || return 1
  if [ -n "${TMUX:-}" ] || [ -z "$sess" ]; then
    v=$(tmux display-message -p -t "$win" '#{@agent_status_ts}|#{@agent_status}' 2>/dev/null)
  else
    v=$(_fleet_tmux "$sess" display-message -p -t "$win" '#{@agent_status_ts}|#{@agent_status}' 2>/dev/null)
  fi
  ts=${v%%|*}
  case "$ts" in ''|*[!0-9]*) return 1 ;; esac
  case "$v" in *'"state":"exited"'*) return 1 ;; esac
  now=$(date +%s)
  [ $((now - ts)) -lt "$max" ]
}

# fleet_state_carry <socket|''> <win> <state> — stamp a state carried over from
# another window (migrate, move, restore) as a BOOTSTRAP value: only while the
# new agent has said nothing yet (no @agent_status_ts), checked and written in
# one tmux command, so a carried `looping` never lands on top of the agent's own
# first report (issue #2537: two sessions migrated from mac-d read looping while
# they worked). Labelled `carried`, the lowest rank: any writer replaces it.
fleet_state_carry() {
  local sock="${1:-}" win="${2:-}" st="${3:-}" now
  [ -n "$win" ] && [ -n "$st" ] || return 1
  case "$st" in *[!a-z]*) return 1 ;; esac
  now=$(date +%s)
  tmux ${sock:+-L "$sock"} if-shell -F -t "$win" '#{@agent_status_ts}' '' \
    "set-option -w -t $win @claude_state $st ; set-option -w -t $win @claude_state_ts $now ; set-option -w -t $win @claude_state_src carried" 2>/dev/null
}

# --- the mod's command inbox (issue #1337, EPIC #1334 C3) -----------------------
# A slash command the fleet used to TYPE into a pane (`/clear`, `/compact …`,
# `/model …`, the handoff pickup) is posted to the pane's inbox instead; the mod
# (mod/fleet/hooks/inbox.ts) takes it on its 1s timer and runs it with
# `$.command.run`, which the engine queues until the session is idle. No
# keystroke, no bracketed-paste race, no draft with "/clear" glued on.
#
#   $FLEET_CONF_DIR/global/mod-inbox/<socket-label>/<pane-id>/
#     <seq>.json   {"cmd":"/clear","args":"","from":"handoff-cycle"} — posted by
#                  rename from a dot-temp, so the mod never reads half a file
#     <seq>.taken  the mod's CLAIM: an atomic `mv` of the .json, so exactly one
#                  of {mod runs it, the poster cancels it} ever happens
#     <seq>.done   {"ok":true} | {"ok":false,"error":"…"} once the command ran
#     <seq>.cancel the poster gave up before the mod took it
#
# Keyed by socket label AND pane id: a pane id is unique per tmux SERVER only, and
# every fleet runs its own (issue #159) — `%7` exists once per fleet.
fleet_mod_inbox_root() { printf '%s/global/mod-inbox' "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}"; }

# fleet_mod_inbox_reset <socket-label> — empty that socket's inbox when its tmux
# SERVER is not the one that wrote it (issue #1538). A pane id is unique per server
# LIFETIME only: after a restart the new server hands out `%7` again, and a `/clear`
# left in the old `%7`'s dir (a poster SIGKILLed before it could cancel) would run
# in whatever session the new `%7` is. The inbox remembers its server as
# `.server` = `<pid>.<start_time>`; a different (or unreadable) server wipes every
# pane dir under the label first. Called before every post and by fleet-up when it
# starts the server. Never fails the caller.
fleet_mod_inbox_reset() {
  local sock="${1:-}" root id old=''
  sock="${sock##*/}"
  [ -n "$sock" ] || return 0
  id=$(tmux -L "$sock" display-message -p '#{pid}.#{start_time}' 2>/dev/null)
  case "$id" in [0-9]*.[0-9]*) : ;; *) return 0 ;; esac
  root="$(fleet_mod_inbox_root)/$sock"
  [ -f "$root/.server" ] && old=$(cat "$root/.server" 2>/dev/null)
  [ "$old" = "$id" ] && return 0
  if [ -d "$root" ]; then
    find "$root" -mindepth 1 -maxdepth 1 -name '[0-9]*' -exec rm -rf {} + 2>/dev/null
  fi
  mkdir -p "$root" 2>/dev/null || return 0
  printf '%s\n' "$id" > "$root/.server.$$" 2>/dev/null && mv -f "$root/.server.$$" "$root/.server" 2>/dev/null
  return 0
}

# fleet_session_command [--socket <label>] [--from <who>] <target> '/cmd args'
# Run a slash command in <target>'s Claude session through the mod. Exit codes —
# the caller falls back to today's send-keys path on 3, 4 and 5, and must NOT on
# 0 or 6 (the command ran, or is running: typing it again would run it twice):
#   0  executed (the mod wrote .done ok)
#   3  the mod is not here (fleet_mod_alive false, FLEET_MOD=0, no pane, no socket)
#   4  timed out before the mod TOOK it — cancelled, it will never run
#   5  the engine refused it (.done ok=false: unknown command, turn-bound hook…)
#   6  taken but not done within the wait — running (a long /compact); outcome unknown
#   2  usage
# Knobs: FLEET_MOD_TAKE_SECS (5) to be taken, FLEET_MOD_DONE_SECS (20) to finish.
# Outside a pane, --socket names the fleet's server (the label == the session).
# C1: the one wake road. Callers carry only identity, reason and a seed file;
# the gate owns arbitration and the wrapper resumes the same conversation.
fleet_park_wake() {
  local fid="${1:-}" bin
  [ -n "$fid" ] || return 2
  shift
  bin="${_FLEET_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)}"
  python3 "$bin/fleet_session_gate.py" wake --fid "$fid" "$@"
}

fleet_session_command() {
  local sock='' from='' target line
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --socket) sock="${2:-}"; shift 2 ;;
      --from)   from="${2:-}"; shift 2 ;;
      *) break ;;
    esac
  done
  target="${1:-}" line="${2:-}"
  [ -n "$target" ] || return 2
  case "$line" in /?*) : ;; *) return 2 ;; esac
  fleet_mod_on || return 3
  [ -n "$sock" ] || sock="${TMUX%%,*}"
  sock="${sock##*/}"
  [ -n "$sock" ] || return 3
  # Always by label: from inside a pane `-L <its own label>` is the same server.
  local pane
  pane=$(tmux -L "$sock" display-message -p -t "$target" '#{pane_id}' 2>/dev/null)
  case "$pane" in %[0-9]*) : ;; *) return 3 ;; esac
  # fleet_mod_alive's [session] arg is the socket label (fleet_socket is identity).
  ( unset TMUX; fleet_mod_alive "$pane" "$sock" ) || return 3

  local cmd args dir seq f j t tw dw
  cmd="${line%% *}"; cmd="${cmd#/}"
  case "$line" in *' '*) args="${line#* }" ;; *) args='' ;; esac
  fleet_mod_inbox_reset "$sock"
  dir="$(fleet_mod_inbox_root)/$sock/${pane#%}"
  mkdir -p "$dir" 2>/dev/null || return 3
  seq="$(date +%s)-$$-${RANDOM:-0}"
  f="$dir/$seq"
  j=$(FC_CMD="/$cmd" FC_ARGS="$args" FC_FROM="${from:-?}" python3 -c '
import json, os
print(json.dumps({"cmd": os.environ["FC_CMD"], "args": os.environ["FC_ARGS"], "from": os.environ["FC_FROM"]}, ensure_ascii=False))' 2>/dev/null) || return 3
  printf '%s\n' "$j" > "$dir/.$seq.tmp" 2>/dev/null && mv -f "$dir/.$seq.tmp" "$f.json" 2>/dev/null || { rm -f "$dir/.$seq.tmp"; return 3; }

  tw="${FLEET_MOD_TAKE_SECS:-5}"; dw="${FLEET_MOD_DONE_SECS:-20}"
  case "$tw" in ''|*[!0-9]*) tw=5 ;; esac
  case "$dw" in ''|*[!0-9]*) dw=20 ;; esac
  t=0
  while [ -f "$f.json" ] && [ "$t" -lt $((tw * 4)) ]; do sleep 0.25 2>/dev/null || sleep 1; t=$((t + 1)); done
  if [ -f "$f.json" ]; then
    # Cancel by the same atomic rename the mod claims with: whichever mv wins decides.
    if mv "$f.json" "$f.cancel" 2>/dev/null; then rm -f "$f.cancel"; return 4; fi
  fi
  t=0
  while [ ! -f "$f.done" ] && [ "$t" -lt $((dw * 4)) ]; do sleep 0.25 2>/dev/null || sleep 1; t=$((t + 1)); done
  [ -f "$f.done" ] || return 6   # .taken stays: the mod writes .done when it finishes
  local ok
  ok=$(python3 -c 'import json,sys; print(1 if json.load(open(sys.argv[1])).get("ok") else 0)' "$f.done" 2>/dev/null)
  if [ "$ok" = 1 ]; then rm -f "$f.taken" "$f.done"; return 0; fi
  sed -n 's/.*"error" *: *"\([^"]*\)".*/fleet_session_command: refused: \1/p' "$f.done" >&2 2>/dev/null
  rm -f "$f.taken" "$f.done"
  return 5
}

# fleet_wt_window <session> <worktree-dir> — the live window sitting in a worktree,
# addressed by PANE CWD (issue #589). An `issue-<N>` worker is addressed by its
# @issue binding instead, which is cwd-INdependent and therefore the better key
# (issue #353); a scratch / ad-hoc worktree carries no such binding, so cwd is the
# only link back to its window. Match the worktree root or any subdir of it —
# the same exact-or-prefix rule the worktree janitor's liveness gate uses, so a
# session whose cwd wandered into a subdir still reads as live.
# Prints "<window_id><TAB><@claude_state>" for the FIRST pane that matches ('-'
# when the state option is unset) and NOTHING when no live pane sits in the
# worktree. Two reads rather than one combined format on purpose: an unset
# @claude_state would collapse to nothing mid-line and shift the path field.
fleet_wt_window() {
  local sess="${1:-}" dir="${2:-}" wid st
  [ -n "$sess" ] && [ -n "$dir" ] || return 0
  dir="${dir%/}"
  wid=$(_fleet_tmux "$sess" list-panes -s -t "$sess" \
          -F '#{window_id} #{pane_current_path}' 2>/dev/null \
        | awk -v d="$dir" '{ w=$1; p=$0; sub(/^[^ ]* /, "", p)
                             if (p == d || index(p, d "/") == 1) { print w; exit } }')
  [ -n "$wid" ] || return 0
  st=$(_fleet_tmux "$sess" list-windows -t "$sess" \
          -F '#{window_id} #{@claude_state}' 2>/dev/null \
       | awk -v w="$wid" '$1 == w { print $2; exit }')
  printf '%s\t%s' "$wid" "${st:--}"
}

# fleet_wt_helpers_close <sess> <worktree> <reaped window> — close the HELPER
# windows a reaped session leaves in its worktree (issue #3352): a shell or a view
# someone opened beside the agent, every pane of it inside <worktree>, bound to no
# session of its own (no @issue but the reaped one's, no @raw, no @worktree
# elsewhere, not home / a panel) and not live by fleet-reap-live.py (no agent
# under it). Each is retired first (fleet_win_retire — the fleet's close, never one
# restore pulls back) and killed; prints `helper:<id>` per window closed. The
# reaped window's own extra panes go with its kill-window; this is the rest.
fleet_wt_helpers_close() {
  local sess="${1:-}" dir="${2:-}" keep="${3:-}" wid ok iss raw wt role name kissue
  [ -n "$sess" ] && [ -n "$dir" ] || return 0
  dir="${dir%/}"
  kissue=$(_fleet_tmux "$sess" show-options -wqv -t "$keep" @issue 2>/dev/null)
  _fleet_tmux "$sess" list-panes -s -t "$sess" -F '#{window_id} #{pane_current_path}' 2>/dev/null \
    | awk -v d="$dir" '{ w=$1; p=$0; sub(/^[^ ]* /, "", p)
                         if (!(w in seen)) { seen[w]=1; order[++n]=w; inside[w]=1 }
                         if (!(p == d || index(p, d "/") == 1)) inside[w]=0 }
                       END { for (i=1; i<=n; i++) if (inside[order[i]]) print order[i] }' \
    | while read -r wid; do
        [ -n "$wid" ] && [ "$wid" != "$keep" ] || continue
        IFS='|' read -r iss raw wt role name <<EOF
$(_fleet_tmux "$sess" display-message -p -t "$wid" '#{@issue}|#{@raw}|#{@worktree}|#{@fleet_role}|#{window_name}' 2>/dev/null)
EOF
        [ -z "$iss" ] || [ "$iss" = "$kissue" ] || continue
        [ "$raw" != 1 ] || continue
        [ -z "$wt" ] || [ "${wt%/}" = "$dir" ] || continue
        case "$role" in home|panel) continue ;; esac
        case "$name" in dash|plan|backlog|home) continue ;; esac
        ok=1
        if [ -n "${TMUX:-}" ]; then
          python3 "$(dirname "${BASH_SOURCE[0]:-$0}")/fleet-reap-live.py" "$wid" >/dev/null 2>&1 || ok=0
        else
          python3 "$(dirname "${BASH_SOURCE[0]:-$0}")/fleet-reap-live.py" "$wid" \
            --socket-name "$(fleet_socket "$sess")" >/dev/null 2>&1 || ok=0
        fi
        [ "$ok" = 1 ] || continue
        if [ -n "${TMUX:-}" ]; then fleet_win_retire "$wid" "" reaped
        else fleet_win_retire "$wid" "$(fleet_socket "$sess")" reaped; fi
        _fleet_tmux "$sess" kill-window -t "$wid" 2>/dev/null && printf 'helper:%s\n' "$wid"
      done
  return 0
}

# fleet_pid_alive <pid> — has this process NOT exited? `kill -0` alone answers
# "does the pid exist", and an exited child stays a zombie until its parent reaps
# it. tmux 3.4 (the Linux CI runner) sometimes never handles SIGCHLD for a pane
# process, so an agent that quit on /exit lingers as `Z` for 40s+ and every
# `kill -0` wait times out on a process that is already gone (issue #842, same
# root as #781's sleep-record check, retired with T548). A zombie is exited. Only a
# positive `Z` reads as exited: a failed `ps` keeps the kill -0 answer (alive),
# so a caller that launches a replacement on "exited" can never be told so early.
fleet_pid_alive() {
  local st
  kill -0 "$1" 2>/dev/null || return 1
  st=$(ps -o stat= -p "$1" 2>/dev/null) || st=''
  case "$st" in *Z*) return 1 ;; esac
  return 0
}

# Age of a process in SECONDS, portably (issue #469). macOS `ps` has no `etimes`
# (Linux does), so parse the POSIX `etime` field — [[dd-]hh:]mm:ss. Prints 0 for a
# pid that is gone or unparseable, which makes an age gate fail CLOSED (the process
# is treated as brand new and therefore skipped).
fleet_proc_age() {
  local et
  et="$(ps -o etime= -p "${1:-0}" 2>/dev/null | tr -d ' ')"
  [ -n "$et" ] || { printf '0\n'; return 0; }
  printf '%s' "$et" | awk -F'[-:]' '
    { if (NF==4)      s=$1*86400 + $2*3600 + $3*60 + $4
      else if (NF==3) s=$1*3600 + $2*60 + $3
      else if (NF==2) s=$1*60 + $2
      else            s=0
      printf "%d\n", s }'
}

# Kill a process AND every descendant it has — TERM the whole tree, brief grace,
# then SIGKILL whatever survived (issue #582) — and then VERIFY that it is
# actually gone (issue #682). Two reasons a plain `kill -TERM <pid>` is not
# enough for a wedged daemon tick:
#
#   (1) bash DEFERS a trapped signal until the current FOREGROUND command
#       returns. A tick blocked inside `x=$(slow-child)` keeps running for as
#       long as the child takes — a 2026-09-13 quotawatch tick survived its
#       supersede by 26 MINUTES against a 120 s deadline, because it sat in a
#       `tmux display-message` that never came back.
#   (2) killing only the script leaves its children (the actual tmux clients)
#       attached to a loaded server, which is what made the next tick slow too.
#
# TWO ways to reach the tree, used together (issue #682):
#
#   (a) PROCESS GROUP, when <root> leads its own — `kill -<sig> -<pgid>`. This is
#       the one that cannot race: one syscall reaches every descendant, including
#       the ones forked AFTER the sweep began, and it keeps reaching orphans
#       after the root itself is gone (they keep the pgid; they lose the parent).
#       fleet_timebox launches under `set -m` precisely so its job is a leader.
#   (b) the `pgrep -P` walk, for a root we did not launch — quotawatch supersedes
#       a pid read off its lock dir — or where the leader bit is not ours to have.
#
# Why (b) alone was not enough, i.e. the #682 incident. fleet_timebox logged
# "killed" for phase after phase whose trees were still running, and the next tick
# started fresh ones on top of them: at load 170+ under launchd
# `ProcessType=Background`, every `pgrep` fork in the walk is itself starved for
# tens of seconds, so the set being signalled was already minutes stale when the
# signal landed, and everything forked in the gap survived as an orphan. Budgets
# were being enforced against a SNAPSHOT of a tree, which is not enforcement:
# `FLEET_COLLECT_TICK_BUDGET` read 120s while the tick ran 3259s.
#
# Returns 0 when the tree is gone, 1 when something outlived the SIGKILL — so a
# caller that must not proceed over a live tree can finally tell. It still never
# fails on a race with a normally-exiting child: a tree that leaves on its own
# reads as gone.
#
#   $1  root pid (required)
#   $2  grace seconds between TERM and KILL (default 2)

# _fleet_proc_tree <root> [pgid] — every live pid in the tree, root first, one per
# line. Walks `pgrep -P` breadth-first; when <pgid> is given, the group membership
# is unioned in, which is what still sees ORPHANS once the root has been reaped.
# Never lists this process or pid ≤ 1. No pgrep ⇒ just the root.
_fleet_proc_tree() {
  local root="${1:-}" pgid="${2:-}" all="" frontier="" next="" p c
  case "$root" in ''|*[!0-9]*) return 0 ;; esac
  frontier="$root"
  while [ -n "$frontier" ]; do
    all="$all $frontier"; next=""
    for p in $frontier; do
      for c in $(pgrep -P "$p" 2>/dev/null); do
        [ "$c" != "$$" ] && next="$next $c"
      done
    done
    frontier="${next# }"
  done
  case "$pgid" in
    ''|*[!0-9]*) : ;;
    *) for p in $(pgrep -g "$pgid" 2>/dev/null); do
         [ "$p" != "$$" ] && all="$all $p"
       done ;;
  esac
  for p in $all; do
    [ "$p" -gt 1 ] 2>/dev/null || continue
    [ "$p" = "$$" ] && continue
    kill -0 "$p" 2>/dev/null && printf '%s\n' "$p"
  done | sort -un
}

fleet_kill_tree() {
  local root="${1:-}" grace="${2:-2}" pgid="" live="" round=0
  case "$root" in ''|*[!0-9]*) return 0 ;; esac
  [ "$root" -gt 1 ] || return 0
  [ "$root" != "$$" ] || return 0
  case "$grace" in ''|*[!0-9]*) grace=2 ;; esac

  # Is the root its own group leader? Only then may we signal the GROUP — a
  # negative pid that is not our own job's group could reach a whole unrelated
  # session, so this is checked, never assumed.
  pgid=$(ps -o pgid= -p "$root" 2>/dev/null | tr -d ' ')
  case "$pgid" in ''|*[!0-9]*) pgid='' ;; esac
  [ "$pgid" = "$root" ] || pgid=''
  [ "$pgid" = "$$" ] && pgid=''

  # Round 1 — TERM. Parents first: a TERMed parent cannot fork a replacement
  # child mid-sweep. The group signal goes first because it is the one that does
  # not depend on the walk finishing in time.
  [ -n "$pgid" ] && kill -TERM -"$pgid" 2>/dev/null
  live=$(_fleet_proc_tree "$root" "$pgid")
  [ -n "$live" ] || return 0
  kill -TERM $live 2>/dev/null
  sleep "$grace"

  # Rounds 2-3 — SIGKILL, RE-ENUMERATING each round. The re-read is the whole
  # point: the previous round's signal landed on a set that may have grown while
  # the walk was being starved. SIGKILL cannot be deferred or trapped, so a tree
  # that is still there after two rounds is not merely slow to die.
  while [ "$round" -lt 2 ]; do
    [ -n "$pgid" ] && kill -KILL -"$pgid" 2>/dev/null
    live=$(_fleet_proc_tree "$root" "$pgid")
    [ -n "$live" ] || return 0
    kill -KILL $live 2>/dev/null
    round=$((round+1))
  done

  # The verdict is a READ, never an assumption — that is the #682 lesson.
  live=$(_fleet_proc_tree "$root" "$pgid")
  [ -n "$live" ] || return 0
  return 1
}

# Run a command under a WALL-CLOCK budget (issue #582). Prints the command's
# stdout/stderr through untouched, returns its exit status — or 124, GNU
# timeout's convention, when the budget ran out and the whole tree was killed.
#
# Why not `timeout(1)`: it is coreutils, and macOS ships neither it nor
# `gtimeout` unless someone installed them. This machine has neither, and the
# daemons that most need a budget are exactly the ones running unattended there.
#
# A private FIFO wakes the caller when the background job exits (issue #701).
# Waiting uses bash's builtin `read -t 1`: no fork per poll, and normal completion
# wakes it immediately instead of paying a mandatory `sleep 1`. Integer timeouts
# work on macOS bash 3.2 too; fractional `read -t` and `{fd}<>` do not. The FIFO is
# unlinked as soon as it is open, and never carries the job's stdout/stderr.
# If a job replaces its EXIT trap or execs, the one-second liveness check still
# catches its exit. An already-open fd 9 is left to the caller and its children;
# that case uses the old bounded loop. Safe inside `$( )`: stdout is unchanged.
#
# The poll compares against a WALL-CLOCK DEADLINE, and this is load-bearing
# (issue #653). It used to count iterations instead —
#
#     while [ "$waited" -lt "$budget" ]; do …; sleep 1; waited=$((waited+1)); done
#
# — on the assumption that one iteration costs one second. That assumption breaks
# exactly when a budget matters. The collector runs under launchd
# `ProcessType=Background` (lowest CPU + I/O tier); at load 40+ the `sleep`
# fork/exec in each iteration cost SECONDS, so a 30s git budget spent 56s and then
# 126s of wall clock — 1.9x and 4.2x — while `waited` counted dutifully to 30. The
# budget inflated by the very factor that made the work slow, i.e. it was loosest
# at the moment it was needed, and the tick it was meant to bound ran 454s against
# a 60s interval. A deadline cannot drift that way: however long an iteration
# takes, the loop stops at the first poll past it, so the overshoot is bounded by
# ONE poll instead of multiplying with the load.
#
# READING that deadline must itself be free, which is the #682 half. The check
# used to be `$(date +%s)` — a FORK, once per poll — and a fork is precisely what
# is starved under `ProcessType=Background`: measured on the incident host at load
# 170+, a background-QoS process could not complete three 5-second budgets in 600
# seconds, while the same script at normal priority took 6. So the loop could not
# OBSERVE its own deadline often enough to enforce it, and #653's honest budget
# went unread. `SECONDS` is a bash builtin counting wall clock since the shell
# started: same clock, no fork. The FIFO removes the remaining `sleep` fork from
# the normal poll path. Setup uses mkfifo/rm once per call, never per poll;
# if that setup fails, retain the old bounded sleep loop rather than run unbounded.
#
#   $1   budget in seconds (0 or non-numeric ⇒ run unbudgeted)
#   $2+  the command and its arguments (not a shell string — no eval)
fleet_timebox() {
  local budget="${1:-0}"; shift
  case "$budget" in ''|*[!0-9]*) budget=0 ;; esac
  [ "$budget" -gt 0 ] || { "$@"; return $?; }

  if { : >&9; } 2>/dev/null; then
    _fleet_timebox_run '' "$budget" "$@"
    return $?
  fi
  # mkfifo creates exclusively: a collision/symlink fails without touching the
  # existing path. Mode 600 keeps this private without a separate temp directory.
  local wake="${TMPDIR:-/tmp}/fleet-timebox.$$.$RANDOM.$RANDOM" opened=0 rc=0
  if mkfifo -m 600 "$wake" 2>/dev/null; then
    # Scoped redirection restores fd 9. Read/write avoids an open rendezvous or
    # EOF spin. Only the wrapper's EXIT trap writes; the job gets fd 9 closed.
    { opened=1; _fleet_timebox_run "$wake" "$budget" "$@"; } 9<> "$wake"; rc=$?
    [ "$opened" = 1 ] || rm -f "$wake"   # also clean up if opening fd 9 failed
    return "$rc"
  fi
  _fleet_timebox_run '' "$budget" "$@"
}

_fleet_timebox_run() {
  local wake="$1" budget="$2"; shift 2
  [ -z "$wake" ] || rm -f "$wake"

  # Launch the job as its own PROCESS-GROUP LEADER (issue #682), so the kill below
  # is a group signal and not a race against a tree that keeps forking. `set -m`
  # in a non-interactive shell does exactly that; it is restored immediately, so
  # the caller's job-control setting is untouched.
  # stdin from /dev/null EXPLICITLY. Without job control bash gives a background
  # job /dev/null by itself; with `set -m` it hands over the caller's stdin
  # instead, which on a tty would let a phase stop on SIGTTIN rather than see EOF.
  # No caller feeds a timeboxed command anything on stdin, so this just keeps the
  # behaviour the job always effectively had.
  local mflag=0; case "$-" in *m*) mflag=1 ;; esac
  set -m
  if [ -n "$wake" ]; then
    ( trap 'printf "\n" 2>/dev/null >&9' EXIT; "$@" 9>&- ) </dev/null &
  else
    "$@" </dev/null &
  fi
  local job=$!
  [ "$mflag" = 1 ] || set +m

  local start=$SECONDS name="${1:-job}" notice=''
  # Poll order is: is the job done? → is the clock up? → wait for completion. A job
  # that finishes is always noticed before the deadline is declared blown, and the
  # loop never sleeps past a deadline it has already reached.
  while :; do
    kill -0 "$job" 2>/dev/null || { wait "$job"; return $?; }
    [ $(( SECONDS - start )) -lt "$budget" ] || break
    if [ -n "$wake" ]; then
      if IFS= read -r -t 1 -u 9 notice && [ -z "$notice" ]; then
        # Only the wrapper's EXIT trap sends this: the job is already exiting, so
        # wait returns its actual status, including failures and explicit exit.
        wait "$job"; return $?
      fi
    else
      sleep 1
    fi
  done
  kill -0 "$job" 2>/dev/null || { wait "$job"; return $?; }

  # SAY SO when the kill did not take. Before #682 this path returned 124 either
  # way and every caller printed "killed", which is how a machine came to be
  # running fifty-four minutes of phases that the log said had been killed.
  if ! fleet_kill_tree "$job" 1; then
    printf 'fleet_timebox: %s (pid %s) SURVIVED its %ss budget and the SIGKILL — orphans are still running; the next tick will start another one on top\n' \
      "$name" "$job" "$budget" >&2
  fi
  wait "$job" 2>/dev/null
  return 124
}

# fleet_timebox_open / fleet_timebox_fd — fleet_timebox for a caller that boxes MANY
# commands in a row (the collector: one a phase, every tick). fleet_timebox pays a
# mkfifo and an rm a call; here the caller opens ONE private FIFO on fd 9 for its
# whole run and every box after it costs exactly the job's own process.
#
#   fleet_timebox_open            once, in the caller's own shell (never a subshell)
#   fleet_timebox_fd <secs> cmd…  as fleet_timebox: the command's status, or 124
#                                 after the budget — the tree killed, by the same
#                                 fleet_kill_tree, and said so when it survives
#
# Nothing of the box is weaker: the job is still its own process-group leader, its
# stdin is /dev/null, it does not hold fd 9, the deadline is the same wall clock
# read off $SECONDS, and a job that ends wakes the caller at once. What a shared
# FIFO adds is a wake that is not this job's — a job killed at its deadline can
# have written its line a moment before — so every job writes its own sequence
# number and a line that is not the running job's is dropped, never believed.
# No FIFO (fd 9 already somebody's, mkfifo refused, a subshell of the opener) ⇒
# fleet_timebox_fd IS fleet_timebox, each call on its own.
# _FLEET_TBX_ONWAIT names a function called each time a one-second wait ends
# with the job still running: the caller's «still alive» hook (the collector
# writes its heartbeat there). It runs in the caller's shell and must not block.
fleet_timebox_open() {
  _FLEET_TBX_PID=''; _FLEET_TBX_SEQ=0
  if { : >&9; } 2>/dev/null; then return 1; fi
  local wake="${TMPDIR:-/tmp}/fleet-timebox.$$.$RANDOM.$RANDOM"
  mkfifo -m 600 "$wake" 2>/dev/null || return 1
  # read/write: no open rendezvous, no EOF spin; unlinked as soon as it is open
  if { exec 9<> "$wake"; } 2>/dev/null; then
    rm -f "$wake"
    _FLEET_TBX_PID="$$:${BASH_SUBSHELL:-0}"
    return 0
  fi
  rm -f "$wake"
  return 1
}
fleet_timebox_fd() {
  local budget="${1:-0}"; shift
  case "$budget" in ''|*[!0-9]*) budget=0 ;; esac
  [ "$budget" -gt 0 ] || { "$@"; return $?; }
  if [ "${_FLEET_TBX_PID:-}" != "$$:${BASH_SUBSHELL:-0}" ] || ! { : >&9; } 2>/dev/null; then
    fleet_timebox "$budget" "$@"; return $?
  fi
  _FLEET_TBX_SEQ=$(( ${_FLEET_TBX_SEQ:-0} + 1 ))
  local tok="$_FLEET_TBX_SEQ" mflag=0 job start=$SECONDS name="${1:-job}" notice=''
  case "$-" in *m*) mflag=1 ;; esac
  set -m
  # shellcheck disable=SC2064  # the token is this job's, fixed now
  ( trap "printf '%s\\n' '$tok' 2>/dev/null >&9" EXIT; "$@" 9>&- ) </dev/null &
  job=$!
  [ "$mflag" = 1 ] || set +m
  while :; do
    kill -0 "$job" 2>/dev/null || { wait "$job"; return $?; }
    [ $(( SECONDS - start )) -lt "$budget" ] || break
    if IFS= read -r -t 1 -u 9 notice; then
      # only the running job's own line means «it is exiting»; an older job's is dropped
      [ "$notice" = "$tok" ] && { wait "$job"; return $?; }
    elif [ -n "${_FLEET_TBX_ONWAIT:-}" ]; then
      "$_FLEET_TBX_ONWAIT"
    fi
  done
  kill -0 "$job" 2>/dev/null || { wait "$job"; return $?; }
  if ! fleet_kill_tree "$job" 1; then
    printf 'fleet_timebox: %s (pid %s) SURVIVED its %ss budget and the SIGKILL — orphans are still running; the next tick will start another one on top\n' \
      "$name" "$job" "$budget" >&2
  fi
  wait "$job" 2>/dev/null
  return 124
}

# Reap any processes still anchored to a worktree BEFORE it is removed (issue
# #151). A worker can detach processes — selftest tmux servers, backgrounded
# scripts, hung pipes — that outlive `git worktree remove`: reparented to init,
# invisible to the janitor, they keep burning CPU/fds against the SHARED tmux
# server (a since-fixed hang became a permanent 100%-core drain in crash #3).
# Nothing should outlive its worktree.
#
#   $1  worktree dir (required; a broad root like / or $HOME is refused)
#   $2  mode: "kill" (default) SIGTERM→grace→SIGKILL, or "dry" (report only)
#   $3  grace seconds before SIGKILL (default 2; ignored in dry mode)
#   $4  minimum process age in seconds (default 0 = no age gate) — see below
#
# Finds them THREE ways, because each earlier pair missed a real orphan:
#   (1) argv references the worktree path (pgrep -f — catches e.g. a selftest
#       `tmux -S <dir>/sock`);
#   (2) cwd is inside the worktree (lsof, or /proc on Linux) — the crash-#3 orphan
#       had a RELATIVE argv but its cwd was in the worktree;
#   (3) cwd/argv is inside the Claude Code SESSION SCRATCHPAD anchored to this
#       worktree (issue #469). That dir lives OUTSIDE the worktree, at
#       …/claude-<uid>/<worktree-path-with-/-turned-to->/<session-uuid>/scratchpad,
#       so a mock server started there (`node mock-yaya-server.js`) matches neither
#       (1) nor (2). Eleven such orphans were found alive 2 days after their window
#       closed. Matched on the mangled component with BOTH delimiters, so
#       `…-scratch-1/` cannot swallow `…-scratch-11/`.
#
# The AGE GATE ($4) exists because (1) greps argv: a live session's transient
# command that merely MENTIONS the path (a `grep`, an `ls`) must never be caught.
# Prune-time callers pass nothing (the dir is going away anyway); the recurring
# kept-worktree sweep in worktree-autoclean.sh passes ~600 so only something that
# has genuinely settled in is eligible.
#
# Never touches this process, its parent, pid≤1, the shared tmux server, or a
# process running under a live tmux PANE (issue #550). Prints a one-line summary to
# stdout (the caller logs it). Best-effort: absent pgrep/lsof simply narrow the
# search; it never fails the caller.
#
# The MATCHER itself is _fleet_worktree_anchored_pids below — the same three ways,
# without the killing — because the janitor has to ask the question too, and a
# second copy of it would be a second thing to get wrong.
# Candidate pids ANCHORED to a worktree by the three matchers above. Split out of
# the reaper (issue #550) so a caller can ask the SAME question without killing
# anything — "is anything still running in here?" is the janitor's liveness
# question, and it must be answered by the process table, not by tmux metadata.
# Prints one numeric pid per line, sorted + deduped; prints NOTHING for an empty
# dir or a broad root (each caller does its own refusing).
# fleet_mangle_path <path> — the directory name Claude Code derives from a path
# for its per-session scratch + transcript dirs: EVERY non-alphanumeric byte
# becomes `-`, not just `/` (issue #1154). `tr '/' '-'` alone left the dots in, so
# every worktree under a `*.noindex` FLEET_WORKTREE_ROOT (#886's recommended
# layout — `/…/.fleet-worktrees.noindex/…` is `-…--fleet-worktrees-noindex-…` on
# disk) silently fell out of matcher (3) below.
fleet_mangle_path() {
  printf '%s' "${1:-}" | LC_ALL=C tr -c 'A-Za-z0-9' '-'
}

_fleet_worktree_anchored_pids() {
  local dir="${1:-}"
  [ -n "$dir" ] || return 0
  dir="${dir%/}"
  case "$dir" in /|/Users|/home|/tmp|/var|"$HOME") return 0 ;; esac

  # Canonical (symlink-resolved) form for the cwd match: lsof/readlink report the
  # PHYSICAL path (macOS /var → /private/var), so compare against that. argv match
  # keeps the path as passed (that's how the process references it on its cmdline).
  local cdir; cdir="$(cd "$dir" 2>/dev/null && pwd -P)"; [ -n "$cdir" ] || cdir="$dir"

  # Scratchpad patterns (issue #469): the mangled worktree path, delimited on both
  # sides. Both the canonical and the as-passed form are tried — Claude Code mangles
  # the path it was LAUNCHED with, which may or may not be symlink-resolved; on macOS
  # a $TMPDIR worktree differs between the two (/var → /private/var). They stay TWO
  # scalars rather than one joined list because macOS awk rejects a literal newline
  # inside a -v assignment ("awk: newline in string"), which silently killed the whole
  # cwd matcher when the two forms diverged.
  local mp1 mp2
  mp1="/$(fleet_mangle_path "$cdir")/"
  mp2="/$(fleet_mangle_path "$dir")/"
  [ "$mp2" = "$mp1" ] && mp2=""

  local pids="" p re pat
  # 1) argv references the worktree path. Escape ERE metacharacters so a `.` in
  #    the path can't over-match an unrelated process (pgrep -f is a regex).
  if command -v pgrep >/dev/null 2>&1; then
    for pat in "$dir" "$mp1" "$mp2"; do
      [ -n "$pat" ] || continue
      re="$(printf '%s' "$pat" | sed 's/[][\\.^$*+?(){}|]/\\&/g')"
      pids="$pids
$(pgrep -f "$re" 2>/dev/null)"
    done
  fi
  # 2) cwd is inside the worktree. One lsof lists every process's cwd (macOS +
  #    Linux); fall back to /proc where lsof is absent. Exact prefix match on $cdir.
  if command -v lsof >/dev/null 2>&1; then
    pids="$pids
$(lsof -w -d cwd -Fpn 2>/dev/null | awk -v d="$cdir" -v m1="$mp1" -v m2="$mp2" '
        /^p/ { pid=substr($0,2) }
        /^n/ { path=substr($0,2)
               if (path==d || substr(path,1,length(d)+1)==d"/") { print pid; next }
               if (m1 != "" && index(path, m1)) { print pid; next }
               if (m2 != "" && index(path, m2)) { print pid } }')"
  elif [ -d /proc ]; then
    local cw hit
    for p in /proc/[0-9]*/cwd; do
      cw="$(readlink "$p" 2>/dev/null)"; hit=0
      case "$cw" in "$cdir"|"$cdir"/*) hit=1 ;; esac
      if [ "$hit" = 0 ]; then
        for pat in "$mp1" "$mp2"; do
          [ -n "$pat" ] || continue
          case "$cw" in *"$pat"*) hit=1; break ;; esac
        done
      fi
      [ "$hit" = 1 ] && { p="${p#/proc/}"; pids="$pids ${p%/cwd}"; }
    done
  fi

  printf '%s\n' $pids | grep -E '^[0-9]+$' | sort -un
}

# Live tmux SERVER pids — the root of every pane's process tree (issue #550).
# Socket-agnostic on purpose: this answers "is a tmux running it", which is true of
# a pane on ANY socket, including a fleet whose conf this process cannot read and a
# selftest's private `-S` one.
#
# Read from `ps`, NOT pgrep, and that is the whole point: macOS pgrep excludes the
# CALLER'S OWN ANCESTORS from every match unless given -a. So a `pgrep -x tmux` run
# from inside a pane silently omits the one server that matters — the server that
# is running the caller — which is how a reaper invoked from a fleet pane could
# fail to recognise its own tmux (verified on macOS 25.4: the fleet's server was
# absent from `pgrep -x tmux` while `ps` listed it). `comm` is the executable, so
# a basename match is immune to tmux's setproctitle rename ("tmux: server (…)").
fleet_tmux_server_pids() {
  fleet_ps pid=,comm= 2>/dev/null | awk '
    { c = $2; sub(/.*\//, "", c)
      if (c == "tmux" || c ~ /^tmux:/) print $1 + 0 }' | sort -un
}

# fleet_pids_under_tmux <pid>… — of the pids given, print those whose ancestry
# reaches a live tmux server, i.e. the ones running inside a live PANE (issue
# #550). A tmux server is the parent of every pane's shell, so this is the one
# liveness signal that does not depend on a window option being set yet: during an
# account rotation's close→resume gap the new window exists with no @issue binding
# and a pane_current_path that has not settled, and every tmux-metadata gate reads
# it as dead while a very much alive claude runs under it.
#
# ONE `ps` snapshot — parent map and server set from the same rows, so the two can
# never disagree — walked upward per pid with a hop cap (a table read while the
# machine forks can contain a cycle). `want` is SPACE-joined because macOS awk
# rejects a literal newline inside a -v assignment.
#
# Every caller KILLS what this does not print, and the table is the machine census:
# up to five seconds old, unreadable while another reader refreshes it. So a pid
# the table does not hold is never read as "not under tmux" — a listener started
# in a live pane after the snapshot was being reaped at a sibling window's
# teardown. Such a pid is marked `?`, and the census is asked ONCE for a snapshot
# taken now (`--fresh`: the shared refresh under the census lock, published for
# every other reader — never a private ps). A pid that one lacks too has exited.
# No snapshot to be had (busy, failed, a machine whose publisher is root: `!`)
# keeps the first answer and prints the pids it could not place with the live
# ones: spared this pass, judged by the next snapshot.
fleet_pids_under_tmux() {
  [ "$#" -gt 0 ] || return 0
  local out again
  out="$(_fleet_pids_under_tmux '' "$@")"
  case "$out" in *'?'*)
    again="$(_fleet_pids_under_tmux --fresh "$@")"
    [ "$again" = '!' ] || out="$again" ;;
  esac
  [ -n "$out" ] && printf '%s\n' "$out" | tr -d '?'
  return 0
}
_fleet_pids_under_tmux() {   # <''|--fresh> <pid>…
  local fresh="$1"; shift
  fleet_ps pid=,ppid=,comm= $fresh 2>/dev/null | awk -v fresh="$fresh" -v want="$(printf '%s ' "$@")" '
    { p = $1 + 0; par[p] = $2 + 0
      c = $3; sub(/.*\//, "", c)
      if (c == "tmux" || c ~ /^tmux:/) srv[p] = 1 }
    END {
      if (!NR && fresh != "") { print "!"; exit }
      m = split(want, w, /[ \t\n]+/)
      for (i = 1; i <= m; i++) {
        pid = w[i] + 0; if (pid <= 1) continue
        if (!(pid in par)) { if (fresh == "") print "?" pid; continue }
        p = pid; hops = 0
        while (p > 1 && hops++ < 64) {
          if (srv[p]) { print pid; break }
          if (!(p in par)) break
          q = par[p]; if (q == p) break
          p = q
        }
      }
    }'
}

# fleet_worktree_live_procs <dir> — the pids anchored to <dir> that are running
# under a live tmux pane, space-separated (empty = nothing live in there). This is
# the janitor's THIRD liveness gate (issue #550): the first two ask tmux what it
# thinks is bound where, this one asks the process table what is actually running.
fleet_worktree_live_procs() {
  local pids; pids="$(_fleet_worktree_anchored_pids "${1:-}")"
  [ -n "$pids" ] || return 0
  # shellcheck disable=SC2086
  fleet_pids_under_tmux $pids | tr '\n' ' ' | sed 's/ *$//'
}

# ---- rotation lease: "this worktree is mid-account-move" (issue #550) ---------
# An account rotation (bin/fleet-migrate.sh) is a CLOSE + RESUME, never an in-place
# swap: the window is asked to /exit, the SessionEnd hook closes it, and a NEW
# window is opened and re-bound seconds later. Through that gap the worktree has no
# window, no @issue binding and — for part of it — no process at all, so it reads
# to any timer-driven reaper exactly like a worker that finished. On 2026-09-11 the
# janitor ran inside one and swept 15 pids of a live worker, claude included.
#
# The lease is the one thing a scan cannot infer: the mover STATES that the gap is
# deliberate. It is a hint that fails OPEN — TTL-bounded (FLEET_ROTATE_LEASE_TTL,
# default 900s, stamped in the file so a long move can ask for more) so a mover
# that dies mid-move can never make a worktree unreapable, and an unwritable state
# dir simply means no lease rather than a broken rotation.
fleet_rotate_lease_file() {   # $1=worktree dir → path (creates the dir)
  local dir="${1:-}"; [ -n "$dir" ] || return 1
  dir="${dir%/}"
  # Key on the PHYSICAL path: the mover reads the window's @worktree while the
  # janitor reads `git worktree list`, and on macOS those two can spell the same
  # directory differently (/var vs /private/var). A lease nobody can find again is
  # worse than no lease, so both sides resolve before hashing.
  local phys; phys="$(cd "$dir" 2>/dev/null && pwd -P)"; [ -n "$phys" ] && dir="$phys"
  local d="$FLEET_CONF_DIR/rotating"
  mkdir -p "$d" 2>/dev/null || return 1
  printf '%s/%s' "$d" "$(printf '%s' "$dir" | LC_ALL=C tr -c 'A-Za-z0-9._-' '_')"
}

fleet_rotate_lease_take() {   # $1=worktree dir  [$2=note]  [$3=ttl seconds]
  local f; f="$(fleet_rotate_lease_file "${1:-}")" || return 1
  printf '%s %s %s %s\n' "$$" "$(date +%s 2>/dev/null || echo 0)" \
    "${3:-${FLEET_ROTATE_LEASE_TTL:-900}}" "${2:-}" > "$f" 2>/dev/null || return 1
  return 0
}

# Transition exclusion is distinct from the janitor's TTL lease. All movers use
# transfer's atomic mkdir; a crashed owner's kept request is left for inspection,
# never guessed — only a lock holding nothing but a dead pid is freed, by
# worktree-autoclean (fleet_worktree_space.py transition-stale).
fleet_transition_lock_take() {
  local lock
  lock="$(fleet_rotate_lease_file "$1").transfer-lock" || return 1
  mkdir "$lock" 2>/dev/null || return 1
  printf '%s\n' "$$" > "$lock/pid"
}
fleet_transition_lock_drop() {
  local lock
  lock="$(fleet_rotate_lease_file "$1").transfer-lock" || return 1
  [ "$(cat "$lock/pid" 2>/dev/null)" = "$$" ] || return 0
  [ ! -e "$lock/request" ] || return 0
  rm -f "$lock/pid"; rmdir "$lock" 2>/dev/null || :
}

fleet_rotate_lease_drop() {   # $1=worktree dir
  local f; f="$(fleet_rotate_lease_file "${1:-}")" || return 1
  rm -f "$f" 2>/dev/null
  return 0
}

# exit 0 iff a lease on $1 exists and has not expired; prints "<age>s <note>".
# An unreadable/garbled stamp reads as epoch 0 ⇒ expired ⇒ NOT held: a lease file
# that cannot be understood must not park a worktree forever.
fleet_rotate_lease_held() {   # $1=worktree dir
  local f pid took ttl note now
  f="$(fleet_rotate_lease_file "${1:-}")" || return 1
  [ -f "$f" ] || return 1
  read -r pid took ttl note < "$f" 2>/dev/null
  case "${took:-}" in ''|*[!0-9]*) took=0 ;; esac
  case "${ttl:-}"  in ''|*[!0-9]*) ttl="${FLEET_ROTATE_LEASE_TTL:-900}" ;; esac
  now="$(date +%s 2>/dev/null || echo 0)"
  [ "$took" -gt 0 ] 2>/dev/null || return 1
  [ $((now - took)) -lt "$ttl" ] 2>/dev/null || return 1
  printf '%ss%s' "$((now - took))" "${note:+ $note}"
  return 0
}

fleet_reap_worktree_procs() {
  local dir="${1:-}" mode="${2:-kill}" grace="${3:-2}" minage="${4:-0}"
  [ -n "$dir" ] || { printf 'no worktree dir\n'; return 0; }
  dir="${dir%/}"
  # Never sweep a broad root — a bad caller must not turn this into a mass kill.
  case "$dir" in ""|/|/Users|/home|/tmp|/var|"$HOME") printf 'refused (broad root: %s)\n' "$dir"; return 0 ;; esac

  local pids p list="" tmuxpid="" livepids=""
  pids="$(_fleet_worktree_anchored_pids "$dir")"

  # Drop self, parent, pid≤1, the shared tmux server, and anything running UNDER a
  # live tmux pane → keep runnable.
  local self=$$ parent="${PPID:-0}"
  tmuxpid="$(fleet_tmux_server_pids)"
  # The pane-ancestry rail (issue #550). A process whose ancestry reaches a live
  # tmux server is a PANE's process — by definition not an orphan, whatever the
  # window's @issue binding reads at this instant. Without it the sweep is only as
  # correct as tmux's metadata: on 2026-09-11 an account rotation's close→resume
  # gap made a live worker's worktree look unbound, and this reaper killed all 15
  # of its processes — claude and the pane's shell included, so the window went
  # with them. An orphan proper (its window long gone) is reparented to init, has
  # no tmux ancestor, and is still reaped exactly as #151/#469 intend.
  #
  # The explicit reapers (dash ⌃x, the SessionEnd hook, the janitor's own prune
  # path) kill the WINDOW first, so by the time they get here the guard has nothing
  # to spare. Should one of them beat the kernel's reparenting by a moment, the cost
  # is a lingering orphan that the next hourly sweep takes — which is the deal
  # #469 already makes, and strictly cheaper than the reverse mistake.
  # shellcheck disable=SC2086
  [ -n "$pids" ] && livepids="$(fleet_pids_under_tmux $pids)"
  for p in $pids; do
    [ "$p" -gt 1 ] 2>/dev/null || continue
    [ "$p" = "$self" ] && continue
    [ "$p" = "$parent" ] && continue
    printf '%s\n' $tmuxpid | grep -qx "$p" && continue
    printf '%s\n' $livepids | grep -qx "$p" && continue
    # Age gate (issue #469): skip anything younger than $minage seconds — matcher
    # (1) greps argv, so a live session's transient command that merely names the
    # path would otherwise be caught by a recurring sweep. 0 = gate off.
    if [ "$minage" -gt 0 ] 2>/dev/null; then
      [ "$(fleet_proc_age "$p")" -ge "$minage" ] 2>/dev/null || continue
    fi
    list="$list $p"
  done
  list="${list# }"
  [ -n "$list" ] || { printf 'no orphan procs\n'; return 0; }

  if [ "$mode" = dry ]; then printf 'would reap:%s\n' " $list"; return 0; fi

  kill -TERM $list 2>/dev/null
  # brief grace, then SIGKILL survivors (a spinning orphan may ignore SIGTERM).
  local i=0; while [ "$i" -lt "$grace" ]; do sleep 1; i=$((i+1)); done
  local survivors=""
  for p in $list; do kill -0 "$p" 2>/dev/null && survivors="$survivors $p"; done
  [ -n "$survivors" ] && kill -KILL $survivors 2>/dev/null
  printf 'reaped:%s%s\n' " $list" "${survivors:+ (SIGKILL$survivors)}"
}

# ---- orphaned LISTENERS: the LAN leak (issue #1154) ----------------------------
# The reapers above find their targets THROUGH a worktree or a session scratchpad,
# and only at the moments a worktree is pruned or swept. A 2026-09-24 audit still
# found three agent-started `python3 -m http.server` orphans (PPID=1) bound to
# `*:<port>` — one serving the WHOLE scratchpad root /private/tmp/claude-<uid>
# (every session's scratch dir, to anyone on the LAN), one in a scratchpad whose
# window was long gone, one in a worktree built weeks earlier — plus four node dev
# servers on another host. Three shapes no worktree matcher can reach: a cwd that
# belongs to NO single session (the scratchpad root), a cwd whose worktree was
# already removed (lsof still reports the old path), and a KEPT worktree whose
# process outlived its window by weeks.
#
# So this half asks the question from the other end: start from the sockets. A
# LISTEN socket is rare, cheap to enumerate (one lsof for this user), and the one
# kind of orphan that is not just waste but exposure.
#
# fleet_claude_tmp_roots — Claude Code's scratchpad roots (claude-<uid>), physical
# form, one per line. FLEET_CLAUDE_TMP_ROOT overrides (the selftest's sandbox).
fleet_claude_tmp_roots() {
  if [ -n "${FLEET_CLAUDE_TMP_ROOT:-}" ]; then
    printf '%s\n' "${FLEET_CLAUDE_TMP_ROOT%/}"; return 0
  fi
  local uid d r; uid="$(id -u 2>/dev/null)"; [ -n "$uid" ] || return 0
  for d in /tmp /private/tmp "${TMPDIR:-/tmp}"; do
    r="$(cd "${d%/}/claude-$uid" 2>/dev/null && pwd -P)" && printf '%s\n' "$r"
  done | sort -u
}

# fleet_listen_anchor <cwd> — is <cwd> a place only a fleet/Claude session puts a
# process? Prints "<kind>\t<key>", or nothing:
#   scratchroot  <root>        the claude-<uid> root ITSELF — no session owns it
#   session      <mangled>     inside one session's dir under that root; <mangled>
#                              is the worktree path with / turned to - (how Claude
#                              Code names it), the key a live pane is matched on
#   worktree     <dir>         inside a fleet worktree (`…-issue-N` / `…-scratch-N`,
#                              existing or already removed) or a .fleet-trash
#   home         ~/.claude     under the Claude/fleet config tree
# A path anywhere else (an operator's own project, launchd's `/`) prints nothing —
# this is never a machine-wide listener hunt.
fleet_listen_anchor() {
  local c="${1:-}" r rest
  c="${c% (deleted)}"   # Linux /proc spells a removed cwd this way
  [ -n "$c" ] || return 0
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    case "$c" in
      "$r") printf 'scratchroot\t%s\n' "$r"; return 0 ;;
      "$r"/*) rest="${c#"$r"/}"; printf 'session\t%s\n' "${rest%%/*}"; return 0 ;;
    esac
  done <<EOF
$(fleet_claude_tmp_roots)
EOF
  local wt
  wt="$(printf '%s' "$c" | awk -F/ '{
      out=""; for (i=2;i<=NF;i++) { out=out "/" $i
        if ($i ~ /-(issue|scratch)-[0-9]+$/ || $i == ".fleet-trash") { print out; exit } } }')"
  [ -n "$wt" ] && { printf 'worktree\t%s\n' "$wt"; return 0; }
  case "$c" in "$HOME/.claude"|"$HOME/.claude/"*) printf 'home\t%s\n' "$HOME/.claude" ;; esac
  return 0
}

# Legitimate fleet listeners that must never be counted or reaped: a tunnel.
# FLEET_LISTEN_EXEMPT_RE extends it.
FLEET_LISTEN_EXEMPT_RE_DEFAULT='cloudflared|tailscale'

# fleet_listen_rows — every TCP LISTEN socket this user owns, one row per PROCESS:
#   pid \t ppid \t age_s \t exposure \t addrs \t cwd \t argv
# exposure is the WORST of its sockets: lan (`*`, 0.0.0.0, [::], a LAN address)
# > tailnet (100.64/10, fd7a:115c:a1e0::/48 — tailscale's ranges, deliberate) >
# local (loopback). Three process-table reads, whatever the number of listeners.
fleet_listen_rows() {
  command -v lsof >/dev/null 2>&1 || return 0
  local me socks pids
  me="$(id -un 2>/dev/null)"; [ -n "$me" ] || return 0
  socks="$(lsof -nP -w -a -u "$me" -iTCP -sTCP:LISTEN -Fpn 2>/dev/null \
    | awk '/^p/{p=substr($0,2)} /^n/{print p "\t" substr($0,2)}')"
  [ -n "$socks" ] || return 0
  pids="$(printf '%s\n' "$socks" | cut -f1 | sort -un | paste -sd, -)"
  {
    printf '%s\n' "$socks" | sed 's/^/S\t/'
    lsof -w -a -p "$pids" -d cwd -Fpn 2>/dev/null \
      | awk '/^p/{p=substr($0,2)} /^n/{print "C\t" p "\t" substr($0,2)}'
    ps -o pid=,ppid=,etime=,command= -p "$pids" 2>/dev/null \
      | awk '{ a=""; for (i=4;i<=NF;i++) a=a (i>4?" ":"") $i
               print "P\t" $1 "\t" $2 "\t" $3 "\t" a }'
  } | awk -F'\t' '
    function cls(n,   a) {
      a = n; sub(/:[0-9]+$/, "", a)
      if (a ~ /^127\./ || a == "[::1]" || a == "localhost") return 1
      if (a ~ /^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\./ || a ~ /^\[fd7a:115c:a1e0:/) return 2
      return 3 }
    function secs(et,   f, n) {
      n = split(et, f, /[-:]/)
      if (n == 4) return f[1]*86400 + f[2]*3600 + f[3]*60 + f[4]
      if (n == 3) return f[1]*3600 + f[2]*60 + f[3]
      if (n == 2) return f[1]*60 + f[2]
      return 0 }
    $1 == "S" { c = cls($3); if (c > w[$2]) w[$2] = c
                ad[$2] = (ad[$2] == "" ? $3 : ad[$2] "," $3); next }
    $1 == "C" { cw[$2] = $3; next }
    $1 == "P" { pp[$2] = $3; ag[$2] = secs($4); av[$2] = $5; next }
    END { for (p in w) {
            if (!(p in pp)) continue          # exited between the reads
            e = (w[p] == 3 ? "lan" : (w[p] == 2 ? "tailnet" : "local"))
            printf "%s\t%s\t%d\t%s\t%s\t%s\t%s\n", p, pp[p], ag[p], e, ad[p], cw[p], av[p] } }' \
    | sort -n
}

# fleet_listen_fleet_rows — fleet_listen_rows narrowed to fleet-ANCHORED, non-exempt
# listeners, with the anchor appended: … \t argv \t kind \t key. The doctor's list.
fleet_listen_fleet_rows() {
  local re="$FLEET_LISTEN_EXEMPT_RE_DEFAULT${FLEET_LISTEN_EXEMPT_RE:+|$FLEET_LISTEN_EXEMPT_RE}"
  local pid ppid age exp addrs cwd cmdline anc
  fleet_listen_rows | while IFS="$(printf '\t')" read -r pid ppid age exp addrs cwd cmdline; do
    [ -n "$pid" ] || continue
    printf '%s' "$cmdline" | grep -Eq "$re" && continue
    anc="$(fleet_listen_anchor "$cwd")"; [ -n "$anc" ] || continue
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$pid" "$ppid" "$age" "$exp" "$addrs" "$cwd" "$cmdline" "$anc"
  done
}

# _fleet_pane_cwd_keys — for every process running under a live tmux pane, and
# every live `claude` anywhere (a session outside tmux still owns its scratchpad),
# its cwd (physical) AND that cwd mangled the way Claude Code names a session dir,
# one per line. The liveness question for a worktree/session anchor: "is some
# session still working there?" Only asked when there is a candidate, so the full
# cwd read is rare.
_fleet_pane_cwd_keys() {
  local tree; tree="$(fleet_ps pid=,ppid=,comm= 2>/dev/null | awk '
    { p=$1+0; par[p]=$2+0; c=$3; sub(/.*\//,"",c); if (c=="tmux"||c~/^tmux:/) srv[p]=1
      if (c=="claude" || $3 ~ /\/claude\/versions\//) cl[p]=1 }
    END { for (p in par) { if (cl[p]) { print p; continue }; q=p; h=0
            while (q>1 && h++<64) { if (srv[par[q]]) { print p; break }; q=par[q] } } }' \
    | paste -sd, -)"
  [ -n "$tree" ] || return 0
  lsof -w -a -p "$tree" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | sort -u \
    | while IFS= read -r c; do
        printf 'D\t%s\n' "$c"
        printf 'M\t%s\n' "$(fleet_mangle_path "$c")"
      done
}

# fleet_orphan_listeners <minage-secs> — the reap candidates: a fleet-anchored,
# non-exempt listener that has been up >= minage AND whose process tree is
# ORPHANED: walking up from it reaches init without passing a tmux server or a
# `claude` (a live pane / a live session outside tmux owns it), and the topmost
# process below init is itself fleet-anchored (so a server started from the
# operator's own terminal — Terminal.app sits below launchd with cwd `/` — is
# never taken). A worktree/session anchor is also spared while any live pane
# still has its cwd there. Rows: … \t kind \t key \t top (the pid to kill the tree of).
fleet_orphan_listeners() {
  local minage="${1:-0}" rows tops panes
  case "$minage" in ''|*[!0-9]*) minage=0 ;; esac
  rows="$(fleet_listen_fleet_rows | awk -F'\t' -v m="$minage" '$3+0 >= m')"
  [ -n "$rows" ] || return 0
  # top-below-init for each candidate, or "" when a tmux/claude ancestor owns it
  tops="$(fleet_ps pid=,ppid=,comm= 2>/dev/null | awk -v want="$(printf '%s\n' "$rows" | cut -f1 | tr '\n' ' ')" '
    { p=$1+0; par[p]=$2+0; c=$3; sub(/.*\//,"",c); cm[p]=c
      # the native build runs as …/claude/versions/<semver>, so its comm is a version
      if ($3 ~ /\/claude\/versions\//) cm[p]="claude" }
    END { n=split(want, w, / +/)
      for (i=1;i<=n;i++) { p=w[i]+0; if (p<=1) continue; q=p; h=0; top=""; owned=0
        while (q>1 && h++<64) {
          if (cm[q]=="tmux" || cm[q] ~ /^tmux:/ || cm[q]=="claude") { owned=1; break }
          if (!(q in par)) break
          if (par[q]==1) { top=q; break }
          q=par[q] }
        if (!owned && top!="") print p "\t" top } }')"
  [ -n "$tops" ] || return 0
  panes="$(_fleet_pane_cwd_keys)"
  local pid ppid age exp addrs cwd cmdline kind key top tcwd live
  printf '%s\n' "$rows" | while IFS="$(printf '\t')" read -r pid ppid age exp addrs cwd cmdline kind key; do
    top="$(printf '%s\n' "$tops" | awk -F'\t' -v p="$pid" '$1==p{print $2; exit}')"
    [ -n "$top" ] || continue
    if [ "$top" != "$pid" ]; then
      tcwd="$(lsof -w -a -p "$top" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -1)"
      [ -n "$(fleet_listen_anchor "$tcwd")" ] || continue
    fi
    live=0
    case "$kind" in
      worktree) printf '%s\n' "$panes" | awk -F'\t' -v k="$key" '
                  $1=="D" && ($2==k || index($2, k "/")==1) {f=1} END{exit !f}' && live=1 ;;
      session)  printf '%s\n' "$panes" | awk -F'\t' -v k="$key" '
                  $1=="M" && ($2==k || index($2, k "-")==1) {f=1} END{exit !f}' && live=1 ;;
    esac
    [ "$live" = 1 ] && continue
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$pid" "$ppid" "$age" "$exp" "$addrs" "$cwd" "$cmdline" "$kind" "$key" "$top"
  done
}

# fleet_reap_orphan_listeners [kill|dry] [minage-secs] — the periodic backstop
# (diskguard's tick). Kills each candidate's WHOLE tree from its top (an `npm run
# dev` wrapper and its node child go together). Prints one line per candidate:
# "reaped|would reap <pid> <exposure> <addrs> cwd=<cwd> age=<s>s top=<top>".
fleet_reap_orphan_listeners() {
  local mode="${1:-kill}" minage="${2:-0}" pid ppid age exp addrs cwd cmdline kind key top
  fleet_orphan_listeners "$minage" | while IFS="$(printf '\t')" read -r pid ppid age exp addrs cwd cmdline kind key top; do
    [ -n "$pid" ] || continue
    [ "$top" -gt 1 ] 2>/dev/null || continue
    [ "$top" = "$$" ] && continue
    if [ "$mode" = dry ]; then
      printf 'would reap %s %s %s cwd=%s age=%ss top=%s\n' "$pid" "$exp" "$addrs" "$cwd" "$age" "$top"
    else
      fleet_kill_tree "$top" 2 >/dev/null 2>&1
      printf 'reaped %s %s %s cwd=%s age=%ss top=%s\n' "$pid" "$exp" "$addrs" "$cwd" "$age" "$top"
    fi
  done
}

# ---- a closed window takes its process trees with it (issue #1298) ------------
# The reapers above all run at a worktree's REMOVAL or on a timer, so a tree a
# window started and abandoned — a disowned job, a Bash-tool `&`, the headless
# browser an MCP server forks — outlives the window as a PPID=1 orphan until a
# scan finds it. On 2026-10-03 three such browsers held ~50 GB for five days.
# So the close itself sweeps: tmux's window-unlinked / pane-exited hooks run
# bin/fleet-window-reap.sh, which kills every ORPHANED TREE that the window
# leaves with nobody working in its anchor.
#
# tmux cannot say which worktree the closed window had (window-unlinked expands
# its formats against the session's NEW current window, and pane-exited does not
# fire for kill-window), and macOS has no session id to follow (`ps -o sess` is
# 0). So the question is asked from the process table, with the same three
# guards memguard rule B and the listener reaper use:
#   1. the tree's top is a direct child of init (PPID=1), owned by this user —
#      a shell in Terminal.app or a launchd job's child is never a top;
#   2. the top's cwd is a fleet anchor of kind worktree or session
#      (fleet_listen_anchor: a `*-issue-N` / `*-scratch-N` worktree, even a
#      removed one, or one session's scratchpad dir) — never ~/.claude, never
#      the scratchpad root, never anywhere else on the machine;
#   3. NO live pane process and no live `claude` has its cwd in that anchor —
#      another window still in the worktree keeps every orphan there (a worker's
#      own `nohup … &` server is PPID=1 from birth and must live while it does).
# Plus: the top is not a tmux server and not an agent, no argv in its tree is exempt
# (the fleet's own detached teardown scripts — FLEET_WINDOW_REAP_EXEMPT_RE
# extends), and its worktree is not under a rotation lease (#550: a close→resume
# move leaves the worktree briefly windowless on purpose).
# FLEET_WINDOW_REAP_ROOT (selftests) narrows the sweep to tops whose cwd is under it.
FLEET_WINDOW_REAP_EXEMPT_RE_DEFAULT='/bin/(session-end-hook|dash-reap|fleet-[a-z0-9-]+|worktree-autoclean|tmux-[a-z0-9-]+)\.(sh|py)'

# _fleet_agent_cred_daemons — the fourth anchor (issue #1972, EPIC #1967 C5): a
# session launched through the credential proxy whose agent leaves a service behind
# (the adapter table's `daemon` column — Codex's `codex app-server`) runs in its own
# credential-free home, $FLEET_CONF_DIR/cred-proxy/<cred_home>/<sid>, and that
# service carries the session credential in its environment. An agent is never a
# tree top above, so this asks the daemon's own home instead (macOS: what it holds
# open there): a PPID=1 daemon of ours whose home is such a dir and whose session is
# over (the wrapper's revoke marked it `.revoked`, or no session record is left) is
# a candidate — kind `<agent>home` (codexhome), key the sid. A live session's daemon
# (record present, not revoked) is never one. Every agent the table gives a daemon
# AND a cred_home is swept the same way (T631, EPIC T580 C8); none ⇒ nothing.
# Same row shape as fleet_orphan_trees. FLEET_WINDOW_REAP_ROOT narrows it too.
_fleet_agent_cred_daemons() {
  local me st ag dm ch hd pid ppid uid et cmdline home sid age
  me="$(id -u 2>/dev/null)"; [ -n "$me" ] || return 0
  command -v fleet_agent_get >/dev/null 2>&1 || return 0
  st="${FLEET_CONF_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/claude-fleet}/cred-proxy"
  for ag in $FLEET_AGENTS; do
    dm=$(fleet_agent_get "$ag" daemon); ch=$(fleet_agent_get "$ag" cred_home)
    [ -n "$dm" ] && [ -n "$ch" ] && [ -d "$st/$ch" ] || continue
    hd="$st/$ch"
    fleet_ps pid=,ppid=,uid=,etime=,command= 2>/dev/null | awk -v me="$me" -v dm="$dm" -v ag="$ag" '
      $2 == 1 && $3 == me && index($0, dm) && index($0, ag) { print }' \
    | while read -r pid ppid uid et cmdline; do
        # Its home: the environment where the OS shows it (Linux), else a file it
        # holds open inside the session dir (macOS keeps another process's
        # environment to itself; the dir's own `tmp` — never linked — holds its socket).
        home=''
        if [ -r "/proc/$pid/environ" ]; then
          home="$(tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null | sed -n 's/^[A-Z_]*=//p' | grep -F "$hd/" | head -n 1)"
        fi
        if [ -z "$home" ] && command -v lsof >/dev/null 2>&1; then
          home="$(lsof -w -p "$pid" -Fn 2>/dev/null | sed -n 's/^n//p' | grep -F "$hd/" | head -n 1)"
        fi
        case "$home" in "$hd/"*) ;; *) continue ;; esac
        sid="${home#"$hd/"}"; sid="${sid%%/*}"
        [ -n "$sid" ] || continue
        if [ -n "${FLEET_WINDOW_REAP_ROOT:-}" ]; then
          case "$home" in "$FLEET_WINDOW_REAP_ROOT"|"$FLEET_WINDOW_REAP_ROOT"/*) ;; *) continue ;; esac
        fi
        [ -e "$hd/$sid/.revoked" ] || [ ! -e "$st/sessions/$sid" ] || continue
        age="$(printf '%s' "$et" | awk -F'[-:]' '{ if (NF==4) print $1*86400+$2*3600+$3*60+$4
          else if (NF==3) print $1*3600+$2*60+$3; else if (NF==2) print $1*60+$2; else print 0 }')"
        printf '%s\t%s\t%shome\t%s\t%s\t%s\n' "$pid" "$age" "$ag" "$sid" "$home" "$cmdline"
      done
  done
}

# fleet_orphan_trees — the candidates, one row per tree:
#   top \t age_s \t kind \t key \t cwd \t argv
fleet_orphan_trees() {
  local me tops cwds
  me="$(id -u 2>/dev/null)"; [ -n "$me" ] || return 0
  _fleet_agent_cred_daemons
  command -v lsof >/dev/null 2>&1 || return 0
  local re="$FLEET_LISTEN_EXEMPT_RE_DEFAULT|$FLEET_WINDOW_REAP_EXEMPT_RE_DEFAULT${FLEET_WINDOW_REAP_EXEMPT_RE:+|$FLEET_WINDOW_REAP_EXEMPT_RE}"
  # PPID=1 tops of ours that are neither a tmux server nor an agent, and whose
  # tree holds no exempt argv anywhere (an exempt server under a wrapper shell is
  # still exempt).
  tops="$(fleet_ps pid=,ppid=,uid=,etime=,command= 2>/dev/null | awk -v me="$me" -v self="$$" -v re="$re" '
    function secs(et,   f, n) {
      n = split(et, f, /[-:]/)
      if (n == 4) return f[1]*86400 + f[2]*3600 + f[3]*60 + f[4]
      if (n == 3) return f[1]*3600 + f[2]*60 + f[3]
      if (n == 2) return f[1]*60 + f[2]
      return 0 }
    { p = $1 + 0; par[p] = $2 + 0
      a = ""; for (i = 5; i <= NF; i++) a = a (i > 5 ? " " : "") $i
      if (a ~ re) ex[p] = 1
      if ($2 != 1 || $3 != me || p == self) next
      b = $5; sub(/.*\//, "", b)
      if (b == "tmux" || b ~ /^tmux:/ || b == "claude" || b == "codex" || $5 ~ /\/claude\/versions\//) next
      if (b == "node" && ($6 ~ /claude-code|\/codex/)) next
      top[p] = 1; ag[p] = secs($4); av[p] = a; ids[++n] = p }
    END {
      for (p in ex) { q = p; h = 0
        while (q > 1 && h++ < 64) { if (q in top) { bad[q] = 1; break }; if (!(q in par)) break; q = par[q] } }
      for (i = 1; i <= n; i++) { p = ids[i]; if (!(p in bad)) printf "%d\t%d\t%s\n", p, ag[p], av[p] } }')"
  [ -n "$tops" ] || return 0
  cwds="$(lsof -w -a -p "$(printf '%s\n' "$tops" | cut -f1 | paste -sd, -)" -d cwd -Fpn 2>/dev/null \
    | awk '/^p/{p=substr($0,2)} /^n/{print p "\t" substr($0,2)}')"
  [ -n "$cwds" ] || return 0
  local pid age cmdline cwd anc kind key rows="" panes="" live roots
  # A login carries hundreds of PPID=1 processes (every launchd agent), so the
  # cheap shape test runs once in awk and only its few survivors pay for
  # fleet_listen_anchor's exact verdict.
  roots="$(fleet_claude_tmp_roots | paste -sd' ' -)"
  while IFS="$(printf '\t')" read -r pid age cwd cmdline; do
    [ -n "$pid" ] || continue
    anc="$(fleet_listen_anchor "$cwd")"
    kind="${anc%%	*}"; key="${anc#*	}"
    case "$kind" in worktree|session) ;; *) continue ;; esac
    rows="$rows$pid	$age	$kind	$key	$cwd	$cmdline
"
  done <<EOT
$({ printf '%s\n' "$cwds" | sed 's/^/C\t/'; printf '%s\n' "$tops" | sed 's/^/T\t/'; } \
  | awk -F'\t' -v roots="$roots" -v only="${FLEET_WINDOW_REAP_ROOT:-}" '
      BEGIN { nr = split(roots, R, / +/) }
      function shaped(c,   i) {
        if (only != "" && c != only && index(c, only "/") != 1) return 0
        for (i = 1; i <= nr; i++) if (R[i] != "" && (c == R[i] "" || index(c, R[i] "/") == 1)) return 1
        return (c ~ /-(issue|scratch)-[0-9]+(\/|$)/ || c ~ /\/\.fleet-trash(\/|$)/) }
      $1 == "C" { cw[$2] = $3; next }
      $1 == "T" && ($2 in cw) && shaped(cw[$2]) { print $2 "\t" $3 "\t" cw[$2] "\t" $4 }')
EOT
  [ -n "$rows" ] || return 0
  panes="$(_fleet_pane_cwd_keys)"
  printf '%s' "$rows" | while IFS="$(printf '\t')" read -r pid age kind key cwd cmdline; do
    [ -n "$pid" ] || continue
    live=0
    case "$kind" in
      worktree) printf '%s\n' "$panes" | awk -F'\t' -v k="$key" '
                  $1=="D" && ($2==k || index($2, k "/")==1) {f=1} END{exit !f}' && live=1
                [ "$live" = 0 ] && fleet_rotate_lease_held "$key" >/dev/null 2>&1 && live=1 ;;
      session)  printf '%s\n' "$panes" | awk -F'\t' -v k="$key" '
                  $1=="M" && ($2==k || index($2, k "-")==1) {f=1} END{exit !f}' && live=1 ;;
    esac
    [ "$live" = 1 ] && continue
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$pid" "$age" "$kind" "$key" "$cwd" "$cmdline"
  done
}

# fleet_reap_orphan_trees [kill|dry] [grace] [minage] — kill each candidate's WHOLE
# tree from its top (fleet_kill_tree: TERM, grace, KILL, re-enumerated). One line
# each: "reaped|would reap <top> <kind> cwd=<cwd> age=<s>s argv=<argv>". [minage]
# (seconds, default 0) spares a younger top — the timed backstop's gate (#4360).
fleet_reap_orphan_trees() {
  local mode="${1:-kill}" grace="${2:-2}" minage="${3:-0}" top age kind key cwd cmdline verb=reaped
  [ "$mode" = dry ] && verb='would reap'
  case "$minage" in ''|*[!0-9]*) minage=0 ;; esac
  fleet_orphan_trees | while IFS="$(printf '\t')" read -r top age kind key cwd cmdline; do
    [ "$top" -gt 1 ] 2>/dev/null || continue
    [ "$top" = "$$" ] && continue
    [ "${age:-0}" -ge "$minage" ] 2>/dev/null || continue
    [ "$mode" = dry ] || fleet_kill_tree "$top" "$grace" >/dev/null 2>&1
    printf '%s %s %s cwd=%s age=%ss argv=%.160s\n' "$verb" "$top" "$kind" "$cwd" "$age" "$cmdline"
  done
}

# ---- a ghost pane: a closed window tmux never freed (a managed Mac, 2026-12-23) --------
# tmux frees a window only when its last reference goes. A notification queued for
# it holds one, and a notification runs only when tmux's GLOBAL queue gets to it —
# so on a server whose global queue is stuck (a conf-time `run-shell` that never
# returns: fleet-human-menu.sh's sweep, before it was bounded) every closed window
# stays alive UNLINKED: no session lists it, its pane's pty stays open, the pane's
# process group never gets SIGHUP, and the agent tree lives on as a child of the
# tmux server (78 such panes, 35 live agents, 21.7 GB on one 16 GB Mac). Nothing
# else sees them: fleet_orphan_trees takes PPID=1 tops only, and every count reads
# tmux's window list. tmux 3.8 frees such a window anyway; the reaper is the
# backstop for any version, and for whatever else leaves a pane unlinked.
#
# A ghost = a pane id that RESOLVES on a fleet socket (`#{pane_id}` echoes the id
# asked for — display-message on a missing pane prints empty fields and exits 0)
# with an empty `#{session_name}`, seen twice ≥ 1 s apart with the same pane pid
# (a window mid break-pane / move-window is unlinked for an instant only). Pane ids
# are never listed for an unlinked window, so they are PROBED, in batches of
# display-message joined by `;`, from %0 to 32 past the highest id seen.
_FLEET_GHOST_FMT='#{pane_id}	#{session_name}	#{pane_pid}	#{pid}	#{window_id}	#{window_name}'

# _fleet_ghost_probe <-L|-S> <socket> <id>… → the ghost rows among those ids:
#   pane_id \t pane_pid \t server_pid \t window_id \t window_name
# (positional only: fleet-lib is read by sh too — no arrays)
_fleet_ghost_probe() {
  local f="$1" k="$2" id n=0
  shift 2
  [ "$#" -gt 0 ] || return 0
  for id; do
    if [ "$n" = 0 ]; then set -- "$@" display-message -p -t "%$id" "$_FLEET_GHOST_FMT"
    else set -- "$@" ';' display-message -p -t "%$id" "$_FLEET_GHOST_FMT"; fi
    n=$((n + 1))
  done
  shift "$n"
  fleet_timebox 10 tmux "$f" "$k" "$@" 2>/dev/null \
    | awk -F'\t' '$1 ~ /^%[0-9]+$/ && $2 == "" && $3 ~ /^[0-9]+$/ { print $1 "\t" $3 "\t" $4 "\t" $5 "\t" $6 }'
}

# fleet_ghost_panes <-L|-S> <socket> — this server's ghost panes, confirmed
# (rows as _fleet_ghost_probe).
fleet_ghost_panes() {
  local max id hi lo ids first again row
  max=$(fleet_timebox 10 tmux "$1" "$2" list-panes -a -F '#{pane_id}' 2>/dev/null \
    | tr -d '%' | awk '$1 ~ /^[0-9]+$/ && $1 + 0 > m { m = $1 + 0 } END { print m + 0 }')
  [ -n "$max" ] || return 0
  first=''; lo=0; hi=$((max + 32))
  while [ "$lo" -le "$hi" ]; do
    ids=''; id=$lo
    while [ "$id" -le "$hi" ] && [ "$id" -lt $((lo + 128)) ]; do ids="$ids $id"; id=$((id + 1)); done
    # shellcheck disable=SC2086
    row=$(_fleet_ghost_probe "$1" "$2" $ids)
    if [ -n "$row" ]; then
      first="$first$row
"
      # a ghost above every linked pane: look 32 past it too
      id=$(printf '%s\n' "$row" | tr -d '%' | awk -F'\t' '$1 + 0 > m { m = $1 + 0 } END { print m + 0 }')
      [ $((id + 32)) -gt "$hi" ] && hi=$((id + 32))
    fi
    lo=$((lo + 128))
  done
  [ -n "$first" ] || return 0
  sleep "${FLEET_GHOST_CONFIRM_SECS:-1}"
  # shellcheck disable=SC2046
  again=$(_fleet_ghost_probe "$1" "$2" $(printf '%s' "$first" | cut -f1 | tr -d '%'))
  printf '%s' "$first" | while IFS="$(printf '\t')" read -r id pp sp wid wname; do
    [ -n "$id" ] || continue
    printf '%s\n' "$again" | awk -F'\t' -v i="$id" -v p="$pp" '$1 == i && $2 == p { f = 1 } END { exit !f }' \
      && printf '%s\t%s\t%s\t%s\t%s\n' "$id" "$pp" "$sp" "$wid" "$wname"
  done
}

# _fleet_ghost_servers — `-L <label>` / `-S <path>` per line: every fleet socket of
# this login. FLEET_GHOST_SOCKETS (paths, space-separated) replaces the list — a
# selftest's private servers; a sweep narrowed by FLEET_WINDOW_REAP_ROOT (a
# selftest) without it looks at no server at all, never the login's fleets.
_fleet_ghost_servers() {
  local s
  if [ -n "${FLEET_GHOST_SOCKETS:-}" ]; then
    for s in $FLEET_GHOST_SOCKETS; do printf -- '-S\t%s\n' "$s"; done
    return 0
  fi
  [ -z "${FLEET_WINDOW_REAP_ROOT:-}" ] || return 0
  fleet_sockets 2>/dev/null | while IFS= read -r s; do
    [ -n "$s" ] && printf -- '-L\t%s\n' "$(fleet_socket "$s")"
  done
}

# fleet_reap_ghost_panes [kill|dry] — close every ghost pane of this login's fleet
# servers: SIGHUP to the pane root's process group (what tmux would have sent when
# the pty closed — the wrapper, the relay, the agent and its MCP servers exit on
# it), then TERM / KILL for what is left of the tree read BEFORE the hangup (each
# pid checked against its start time, so a reused pid is never hit). Only a root
# that is still a CHILD of that tmux server and this login's own is touched.
# One line each: "reaped|would reap ghost <pane> <window> server=<sock> root=<pid>
# procs=<n> left=<n> name=<window name>". FLEET_GHOST_REAP=0 turns it off.
fleet_reap_ghost_panes() {
  local mode="${1:-kill}" verb='reaped ghost' me flag sock id pp sp wid wname info ppid uid pgid tree snap left n i
  [ "${FLEET_GHOST_REAP:-1}" = 0 ] && return 0
  [ "$mode" = dry ] && verb='would reap ghost'
  me=$(id -u 2>/dev/null); [ -n "$me" ] || return 0
  _fleet_ghost_servers | while IFS="$(printf '\t')" read -r flag sock; do
    [ -n "$sock" ] || continue
    fleet_ghost_panes "$flag" "$sock" | while IFS="$(printf '\t')" read -r id pp sp wid wname; do
      case "$pp" in ''|*[!0-9]*) continue ;; esac
      [ "$pp" -gt 1 ] && [ "$pp" != "$$" ] || continue
      info=$(ps -o ppid=,uid=,pgid= -p "$pp" 2>/dev/null) || continue
      read -r ppid uid pgid <<EOT
$info
EOT
      [ "$ppid" = "$sp" ] && [ "$uid" = "$me" ] || continue
      [ "$pgid" = "$pp" ] || pgid=''
      tree=$(_fleet_proc_tree "$pp" "$pgid" | tr '\n' ' ')
      n=$(printf '%s\n' $tree | grep -c .)
      left=0
      if [ "$mode" != dry ]; then
        # shellcheck disable=SC2086
        snap=$(ps -o pid=,lstart= -p "$(printf '%s' "$tree" | tr ' ' ',' | sed 's/,$//')" 2>/dev/null)
        if [ -n "$pgid" ]; then kill -HUP -- "-$pgid" 2>/dev/null; else kill -HUP "$pp" 2>/dev/null; fi
        i=0
        while [ "$i" -lt "${FLEET_GHOST_HUP_SECS:-5}" ]; do
          _fleet_ghost_alive "$snap" >/dev/null || break
          sleep 1; i=$((i + 1))
        done
        left=$(_fleet_ghost_alive "$snap" | grep -c .)
        if [ "$left" -gt 0 ]; then
          # shellcheck disable=SC2046
          kill -TERM $(_fleet_ghost_alive "$snap") 2>/dev/null; sleep 2
          # shellcheck disable=SC2046
          kill -KILL $(_fleet_ghost_alive "$snap") 2>/dev/null
        fi
      fi
      printf '%s %s %s server=%s root=%s procs=%s left=%s name=%.80s\n' \
        "$verb" "$id" "$wid" "$sock" "$pp" "$n" "$left" "$wname"
    done
  done
}

# _fleet_ghost_alive <`ps -o pid=,lstart=` snapshot> — the snapshot's pids still
# running AS THE SAME PROCESS (same start time); rc 1 when none is.
_fleet_ghost_alive() {
  local snap="$1" pid st now any=1
  [ -n "$snap" ] || return 1
  while read -r pid st; do
    [ -n "$pid" ] || continue
    now=$(ps -o lstart= -p "$pid" 2>/dev/null) || continue
    # ps pads lstart; read trimmed the snapshot's: compare the words
    # shellcheck disable=SC2086
    now=$(printf '%s ' $now); st=$(printf '%s ' $st)
    [ "$now" = "$st" ] || continue
    printf '%s\n' "$pid"; any=0
  done <<EOT
$snap
EOT
  return "$any"
}

# fleet_reap_worktree_listeners <dir> [wait-secs] — TEARDOWN half (issue #1154):
# called right after a worker's window is closed on a path that KEEPS its worktree
# (dirty/unmerged), where fleet_reap_worktree_procs does not run. Kills only the
# LISTENERS anchored to <dir> or its session scratchpad — the exposure — and leaves
# every other process to the kept-worktree sweep's age-gated judgement. A listener
# still under a tmux pane is spared as ever (#550); since the window was JUST
# killed, its tree may not have reparented yet, so this waits up to [wait] seconds
# (default 5) for that before giving up — the diskguard sweep is the backstop.
fleet_reap_worktree_listeners() {
  local dir="${1:-}" wait="${2:-5}" anchored lpids cand live i=0 p out=""
  [ -n "$dir" ] || return 0
  case "$wait" in ''|*[!0-9]*) wait=5 ;; esac
  while :; do
    anchored="$(_fleet_worktree_anchored_pids "$dir")"
    [ -n "$anchored" ] || break
    lpids="$(fleet_listen_rows | cut -f1)"
    cand="$(printf '%s\n' $anchored $lpids | sort -n | uniq -d)"
    [ -n "$cand" ] || break
    # shellcheck disable=SC2086
    live="$(fleet_pids_under_tmux $cand)"
    cand="$(printf '%s\n' $cand $live $live | sort -n | uniq -u)"
    for p in $cand; do
      [ "$p" -gt 1 ] 2>/dev/null || continue
      [ "$p" = "$$" ] && continue
      fleet_kill_tree "$p" 2 >/dev/null 2>&1; out="$out $p"
    done
    [ -n "$live" ] && [ "$i" -lt "$wait" ] || break
    i=$((i+1)); sleep 1
  done
  [ -n "$out" ] && printf 'reaped listeners:%s\n' "$out"
  return 0
}

# ---- memory: the readings memguard acts on (issue #1292, EPIC #1291) -----------
# 2026-10-03 the Mac mini froze and rebooted with every session on it: one `git`
# went from nothing to ~40 GB in about two seconds, beside three headless-browser
# orphans that had been holding ~50 GB for five days without anyone knowing.
# Nothing here watched memory at all. These are the shared READINGS — the
# watchdog (bin/fleet-memguard.sh), the doctor's memory line and the admission
# gate all ask the same three questions through them, so they cannot disagree.

# ---- the machine's ONE reading (issue #3546, EPIC #3500 C1) ---------------------
# A node whose daemon runs the machine-level work ONCE publishes what every login
# would otherwise probe for itself — memory pressure, total memory, load per core —
# as cluster/machine.json, every 15 s (bin/fleet-machine-tasks.py tick, the node
# daemon's `machine-reading` task; conf/node-tasks.tsv is the table of which loop
# is the machine's and which a login's). A login with FLEET_MACHINE_TASKS=off
# (install-apply writes it for a login the node daemon manages) reads it here
# instead of probing: a copy pushed into its own $FLEET_CONF_DIR/cluster/ first,
# else the machine's $FLEET_NODE_STATE/cluster/machine.json (root's state dir, the
# same trust fleet_node_manages gives accounts.json there). Older than
# FLEET_MACHINE_READING_SECS (60), an empty value, or no file ⇒ rc 1 and the probe
# runs here as before. Switch unset ⇒ byte for byte as before. No fork with a
# bash that has EPOCHSECONDS (one `date` on bash 3.2): never dearer than the probe
# it stands in for. BREAK-IT per-login-machine-loops.
fleet_machine_reading() {   # <key> → its value; rc 1 = no reading to use
  _fleet_machine_reading_v "$1" || return 1
  printf '%s\n' "$_fleet_mr"
}
# _fleet_machine_reading_v <key> → _fleet_mr, same rc: the reading in a variable,
# for the capacity read — every `$(fleet_machine_reading …)` is a process, and a
# managed login asks five of them a read.
_fleet_machine_reading_v() {
  _fleet_mr=''
  [ "${FLEET_MACHINE_TASKS:-}" = off ] || return 1
  local f ln ts='' v='' max now
  f="$FLEET_CONF_DIR/cluster/machine.json"
  [ -f "$f" ] || f="${FLEET_NODE_STATE:-/var/db/fleet-node}/cluster/machine.json"
  [ -f "$f" ] || return 1
  while IFS= read -r ln; do
    case "$ln" in
      '"ts": '*) ts="${ln#\"ts\": }"; ts="${ts%,}" ;;
      "\"$1\": \""*) v="${ln#*: \"}"; v="${v%,}"; v="${v%\"}" ;;
    esac
  done < "$f"
  case "$ts" in ''|*[!0-9]*) return 1 ;; esac
  [ -n "$v" ] || return 1
  max="${FLEET_MACHINE_READING_SECS:-60}"; case "$max" in ''|*[!0-9]*) max=60 ;; esac
  now="${EPOCHSECONDS:-}"; [ -n "$now" ] || now=$(date +%s)
  [ $((now - ts)) -le "$max" ] && [ $((ts - now)) -le "$max" ] || return 1
  _fleet_mr=$v
}

# _fleet_cgroup_mem_v → _fleet_cgm_probe (a fleet_mem_probe line) + _fleet_cgm_total
# (MB), rc 0; rc 1 = not a person's pod, or its cgroup has no memory limit. A
# person's pod (FLEET_USER_POD=1, issue #5789) is held to its fleet container's
# memory.max, not the node's RAM — /proc/meminfo there is the k3s node's (11.5/15
# GiB free while the container sat at 2.4/3 GiB), and fleet-ops' reading is
# metrics-server's working set, which counts active page cache as used. So the
# pod reads its OWN cgroup v2 files: used = memory.current − (active_file +
# inactive_file) from memory.stat — page cache the kernel reclaims before it
# OOM-kills anything, the cgroup's analogue of MemAvailable (a freshly unpacked
# moved transcript put 2 GiB of cache on a pod whose processes used 373 MB).
# No process: `read` only. FLEET_MEM_CGROUP_DIR (a seam) names the cgroup dir.
_fleet_cgroup_mem_v() {
  _fleet_cgm_probe=''; _fleet_cgm_total=''
  [ "${FLEET_USER_POD:-}" = 1 ] || return 1
  local d="${FLEET_MEM_CGROUP_DIR:-/sys/fs/cgroup}" mx='' cur='' k v act=0 inact=0 used avail pct lvl
  [ -r "$d/memory.max" ] && [ -r "$d/memory.current" ] || return 1
  read -r mx < "$d/memory.max" 2>/dev/null || :
  read -r cur < "$d/memory.current" 2>/dev/null || :
  case "$mx" in ''|*[!0-9]*) return 1 ;; esac
  case "$cur" in ''|*[!0-9]*) return 1 ;; esac
  [ "$mx" -gt 0 ] || return 1
  if [ -r "$d/memory.stat" ]; then
    while read -r k v; do
      case "$v" in ''|*[!0-9]*) continue ;; esac
      case "$k" in active_file) act=$v ;; inactive_file) inact=$v ;; esac
    done < "$d/memory.stat"
  fi
  used=$(( cur - act - inact )); [ "$used" -lt 0 ] && used=0
  avail=$(( mx - used )); [ "$avail" -lt 0 ] && avail=0
  pct=$(( avail * 100 / mx ))
  if [ "$pct" -lt 5 ]; then lvl=4; elif [ "$pct" -lt 15 ]; then lvl=2; else lvl=1; fi
  _fleet_cgm_probe="$lvl $pct 0 0"
  _fleet_cgm_total=$(( mx / 1048576 ))
}

# fleet_mem_probe — the machine's memory pressure, ONE line, space-separated:
#   <level> <avail_pct> <compressor_pct> <swap_used_mb>
# level uses the kernel's own numbering (macOS kern.memorystatus_vm_pressure_level):
# 1 normal, 2 warn, 4 critical. On Linux it is derived from MemAvailable (<5% → 4,
# <15% → 2). FLEET_MEM_PROBE_CMD replaces the whole reading (a selftest stub:
# `echo 4 5 97 0`). Prints nothing when the machine will not say.
fleet_mem_probe() {
  if [ -n "${FLEET_MEM_PROBE_CMD:-}" ]; then
    sh -c "$FLEET_MEM_PROBE_CMD" 2>/dev/null | awk 'NF{print; exit}'; return 0
  fi
  if _fleet_cgroup_mem_v; then printf '%s\n' "$_fleet_cgm_probe"; return 0; fi
  fleet_machine_reading mem_probe && return 0
  if [ -r /proc/meminfo ]; then
    awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} /^SwapTotal:/{st=$2} /^SwapFree:/{sf=$2}
      END { if (t <= 0) exit; p = int(a * 100 / t); l = (p < 5 ? 4 : (p < 15 ? 2 : 1))
            printf "%d %d 0 %d\n", l, p, int((st - sf) / 1024) }' /proc/meminfo 2>/dev/null
    return 0
  fi
  command -v vm_stat >/dev/null 2>&1 || return 0
  { sysctl -n kern.memorystatus_vm_pressure_level hw.memsize vm.swapusage 2>/dev/null
    printf '%s\n' '--vm'; vm_stat 2>/dev/null; } | awk '
    function pages(s) { s = $NF; gsub(/[^0-9]/, "", s); return s + 0 }
    $0 == "--vm" { vm = 1; next }
    !vm { n++
          if (n == 1) lvl = $1 + 0
          else if (n == 2) mem = $1 + 0
          else if ($0 ~ /used = /) { u = $0; sub(/.*used = /, "", u); sub(/M.*/, "", u); sw = u + 0 }
          next }
    /page size of/ { ps = $0; sub(/.*page size of /, "", ps); ps += 0; next }
    /^Pages free:/ { fr = pages() } /^Pages inactive:/ { in_ = pages() }
    /^Pages speculative:/ { sp = pages() } /^Pages occupied by compressor:/ { co = pages() }
    END { if (mem <= 0 || ps <= 0) exit
          tp = mem / ps; if (lvl != 1 && lvl != 2 && lvl != 4) lvl = 1
          printf "%d %d %d %d\n", lvl, int((fr + in_ + sp) * 100 / tp), int(co * 100 / tp), int(sw) }'
}

# _fleet_mem_probe_v → _fleet_mp: fleet_mem_probe's line in a variable — no process
# when the machine's one reading answers, else the function itself, as ever.
_fleet_mem_probe_v() {
  if [ -z "${FLEET_MEM_PROBE_CMD:-}" ] && _fleet_cgroup_mem_v; then _fleet_mp=$_fleet_cgm_probe
  elif [ -z "${FLEET_MEM_PROBE_CMD:-}" ] && _fleet_machine_reading_v mem_probe; then _fleet_mp=$_fleet_mr
  else _fleet_mp=$(fleet_mem_probe 2>/dev/null); fi
}
# _fleet_mem_total_mb_v → _fleet_mt: fleet_mem_total_mb's, the same way.
_fleet_mem_total_mb_v() {
  case "${FLEET_MEM_TOTAL_MB:-}" in ''|*[!0-9]*) : ;; *) _fleet_mt=$FLEET_MEM_TOTAL_MB; return 0 ;; esac
  if _fleet_cgroup_mem_v; then _fleet_mt=$_fleet_cgm_total
  elif _fleet_machine_reading_v mem_total_mb; then _fleet_mt=$_fleet_mr
  else _fleet_mt=$(fleet_mem_total_mb 2>/dev/null); fi
}

# fleet_mem_total_mb — physical memory in MB (FLEET_MEM_TOTAL_MB overrides — a
# stub, or a host that wants its percentages taken of a smaller figure).
fleet_mem_total_mb() {
  case "${FLEET_MEM_TOTAL_MB:-}" in ''|*[!0-9]*) : ;; *) printf '%s\n' "$FLEET_MEM_TOTAL_MB"; return 0 ;; esac
  if _fleet_cgroup_mem_v; then printf '%s\n' "$_fleet_cgm_total"; return 0; fi
  fleet_machine_reading mem_total_mb && return 0
  if [ -r /proc/meminfo ]; then awk '/^MemTotal:/{printf "%d\n", $2/1024; exit}' /proc/meminfo; return 0; fi
  sysctl -n hw.memsize 2>/dev/null | awk 'NF{printf "%d\n", $1/1048576; exit}'
}

# fleet_proc_mem_rows — every process of THIS user, from ONE `ps` (cheap enough to
# run every 2s), one row each, sorted by RSS descending:
#   pid \t ppid \t rss_mb \t age_s \t class \t argv
# class answers "is this ours?" from the process tree alone, no lsof:
#   agent   a claude / codex session process itself (executable basename, the
#           native build's …/claude/versions/<semver>, or node running one) —
#           never killed by memguard's spike rule: losing a session is the outage
#   fleet   a DESCENDANT of an agent, or of a tmux server on a NAMED socket (`-L`
#           — every fleet runs on one, issue #159; an ad-hoc default-socket tmux
#           is not a fleet), so: a command some session started
#   orphan  reparented to init (PPID=1) and not an agent — ours only if its cwd is
#           a fleet anchor (fleet_listen_anchor); the caller decides, with lsof,
#           only for the rare row that crosses a line
#   other   everything else (the operator's own apps, launchd agents) — not ours
# FLEET_MEM_PS_CMD replaces the `ps` (a selftest stub); its output is
# `pid ppid uid rss_kb etime command…`, the shape `ps -Ao` prints below.
# _FLEET_PS_TABLE (never exported — one pass of one script sets it, see
# fleet-diskguard.sh ps_table) names a file holding that same `ps` output, taken
# once for several readers of one tick: a machine-wide `ps … command=` over ~2000
# processes is the expensive part, and every login ran it twice a minute.
fleet_proc_mem_rows() {
  local uid="${EUID:-}"   # bash's (and zsh's) own effective uid: what `id -u` prints
  [ -n "$uid" ] || uid="$(id -u 2>/dev/null)"
  { if [ -n "${FLEET_MEM_PS_CMD:-}" ]; then sh -c "$FLEET_MEM_PS_CMD" 2>/dev/null
    elif [ -n "${_FLEET_PS_TABLE:-}" ] && [ -r "$_FLEET_PS_TABLE" ]; then cat "$_FLEET_PS_TABLE" 2>/dev/null
    else fleet_ps pid=,ppid=,uid=,rss=,etime=,command= 2>/dev/null; fi; } | awk -v me="$uid" '
    function secs(et,   f, n) {
      n = split(et, f, /[-:]/)
      if (n == 4) return f[1]*86400 + f[2]*3600 + f[3]*60 + f[4]
      if (n == 3) return f[1]*3600 + f[2]*60 + f[3]
      if (n == 2) return f[1]*60 + f[2]
      return 0 }
    function base(s) { sub(/.*\//, "", s); return s }
    { if ($3 != me) next
      p = $1 + 0; par[p] = $2 + 0; rss[p] = int($4 / 1024); ag[p] = secs($5)
      a = ""; for (i = 6; i <= NF; i++) a = a (i > 6 ? " " : "") $i; av[p] = a
      b0 = base($6); b1 = base($7)
      agent[p] = (b0 == "claude" || b0 == "codex" || $6 ~ /\/claude\/versions\// \
                  || (b0 == "node" && ($7 ~ /claude-code|\/codex/ || b1 == "claude" || b1 == "codex")))
      srv[p] = ((b0 == "tmux" || b0 ~ /^tmux:/) && a ~ / -L /)
      ids[++n] = p }
    END {
      for (i = 1; i <= n; i++) { p = ids[i]
        if (agent[p]) c = "agent"
        else {
          c = ""; q = par[p]; h = 0
          while (q > 1 && h++ < 64) {
            if (agent[q] || srv[q]) { c = "fleet"; break }
            if (!(q in par)) break
            q = par[q] }
          if (c == "") c = (par[p] == 1 && !srv[p] ? "orphan" : "other") }
        printf "%d\t%d\t%d\t%d\t%s\t%s\n", p, par[p], rss[p], ag[p], c, av[p] } }' \
    | sort -t "$(printf '\t')" -k3,3nr
}

# fleet_files_probe / fleet_pty_probe — the two kernel tables that can run out
# under a big fleet and take the whole machine with them (issue #1293, EPIC #1291
# "④ handles / terminals exhausted"): ONE line `<used> <max>`, or nothing when the
# machine will not say. Files: macOS kern.num_files / kern.maxfiles; Linux
# /proc/sys/fs/file-nr (allocated − free, max). Ptys: macOS /dev/ttys* nodes /
# kern.tty.ptmx_max; Linux /dev/pts/N / /proc/sys/kernel/pty/max.
# FLEET_FILES_PROBE_CMD / FLEET_PTY_PROBE_CMD replace the reading (a selftest stub).
fleet_files_probe() {
  if [ -n "${FLEET_FILES_PROBE_CMD:-}" ]; then
    sh -c "$FLEET_FILES_PROBE_CMD" 2>/dev/null | awk 'NF{print; exit}'; return 0
  fi
  if [ -r /proc/sys/fs/file-nr ]; then
    awk 'NF >= 3 && $3 > 0 { printf "%d %d\n", $1 - $2, $3; exit }' /proc/sys/fs/file-nr 2>/dev/null
    return 0
  fi
  sysctl -n kern.num_files kern.maxfiles 2>/dev/null \
    | awk 'NF { v[++n] = $1 + 0 } END { if (n == 2 && v[2] > 0) printf "%d %d\n", v[1], v[2] }'
}
fleet_pty_probe() {
  local n=0 max f
  if [ -n "${FLEET_PTY_PROBE_CMD:-}" ]; then
    sh -c "$FLEET_PTY_PROBE_CMD" 2>/dev/null | awk 'NF{print; exit}'; return 0
  fi
  if [ -r /proc/sys/kernel/pty/max ]; then
    max="$(cat /proc/sys/kernel/pty/max 2>/dev/null)"
    for f in /dev/pts/[0-9]*; do [ -e "$f" ] && n=$((n + 1)); done
  else
    max="$(sysctl -n kern.tty.ptmx_max 2>/dev/null)"
    for f in /dev/ttys[0-9]*; do [ -e "$f" ] && n=$((n + 1)); done
  fi
  case "$max" in ''|*[!0-9]*|0) return 0 ;; esac
  printf '%d %d\n' "$n" "$max"
}

# fleet_proc_cwd <pid> — the process's working directory, or nothing.
fleet_proc_cwd() {
  if [ -d "/proc/${1:-x}" ]; then readlink "/proc/$1/cwd" 2>/dev/null; return 0; fi
  command -v lsof >/dev/null 2>&1 || return 0
  lsof -w -a -p "${1:-0}" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -1
}

# fleet_is_fleet_proc <pid> — 0 iff <pid> is ours: an agent, a command an agent /
# fleet pane started, or an orphan whose cwd is a fleet anchor (a scratchpad, a
# `*-issue-N` / `*-scratch-N` worktree, ~/.claude). Never a machine-wide verdict.
fleet_is_fleet_proc() {
  local pid="${1:-}" cls
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  cls="$(fleet_proc_mem_rows | awk -F'\t' -v p="$pid" '$1 == p { print $5; exit }')"
  case "$cls" in
    agent|fleet) return 0 ;;
    orphan) [ -n "$(fleet_listen_anchor "$(fleet_proc_cwd "$pid")")" ] ;;
    *) return 1 ;;
  esac
}

# ---- machine metrics: the record a crash leaves behind (issue #1294) ----------
# After the 2026-10-03 reboot the system's own reports said WHAT died, but there
# was no curve of the minutes before it — memory, files, ptys, which of our
# processes were growing — so the cause had to be inferred. The diskguard tick
# appends one row a minute; memguard one every 10s while pressure is ≥ warn, so
# the run-up to a freeze has resolution. One file a day, kept FLEET_METRICS_KEEP_DAYS
# (7). Columns are named in the file's header comment and only ever APPENDED to,
# so a reader written against today's file keeps working on tomorrow's.
FLEET_METRICS_COLS='ts	load1	cores	pressure	avail_pct	compressor_pct	swap_mb	num_files	ptys	claude_procs	top_rss	src'

fleet_machine_dir() { printf '%s/machine\n' "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}"; }

# fleet_metrics_row [src] — one TSV row (no newline handling beyond the trailing \n).
# Every reading is best-effort: an unreadable one is `-`, never a missing column.
fleet_metrics_row() {
  local src="${1:-diskguard}" load cores mem nf pty=0 cl top t
  load="$({ sysctl -n vm.loadavg 2>/dev/null || cat /proc/loadavg 2>/dev/null; } | tr -d '{}' | awk 'NF{print $1+0; exit}')"
  cores="$({ sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null; } | awk 'NF{print $1+0; exit}')"
  mem="$(fleet_mem_probe)"; [ -n "$mem" ] || mem='- - - -'
  nf="$({ sysctl -n kern.num_files 2>/dev/null || awk '{print $1}' /proc/sys/fs/file-nr 2>/dev/null; } | awk 'NF{print $1+0; exit}')"
  for t in /dev/pts/[0-9]* /dev/ttys[0-9]*; do [ -e "$t" ] && pty=$((pty + 1)); done
  # the tick's one table when it has one (_FLEET_PS_TABLE: its argv[0] is column 6)
  if [ -n "${_FLEET_PS_TABLE:-}" ] && [ -r "$_FLEET_PS_TABLE" ]; then
    cl="$(awk '{ n = $6; sub(/.*\//, "", n); if (n == "claude" || $6 ~ /\/claude\/versions\//) c++ } END { print c+0 }' "$_FLEET_PS_TABLE" 2>/dev/null)"
  else
    cl="$(fleet_ps comm= 2>/dev/null | awk '{ n = $0; sub(/.*\//, "", n); if (n == "claude" || $0 ~ /\/claude\/versions\//) c++ } END { print c+0 }')"
  fi
  # the three largest of OUR processes (fleet_proc_mem_rows is RSS-sorted) as name:MB
  top="$(fleet_proc_mem_rows | awk -F'\t' '$5 != "other" { split($6, w, " "); n = w[1]; sub(/.*\//, "", n)
      gsub(/[^A-Za-z0-9._+-]/, "", n); if (n == "") n = "?"; o = o (k++ ? "," : "") n ":" $3; if (k == 3) exit }
      END { print (o == "" ? "-" : o) }')"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "${load:--}" "${cores:--}" \
    "$(printf '%s' "$mem" | tr ' ' '\t')" "${nf:--}" "${pty:--}" "${cl:--}" "${top:--}" "$src"
}

# fleet_metrics_append [src] — append a row to today's metrics-YYYYMMDD.tsv (header
# on a new file) and drop files past the retention. Never fails the caller.
fleet_metrics_append() {
  local d f keep cut old
  d="$(fleet_machine_dir)"; mkdir -p "$d" 2>/dev/null || return 0
  f="$d/metrics-$(date '+%Y%m%d').tsv"
  [ -s "$f" ] || printf '# fleet machine metrics (issue #1294) — columns only ever appended\n# %s\n' "$FLEET_METRICS_COLS" > "$f" 2>/dev/null
  fleet_metrics_row "${1:-diskguard}" >> "$f" 2>/dev/null
  keep="${FLEET_METRICS_KEEP_DAYS:-7}"; case "$keep" in ''|*[!0-9]*|0) keep=7 ;; esac
  cut="$(date -v-"${keep}"d '+%Y%m%d' 2>/dev/null || date -d "-$keep days" '+%Y%m%d' 2>/dev/null)"  # portable-ok: BSD/GNU both-ways
  [ -n "$cut" ] || return 0
  for old in "$d"/metrics-*.tsv; do
    [ -f "$old" ] || continue
    case "${old##*/metrics-}" in [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9].tsv) ;; *) continue ;; esac
    [ "${old##*/metrics-}" \< "$cut.tsv" ] && rm -f "$old" 2>/dev/null
  done
  return 0
}

# ---- retiring a worktree without paying for its bytes (issue #586) ------------
# `git worktree remove` deletes the tree SYNCHRONOUSLY, one unlink at a time. In a
# monorepo worktree that is 2.8 GB / 308k files of node_modules, and it measured
# ~0.4 files/s on a live machine: ONE teardown held the cleanup daemon for 67
# minutes on 54 seconds of CPU. That daemon is a single-process loop on
# `StartInterval=60`, so launchd will not start the next tick while the old one
# lives — and the reaping of THREE fleets stopped dead behind it: merged workers
# stayed on the dash holding their slots, and the base fast-forward (same script)
# stalled with master four commits behind, so new workers branched off a stale base.
# The second occurrence the same night was worse: the tick outlived its 300 s lease
# TTL, the next tick stole the lease and SIGTERMed it mid-unlink, leaving a
# half-deleted 359 MB orphan directory behind.
#
# So an UNATTENDED teardown never deletes a tree inline. It RENAMES it into a
# sibling `.fleet-trash/` — one `mv`, O(1), milliseconds regardless of file count —
# prunes git's admin entry so the worktree is gone from `git worktree list` at once,
# and leaves the bytes to fleet_trash_sweep, which runs under a wall-clock budget
# and can be interrupted at any point without consequence: what it does not finish
# is already OUT of the worktree list and out of everyone's way, and the next sweep
# picks it up.
#
# fleet_trash_dir <path> — the trash directory for a worktree: a `.fleet-trash`
# SIBLING of it. Sibling, not a fixed location, because a rename is only O(1) (and
# only atomic) within one filesystem, and a sibling shares one by construction.
# Fleet worktrees are siblings of the base checkout, so passing either the worktree
# or `$FLEET_MAIN` names the same trash — which is what lets the sweep find it.
fleet_trash_dir() {
  local d="${1:-}"
  [ -n "$d" ] || return 1
  d="${d%/}"
  printf '%s/.fleet-trash' "$(dirname "$d")"
}

# ---- worktree placement (issue #886) — the ONE exit for a new worktree's path ----
# Every code path that creates a worktree (issue spawn, scratch alloc, `cw`) asks
# these two functions where it goes, so moving the whole estate is one conf key,
# not three hand-built strings. Any NEW worktree-creating code must go through them.
#
# FLEET_WORKTREE_ROOT unset/empty (the default) ⇒ `<dirname main>/<basename main>-<slug>`,
# the historic sibling-of-the-base layout, byte for byte. Set ⇒
# `$FLEET_WORKTREE_ROOT/<basename main>-<slug>`: the BASENAME keeps its shape
# (`<main>-issue-N` / `<main>-scratch-N`), so everything that recognises a worktree
# by its basename — fleet_seat, fleet_scratch_key, the dash rows, the fold toggle —
# needs no change, and fleet_trash_dir (a sibling of the worktree) lands under the
# root on its own. The point of a root is a directory Spotlight skips: name it
# `*.noindex` (e.g. ~/projects/.fleet-worktrees.noindex) — fleet-doctor says so.
#
# fleet_worktree_root — the resolved root (a leading ~/ expanded, trailing / cut),
# or empty for the sibling layout.
fleet_worktree_root() {
  local r="${FLEET_WORKTREE_ROOT:-}"
  # shellcheck disable=SC2088  # a LITERAL ~ from a quoted conf value, expanded by hand
  case "$r" in
    '~')   r="$HOME" ;;
    '~/'*) r="$HOME/${r#\~/}" ;;
  esac
  while [ "${#r}" -gt 1 ] && [ "${r%/}" != "$r" ]; do r="${r%/}"; done
  printf '%s' "$r"
}

# fleet_worktree_dir <main> <slug> — the path a worktree for <slug> lives at.
#
# A shared root can hold two checkouts with the SAME basename — two hosted repos
# (issue #795: …/a/app and …/b/app both map to <root>/app-issue-12), or two
# fleets sharing one FLEET_WORKTREE_ROOT. The spawner reuses an existing dir, so
# the second repo's worker would open inside the FIRST repo's worktree. So when
# the plain path is a worktree of a DIFFERENT checkout, this main takes
# `<basename main>-r<cksum of main>-<slug>` instead, and keeps it for as long as
# that dir exists (a respawn finds its worktree again after the plain path frees
# up). The basename still ends `-issue-N` / `-scratch-N`, which is all any reader
# parses. A path that is free, or already this main's, is unchanged — so every
# fleet without a clash lays out exactly as before.
fleet_worktree_dir() {
  local main="${1:-}" slug="${2:-}" root dir alt
  [ -n "$main" ] && [ -n "$slug" ] || return 1
  root="$(fleet_worktree_root)"
  [ -n "$root" ] || root="$(dirname "$main")"
  dir="$root/$(basename "$main")-$slug"
  alt="$root/$(basename "$main")-r$(printf '%s' "${main%/}" | cksum | awk '{print $1}')-$slug"
  if [ -e "$alt" ] || { [ -e "$dir" ] && ! _fleet_wt_of "$dir" "$main"; }; then dir="$alt"; fi
  printf '%s\n' "$dir"
}

# _fleet_wt_of <dir> <main> — 0 unless <dir> is a git checkout/worktree whose
# common git dir is NOT <main>'s. A plain dir (no git) counts as <main>'s: that is
# the historic reuse, and nothing else can claim it.
_fleet_wt_of() {
  local a b
  [ -e "$1/.git" ] || return 0      # not a checkout/worktree root of its own
  a=$(cd "$1" 2>/dev/null && d=$(git rev-parse --git-common-dir 2>/dev/null) && cd "$d" 2>/dev/null && pwd -P) || return 0
  [ -n "$a" ] || return 0
  b=$(cd "$2" 2>/dev/null && d=$(git rev-parse --git-common-dir 2>/dev/null) && cd "$d" 2>/dev/null && pwd -P) || return 0
  [ "$a" = "$b" ]
}

# fleet_worktree_create <main> <slug> <base> [--reuse] [--branch <b>] — create the
# worktree for <slug> at fleet_worktree_dir, on a NEW branch (<slug>, or --branch
# for a name the slug had to flatten, e.g. `cw feat/x` → slug `feat-x`) off
# origin/<base>, falling back to the local <base>; an empty <base> = the checkout's
# HEAD. --reuse also accepts an EXISTING branch of that name (a respawn whose
# branch survived); without it, `-b` failing IS the answer — the scratch allocator
# relies on that as its serialization point. Creates the root on first use. Silent
# on both streams (under `run-shell -b` any stdout becomes an overlay over the
# dash, #401/#446); prints the worktree path on success, rc 1 on failure.
# What a new worktree gets beyond the checkout is fleet_worktree_setup's (#885).
fleet_worktree_create() {
  local main="" slug="" base="" br="" reuse=0 n=0 wt nco=''
  while [ $# -gt 0 ]; do
    case "$1" in
      --reuse)  reuse=1 ;;
      # --no-checkout (issue #2237): the worktree and its branch, no files and no
      # setup hook — fleet_worktree_fill does both later, while the agent starts.
      --no-checkout) nco=--no-checkout ;;
      --branch) br="${2:-}"; shift ;;
      *) n=$((n + 1)); case "$n" in 1) main="$1" ;; 2) slug="$1" ;; 3) base="$1" ;; esac ;;
    esac
    shift
  done
  [ -n "$main" ] && [ -n "$slug" ] || return 1
  [ -n "$br" ] || br="$slug"
  wt="$(fleet_worktree_dir "$main" "$slug")" || return 1
  mkdir -p "$(dirname "$wt")" 2>/dev/null
  # Always made without files: they come from fleet_worktree_populate (an APFS
  # clone of the base tree when it can, a plain checkout else).
  if [ -n "$base" ]; then
    git -C "$main" worktree add --no-checkout -b "$br" "$wt" "origin/$base" >/dev/null 2>&1 \
      || git -C "$main" worktree add --no-checkout -b "$br" "$wt" "$base" >/dev/null 2>&1 \
      || { [ "$reuse" = 1 ] && git -C "$main" worktree add --no-checkout "$wt" "$br" >/dev/null 2>&1; } \
      || return 1
  else
    git -C "$main" worktree add --no-checkout -b "$br" "$wt" >/dev/null 2>&1 \
      || { [ "$reuse" = 1 ] && git -C "$main" worktree add --no-checkout "$wt" "$br" >/dev/null 2>&1; } \
      || return 1
  fi
  if [ -z "$nco" ]; then
    fleet_worktree_populate "$main" "$wt" --hook || return 1
    fleet_worktree_setup "$main" "$wt"
  fi
  printf '%s\n' "$wt"
}

# fleet_worktree_populate <main> <wt> [--hook] — the files of a worktree made
# with `git worktree add --no-checkout` (its HEAD already the commit it wants):
# THE one way a fleet worktree's files arrive (APFS clones). With
# FLEET_WORKTREE_CLONE on (the default, 1) and a base tree of this checkout on
# the same APFS volume, bin/fleet_worktree_clone.py clones the base's files in
# (clonefile: blocks shared until written), hands git the base's index with the
# clones' stat data, and `git reset --hard` rewrites only what differs from HEAD
# — 2.5 s and a few MB for a 27k-file monorepo, against 11 s and 690 MB. The
# result is the checkout a plain `git worktree add` makes (same HEAD, index,
# files, modes, symlinks; nothing ignored). Anything else — the knob 0, not
# APFS, no base yet, sparse checkout, any failure — is the plain road
# (`git reset --hard`). Each run is one line in logs/worktree-clone.log
# (clone|plain + why + seconds), and a background base-refresh then brings the
# base to origin/<FLEET_BASE_BRANCH> (only changed files rewritten; the first
# one writes the whole tree once). --hook: run the post-checkout hook a plain
# `git worktree add` would have run. Silent; rc 1 only when the plain checkout
# failed too.
fleet_worktree_populate() {
  local main="${1:-}" wt="${2:-}" hook="${3:-}" root bin out rc=3 how t0 log
  [ -n "$main" ] && [ -d "$wt" ] || return 1
  t0=$(date +%s)
  root="$(fleet_worktree_root)"; [ -n "$root" ] || root="$(dirname "$main")"
  bin="${_FLEET_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)}"
  if [ "${FLEET_WORKTREE_CLONE:-1}" = 0 ]; then
    out="plain off (FLEET_WORKTREE_CLONE=0)"
  elif [ ! -f "$bin/fleet_worktree_clone.py" ]; then
    out="plain no helper"
  else
    out=$(python3 "$bin/fleet_worktree_clone.py" fill "$main" "$root" "$wt" 2>&1 </dev/null); rc=$?
  fi
  how=clone
  if [ "$rc" != 0 ]; then
    how=plain
    git -C "$wt" reset -q --hard >/dev/null 2>&1 </dev/null || how=failed
  fi
  log="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/logs/worktree-clone.log"
  mkdir -p "$(dirname "$log")" 2>/dev/null
  printf '%s %s %s %ss rc=%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$how" "$wt" \
    "$(( $(date +%s) - t0 ))" "$rc" "$(printf '%s' "$out" | tr '\n' ' ' | cut -c1-300)" >>"$log" 2>/dev/null
  [ "$how" = failed ] && return 1
  if [ "$hook" = --hook ]; then
    git -C "$wt" hook run --ignore-missing post-checkout -- \
      0000000000000000000000000000000000000000 "$(git -C "$wt" rev-parse HEAD 2>/dev/null)" 1 \
      </dev/null >/dev/null 2>&1
  fi
  if [ "${FLEET_WORKTREE_CLONE:-1}" != 0 ] && [ "${FLEET_WORKTREE_CLONE_BG:-1}" != 0 ] \
     && [ -f "$bin/fleet_worktree_clone.py" ]; then
    ( cd / && python3 "$bin/fleet_worktree_clone.py" base-refresh "$main" "$root" \
        "origin/${FLEET_BASE_BRANCH:-master},origin/HEAD,HEAD" 2>&1 \
        | sed "s|^|$(date -u +%Y-%m-%dT%H:%M:%SZ) base $main |" >>"$log" ) </dev/null >/dev/null 2>&1 &
  fi
  return 0
}

# fleet_worktree_boot <wt> — after fleet_worktree_create --no-checkout: check out
# only what an agent reads AS IT STARTS (issue #2237) — CLAUDE.md / AGENTS.md, the
# project's .claude/ and .codex/, .mcp.json — so it can be launched now, before
# the rest of the tree. Silent; rc of the checkout (0 when the repo has none).
fleet_worktree_boot() {
  local wt="${1:-}" f
  [ -d "$wt" ] || return 1
  f=$(git -C "$wt" ls-tree --name-only HEAD -- CLAUDE.md CLAUDE.local.md AGENTS.md .claude .codex .mcp.json 2>/dev/null)
  [ -n "$f" ] || return 0
  # shellcheck disable=SC2086  # one top-level name per line, none with a space
  ( IFS=$'\n'; git -C "$wt" checkout -q HEAD -- $f ) >/dev/null 2>&1
}

# fleet_worktree_fill <main> <wt> — the rest of a --no-checkout worktree (issue
# #2237): every file of its HEAD, then the per-worktree setup hook, exactly what
# fleet_worktree_create does in one go. rc 1 when the checkout failed; no
# directory = nothing to fill (rc 0 — the spawn's own worktree check stands).
fleet_worktree_fill() {
  local main="${1:-}" wt="${2:-}"
  [ -d "$wt" ] || return 0
  fleet_worktree_populate "$main" "$wt" || return 1
  fleet_worktree_setup "$main" "$wt"
  return 0
}

# fleet_worktree_setup <main> <wt> — the per-worktree setup hook (issue #885). When
# the conf sets FLEET_WORKTREE_SETUP, run it as `<cmd> <wt> <main>` with cwd = the
# new worktree, under fleet_timebox (FLEET_WORKTREE_SETUP_TIMEOUT, default 120 s).
# The stock one is bin/fleet-deps-link.sh (borrow the base's node_modules).
#
# It can never cost the spawn: every outcome — not found, non-zero, timed out — is
# one line in $FLEET_CONF_DIR/logs/worktree-setup.log and rc 0 here. Its streams go to
# that log too, because fleet_worktree_create must stay silent on both (#401/#446).
# A relative path resolves against the install root (`bin/fleet-deps-link.sh`), a
# bare name against bin/, a leading ~/ against $HOME. Unset (the default) = no-op.
fleet_worktree_setup() {
  local main="${1:-}" wt="${2:-}" cmd="${FLEET_WORKTREE_SETUP:-}" budget bin log rc
  [ -n "$wt" ] || return 0
  [ -n "$cmd" ] || { fleet_worktree_deps_share "$main" "$wt"; return 0; }
  budget="${FLEET_WORKTREE_SETUP_TIMEOUT:-120}"
  case "$budget" in ''|*[!0-9]*) budget=120 ;; esac
  bin="${_FLEET_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)}"
  # shellcheck disable=SC2088  # a LITERAL ~ from a quoted conf value, expanded by hand
  case "$cmd" in
    '~/'*) cmd="$HOME/${cmd#\~/}" ;;
    /*)    ;;
    */*)   cmd="$(dirname "$bin")/$cmd" ;;
    *)     cmd="$bin/$cmd" ;;
  esac
  log="${FLEET_WORKTREE_SETUP_LOG:-${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/logs/worktree-setup.log}"
  mkdir -p "$(dirname "$log")" 2>/dev/null
  {
    printf '%s start %s (%s)\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$wt" "$cmd"
    if [ -x "$cmd" ]; then
      ( cd "$wt" && fleet_timebox "$budget" "$cmd" "$wt" "$main" ) </dev/null 2>&1; rc=$?
    else
      printf 'not executable: %s\n' "$cmd"; rc=127
    fi
    case "$rc" in
      0)   printf '%s ok %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$wt" ;;
      124) printf '%s TIMEOUT after %ss %s — spawn continues\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$budget" "$wt" ;;
      *)   printf '%s FAILED rc=%s %s — spawn continues\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$rc" "$wt" ;;
    esac
  } >>"$log" 2>&1
  fleet_worktree_deps_share "$main" "$wt"
  return 0
}

# fleet_worktree_deps_share <main> <wt> — the built-in half of a new worktree's
# setup (issue #3403): bin/fleet-deps-share.sh clones in the node_modules this
# login already installed from an identical lockfile (APFS clonefile / reflink)
# and records which way each lockfile dir shares (<git-dir>/fleet-deps-share,
# logs/deps-share.log). Runs after FLEET_WORKTREE_SETUP, so a fleet-deps-link
# symlink stays the operator's choice. Under fleet_timebox
# (FLEET_DEPS_SHARE_TIMEOUT, 60 s), silent on both streams, always rc 0 — a
# failure is the old way (install as usual), never a failed spawn.
# FLEET_DEPS_SHARE=1 opts into this optional setup work.
fleet_worktree_deps_share() {
  local main="${1:-}" wt="${2:-}" budget bin
  [ "${FLEET_DEPS_SHARE:-0}" = 1 ] || return 0
  [ -d "$wt" ] || return 0
  budget="${FLEET_DEPS_SHARE_TIMEOUT:-60}"
  case "$budget" in ''|*[!0-9]*) budget=60 ;; esac
  bin="${_FLEET_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)}"
  [ -x "$bin/fleet-deps-share.sh" ] || return 0
  ( cd "$wt" && fleet_timebox "$budget" "$bin/fleet-deps-share.sh" "$wt" "$main" ) </dev/null >/dev/null 2>&1
  return 0
}

# fleet_base_deps_on — rc 0 iff this (loaded) fleet keeps its BASE checkout's
# dependencies installed from the current lockfile (issue #961): base-sync then
# runs `fleet-deps-link.sh --refresh-base` after each tick. FLEET_BASE_DEPS=1/0 says
# so explicitly; unset, it follows the stock shared-deps hook — on exactly when
# FLEET_WORKTREE_SETUP runs fleet-deps-link, whose links are only safe if the tree
# they point into keeps up with master. Anything else: off (the historic default).
fleet_base_deps_on() {
  case "${FLEET_BASE_DEPS:-}" in
    1) return 0 ;;
    0) return 1 ;;
  esac
  case "${FLEET_WORKTREE_SETUP:-}" in *fleet-deps-link*) return 0 ;; esac
  return 1
}

# fleet_base_off_branch <main> <base> — rc 0 iff the base checkout at <main> is
# NOT on <base> (issue #1044), printing what it IS on: the branch name, or
# `detached HEAD`. rc 1 = on <base> (prints nothing) or <main> is unreadable.
# Every base-mover (base-sync, the cleaner) asks this BEFORE `pull --ff-only`,
# because the pull follows whatever branch is checked out: a base left on a side
# branch is level with ITS OWN upstream, so the pull is a clean no-op that reads
# "already current" forever while the real base branch runs away (2026-09-23: the
# monorepo base sat 834 commits behind for 10 days on an ops/* branch).
fleet_base_off_branch() {
  git -C "$1" rev-parse --git-dir >/dev/null 2>&1 || return 1
  local cur
  cur=$(git -C "$1" symbolic-ref --quiet --short HEAD 2>/dev/null) || cur="detached HEAD"
  [ "$cur" = "$2" ] && return 1
  printf '%s\n' "$cur"
}

# fleet_worktree_retire_metadata <dir> [--native] — the worktree's git dir, or one
# refusal token (rc 2). A Claude Code native worktree (CLAUDE_BASE) is its owner's:
# refused unless the caller passes --native, which only worktree-autoclean's native
# gate does once the worktree is idle, clean and unused (task T1253).
fleet_worktree_retire_metadata() {
  local metadata
  if ! metadata=$(git -C "$1" rev-parse --absolute-git-dir 2>/dev/null); then
    printf 'error:not-a-worktree\n'; return 2
  fi
  [ -n "$metadata" ] || { printf 'error:not-a-worktree\n'; return 2; }
  if [ "${2:-}" != --native ] && { [ -e "$metadata/CLAUDE_BASE" ] || [ -L "$metadata/CLAUDE_BASE" ]; }; then
    printf 'error:native-owned\n'; return 2
  fi
  if [ -e "$metadata/locked" ] || [ -L "$metadata/locked" ]; then
    printf 'error:locked\n'; return 2
  fi
  printf '%s\n' "$metadata"
}

# fleet_worktree_drop <main> <worktree-dir> [--force] [--native] — retire a worktree WITHOUT
# paying for its bytes. Prints exactly one token; rc 0 ⇔ the worktree is gone from
# `git worktree list`:
#
#   trashed:<path>   renamed into .fleet-trash/ — the normal path
#   removed:<dir>    the rename was impossible (unwritable parent, a mount point,
#                    a cross-device layout) so it fell back to the old synchronous
#                    `git worktree remove --force` rather than leave debris behind
#   gone             nothing there — the admin entry is pruned anyway (idempotent)
#   dirty            rc 1: uncommitted or untracked work and no --force. Same gate
#                    plain `git worktree remove` (without -f) enforces: never move
#                    someone's unsaved work out from under them.
#   error:<reason>   rc 2 (usage, a refused broad root, no main checkout, failure)
#
# The dirty gate is the ONLY thing --force overrides; --native lets a Claude Code
# native worktree (CLAUDE_BASE) go too (task T1253). Nothing here is destructive
# by itself — the bytes survive in the trash until a sweep gets to them.
fleet_worktree_drop() {
  local main="" dir="" force=0 native="" a
  for a in "$@"; do
    case "$a" in
      --force|-f) force=1 ;;
      --native)   native=--native ;;
      -*)         printf 'error:bad-flag\n'; return 2 ;;
      *)          if [ -z "$main" ]; then main="$a"; elif [ -z "$dir" ]; then dir="$a"; fi ;;
    esac
  done
  [ -n "$main" ] && [ -n "$dir" ] || { printf 'error:usage\n'; return 2; }
  dir="${dir%/}"
  # Never accept a broad root — a caller with an empty variable must not turn this
  # into a mass mv (the same refusal fleet_reap_worktree_procs makes).
  case "$dir" in
    ''|/|.|..|"$HOME"|/Users|/home|/tmp|/var|/private) printf 'error:refused\n'; return 2 ;;
  esac
  [ -e "$main/.git" ] || { printf 'error:no-main\n'; return 2; }

  if [ ! -e "$dir" ]; then
    git -C "$main" worktree prune >/dev/null 2>&1
    printf 'gone\n'; return 0
  fi

  local gd l
  gd=$(fleet_worktree_retire_metadata "$dir" $native) || { printf '%s\n' "$gd"; return 2; }

  if [ "$force" != 1 ]; then
    local st rc
    st=$(git -C "$dir" status --porcelain 2>/dev/null); rc=$?
    [ "$rc" -eq 0 ] || { printf 'error:not-a-worktree\n'; return 2; }
    [ -n "$st" ] && { printf 'dirty\n'; return 1; }
  fi

  # Borrowed dependencies (issue #885): a node_modules that is a LINK into the base
  # checkout goes as a link — removed here, before the tree moves, so neither the
  # trash sweep's rm -rf nor the `worktree remove` fallback below ever holds a path
  # into the base's live tree. Only what fleet-deps-link recorded, and only a link.
  if [ -n "$gd" ] && [ -f "$gd/fleet-deps-links" ]; then
    while IFS= read -r l; do
      case "$l" in ''|/*|..|../*|*/../*|*/..) continue ;; esac
      [ "$l" = . ] && l="$dir/node_modules" || l="$dir/$l/node_modules"
      [ -L "$l" ] && rm -f "$l"
    done < "$gd/fleet-deps-links"
  fi

  local trash target n=0
  trash="$(fleet_trash_dir "$dir")"
  if mkdir -p "$trash" 2>/dev/null; then
    # Self-ignoring: a layout that parks worktrees INSIDE a checkout would otherwise
    # make the trash show up as untracked in every `git status` (and read as dirty
    # to the gate above). A `.gitignore` of `*` covers itself, so the directory has
    # no non-ignored content and git stops reporting it, wherever it lands.
    [ -f "$trash/.gitignore" ] || printf '*\n' > "$trash/.gitignore" 2>/dev/null
    target="$trash/${dir##*/}.$(date +%s 2>/dev/null || echo 0).$$"
    while [ -e "$target" ] && [ "$n" -lt 99 ]; do
      n=$((n + 1)); target="$trash/${dir##*/}.$(date +%s 2>/dev/null || echo 0).$$.$n"
    done
    if mv "$dir" "$target" 2>/dev/null; then
      git -C "$main" worktree prune >/dev/null 2>&1
      printf 'trashed:%s\n' "$target"; return 0
    fi
  fi

  # Rename impossible → the old synchronous delete. Slow, but a worktree left
  # behind is worse: it holds a dash slot and blocks the next spawn on that issue.
  if git -C "$main" worktree remove --force "$dir" >/dev/null 2>&1; then
    git -C "$main" worktree prune >/dev/null 2>&1
    printf 'removed:%s\n' "$dir"; return 0
  fi
  printf 'error:drop-failed\n'; return 2
}

# fleet_trash_sweep <main-or-worktree> [budget_seconds] — delete what
# fleet_worktree_drop set aside, under a WALL-CLOCK BUDGET. This is the ONLY place
# the fleet pays for those bytes, and it pays in bounded instalments: an entry the
# budget cuts short stays half-deleted in the trash and the next sweep continues it.
# That is safe precisely because a trashed tree is already unlinked from git's
# worktree list — nothing waits on it.
#
# Budget: $2, else $FLEET_TRASH_SWEEP_BUDGET, else 20 s; 0 ⇒ unbudgeted.
# Prints "swept:<n> left:<m>" and always returns 0 — a janitor never fails its
# caller. Dotfiles are skipped, which is what keeps the trash's own .gitignore.
#
# SLOW PURGE (issue #893), off unless $FLEET_TRASH_PURGE_PER_TICK is a positive N.
# A trashed worktree with its node_modules is ~200k unlinks, and emptying several
# in one go floods the file-event daemon (fseventsd) exactly the way an install
# does. Set, the sweep deletes at most N entries per call (the rest are `left:`),
# each under `nice -n 19`, and defers the WHOLE call — "swept:0 left:<m>
# deferred:load <x>/core" — when the 1-minute load per core is over
# $FLEET_TRASH_PURGE_MAX_LOAD (default 1; 0 ⇒ never defer). Deferral is the one
# thing an urgent caller must be able to override: $FLEET_TRASH_PURGE_URGENT=1
# (the cleanup daemon sets it when the disk gate is closed) drops both the cap and
# the load check, because the bytes in the trash are what frees a full disk.
fleet_trash_sweep() {
  local main="${1:-}" budget="${2:-${FLEET_TRASH_SWEEP_BUDGET:-20}}"
  case "$budget" in ''|*[!0-9]*) budget=20 ;; esac
  [ "$budget" -gt 0 ] || budget=86400
  [ -n "$main" ] || { printf 'swept:0 left:0\n'; return 0; }
  local cap="${FLEET_TRASH_PURGE_PER_TICK:-0}" maxload="${FLEET_TRASH_PURGE_MAX_LOAD:-1}"
  case "$cap" in ''|*[!0-9]*) cap=0 ;; esac
  case "$maxload" in ''|*[!0-9.]*) maxload=1 ;; esac
  [ "${FLEET_TRASH_PURGE_URGENT:-0}" = 1 ] && cap=0
  # Two trashes when FLEET_WORKTREE_ROOT is set (issue #886): the root's, where
  # every worktree created since lives and is dropped, and the base's sibling one,
  # which still holds whatever was created before the root was switched on.
  local trash root rtrash; trash="$(fleet_trash_dir "$main")"
  root="$(fleet_worktree_root)"
  rtrash=""; [ -n "$root" ] && rtrash="$root/.fleet-trash"
  [ "$rtrash" = "$trash" ] && rtrash=""

  local deadline swept=0 left=0 t e remaining per="" nice_n=0
  if [ "$cap" -gt 0 ]; then
    nice_n=19
    per="$(_fleet_load_per_core)"
    if [ -n "$per" ] && awk -v p="$per" -v m="$maxload" 'BEGIN{ exit !(m > 0 && p > m) }'; then
      for t in "$trash" "$rtrash"; do
        case "${t##*/}" in .fleet-trash) ;; *) continue ;; esac
        for e in "$t"/*; do [ -e "$e" ] && left=$((left + 1)); done
      done
      [ "$left" -gt 0 ] || { printf 'swept:0 left:0\n'; return 0; }
      printf 'swept:0 left:%s deferred:load %s/core\n' "$left" "$per"
      return 0
    fi
  fi
  deadline=$(( $(date +%s 2>/dev/null || echo 0) + budget ))
  for t in "$trash" "$rtrash"; do
    case "${t##*/}" in .fleet-trash) ;; *) continue ;; esac
    [ -d "$t" ] || continue
    for e in "$t"/*; do
      [ -e "$e" ] || continue                     # empty trash → the glob is literal
      if [ "$cap" -gt 0 ] && [ "$swept" -ge "$cap" ]; then left=$((left + 1)); continue; fi
      remaining=$(( deadline - $(date +%s 2>/dev/null || echo 0) ))
      if [ "$remaining" -le 0 ]; then left=$((left + 1)); continue; fi
      if fleet_timebox "$remaining" nice -n "$nice_n" rm -rf "$e" >/dev/null 2>&1; then
        swept=$((swept + 1))
      else
        left=$((left + 1))                        # timed out mid-delete — next sweep
      fi
    done
  done
  printf 'swept:%s left:%s\n' "$swept" "$left"
  return 0
}

# fleet_disk_target → the directory whose volume the disk rails measure (diskguard's
# warn/floor and its spawn gate, the bar's disk alert):
# FLEET_DISK_TARGET, else $TMPDIR, else $HOME, else /tmp. A Mac (and a demoted
# account job) always has TMPDIR — byte for byte as before. A Linux pod has none,
# and there /tmp is the NODE's shared root disk (issue #3974: 13 GB free of 61 GB
# because of other tenants, while the login's own home volume had 46 GB) — the
# pool held at `disk 13GB < 15GB`, every ⌘N cold-started, and the floor was 1 GB
# from refusing every spawn. What the fleet writes (worktrees, transcripts, the
# conf dir) lives under $HOME. fleet-alerts.sh keeps an inline copy — KEEP IN SYNC.
fleet_disk_target() {
  printf '%s' "${FLEET_DISK_TARGET:-${TMPDIR:-${HOME:-/tmp}}}"
}

# _fleet_load_per_core → the 1-minute load average divided by the core count, two
# decimals, or empty when the load is unreadable (the caller then does not defer).
# Same sources as fleet-diskguard.sh's machine_load/machine_cores (macOS sysctl,
# Linux /proc).
_fleet_load_per_core() {
  local c l
  # FLEET_LOAD_PROBE_CMD replaces the whole reading (a selftest stub: `echo 3.50`).
  if [ -n "${FLEET_LOAD_PROBE_CMD:-}" ]; then
    l=$(sh -c "$FLEET_LOAD_PROBE_CMD" 2>/dev/null | awk 'NF{print $1; exit}')
    case "$l" in ''|*[!0-9.]*) return 0 ;; esac
    printf '%s' "$l"; return 0
  fi
  if l=$(fleet_machine_reading load_per_core); then printf '%s' "$l"; return 0; fi
  c=$({ sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null; } \
      | head -1 | awk '{ n=$1+0; print (n>0 ? n : 1) }')
  l=$({ sysctl -n vm.loadavg 2>/dev/null | tr -d '{}' || awk '{print $1}' /proc/loadavg 2>/dev/null; } \
      | head -1 | awk '{ print $1 }')
  case "$l" in ''|*[!0-9.]*) return 0 ;; esac
  awk -v l="$l" -v c="${c:-1}" 'BEGIN{ printf "%.2f", l / c }'
}

# _fleet_load_per_core_v → _fleet_lpc: the same reading in a variable — no process
# when the machine's one reading answers (a managed login), else the function.
_fleet_load_per_core_v() {
  if [ -z "${FLEET_LOAD_PROBE_CMD:-}" ] && _fleet_machine_reading_v load_per_core; then _fleet_lpc=$_fleet_mr
  else _fleet_lpc="$(_fleet_load_per_core)"; fi
}

# A bounded correction for Darwin's waiting process/thread population. CPU busy
# remains the primary gate; this only raises the emergency load ceiling, at most
# threefold. Linux and missing population retain the configured hard ceiling.
_fleet_load_hard_limit() {
  awk -v cap="${1:-5}" -v p="${2:-0}" -v t="${3:-0}" -v c="${4:-0}" -v kernel="${5:-}" 'BEGIN {
    factor=1; if (kernel == "Darwin" && c > 0 && p > 0 && t >= p) {
      factor=1+(p+t)/(200*c); if (factor > 3) factor=3
    }
    printf "%.2f", cap*factor
  }'
}

_fleet_load_population() {
  local v c
  # Fixture load readings must not mix with the real host population.
  [ -z "${FLEET_LOAD_PROBE_CMD:-}" ] || return 0
  if v=$(fleet_machine_reading load_population); then printf '%s' "$v"; return 0; fi
  [ "$(uname -s)" = Darwin ] || return 0
  c=$(sysctl -n hw.ncpu 2>/dev/null) || return 0
  ps -A -M -o pid= 2>/dev/null | awk -v c="$c" '$1 ~ /^[0-9]+$/ { p[$1]=1; t++ }
    END { for (i in p) n++; if (n && c > 0) printf "%d %d %d", n,t,c }'
}

# _fleet_pct <share 0..1> → "40%" (a busy share as the hold's words say it).
_fleet_pct() { awk -v b="${1:-0}" 'BEGIN{ printf "%d%%", b * 100 + 0.5 }'; }

# _fleet_cpu_busy → the machine's CPU busy share — user + system time over about
# a sampling interval, 0..1, three decimals — or empty when it will not say (issue
# #4077). The same reading the node agent's beat carries as cpu_busy and the hub's
# cpuVerdict judges first (#2882): macOS's load average counts every runnable and
# uninterruptible-waiting process, so a machine of two hundred short-lived fleet
# shells read 3.1/core on 15 cores while its CPU was 40 % busy. macOS uses
# iostat's CPU interval (discard the since-boot first sample), the same source
# as the node heartbeat, rather than summing decayed per-process percentages.
# Linux: two /proc/stat reads FLEET_ADMIT_CPU_SAMPLE_SECS
# (0.5) apart. FLEET_CPU_BUSY_PROBE_CMD replaces the whole reading (a selftest
# stub: `echo 0.40`; one that prints nothing = no reading); a FLEET_LOAD_PROBE_CMD
# stub alone means no busy reading, so a load stub keeps the old rule.
_fleet_cpu_busy() {
  local b='' secs
  if [ -n "${FLEET_CPU_BUSY_PROBE_CMD:-}" ]; then
    b=$(sh -c "$FLEET_CPU_BUSY_PROBE_CMD" 2>/dev/null | awk 'NF{print $1; exit}')
  elif [ -n "${FLEET_LOAD_PROBE_CMD:-}" ]; then
    return 0
  elif b=$(fleet_machine_reading cpu_busy); then
    :
  elif [ -r /proc/stat ]; then
    secs="${FLEET_ADMIT_CPU_SAMPLE_SECS:-0.5}"; case "$secs" in ''|*[!0-9.]*) secs=0.5 ;; esac
    b=$({ awk '$1=="cpu"{print; exit}' /proc/stat; sleep "$secs"; awk '$1=="cpu"{print; exit}' /proc/stat; } 2>/dev/null \
        | awk '{ t=0; for (i=2; i<=9 && i<=NF; i++) t+=$i; tt[NR]=t; id[NR]=$5+$6 }
               END { if (NR < 2) exit; dt=tt[2]-tt[1]; if (dt <= 0) exit; printf "%.3f", 1 - (id[2]-id[1])/dt }')
  elif [ "$(uname -s)" = Darwin ]; then
    b=$(/usr/sbin/iostat -n0 -w1 -c2 2>/dev/null | awk '
      NF == 6 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ {
        n++; idle=$3
      }
      END { if (n >= 2 && idle >= 0 && idle <= 100) printf "%.3f", 1-idle/100 }')
  fi
  case "$b" in ''|*[!0-9.]*) return 0 ;; esac
  awk -v b="$b" 'BEGIN{ if (b > 1) b = 1; printf "%.3f", b }'
}

# _fleet_cpu_busy_v → _fleet_cb: the same reading in a variable. The machine's one
# reading is already `0.ddd` (or 1.000), which the function's own `%.3f` of
# min(b, 1) prints back unchanged — taken with no process; any other spelling,
# and every probe, is the function's.
_fleet_cpu_busy_v() {
  if [ -z "${FLEET_CPU_BUSY_PROBE_CMD:-}" ] && [ -z "${FLEET_LOAD_PROBE_CMD:-}" ] && _fleet_machine_reading_v cpu_busy; then
    case "$_fleet_mr" in 0.[0-9][0-9][0-9]|1.000) _fleet_cb=$_fleet_mr; return 0 ;; esac
  fi
  _fleet_cb="$(_fleet_cpu_busy)"
}

# _fleet_cgroup_cpu [secs] → "<throttled %> <cores used> <cores limit>" off this
# cgroup's own counters (issue #3542), sampled over <secs> (default 1), or nothing
# when there is no cgroup CPU limit (a Mac, a VM, `max`) — the caller then reads the
# load as before. Inside a container /proc/loadavg is the whole HOST's: two idle
# logins on linux-a read 1.4–2.2/core while the pod used 1.1 of 4 cores, 0%
# throttled. Same reading as fleet-doctor.sh's `cpu` row (a /bin/sh script that
# cannot source this file) — KEEP IN SYNC. FLEET_CPU_STAT_FILE / FLEET_CPU_MAX_FILE
# point it elsewhere (a selftest).
_fleet_cgroup_cpu() {
  local st="${FLEET_CPU_STAT_FILE:-/sys/fs/cgroup/cpu.stat}" mx="${FLEET_CPU_MAX_FILE:-/sys/fs/cgroup/cpu.max}"
  local secs="${1:-1}" q p s0 s1
  [ -r "$st" ] && [ -r "$mx" ] || return 0
  read -r q p < "$mx" 2>/dev/null || return 0
  case "$q$p" in ''|*[!0-9]*) return 0 ;; esac
  [ "$p" -gt 0 ] && [ "$q" -gt 0 ] || return 0
  case "$secs" in ''|*[!0-9.]*) secs=1 ;; esac
  s0=$(awk '/^(usage_usec|nr_periods|nr_throttled) /{printf "%s ", $2}' "$st")
  sleep "$secs"
  s1=$(awk '/^(usage_usec|nr_periods|nr_throttled) /{printf "%s ", $2}' "$st")
  printf '%s %s %s %s\n' "$s0" "$s1" "$q" "$p" | awk 'NF==8 {
    dp=$5-$2; dt=$6-$3; du=$4-$1
    s=(dp>0 ? dp*$8 : 0)
    printf "%d %.2f %.2f\n", (dp>0 ? 100*dt/dp : 0), (s>0 ? du/s : 0), $7/$8 }'
}

# _fleet_admit_cpu → the admission gate's cgroup reading (issue #3308):
# "<throttled %> <cores used> <cores limit>", or nothing when there is no cgroup
# CPU limit (the gate then reads the load). Sampled over
# FLEET_ADMIT_CPU_SAMPLE_SECS (0.5 — the backlog header asks too). A
# FLEET_LOAD_PROBE_CMD stub replaces the whole CPU reading, this one included;
# FLEET_ADMIT_CPU_READING is the selftest seam (`-` = no limit).
_fleet_admit_cpu() {
  if [ -n "${FLEET_ADMIT_CPU_READING:-}" ]; then
    [ "$FLEET_ADMIT_CPU_READING" = - ] || printf '%s' "$FLEET_ADMIT_CPU_READING"
    return 0
  fi
  [ -n "${FLEET_LOAD_PROBE_CMD:-}" ] && return 0
  _fleet_cgroup_cpu_window || _fleet_cgroup_cpu "${FLEET_ADMIT_CPU_SAMPLE_SECS:-0.5}"
}

# _fleet_admit_cpu_v → _fleet_acpu: the same reading in a variable. No cgroup
# CPU files to read (a Mac, a VM) is «no limit» with no process — both readers
# below say nothing there; the seam and the load stub are answered here too.
_fleet_admit_cpu_v() {
  _fleet_acpu=''
  case "${FLEET_ADMIT_CPU_READING:-}" in
    '') ;;
    *'
'*) _fleet_acpu=$(_fleet_admit_cpu); return 0 ;;
    -) return 0 ;;
    *) _fleet_acpu=$FLEET_ADMIT_CPU_READING; return 0 ;;
  esac
  [ -n "${FLEET_LOAD_PROBE_CMD:-}" ] && return 0
  [ -r "${FLEET_CPU_STAT_FILE:-/sys/fs/cgroup/cpu.stat}" ] && [ -r "${FLEET_CPU_MAX_FILE:-/sys/fs/cgroup/cpu.max}" ] || return 0
  _fleet_acpu=$(_fleet_admit_cpu)
}

# _fleet_cgroup_cpu_window → the admission gate's cgroup reading over about the
# last FLEET_ADMIT_CPU_WINDOW_SECS (60), as "<throttled %> <cores used> <cores
# limit> <secs>"; rc 1 = no window yet (the caller samples instead). A 0.5 s
# sample on a 1-core pod swung 0 → 50 % throttled within seconds while the pod
# averaged 0.25 cores — one Claude starting held every new session until the next
# beat (issue #4287: the domestic path's `fleet codex --new` refused 负载过高
# right after its own view step opened two sessions). cpu.stat's counters are
# cumulative, so each call notes them in FLEET_ADMIT_CPU_WINDOW_FILE (one line
# per ≥ win/6 s, kept 2 × win) and judges against the youngest note at least win
# old, else the oldest at least win/4 old — like load average and `ps %cpu`, a
# minute, not an instant. Cores used is over wall time; throttled is the share of
# the periods that ran. A note above today's counters (the pod restarted) is
# dropped. FLEET_ADMIT_CPU_WINDOW_SECS=0 = the old 0.5 s sample.
_fleet_cgroup_cpu_window() {
  local st="${FLEET_CPU_STAT_FILE:-/sys/fs/cgroup/cpu.stat}" mx="${FLEET_CPU_MAX_FILE:-/sys/fs/cgroup/cpu.max}"
  local win="${FLEET_ADMIT_CPU_WINDOW_SECS:-60}" f q p now cur out
  case "$win" in ''|*[!0-9]*) win=60 ;; esac
  [ "$win" -gt 0 ] || return 1
  [ -r "$st" ] && [ -r "$mx" ] || return 1
  read -r q p < "$mx" 2>/dev/null || return 1
  case "$q$p" in ''|*[!0-9]*) return 1 ;; esac
  [ "$p" -gt 0 ] && [ "$q" -gt 0 ] || return 1
  cur=$(awk '/^(usage_usec|nr_periods|nr_throttled) /{ v[$1] = $2 }
    END { if (("usage_usec" in v) && ("nr_periods" in v) && ("nr_throttled" in v)) print v["usage_usec"], v["nr_periods"], v["nr_throttled"] }' "$st" 2>/dev/null)
  [ -n "$cur" ] || return 1
  now="${EPOCHSECONDS:-}"; [ -n "$now" ] || now=$(date +%s)
  f="${FLEET_ADMIT_CPU_WINDOW_FILE:-${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/global/admit-cpu.window}"
  mkdir -p "${f%/*}" 2>/dev/null || return 1
  out=$({ cat "$f" 2>/dev/null; } | awk -v now="$now" -v win="$win" -v cur="$cur" -v q="$q" -v p="$p" -v tmp="$f.$$" '
    BEGIN { split(cur, c, " ") }
    NF == 4 && $1 ~ /^[0-9]+$/ && $1 <= now && now - $1 <= 2 * win && $2 <= c[1] && $3 <= c[2] && $4 <= c[3] {
      n++; e[n] = $1; u[n] = $2; pd[n] = $3; t[n] = $4; if ($1 > last) last = $1 }
    END {
      b = 0
      for (i = 1; i <= n; i++) if (now - e[i] >= win && (b == 0 || e[i] > e[b])) b = i
      if (b == 0) for (i = 1; i <= n; i++) if (now - e[i] >= win / 4 && (b == 0 || e[i] < e[b])) b = i
      for (i = 1; i <= n; i++) print e[i], u[i], pd[i], t[i] > tmp
      if (n == 0 || now - last >= win / 6) print now, c[1], c[2], c[3] > tmp
      close(tmp)
      if (b == 0) exit
      s = now - e[b]; dp = c[2] - pd[b]; dt = c[3] - t[b]; du = c[1] - u[b]
      printf "%d %.2f %.2f %d\n", (dp > 0 ? 100 * dt / dp : 0), (s > 0 ? du / (s * 1000000) : 0), q / p, s }')
  [ -f "$f.$$" ] && mv -f "$f.$$" "$f" 2>/dev/null
  rm -f "$f.$$" 2>/dev/null
  [ -n "$out" ] || return 1
  printf '%s' "$out"
}

# path-or-branch → the /fleet-history ledger KEY for a SCRATCH (@raw) session, or
# empty when the argument is not a scratch identity (issue #466).
#
# A scratch has no GitHub issue, so the ledger keys it by the `scratch-<N>` slug
# dash-raw-session.sh allocates — the one identity stable across the session's whole
# life: the branch IS `scratch-<N>`, the worktree IS `<repo-dir>-scratch-<N>`, and
# both outlive a /clear (which cycles the session id) and a window rename. Accepts
# either shape:
#   scratch-4                      (branch)         → scratch-4
#   /repos/claude-fleet-scratch-4  (worktree path)  → scratch-4
#   /repos/claude-fleet-scratch-4/docs (wandered cwd) → ""   (strict — see below)
#   /repos/claude-fleet-issue-9, /main, ""           → ""
# STRICT by design: only a basename ending in `scratch-<digits>` matches, so a pane
# whose cwd wandered into a SUBDIR of a scratch worktree yields NO key rather than a
# bogus one (`scratch-4-docs`) that would never resolve back to a worktree. Callers
# pass @worktree — which dash-raw-session.sh always binds — so the strict rule costs
# nothing real and keeps every scratch key in the ledger reconstructable.
fleet_scratch_key() {
  local s="${1:-}"
  [ -n "$s" ] || return 0
  s="${s%/}"; s="${s##*/}"                     # basename (a branch has no slash)
  case "$s" in
    scratch-*)   s="${s#scratch-}" ;;
    *-scratch-*) s="${s##*-scratch-}" ;;
    *)           return 0 ;;
  esac
  case "$s" in ''|*[!0-9]*) return 0 ;; esac    # digits only → a real scratch-<N>
  printf 'scratch-%s' "$s"
}

# ---- repo-qualified keys + self-stamping windows (issue #789) ----------------
# _fleet_key_prefix <sess> <window-target> → "<slug>:" of the window's repo, in
# every fleet (issue #1939); exit 1 when the window's repo is unknown or it is a
# no-repo session — the caller then mints no key rather than guess. A fleet that
# hosts NO repo has nothing to qualify with and nothing to confuse: "" (bare).
_fleet_key_prefix() {
  local r
  r=$(fleet_window_repo "${1:-}" "${2:-}")
  if [ -z "$r" ]; then [ -z "$(fleet_repos "${1:-}")" ] && return 0; return 1; fi
  printf '%s:' "$(fleet_slug "$r")"
}

# fleet_win_stamp_cmd <opt> <val> [<opt> <val>…] → shell text a new window's OWN
# command runs first, stamping window options on itself before the launcher reads
# them. fleet_load_conf is window-aware (#788), so a spawner's set-option AFTER
# new-window races the launcher: a repo-B session would load repo A's trust, model and
# MCP. Bare tmux + $TMUX_PANE: inside the pane both name its own server and window.
fleet_win_stamp_cmd() {
  local out='' v
  while [ "$#" -ge 2 ]; do
    v=$(printf '%s' "$2" | sed "s/'/'\\\\''/g")
    out="${out}tmux set-option -w -t \"\$TMUX_PANE\" $1 '$v' 2>/dev/null; "
    shift 2
  done
  printf '%s' "$out"
}

# fleet_origin_key — spawn provenance (issue #503): which fleet session is running
# THIS script? Prints the CALLER's own ledger key — `issue-<N>` when the calling
# pane's window carries @issue, `scratch-<N>` when it sits in a scratch worktree
# (key derived from @worktree, else the pane cwd, via the STRICT fleet_scratch_key;
# NO @raw precondition — see below) — and prints NOTHING for everything else: the
# dash/backlog/plan panels, the hub, a headless caller (no $TMUX). Empty ≡ "hub"
# everywhere downstream (@origin unset, blank ledger column), so the operator's own
# spawns stay untagged.
# Spawn scripts call this in their FOREGROUND pass — a run-shell -b / fleet_bg
# tail has no caller pane, so the detected value must ride a --origin flag into
# any backgrounded re-invocation. Bare tmux on purpose: inside a pane $TMUX
# already names the right per-fleet socket (the CLAUDE.md socket rail).
#
# The key is repo-qualified (issue #789) — `<slug>:issue-<N>` / `<slug>:scratch-<N>`,
# slug = fleet_slug(owner/name) — in EVERY fleet (issue #1939): issue-12 and
# scratch-4 exist once per repo, and a one-repo fleet that gains a second repo must
# not rename its sessions. A window whose repo is unknown yields NOTHING (≡ hub)
# rather than a bare key that could name another repo's window.
fleet_origin_key() {
  [ -n "${TMUX:-}" ] && [ -n "${TMUX_PANE:-}" ] || return 0
  local o iss owt pth k pre fid
  o=$(tmux display-message -p -t "$TMUX_PANE" \
        '#{@fleet_id}|#{@fleet_role}|#{@issue}|#{@worktree}|#{pane_current_path}' 2>/dev/null)
  [ -n "$o" ] || return 0
  fid=${o%%|*}; o=${o#*|}
  # A session with no key of its own — no issue, no scratch, no repo: a session
  # template opened bare, a person's own no-repo session — answers to its IDENTITY
  # (issue #4341): its spawns name it as their parent and every child reports back
  # to it. home and the panels are no session: nothing, ≡ the hub.
  case "${o%%|*}" in home|panel) fid='' ;; esac
  fleet_is_fid "$fid" || fid=''
  o=${o#*|}
  iss=${o%%|*}; o=${o#*|}; owt=${o%%|*}; pth=${o#*|}
  pre=$(_fleet_key_prefix "$(fleet_current_session)" "$TMUX_PANE") || { printf '%s' "$fid"; return 0; }
  case "$iss" in
    ''|*[!0-9]*) : ;;
    *) printf '%sissue-%s' "$pre" "$iss"; return 0 ;;
  esac
  # Scratch: @worktree first (the stamped path), else the pane cwd — deliberately
  # WITHOUT an @raw=1 gate. A crash-restored scratch carries neither @raw nor
  # @worktree (fleet-restore.sh re-stamps only @issue/@origin/@claude_state), yet
  # its cwd IS the scratch worktree — the very path-only rule the dash's okey_v keys
  # the PARENT side by. Gated on @raw, every spawn from such a window read as
  # hub-spawned (#4594 on the monorepo dash, filed from a restored scratch-28).
  # fleet_scratch_key is STRICT (…-scratch-<digits> only), so a plain window whose
  # cwd is the base checkout never keys as a scratch.
  k=$(fleet_scratch_key "$owt")
  [ -z "$k" ] && k=$(fleet_scratch_key "$pth")
  if [ -n "$k" ]; then printf '%s%s' "$pre" "$k"; else printf '%s' "$fid"; fi
  return 0
}

# fleet_epic_parent_key <sess> <repo> <epic> → the key an EPIC loop's ledger is
# kept under (issue #1110): this pane's own key (fleet_origin_key) when it has
# one — a scratch, or a worker — else the EPIC's, `[<slug>:]issue-<epic>`. A hub
# pane has no key, and a loop run there (or picked up there after a handoff) used
# to spawn every member with an empty @origin: no child reported anywhere, and
# `fleet-children.sh` answered `no parent key` for the whole batch. The loop
# passes the key it gets here as `--origin` on every spawn and names it to
# fleet-children.sh, so the book is the same on every
# tick whichever pane drives it. No window answers to the EPIC's key, so a report
# is ledgered (never relayed) — the loop reads the ledger each tick anyway.
#
# No pane key ⇒ rc 1 and one stderr line, never the EPIC's key (issue #1355, EPIC
# #1645 C2). The EPIC fallback named a parent no window answers to: every member's
# report was ledgered and never relayed, and a spawn's live-parent gate
# (fleet_origin_gate) now refuses such a key anyway. Drive the loop from a scratch
# (or a worker) pane — that window IS the parent the children report to.
fleet_epic_parent_key() {
  local k
  k=$(fleet_origin_key)
  [ -n "$k" ] && { printf '%s' "$k"; return 0; }
  printf 'fleet: this pane has no session key (hub, or no $TMUX_PANE) — run the EPIC loop from a scratch or worker pane, so its children have a live parent to report to\n' >&2
  return 1
}

# Compatibility symbol for old callers. Parent identity no longer gates starts.
fleet_origin_gate() { return 0; }

# fleet_origin_canon <explicit> <detected> [<target-sess>] [<src-sess>] — the ONE
# provenance decision both spawners make (dash-issue-session.sh, dash-raw-session.sh);
# prints the value to stamp into @origin (empty ≡ hub).
#   <explicit>   the caller's --origin, if any. Headless callers state theirs (the
#                dispatcher `autofill`, the bridge `bridge`, a backgrounded tail the
#                key its foreground pass resolved). A Claude in a pane that read the
#                spawner's header tends to pass one too — and gets it wrong: the
#                live #4591 spawn passed its worktree BASENAME, `cd-conductor-
#                scratch-52`, which the dash can neither nest under nor resolve (it
#                groups by KEY: issue-<N> / scratch-<N>), so the row showed a bare
#                `↳cd-conductor-scratch-52` tag and no parent. So an explicit value
#                is CANONICALIZED: `…-scratch-<N>`/`scratch-<N>` → scratch-<N>,
#                `…issue-<N>` → issue-<N>; a canonical key and the known literals
#                pass through (`hub` → empty: stamp nothing, issue #896); anything else yields to <detected> when there is
#                one (a stderr warning names the swap — a Claude caller sees it in
#                its tool output) and is otherwise kept as a free-form label
#                (`↳<label>`, no nesting — how a source-fleet name renders).
#   <detected>   fleet_origin_key's pane-derived key, or empty.
#   <target-sess> <src-sess>  the #516 cross-fleet rule: a detected key names a
#                window in the SPAWNER's fleet, so when the target is a different
#                fleet the SOURCE fleet name is stamped instead. Applies to whatever
#                was detected — including the garbage-explicit fallback — never to
#                an explicit key (honoured as given, per #516).
# Always sanitized to the key charset (window option + run-shell embed), ≤32 chars.
fleet_origin_canon() {
  local ex="${1:-}" det="${2:-}" tgt="${3:-}" src="${4:-}" k n pre=''
  # A parent's IDENTITY (issue #3439): a hub-placed start hands over the parent's
  # worker_id, `<fleet UUID>/<fleet_id>`, and its tail is a fleet_id — kept whole.
  # The 32-character cut below once made it a 32-character stub no reader could
  # place, and the child's report stopped there, silently.
  fleet_is_fid "$ex" && { printf '%s' "$ex"; return 0; }
  # A repo-qualified key (issue #789, `<slug>:issue-<N>` / `<slug>:scratch-<N>`) keeps
  # its prefix; the rest canonicalizes as below. ':' survives ONLY in that shape.
  case "$ex" in
    ?*:?*) pre=$(printf '%s' "${ex%%:*}" | LC_ALL=C tr -cd 'A-Za-z0-9._-' | cut -c1-96)
           [ -n "$pre" ] && ex=${ex#*:} ;;
  esac
  ex=$(printf '%s' "$ex" | LC_ALL=C tr -cd 'A-Za-z0-9._-' | cut -c1-32)
  if [ -n "$pre" ]; then
    k=$(fleet_scratch_key "$ex")
    case "$ex" in issue-*) n=${ex#issue-}; case "$n" in ''|*[!0-9]*) : ;; *) k="issue-$n" ;; esac ;; esac
    if [ -n "$k" ]; then printf '%s:%s' "$pre" "$k"; return 0; fi
    ex=$(printf '%s%s' "$pre" "$ex" | cut -c1-32)   # not a key: fold back, as before
  fi
  [ -n "$det" ] && [ -n "$tgt" ] && [ -n "$src" ] && [ "$src" != "$tgt" ] && det=$src
  [ -z "$ex" ] && { printf '%s' "$det"; return 0; }
  case "$ex" in autofill|bridge) printf '%s' "$ex"; return 0 ;; esac
  # `hub` (issue #896): the caller IS the hub's ⌃s by another road — the worker
  # sidebar's input line runs inside a worker's window, so detection would nest
  # the new session under that worker. Empty ≡ hub, whatever was detected.
  [ "$ex" = hub ] && return 0
  k=$(fleet_scratch_key "$ex")                    # scratch-<N> and *-scratch-<N>
  if [ -z "$k" ]; then
    case "$ex" in
      *issue-*) n=${ex##*issue-}; case "$n" in ''|*[!0-9]*) : ;; *) k="issue-$n" ;; esac ;;
    esac
  fi
  if [ -n "$k" ]; then
    # A bare key is the one repo's (issue #1939): written qualified, never bare.
    # No target and no pane: no fleet to read a repo from — the key as it is.
    fleet_key_qualify "${tgt:-$([ -n "${TMUX:-}" ] && fleet_current_session 2>/dev/null)}" "$k"; return 0
  fi
  if [ -n "$det" ]; then
    printf 'fleet: --origin %s is not a provenance key (issue-<N> / scratch-<N>); stamping the detected %s instead\n' "$ex" "$det" >&2
    printf '%s' "$det"; return 0
  fi
  printf '%s' "$ex"
}

# fleet_win_for_key's repo gate (issue #789), run only on a window whose bare key
# already matched: no prefix ⇒ any window; a prefix ⇒ the window's repo must be KNOWN
# and carry that slug. Reads the caller's $pre/$wsess/$wid (bash dynamic scope).
_fleet_wfk_repo_ok() {
  [ -n "$pre" ] || return 0
  local r; r=$(fleet_window_repo "$wsess" "$wid")
  [ -n "$r" ] && [ "$(fleet_slug "$r")" = "$pre" ]
}

# fleet_win_for_key <key> [socket] — the INVERSE of fleet_origin_key (issue #574):
# a provenance key (`issue-<N>` / `scratch-<N>`) → the window id currently carrying
# it on THIS fleet's socket, or nothing (exit 1). @origin has been stamped on every
# spawned window since #503, but every consumer of it was display/archive (the dash's
# `↳#483` tag + grouping, the ledger's provenance column) — nothing ever resolved it
# back to a LIVE window. That resolution is what turns @origin into an ADDRESS, so a
# finished child can push its outcome to the session that spawned it instead of the
# parent polling for it.
#
# SCOPE is this socket, i.e. this fleet — which is the whole truth a key carries: a
# key names a window in the fleet that minted it (#516 stamps the SOURCE FLEET NAME,
# not a key, when a spawn crosses fleets, so a cross-fleet origin never reaches the
# key branch here). `-a`: the server, matching fleet_wid_used.
#
# Matching mirrors the two readers that already exist, so the three never disagree:
#   issue-<N>    the window's @issue (what the spawner binds, fleet_origin_key's
#                first branch)
#   scratch-<N>  @worktree when stamped, else the pane cwd — through the SAME
#                strict digits-only basename rule as fleet_scratch_key / the dash's
#                okey_v (inlined here for the same reason okey_v inlines it: no
#                subshell per window)
#
# THE ONE RESOLVER (issue #1537, EPIC #1529 E8). Every cross-session address — a
# child's report to its parent, fleet-await's child, fleet-peer-send's issue:<N> /
# scratch-<N>, the hub's inbound relay, the children digest — resolves HERE, and a
# key that does not resolve cleanly is a refusal, never a guess:
#   rc 0  exactly one live window answers: its id on stdout
#   rc 1  NOTFOUND: nothing on stdout, nothing on stderr
#   rc 2  AMBIGUOUS: nothing on stdout, ONE stderr line saying why — two windows
#         answer to the key, or the key is a bare `issue-<N>` in a fleet hosting
#         2+ repos (every repo's #N spells that; the key must carry the repo slug,
#         `<slug>:issue-<N>`, as @origin / worker_ids have since #789)
#   ① @worktree, once stamped, is the scratch's identity; the pane cwd is read ONLY
#     when no @worktree exists (a crash-restored scratch) — never as a second chance
#     for a window whose stamp said otherwise
# A bare key in a fleet of ONE repo is read as that repo's (issue #1939): it
# matches the windows a qualified key would.
fleet_win_for_key() {
  local key="${1:-}" sock="${2:-}" wl line wid rest iss wt pth cand bn sn pre='' wsess fleet hits='' n names
  # `<slug>:<key>` (issue #789): match the bare key, then require the window's repo.
  # `agent:<name>` (issue #4341): the session started from that agent file.
  case "$key" in agent:?*) fleet_win_for_agent "${key#agent:}" "$sock"; return $? ;; esac
  case "$key" in ?*:?*) pre=${key%%:*}; key=${key#*:} ;; esac
  case "$key" in
    issue-*|scratch-*) sn=${key#*-}; case "$sn" in ''|*[!0-9]*) return 1 ;; esac ;;
    *) return 1 ;;
  esac
  fleet="$sock"; [ -n "$fleet" ] || fleet=$(fleet_current_session 2>/dev/null)
  if [ -z "$pre" ] && [ -n "$fleet" ]; then
    # a bare key is read in a one-repo fleet (issue #1939): `issue:<N>` with no repo
    case "$key" in issue-*)
      if [ "$(fleet_repos "$fleet" | grep -c .)" -ge 2 ]; then
        printf 'fleet: %s is ambiguous in %s — the fleet hosts several repos and each may bind #%s; qualify the key with the repo slug (<slug>:%s)\n' \
          "$key" "$fleet" "${key#issue-}" "$key" >&2
        return 2
      fi ;;
    esac
  fi
  # window_name is NOT read here: the free-text field would have to ride the same
  # `|` separator (a tab/0x1f separator prints as a literal `\037` on tmux ≤3.4).
  if [ -n "$sock" ]; then
    wl=$(fleet_lw '#{window_id}|#{session_name}|#{@issue}|#{@worktree}|#{pane_current_path}' tmux -L "$sock")
  else
    wl=$(fleet_lw '#{window_id}|#{session_name}|#{@issue}|#{@worktree}|#{pane_current_path}')
  fi
  [ -n "$wl" ] || return 1
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    wid=${line%%|*};  rest=${line#*|}
    wsess=${rest%%|*}; rest=${rest#*|}
    iss=${rest%%|*};  rest=${rest#*|}
    wt=${rest%%|*};   pth=${rest#*|}
    case "$key" in
      issue-*)
        [ -n "$iss" ] && [ "issue-$iss" = "$key" ] && _fleet_wfk_repo_ok && hits="$hits$wid"$'\n'
        ;;
      scratch-*)
        if [ -n "$wt" ]; then cand=$wt; else cand=$pth; fi   # ① the stamp, else the cwd — not both
        bn=${cand##*/}
        case "$bn" in
          scratch-*)   sn=${bn#scratch-} ;;
          *-scratch-*) sn=${bn##*-scratch-} ;;
          *)           sn='' ;;
        esac
        case "$sn" in
          ''|*[!0-9]*) ;;
          *) [ "scratch-$sn" = "$key" ] && _fleet_wfk_repo_ok && hits="$hits$wid"$'\n' ;;
        esac
        ;;
    esac
  done <<EOF
$wl
EOF
  n=$(printf '%s' "$hits" | grep -c .)
  case "$n" in
    0) return 1 ;;
    1) printf '%s' "${hits%%$'\n'*}"; return 0 ;;
  esac
  # Two (or more) windows answer to one key: AMBIGUOUS. Named on stderr so the
  # operator can see which; nothing on stdout, so no caller can act on a pick.
  names=$(printf '%s' "$hits" | while IFS= read -r wid; do
      [ -n "$wid" ] || continue
      if [ -n "$sock" ]; then tmux -L "$sock" display-message -p -t "$wid" "$FLEET_SESSION_FMT:#{window_name}" 2>/dev/null
      else tmux display-message -p -t "$wid" "$FLEET_SESSION_FMT:#{window_name}" 2>/dev/null; fi
    done | paste -sd, - | sed 's/,/, /g')
  printf 'fleet: %s%s is ambiguous — %s windows match: %s\n' "${pre:+$pre:}" "$key" "$n" "$names" >&2
  return 2
}

# ---- worker identity → where it lives (issue #1420, EPIC #1419 C1) -------------
# A window id or `<sess>:<idx>` means something only on the server that minted it;
# the durable address of a worker is its worker_id (docs/dev/FLEET-HUB.md «Worker
# identity»): `<fleet UUID>/<key>`, the key being the same `issue-<N>` /
# `scratch-<N>` / `<slug>:issue-<N>` spelling @origin carries. These helpers answer
# "is that worker HERE, and in which window?" — and, only when it is not and the
# cross-machine hub is switched on (CCQUOTA_FLEET=1), "which node has it?". The
# local answer is today's fleet_win_for_key, unchanged; the hub branch only ever
# reads a local cache, never the network.
#
# Scripts take such a target as `wid:<worker_id>` (or `wid:<key>`, meaning THIS
# fleet). A local hit runs the script's existing path; `remote`/`unknown` refuse
# with a one-line reason, and never fall through to a same-numbered local window.

# fleet_identity_triplet <sess> → `<sess>\0<repo>\0<checkout>\0` — the fleet's OWN
# identity, the three things its UUID hashes: the fleet conf's FLEET_REPO and
# FLEET_MAIN (its first repo), never a pane's. The ONE place it is read, shared by
# fleet_uuid below and fleet-control-read.sh's inventory (what fleet_control.py
# mints the UUID the hub registers from), so the two cannot drift (issue #1498).
# The inventory runs under a scrubbed environment (fleet_control.py environment())
# with no TMUX, so this rebuilds exactly that view from inside any pane:
#   - TMUX unset: fleet_load_conf lays the WINDOW's repo overlay on top (issue
#     #788) — a pane of the second repo minted that repo's UUID (issue #1491);
#   - FLEET_REPO / FLEET_MAIN unset and the global conf re-read: a pane's
#     environment can carry the window's repo exported (a launcher, a hook, a
#     caller that loaded another conf) — the conf then fills only what it sets,
#     and a value it leaves out would come from the pane, never the fleet.
# NUL-separated (a checkout path is arbitrary text); pipe it, never `$(…)` it.
fleet_identity_triplet() {
  local sess="${1:-}"
  [ -n "$sess" ] || return 1
  ( unset TMUX TMUX_PANE FLEET_REPO FLEET_MAIN
    if [ -z "${FLEET_SKIP_GLOBAL_CONF:-}" ]; then
      [ -n "${_FLEET_LIB_DIR:-}" ] && [ -f "$_FLEET_LIB_DIR/../fleet.conf" ] && . "$_FLEET_LIB_DIR/../fleet.conf" >/dev/null 2>&1
      [ -f "$FLEET_CONF_DIR/fleet.settings" ] && . "$FLEET_CONF_DIR/fleet.settings" >/dev/null 2>&1
      [ -f "$FLEET_CONF_DIR/fleet.conf" ] && . "$FLEET_CONF_DIR/fleet.conf" >/dev/null 2>&1
    fi
    # An old-layout conf about to be migrated (fleet_conf_repo_migrate freezes the
    # identity first) still names its repo: those lines ARE its identity, read as
    # they always were — the conf is not read for hosting any more (#4806).
    _fit_cf=$(fleet_conf_file "$sess")
    if [ -f "$_fit_cf" ] && _fleet_conf_txt_names_repo "$(_fleet_conf_sans_global "$_fit_cf")"; then
      eval "$(_fleet_conf_sans_global "$_fit_cf")"
    else
      fleet_load_conf "$sess" >/dev/null 2>&1
    fi
    printf '%s\0' "$sess" "${FLEET_REPO:-}" "${FLEET_MAIN:-}" )
}

# fleet_uuid <sess> → the fleet's durable UUID, FROZEN once (issue #1936): the
# first call computes it — uuid5(<machine id>, canonical JSON of
# fleet_identity_triplet), byte-for-byte what fleet_control.py's inventory used to
# mint from the fleet conf's OWN repo and checkout (issues #1491, #1498) — and
# writes it to fleets/<sess>/identity (fleet_identity_file, 0600: the UUID, then the
# triplet it hashed — issue #3397); every
# later call reads only that file. So a fleet's identity depends on NO repo: a
# FLEET_REPO / FLEET_MAIN that moves or leaves the conf changes nothing, and the
# hub's sessions, leases and records keep their fleet. fleet-install-apply.sh's
# conf pass freezes every fleet before anything rewrites a conf; the inventory
# (fleet-control-read.sh → fleet_control.py) and fleet_uuid_home read the file.
# Only a CONFIGURED fleet is frozen — a name with no conf gets the computed value
# and nothing written. A machine whose control database has no machine id yet
# (fleet-control.py never ran) and no frozen file has no fleet UUID — nothing,
# rc 1 — and so no worker_id either; nothing here creates a machine id.
fleet_identity_file() { printf '%s' "$FLEET_CONF_DIR/fleets/${1:-_}/identity"; }
fleet_uuid() {
  local sess="${1:-}" db="$FLEET_CONF_DIR/control/state.sqlite3" idf u
  [ -n "$sess" ] || return 1
  idf=$(fleet_identity_file "$sess")
  if [ -f "$idf" ]; then
    u=$(head -1 "$idf" 2>/dev/null | tr -d '[:space:]' | tr 'A-F' 'a-f')
    case "$u" in
      ????????-????-????-????-????????????) printf '%s\n' "$u"; return 0 ;;
    esac                               # a damaged file: recompute + rewrite below
  fi
  [ -f "$db" ] || return 1
  u=$(fleet_identity_triplet "$sess" | python3 -c '
import json, sqlite3, sys, uuid
from urllib.parse import quote
try:
    parts = sys.stdin.buffer.read().decode("utf-8").split("\0")
    if len(parts) != 4 or parts[3] != "":
        sys.exit(1)
    con = sqlite3.connect("file:%s?mode=ro" % quote(sys.argv[1]), uri=True)
    row = con.execute("SELECT value FROM metadata WHERE key='"'"'machine_id'"'"'").fetchone()
    name = json.dumps(parts[:3], ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    print(uuid.uuid5(uuid.UUID(row[0]), name))
    print(name)
except Exception:
    sys.exit(1)
' "$db" 2>/dev/null) && [ -n "$u" ] || return 1
  if [ "${2:-}" != --read-only ] && [ -f "$(fleet_conf_file "$sess")" ]; then _fleet_identity_write "$idf" "$u"; fi
  printf '%s\n' "${u%%$'\n'*}"
}

# _fleet_identity_write <file> <uuid>[\n<triplet JSON>] — atomic (temp + rename),
# 0600. Two first calls racing compute the same value, so whichever rename lands
# last is the same. Line 2 is the triplet the UUID was minted from (issue #3397):
# the inventory reports THAT repo + checkout beside the frozen UUID, so the hub's
# re-derivation adds up whatever the fleet's repos did since.
_fleet_identity_write() {
  local f="$1" tmp
  mkdir -p "${f%/*}" 2>/dev/null || return 0
  tmp=$(umask 077; mktemp "${f}.XXXXXX" 2>/dev/null) || return 0
  printf '%s\n' "$2" > "$tmp" && chmod 600 "$tmp" 2>/dev/null && mv -f "$tmp" "$f" 2>/dev/null \
    || rm -f "$tmp" 2>/dev/null
  return 0
}

# ---- a session's lifelong identity: @fleet_id (issue #1646, EPIC #1645 C1) ------
# A key (`issue-<N>` / `scratch-<N>`) is a NAME a window wears, and it changes under
# the session: a scratch once bound to an issue (the retired bind, #4898) stopped
# answering to `scratch-<N>`, so every child whose @origin said so lost its parent —
# reports ledgered into a book nobody reads, sidebar rows sunk to the top level.
# @fleet_id is a UUID minted ONCE per session — at spawn (dash-issue-session.sh /
# dash-raw-session.sh stamp it with the window's first command), else on the first
# fleet_window_fid that asks — and carried verbatim by every road a session takes
# to another window: fleet-restore (the map's FID row), fleet-migrate, fleet-move
# (local and through the hub). It is never re-minted; /clear and a handoff never
# touch it. A spawn records the parent's as @origin_fid beside @origin, and every
# resolver asks for it FIRST, falling back to the key only when it has none.
# Its worker_id is `<fleet UUID>/<fleet_id>`; the old `<fleet UUID>/<key>` stays a
# readable alias for one version (EPIC #1645 rule 2): _fleet_wid_split takes both.
# shellcheck disable=SC2034  # the one spelling of the shape: fleet_is_fid globs it, a caller may grep -E it
FLEET_FID_RE='[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'

# fleet_is_fid <s> — a canonical (lowercase, hyphenated) UUID? A `case`, never a
# `printf | grep` (issue #4261): the restore snapshot asks it of every retired mark
# — ~4,000 on a busy login — and the pipe's two forks each made that one collector
# minute 55 s and ~8,000 processes. The pattern is FLEET_FID_RE spelled as a glob;
# the class lists its digits, as a bash range follows the locale's collation (A-F too).
fleet_is_fid() {
  case "${1:-}" in
    [0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef]-[0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef]-[0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef]-[0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef]-[0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef]) return 0 ;;
  esac
  return 1
}

# fleet_fid_mint → a fresh @fleet_id (uuid4), rc 1 when nothing on PATH can mint.
fleet_fid_mint() {
  local f
  f=$(uuidgen 2>/dev/null | tr 'A-F' 'a-f')
  fleet_is_fid "$f" || f=$(python3 -c 'import uuid; print(uuid.uuid4())' 2>/dev/null)
  fleet_is_fid "$f" || return 1
  printf '%s' "$f"
}

# fleet_window_fid <sess> <window> [<sock>] → that window's @fleet_id, minting and
# stamping one first if it has none (a window spawned before #1646, or by a road
# that does not stamp). rc 1: no such window, or nothing could mint. The stored
# value is re-read after the stamp, so two racing first asks print the same one.
fleet_window_fid() {
  local sess="${1:-}" w="${2:-}" sock="${3:-}" f
  [ -n "$w" ] || return 1
  if [ -n "$sock" ]; then f=$(tmux -L "$sock" show-options -wqv -t "$w" @fleet_id 2>/dev/null)
  else f=$(_fleet_tmux "$sess" show-options -wqv -t "$w" @fleet_id 2>/dev/null); fi
  fleet_is_fid "$f" && { printf '%s' "$f"; return 0; }
  f=$(fleet_fid_mint) || return 1
  if [ -n "$sock" ]; then
    tmux -L "$sock" set-window-option -t "$w" @fleet_id "$f" 2>/dev/null || return 1
    f=$(tmux -L "$sock" show-options -wqv -t "$w" @fleet_id 2>/dev/null)
  else
    _fleet_tmux "$sess" set-window-option -t "$w" @fleet_id "$f" 2>/dev/null || return 1
    f=$(_fleet_tmux "$sess" show-options -wqv -t "$w" @fleet_id 2>/dev/null)
  fi
  fleet_is_fid "$f" || return 1
  printf '%s' "$f"
}

# ---- the fleet closed it on purpose: a retired @fleet_id (issue #1840) ---------
# A session window that vanishes while unfinished is pulled back on the next tick
# (fleet-restore.sh --auto) — unless the FLEET closed it: the cleanup daemon's
# reap, dash ⌃x, the recovery page's q, a move, a stop. tmux cannot
# say who killed a window (no after-kill-window hook, and the window's options are
# gone by then), so each of those closers marks the identity first, while the
# window still answers: one empty file per @fleet_id under global/retired/. A
# window already gone marks nothing (a SessionEnd hook arriving after a person's
# kill-window must not excuse it). FLEET_PULLBACK_RETIRED_DIR is the test seam.
fleet_retired_dir() { printf '%s' "${FLEET_PULLBACK_RETIRED_DIR:-$FLEET_CONF_DIR/global/retired}"; }

# fleet_win_retire <window> [<sock>] [<why>] — mark that window's session as closed by
# the fleet. Never fails; a window with no @fleet_id has nothing to mark. <why> (a
# reap, a stop, an exit) also ends its ID — fleet_id_close, below.
# --- which login a fleet runs under, on the CLIENT (issue #2430) ---------------
# One person may hold two logins on one machine (mac-b: erin + dave, #2210), each
# with its own fleet. The hub places a session in either; the client must ssh in
# AS THE LOGIN THAT HOLDS IT — the far end only finds a worker in its own login's
# fleets, so the wrong login answers "not live". The map is
# $FLEET_C/global/fleet_logins: `<fleet UUID>\t<login>` per line, the last line for
# a UUID wins. Written from the place answer (fleet-client-place.sh) and from
# every fleet_sessions round (fleet-hub-sessions.sh, the rows' fleet_id +
# os_user); read by fleet-remote-view.sh before it connects. No line for a
# fleet ⇒ no login named ⇒ the person's default login, byte for byte as before.
# It is a ROUTING map (which fleet a (machine, login) is — fleet_view.far_reopen_wid)
# and is NOT read to choose a login: the 看台's peer windows, far_where, go_far,
# open_shell and fleet-peerlink.py wanted_targets ask the hub's account table
# (fleet-peerlink.py person_login: /v1/node/peers `accounts`, kept in
# peerlink/peers.json) — one login there, else no window, never a guess
# (BREAK-IT peer-window-other-login, peer-login-not-from-accounts).
fleet_login_map_file() { printf '%s/global/fleet_logins' "$FLEET_C"; }
# fleet_fleet_login <worker_id | fleet UUID> → its login on stdout; rc 1 unknown
fleet_fleet_login() {
  local u="${1#wid:}"
  u=${u%%/*}
  case "$u" in ''|*[!0-9A-Za-z-]*) return 1 ;; esac
  awk -F'\t' -v u="$u" '$1 == u && $2 != "" { l = $2 } END { if (l == "") exit 1; print l }' \
    "$(fleet_login_map_file)" 2>/dev/null
}
# fleet_fleet_login_put <fleet UUID> <login> — remember it (a valid login only)
fleet_fleet_login_put() {
  local u="${1:-}" l="${2:-}" f
  case "$u" in ''|*[!0-9A-Za-z-]*) return 1 ;; esac
  case "$l" in ''|[!a-z0-9_]*|*[!a-z0-9_.-]*) return 1 ;; esac   # a digit first too (a Mac short name)
  [ "$(fleet_fleet_login "$u" 2>/dev/null)" = "$l" ] && return 0
  f=$(fleet_login_map_file)
  mkdir -p "${f%/*}" 2>/dev/null || return 1
  printf '%s\t%s\n' "$u" "$l" >> "$f"
}

fleet_win_retire() {
  local w="${1:-}" sock="${2:-}" why="${3:-}" f d o
  [ -n "$w" ] || return 0
  if [ -n "$sock" ]; then f=$(tmux -L "$sock" show-options -wqv -t "$w" @fleet_id 2>/dev/null)
  else f=$(tmux show-options -wqv -t "$w" @fleet_id 2>/dev/null); fi
  fleet_is_fid "$f" || return 0
  # Another window still carries this ID (T847): it is not over — neither mark it
  # retired nor end it; the last window to go does.
  o=$sock; [ -n "$o" ] || { o=${TMUX:-}; o=${o%%,*}; o=${o##*/}; }
  if [ -n "$why" ] && o=$(fleet_fid_shared "$f" "$o" "$w"); then
    printf 'fleet: %s 还在 %s 跑 — 不结束这个 ID（%s 只关这一个窗口）\n' "$f" "${o#*	}" "$w" >&2
    return 0
  fi
  d=$(fleet_retired_dir)
  [ -d "$d" ] || mkdir -p "$d" 2>/dev/null
  : > "$d/$f" 2>/dev/null
  # A third word — why — is a close that ENDS the window's ID (EPIC T497 C4, S7): its
  # ledger says `closed`, so a window that never reported reads 已退出 and a report
  # or message for it goes to its successor / parent. A move, a park or a migrate
  # retires without one: the ID goes on in the next window.
  [ -n "$why" ] && fleet_id_close "$f" "$why"
  return 0
}
# fleet_id_window <ID> — the live window carrying that @fleet_id on any of this
# login's fleets: `<socket>\t<window>`; rc 1 none (EPIC T497 C4).
fleet_id_window() {
  local s w
  fleet_is_fid "${1:-}" || return 1
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    w=$(fleet_win_for_fid "$1" "$s" 2>/dev/null) || continue
    [ -n "$w" ] && { printf '%s\t%s\n' "$s" "$w"; return 0; }
  done <<EOF
$(fleet_sockets 2>/dev/null)
EOF
  return 1
}
# One record, one window (T847). A second window opened on a record that still had
# one took the same @fleet_id (the record's ID, EPIC T644 C2); when the copy was
# reaped its close ended the ID — and the hub ended the record — while the first
# window still worked (T842 / T844, 2026-10-21). These are the readers both rails use:
# a spawner asks fleet_task_running before it opens a window for a record, and a
# close asks fleet_fid_shared before it ends an ID another window still carries.
#   fleet_task_windows <T<n>> [<ID>] → every window on this login's fleets that runs
#       the record — its @task is <T<n>>, or its @fleet_id is <ID>:
#       `<socket>\t<window>\t<claude_state>` a line; rc 1 none
#   fleet_task_running <T<n>> [<ID>] → the first of them whose agent has not exited:
#       `<socket>\t<window>`; rc 1 none
#   fleet_fid_shared <ID> <socket> <window> → another window (not <window> on
#       <socket>) carrying <ID>: `<socket>\t<window>`; rc 1 none
fleet_task_windows() {
  local t="${1:-}" f="${2:-}" s wid wt wf st out=''
  case "$t" in T[1-9]*) ;; *) t='' ;; esac
  fleet_is_fid "$f" || f=''
  [ -n "$t$f" ] || return 1
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    while IFS='|' read -r wid wt wf st; do
      [ -n "$wid" ] || continue
      { [ -n "$t" ] && [ "$wt" = "$t" ]; } || { [ -n "$f" ] && [ "$wf" = "$f" ]; } || continue
      out="$out$s	$wid	$st
"
    done <<EOF
$(fleet_lw '#{window_id}|#{@task}|#{@fleet_id}|#{@claude_state}' tmux -L "$s" 2>/dev/null)
EOF
  done <<EOF
$(fleet_sockets 2>/dev/null)
EOF
  [ -n "$out" ] || return 1
  printf '%s' "$out"
}
fleet_task_running() {
  local s w st
  while IFS='	' read -r s w st; do
    [ -n "$w" ] && [ "$st" != exited ] || continue
    printf '%s\t%s\n' "$s" "$w"; return 0
  done <<EOF
$(fleet_task_windows "${1:-}" "${2:-}")
EOF
  return 1
}
fleet_fid_shared() {
  local f="${1:-}" xs="${2:-}" xw="${3:-}" s w st
  fleet_is_fid "$f" || return 1
  while IFS='	' read -r s w st; do
    [ -n "$w" ] || continue
    [ "$s" = "$xs" ] && [ "$w" = "$xw" ] && continue
    printf '%s\t%s\n' "$s" "$w"; return 0
  done <<EOF
$(fleet_task_windows '' "$f")
EOF
  return 1
}
# fleet_id_take <ID> — who takes a report / message meant for that ID, by the ID
# ledger (fleet-id.sh route: itself while open, else its successor down the prev
# chain, else up its parent): `<ID>\t<how>\t<socket>\t<window>`. rc 1 nobody here
# (the person's reminder), rc 2 the ledger does not know it (the caller's old road).
fleet_id_take() {
  local r t how loc
  fleet_is_fid "${1:-}" || return 2
  r=$(bash "$_FLEET_LIB_DIR/fleet-id.sh" route "$1" 2>/dev/null)
  t=${r%%$'\t'*}; how=${r#*$'\t'}
  [ "$how" = unknown ] && return 2
  fleet_is_fid "$t" || return 1
  loc=$(fleet_id_window "$t") || return 1
  printf '%s\t%s\t%s\n' "$t" "$how" "$loc"
}
# fleet_id_close <ID> <reason> — the ledger's `closed` (idempotent; never fails).
fleet_id_close() {
  fleet_is_fid "${1:-}" || return 0
  [ -f "$_FLEET_LIB_DIR/fleet_id.py" ] || return 0
  python3 "$_FLEET_LIB_DIR/fleet_id.py" close "$1" --reason "${2:-closed}" >/dev/null 2>&1 || :
  return 0
}

# fleet_fid_retired <fid> — rc 0 when the fleet closed that session on purpose.
fleet_fid_retired() {
  fleet_is_fid "${1:-}" && [ -f "$(fleet_retired_dir)/$1" ]
}

# ---- a session's birth: @born (issue #1750)------------------------------------
# The epoch a session was spawned — the list's ORDER (tmux-dashboard-rows.sh seg_v):
# a row sits where it was born, whatever its state, so it never jumps. Stamped once
# at spawn (dash-issue-session.sh / dash-raw-session.sh) with the time of the
# spawn — NOT the window's window_created: a warm-pool window (#448) was built
# long before the session it now holds was asked for — and carried verbatim beside
# @fleet_id by fleet-migrate and fleet-move (the bundle's `<sid>.born`, beside
# `<sid>.fleet-id`), so a session taken over on another machine keeps its place
# on every list. A window with no @born (spawned before #1750, or by a road that
# does not stamp) reads as its window_created: the list and the hub's inventory
# both read `#{?@born,#{@born},#{window_created}}`.

# fleet_window_born <sess> <window> [<sock>] → that window's @born, stamping it with
# NOW first if it has none (the spawn). Never re-stamped: a window that already
# carries one (a migrated / moved session) keeps it. rc 1: no such window.
fleet_window_born() {
  local sess="${1:-}" w="${2:-}" sock="${3:-}" b
  [ -n "$w" ] || return 1
  if [ -n "$sock" ]; then b=$(tmux -L "$sock" show-options -wqv -t "$w" @born 2>/dev/null)
  else b=$(_fleet_tmux "$sess" show-options -wqv -t "$w" @born 2>/dev/null); fi
  case "$b" in ''|*[!0-9]*) ;; *) printf '%s' "$b"; return 0 ;; esac
  b=$(date +%s)
  if [ -n "$sock" ]; then tmux -L "$sock" set-window-option -t "$w" @born "$b" 2>/dev/null || return 1
  else _fleet_tmux "$sess" set-window-option -t "$w" @born "$b" 2>/dev/null || return 1; fi
  printf '%s' "$b"
}

# fleet_win_for_fid <fleet_id> [<sock>] — fleet_win_for_key's twin for an identity:
# the live window carrying @fleet_id <fleet_id> on this fleet's socket. Same rails:
# rc 0 + the id, rc 1 NOTFOUND, rc 2 AMBIGUOUS (two windows carry it — a copy made
# by hand — said on stderr, never a pick).
fleet_win_for_fid() {
  local fid="${1:-}" sock="${2:-}" wl line wid f hits='' n
  fleet_is_fid "$fid" || return 1
  if [ -n "$sock" ]; then wl=$(fleet_lw '#{window_id}|#{@fleet_id}' tmux -L "$sock")
  else wl=$(fleet_lw '#{window_id}|#{@fleet_id}'); fi
  [ -n "$wl" ] || return 1
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    wid=${line%%|*}; f=${line#*|}
    [ "$f" = "$fid" ] || continue
    hits="$hits$wid"$'\n'
  done <<EOF
$wl
EOF
  n=$(printf '%s' "$hits" | grep -c .)
  case "$n" in
    0) return 1 ;;
    1) printf '%s' "${hits%%$'\n'*}"; return 0 ;;
  esac
  printf 'fleet: identity %s is ambiguous — %s windows carry it: %s\n' "$fid" "$n" \
    "$(printf '%s' "$hits" | paste -sd, - | sed 's/,/, /g')" >&2
  return 2
}

# fleet_is_idcode <s> — rc 0 when <s> is written as an ID's short code (EPIC T497
# C11): `#K3F9`, a bare `K3F9` (any case — letter first, Crockford base32, 4–26),
# or the old `T-hfkc7` (compat-1v: 下一批删). A key (`issue-<N>`, `scratch-<N>`,
# `<slug>:…`, `agent:…`) always has a `-` or `:`, so the two never meet.
fleet_is_idcode() {
  case "${1:-}" in
    [Tt]-?*) return 0 ;;
    '#'?*) _fleet_bare_code "${1#\#}" ;;
    *) _fleet_bare_code "${1:-}" ;;
  esac
}
_fleet_bare_code() {
  case "${1:-}" in
    [A-Za-z][0-9A-Za-z][0-9A-Za-z][0-9A-Za-z]*) case "$1" in *[!0-9A-Za-z]*|*[Uu]*) return 1 ;; esac
       [ "${#1}" -le 26 ] ;;
    *) return 1 ;;
  esac
}

# fleet_id_resolve <code | fleet_id> [<sock>] → the one full ID a short code names
# (EPIC T497 C1): every ID the ledger knows plus every live window's on <sock> (else
# this pane's server). rc 1 none, rc 2 AMBIGUOUS — the candidates on one stderr line,
# never a pick (bin/fleet_id.py resolve).
fleet_id_resolve() {
  local code="${1:-}" sock="${2:-}" live
  if [ -n "$sock" ]; then live=$(fleet_lw '#{@fleet_id}' tmux -L "$sock" 2>/dev/null)
  else live=$(fleet_lw '#{@fleet_id}' 2>/dev/null); fi
  FLEET_ID_LIVE="$live" python3 "$_FLEET_LIB_DIR/fleet_id.py" resolve "$code"
}

# fleet_win_for_addr <key | fleet_id | code> [<sock>] — the one entry for an
# address that may be any: an identity goes to fleet_win_for_fid, a short code
# (`K3F9` / `#K3F9`, EPIC T497 C11; the old `T-k3f9q` for one version) through
# fleet_id_resolve first, a key to fleet_win_for_key.
fleet_win_for_addr() {
  local f
  if fleet_is_fid "${1:-}"; then fleet_win_for_fid "$@"
  elif fleet_is_idcode "${1:-}"; then
    f=$(fleet_id_resolve "$1" "${2:-}") || return $?
    fleet_win_for_fid "$f" "${2:-}"
  else fleet_win_for_key "$@"; fi
}

# fleet_worker_id <sess> <window> → that window's worker_id, `<fleet UUID>/<fleet_id>`
# (issue #1646), or nothing (no fleet UUID on this machine, or a window with no
# durable key — fleet_window_okey: a panel is no worker). A window that cannot get
# an identity (nothing can mint) keeps the old `<fleet UUID>/<key>`.
fleet_worker_id() {
  local u k f
  k=$(fleet_window_okey "${1:-}" "${2:-}"); [ -n "$k" ] || return 1
  u=$(fleet_uuid "${1:-}") && [ -n "$u" ] || return 1
  f=$(fleet_window_fid "${1:-}" "${2:-}") || f=''
  printf '%s/%s' "$u" "${f:-$k}"
}

# fleet_worker_id_key <sess> <window> → the OLD form, `<fleet UUID>/<key>` — a
# readable label (a relay's `from`, the hub's lease holder), never an address.
fleet_worker_id_key() {
  local u k
  k=$(fleet_window_okey "${1:-}" "${2:-}"); [ -n "$k" ] || return 1
  u=$(fleet_uuid "${1:-}") && [ -n "$u" ] || return 1
  printf '%s/%s' "$u" "$k"
}

# _fleet_wid_split <target> → `<uuid>\t<key-or-fleet_id>` (uuid empty for a bare
# one), rc 1 when the target (an optional `wid:` prefix stripped) is no worker_id:
# `<fleet UUID>/<fleet_id>` (issue #1646), the old `<fleet UUID>/<key>`, or either
# half alone (this fleet's).
_fleet_wid_split() {
  local t="${1#wid:}" u='' k
  case "$t" in */*) u=${t%%/*}; k=${t#*/} ;; *) k=$t ;; esac
  if [ -n "$u" ]; then
    fleet_is_fid "$u" || return 1
  fi
  if ! fleet_is_fid "$k"; then
    printf '%s' "$k" | grep -Eqx '([A-Za-z0-9][A-Za-z0-9._-]{0,127}:)?(issue|scratch)-[1-9][0-9]{0,9}' || return 1
  fi
  printf '%s\t%s' "$u" "$k"
}

# fleet_wid_home <target> [<sess>] → the LOCAL fleet a worker_id belongs to: the
# fleet whose UUID it names, or <sess> (default: the caller's) for a bare key.
# rc 1 = another machine's fleet (or a fleet no longer configured here), rc 2 =
# not a worker_id at all. Says nothing about whether the worker is live.
fleet_wid_home() {
  local sp u s
  sp=$(_fleet_wid_split "${1:-}") || return 2
  u=${sp%%$'\t'*}
  if [ -z "$u" ]; then
    s="${2:-}"; [ -n "$s" ] || s=$(fleet_current_session 2>/dev/null)
    [ -n "$s" ] || return 1
    printf '%s' "$s"; return 0
  fi
  fleet_uuid_home "$u"
}

# fleet_uuid_home <fleet UUID> → the fleet configured HERE under that UUID; rc 1
# for another machine's (or a fleet no longer configured here).
fleet_uuid_home() {
  local s _c
  [ -n "${1:-}" ] || return 1
  while IFS=$'\t' read -r s _c; do
    [ -n "$s" ] || continue
    [ "$(fleet_uuid "$s")" = "$1" ] && { printf '%s' "$s"; return 0; }
  done <<EOF
$(fleet_each_conf)
EOF
  return 1
}

# A message no worker sent (issue #1649, EPIC #1645 C10): a shell, a daemon or the
# hub pane — no pane bound to a session key — sends as the PERSON at this login,
# `<fleet UUID>/operator@<login>`. The hub takes it only from the node reporting
# that fleet and only when <login> is the login the fleet runs under, so it labels
# the message truthfully and cannot be picked. A `from`, never an address.
#
# fleet_sender_session [<socket>] → the fleet a pane-less sender speaks from: the
# caller's session, else the one on <socket>, else this login's first fleet (one
# fleet per login, issue #980). Empty (rc 1) when the login has none.
fleet_sender_session() {
  local s='' _c first=''
  # Outside tmux a bare `tmux display-message` asks the DEFAULT server — not a fleet.
  [ -n "${TMUX:-}" ] && s=$(fleet_current_session 2>/dev/null)
  [ -n "$s" ] && { printf '%s' "$s"; return 0; }
  while IFS=$'\t' read -r s _c; do
    [ -n "$s" ] || continue
    [ -n "$first" ] || first=$s
    [ -n "${1:-}" ] && [ "$(fleet_socket "$s")" = "$1" ] && { printf '%s' "$s"; return 0; }
  done <<EOF
$(fleet_each_conf)
EOF
  [ -n "$first" ] && [ -z "${1:-}" ] || return 1
  printf '%s' "$first"
}

# fleet_operator_sender <sess> → `<fleet UUID>/operator@<login>`; rc 1 without a
# fleet UUID or with a login the hub's pattern would refuse.
fleet_operator_sender() {
  local u l
  u=$(fleet_uuid "${1:-}") && [ -n "$u" ] || return 1
  l=$(id -un 2>/dev/null)
  case "$l" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  [ "${#l}" -le 64 ] || return 1
  printf '%s/operator@%s' "$u" "$l"
}

# fleet_is_operator_sender <from> — 0 for `<fleet UUID>/operator@<login>`.
fleet_is_operator_sender() {
  case "${1:-}" in */operator@*) ;; *) return 1 ;; esac
  fleet_is_fid "${1%%/*}" || return 1
  case "${1#*/operator@}" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  return 0
}

# ---- the hub switch, per fleet (issue #1539) ---------------------------------
# CCQUOTA_FLEET=1 switches the cross-machine hub module on. docs/dev/FLEET-HUB.md has
# always said «in the fleet's conf», but the collector, the status bar and the
# spawn path read it from the ENVIRONMENT — the install's fleet.conf /
# fleet.settings — so it was machine-wide in practice. fleet_hub_on <sess> is the
# per-fleet read: the fleet conf's own CCQUOTA_FLEET line decides for that fleet
# (`=0` opts one fleet out of a login-wide 1, `=1` opts one in); a conf that does
# not spell it — and no <sess> at all — reads the environment exactly as before
# (the degenerate case). Pure shell, no fork: the sidebar calls it per render.
# docs/dev/LOCAL-AND-HUB.md is the matrix of what each mode decides.
fleet_hub_on() {
  local sess="${1:-}" f line v='' hit=0
  if [ -n "$sess" ]; then
    f="$FLEET_CONF_DIR/fleets/$sess/conf"; [ -f "$f" ] || fleet_conf_reserved "$sess" || f="$FLEET_CONF_DIR/$sess.conf"
    if [ -f "$f" ]; then
      while IFS= read -r line || [ -n "$line" ]; do
        line="${line#"${line%%[![:space:]]*}"}"
        case "$line" in "export "*|"export	"*) line="${line#export}"; line="${line#"${line%%[![:space:]]*}"}" ;; esac
        case "$line" in CCQUOTA_FLEET=*) ;; *) continue ;; esac
        v=${line#*=}; v=${v%%#*}; v=${v%"${v##*[![:space:]]}"}
        v=${v#\"}; v=${v%\"}; v=${v#\'}; v=${v%\'}; hit=1
      done < "$f"
    fi
  fi
  [ "$hit" = 1 ] || v="${CCQUOTA_FLEET:-0}"
  [ "$v" = 1 ]
}

# fleet_hub_any → rc 0 when the hub is on for ANY fleet configured on this login
# (a machine-wide daemon serving every fleet runs its hub phase when one fleet
# needs it). No fleet configured: the environment, as before.
fleet_hub_any() {
  local s _c n=0
  while IFS='	' read -r s _c; do
    [ -n "$s" ] || continue
    n=1; fleet_hub_on "$s" && return 0
  done <<EOF
$(fleet_each_conf)
EOF
  [ "$n" = 0 ] && [ "${CCQUOTA_FLEET:-0}" = 1 ]
}

# fleet_hub_nudge — «a window's state just changed: report it now» (issue #1481).
# The ccquota agent reports every window every 5 s; the other machines' sidebars
# fetch the hub's list every 10 s; a window that just went 「在问你」 took up to
# 15 s to show up on another machine. This is the ONE entry point that shortens
# it: touch $FLEET_CONF_DIR/global/hub-nudge — one file per login, the agent's
# own scope — whose mtime the agent polls (250 ms, no fsnotify) and answers with
# an extra heartbeat at once, debounced (100 ms, #1526) and capped (2/s per node), so a
# burst of writes is one beat and a runaway writer cannot flood the hub. Call it
# right after every write of @claude_state / @claude_needs that CHANGES them
# (bin/set-claude-state.sh and bin/tmux-spinner.sh are `sh` and cannot source this
# lib: each carries a byte-equivalent inline copy — KEEP THEM IN SYNC). Off
# unless CCQUOTA_FLEET=1: an empty function, so a one-machine fleet writes
# nothing (CLAUDE.md «Degenerate case is sacred»). A builtin redirection, no
# fork: `: >` truncates an already-empty file and still moves its mtime (APFS,
# ext4 — the agent's test pins it).
fleet_hub_nudge() {
  command -v fleet_idle_activity >/dev/null 2>&1 && fleet_idle_activity
  [ "${CCQUOTA_FLEET:-0}" = 1 ] || return 0
  [ -d "$FLEET_CONF_DIR/global" ] || mkdir -p "$FLEET_CONF_DIR/global" 2>/dev/null || return 0
  : > "$FLEET_CONF_DIR/global/hub-nudge" 2>/dev/null
  return 0
}

# _fleet_hub_node <uuid> <key> → the node the cross-machine hub last saw this
# worker on, or rc 1. Off unless CCQUOTA_FLEET=1. Reads ONE local cache,
# $FLEET_CONF_DIR/control/hub-workers.tsv — `<worker_id>\t<node>` per line, the
# hub's fleet_status flattened — trusted while younger than FLEET_HUB_CACHE_SECS
# (30). A stale or missing cache is refreshed by FLEET_HUB_STATUS_CMD when one is
# configured (it prints that TSV on stdout; EPIC #1419 C2 supplies it); otherwise,
# or when it fails, the hub counts as unreachable: one stderr note, rc 1, and the
# caller carries on as a one-machine fleet. A bare key (no uuid) matches a row
# only when exactly one row ends in it.
_fleet_hub_node() {
  local u="${1:-}" k="${2:-}" f="$FLEET_CONF_DIR/control/hub-workers.tsv" ttl m tmp hits
  [ "${CCQUOTA_FLEET:-0}" = 1 ] || return 1
  ttl="${FLEET_HUB_CACHE_SECS:-30}"; case "$ttl" in ''|*[!0-9]*) ttl=30 ;; esac
  # GNU stat FIRST: `stat -f %m` on GNU means "filesystem status" and exits 0.
  m=$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null) || m=0
  if [ $(( $(date +%s) - ${m:-0} )) -gt "$ttl" ]; then
    if [ -n "${FLEET_HUB_STATUS_CMD:-}" ] && mkdir -p "${f%/*}" 2>/dev/null \
       && tmp=$(mktemp "$f.XXXXXX" 2>/dev/null); then
      if bash -c "$FLEET_HUB_STATUS_CMD" >"$tmp" 2>/dev/null </dev/null; then mv -f "$tmp" "$f"
      else rm -f "$tmp"; printf 'fleet: hub unreachable (FLEET_HUB_STATUS_CMD failed) — only this machine is searched\n' >&2; return 1; fi
    else
      printf 'fleet: hub status cache %s is stale or missing — only this machine is searched\n' "$f" >&2
      return 1
    fi
  fi
  if [ -n "$u" ]; then
    awk -F'\t' -v w="$u/$k" '$1 == w && $2 != "" { print $2; f = 1; exit } END { exit !f }' "$f" 2>/dev/null
    return
  fi
  hits=$(awk -F'\t' -v s="/$k" 'length($1) > length(s) && substr($1, length($1) - length(s) + 1) == s && $2 != "" { print $2 }' "$f" 2>/dev/null)
  [ -n "$hits" ] && [ "$(printf '%s\n' "$hits" | grep -c .)" -eq 1 ] || return 1
  printf '%s' "$hits"
}

# ---- the node token the hub commands act with (issue #1491) ---------------------
# `ccquota lease|place|move` act AS THIS MACHINE'S AGENT: they need CCQUOTA_HUB_URL
# + CCQUOTA_TOKEN — the agent's own enrollment — or they exit 1 「no hub configured」.
# A fleet pane has the URL (fleet conf) but never the token: fleet-node-join.sh
# keeps it in $FLEET_CONF_DIR/node.env (0600) and nothing exported it, so until
# #1491 every hub call from a pane fell back silently, misreported as 「hub
# unreachable」. The token stays OUT of the pane's environment — a worker spawned
# from a pane that carried it would hold a node credential — so it is exported only
# inside the command substitution that runs the hub command (`_fleet_hub_env`), and
# dies with it. A login whose agent predates node.env (its token only in the launchd
# plist) writes the file once with `fleet-hub-node.sh env --write`.

# fleet_node_env_file · _fleet_node_env_val · _fleet_node_separated ·
# _fleet_node_broker · fleet_node_pair: bin/fleet-client-core.sh (#4825).

# fleet_spawn_node_default → what a spawn follows when neither --node nor
# FLEET_SPAWN_NODE names a machine (issue #1721, EPIC #1718 C3): `local` on a
# person's own computer (node.env CCQUOTA_FLEET_PERSONAL=1 while compute is on —
# `fleet node compute on --personal`, a laptop's default), so what its client
# opens runs on it; `auto` everywhere else, exactly as before.
fleet_spawn_node_default() {
  if [ "$(_fleet_node_env_val CCQUOTA_FLEET_PERSONAL 2>/dev/null)" = 1 ] \
     && [ "$(_fleet_node_env_val CCQUOTA_FLEET_COMPUTE 2>/dev/null)" != 0 ]; then
    echo local
  else
    echo auto
  fi
}

# _fleet_hub_env — export the hub credentials the environment lacks, from node.env.
# Call it ONLY inside the subshell that runs the hub command
# (`out=$(_fleet_hub_env; bash -c … )`): the exports must die with that call and
# never reach the caller, nor anything the caller spawns.
_fleet_hub_env() {
  local v
  if [ -z "${CCQUOTA_TOKEN:-}" ] && [ ! -r "$(fleet_node_env_file)" ] && _fleet_node_separated; then
    # separated (issue #1971): URL and token are ONE pair — the broker's
    v=$(_fleet_node_broker) && { export CCQUOTA_HUB_URL="${v%%	*}" CCQUOTA_TOKEN="${v#*	}"; }
    return 0
  fi
  if [ -z "${CCQUOTA_TOKEN:-}" ]; then v=$(_fleet_node_env_val CCQUOTA_TOKEN); [ -n "$v" ] && export CCQUOTA_TOKEN="$v"; fi
  if [ -z "${CCQUOTA_HUB_URL:-}" ]; then v=$(_fleet_node_env_val CCQUOTA_HUB_URL); [ -n "$v" ] && export CCQUOTA_HUB_URL="$v"; fi
  return 0
}

# fleet_node_key_file → this login's signing key (issue #3710): $CCQUOTA_NODE_KEY
# (off = none), else node.key beside node.env — none for a separated login (its
# token is not in the home, and neither may its key be). The agent's start makes
# and registers it (ccquota's nodesig.Ensure) and writes <key>.ok; Go's
# nodesig.LoginKeyPath is the same rule.
fleet_node_key_file() {
  case "${CCQUOTA_NODE_KEY:-}" in
    off) return 1 ;;
    '') _fleet_node_separated && return 1; printf '%s/node.key' "$FLEET_CONF_DIR" ;;
    *) printf '%s' "$CCQUOTA_NODE_KEY" ;;
  esac
}

# fleet_node_auth <METHOD> <URL> <token> → the Authorization value a node request
# to URL carries (issue #3710): its FleetSig signature once the hub took this
# login's key (bin/fleet_node_sig.py auth — a signature is good once and for two
# minutes, so a copied header is worth nothing), else `Bearer <token>`, byte for
# byte as before. Sign right before the call: one value per request.
fleet_node_auth() {
  local key v
  if key=$(fleet_node_key_file) && [ -r "$key" ] && [ -r "$key.ok" ] \
     && v=$(python3 -I "$_FLEET_LIB_DIR/fleet_node_sig.py" auth "$key" "$1" "$2" 2>/dev/null) && [ -n "$v" ]; then
    printf '%s' "$v"
  else
    printf 'Bearer %s' "$3"
  fi
}

# fleet_hub_auth_note: bin/fleet-client-core.sh (#4825).

# fleet_hub_auth_fix → ONE phrase on stdout: what to do about a refused hub read
# on this login (issue #2630) — no node token ⇒ write it; an expired connection
# certificate ⇒ `fleet login`; else the hub predates the node-token read door.
fleet_hub_auth_fix() {
  local cert="${FLEET_CERT:-$HOME/.ssh/fleet-cert}-cert.pub" until
  if [ -z "${CCQUOTA_TOKEN:-}" ] && [ -z "$(_fleet_node_env_val CCQUOTA_TOKEN 2>/dev/null)" ]; then
    printf 'no node token on this login (%s) — `bin/fleet-hub-node.sh env --write`, or `fleet login` for a certificate' "$(fleet_node_env_file)"
    return 0
  fi
  if [ -f "$cert" ] && command -v ssh-keygen >/dev/null 2>&1; then
    until=$(ssh-keygen -L -f "$cert" 2>/dev/null | awk '/Valid:/ && $4 == "to" { print $5; exit }')
    if [ -n "$until" ] && [ "$(date +%Y-%m-%dT%H:%M:%S)" \> "$until" ]; then
      printf 'the connection certificate expired %s — `fleet login`' "$until"
      return 0
    fi
  fi
  printf 'the node token is here but the read was refused — a hub image or a ccquota older than the node-token read door (#2630): redeploy the hub / update ccquota; `fleet login` reads with a certificate meanwhile'
}

# _fleet_hub_creds_missing → rc 0 and ONE phrase on stdout — what is missing, and
# the fix — when the default `ccquota …` would exit 1 for want of credentials: no
# token in the environment and none in node.env (or no hub URL anywhere). rc 1 =
# all there. Only the DEFAULT command is held to this: a FLEET_HUB_*_CMD seam (a
# test fake, the operator's place-local.sh) may need no token at all.
_fleet_hub_creds_missing() {
  local f why=''
  f=$(fleet_node_env_file)
  if [ -z "${CCQUOTA_TOKEN:-}" ] && [ -z "$(_fleet_node_env_val CCQUOTA_TOKEN)" ]; then
    if [ -f "$f" ]; then why="CCQUOTA_TOKEN unset and $f has no CCQUOTA_TOKEN= line"
    else why="CCQUOTA_TOKEN unset and $f missing"; fi
  elif [ -z "${CCQUOTA_HUB_URL:-}" ] && [ -z "$(_fleet_node_env_val CCQUOTA_HUB_URL)" ]; then
    why="CCQUOTA_HUB_URL unset and not in $f"
  fi
  [ -n "$why" ] || return 1
  printf 'no node token (%s); fix: `fleet-hub-node.sh env --write` on this login writes node.env from its agent service, or re-join with fleet-node-join.sh' "$why"
}

# _fleet_hub_fail <what> <cmd> <rc> <errfile> → ONE phrase naming why a hub
# command failed, off the command's own stderr (issue #1507). Until then every
# failure read 「hub unreachable」 — including a hub that ANSWERED 403 (a fleet UUID
# the node's heartbeat never registered), which sent the debugging to the network.
# Three forms, fixed:
#   hub unreachable (<cause>)      no answer came back: Go's `Post "<url>": <cause>`
#                                  (dial / DNS / TLS / timeout)
#   <what> refused: HTTP N — <e>   the hub answered non-OK (`hub answered HTTP N: …`);
#                                  <e> = its JSON "error", else the rest of the line
#   <cmd> exit N: <first line>     anything else — `(no stderr)` when there was none
# A `ccquota <cmd>: retry k/n after: …` line (issue #4933) is ccquota's own note
# of a dropped connection it tried again, never the reason: skipped.
_fleet_hub_fail() {
  local what="$1" cmd="$2" rc="$3" f="$4" l code e
  l=$(grep -v -e '^[[:space:]]*$' -e '^ccquota [a-z]*: retry [0-9]' "$f" 2>/dev/null | head -n 1 | sed -E 's/^ccquota( [a-z]+)?: //' | cut -c 1-300)
  case "$l" in
    *'hub answered HTTP '*)
      code=$(printf '%s\n' "$l" | sed -n 's/.*hub answered HTTP \([0-9][0-9]*\).*/\1/p')
      e=$(printf '%s\n' "$l" | sed -n 's/.*"error"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
      [ -n "$e" ] || e=$(printf '%s\n' "$l" | sed 's/.*hub answered HTTP [0-9]*:* *//')
      printf '%s refused: HTTP %s%s' "$what" "$code" "${e:+ — $e}" ;;
    'Post "'*|*'dial tcp'*|*'no such host'*|*'connection refused'*|*'Client.Timeout'*|*'i/o timeout'*|*'context deadline exceeded'*|*'x509:'*|*'tls:'*)
      printf 'hub unreachable (%s)' "$(printf '%s\n' "$l" | sed 's/^Post "[^"]*": //')" ;;
    *) printf '%s exit %s: %s' "${cmd%% *}" "$rc" "${l:-(no stderr)}" ;;
  esac
}

# _fleet_ccquota → the `ccquota` the hub helpers run, as a command prefix (issue
# T672): the release's own, beside these scripts ($BIN/ccquota on a managed
# machine — it moves with every switch), else the one on PATH. A login's PATH
# copy is not kept up to date (on 2026-10-20 one was 12 days old), and an
# old one does not know a flag the scripts of this release pass (--not-here).
_fleet_ccquota() {
  case "$_FLEET_LIB_DIR" in *"'"*) ;; *)
    [ -x "$_FLEET_LIB_DIR/ccquota" ] && { printf "'%s'" "$_FLEET_LIB_DIR/ccquota"; return 0; } ;;
  esac
  command -v ccquota >/dev/null 2>&1 && { printf 'ccquota'; return 0; }
  return 1
}

# fleet_hub_lease acquire|release <sess> <repo> <issue> [--force] — the hub's
# lease on (repo, issue) (issue #1422, EPIC #1419 C3): taken before a session is
# opened so two machines can never both open one issue. Off unless CCQUOTA_FLEET=1.
# Prints the lease command's one line — `GRANTED <node>` / `FORCED <node> <from>
# <wid>` / `HELD <node> <wid> <expires>` / `RELEASED` / `NOT_HELD` — and returns:
#   0  granted / released          3  held by another node (the line names it)
#   1  the hub could not be asked: no lease command, no node token (#1491), no
#      fleet UUID here, or the command failed — one stderr note, and the caller
#      carries on as today
#  10  the hub module is off (CCQUOTA_FLEET unset): nothing ran, nothing printed
# The command is FLEET_HUB_LEASE_CMD, else `ccquota lease` when ccquota is on
# PATH; it is run as `<cmd> <action> [--force] <repo> <issue> <worker_id>`, with
# the node token from node.env in ITS environment only (`_fleet_hub_env`). Node
# names in the line go through FLEET_NODE_ALIASES, as the sidebar's do.
# The worker_id is `<fleet UUID>/<key>`, the key spelled as the session's own
# heartbeat will spell it (`<slug>:issue-<N>` in a multi-repo fleet), so the
# hub's heartbeat renewal recognises the session once its window exists.
fleet_hub_lease() {
  local act="${1:-}" sess="${2:-}" repo="${3:-}" num="${4:-}" force='' cmd u pre='' out rc why ef
  fleet_hub_on "$sess" || return 10
  [ "${5:-}" = --force ] && force=--force
  case "$act" in acquire|release) ;; *) return 1 ;; esac
  case "$num" in ''|*[!0-9]*) return 1 ;; esac
  cmd="${FLEET_HUB_LEASE_CMD:-}"
  if [ -z "$cmd" ]; then
    if cmd=$(_fleet_ccquota); then cmd="$cmd lease"
    else printf 'fleet: hub lease unavailable (no FLEET_HUB_LEASE_CMD, no ccquota on PATH) — no lease guards #%s\n' "$num" >&2; return 1; fi
    # ccquota acts as the agent: without its token it exits 1 「no hub configured」,
    # which read as 「hub unreachable」 until issue #1491. Say what is actually missing.
    if why=$(_fleet_hub_creds_missing); then
      printf 'fleet: %s — no lease guards #%s\n' "$why" "$num" >&2; return 1
    fi
  fi
  u=$(fleet_uuid "$sess") && [ -n "$u" ] || {
    printf 'fleet: hub lease unavailable (no fleet UUID for %s on this machine) — no lease guards #%s\n' "$sess" "$num" >&2; return 1; }
  pre=$(fleet_okey_prefix "$sess" "$repo")
  ef=$(mktemp "${TMPDIR:-/tmp}/fleet-hub-err.XXXXXX" 2>/dev/null) || ef=/dev/null
  out=$(_fleet_hub_env; bash -c "$cmd \"\$@\"" lease "$act" ${force:+"$force"} "$repo" "$num" "$u/${pre}issue-$num" </dev/null 2>"$ef"); rc=$?
  # Name machines the way the sidebar does (FLEET_NODE_ALIASES, `mac-c=mac-b`): the
  # hub only knows a hostname's first label.
  out=$(printf '%s\n' "$out" | head -n1 | awk -v al="${FLEET_NODE_ALIASES:-}" '
    BEGIN { n = split(al, a, " "); for (i = 1; i <= n; i++) if ((p = index(a[i], "=")) > 1) m[substr(a[i], 1, p - 1)] = substr(a[i], p + 1) }
    $1 == "HELD" || $1 == "GRANTED" || $1 == "FORCED" { if ($2 in m) $2 = m[$2] }
    $1 == "FORCED" { if ($3 in m) $3 = m[$3] }
    { print }')
  case "$rc" in
    0|3) [ "$ef" = /dev/null ] || rm -f "$ef"; printf '%s\n' "$out"; return "$rc" ;;
  esac
  printf 'fleet: %s — no lease on #%s\n' "$(_fleet_hub_fail lease "$cmd" "$rc" "$ef")" "$num" >&2
  [ "$ef" = /dev/null ] || rm -f "$ef"
  return 1
}

# fleet_node_is_self: bin/fleet-client-core.sh (#4825).

# fleet_hub_place <sess> <repo> <issue|scratch> <node> [<origin_wid>] [<agent>] [<wait>]
# [<account_class>] [<name>] — ask the hub which machine opens a session on (repo,
# issue) (issue #1425, EPIC #1419 C6), or a raw scratch session of <repo> (issue
# #1541: `scratch` in place of the issue — no lease, the scratch-<N> is minted
# where it opens, so the asker names its fleet UUID; <name> is the scratch's
# optional name). <account_class> (issue #1540) is `local` / `pool` to bind the
# kind of subscription; anything else adds nothing.
# Run AFTER fleet_hub_lease granted the lease: a REMOTE answer means the hub
# already handed that lease to the chosen machine's fleet and sent it the start
# (a journalled worker_start carrying <origin_wid>, the parent) — and, since issue
# #1586, waited for what became of it: <wait> seconds (`--wait`), the hub's own 30
# when empty, 0 = answer on acceptance. Off unless CCQUOTA_FLEET=1. <node> is
# `auto` or a machine name (an alias is turned back into the hostname the hub
# knows). Prints the place command's one line, machine names through
# FLEET_NODE_ALIASES — `LOCAL <m>\t<reason>` / `REMOTE <m> <op> <status>\t<reason>` /
# `REMOTE <m> <op> done <window>\t<reason>` / `DECLINED <m> <op> <exit>\t<line>` /
# `UNKNOWN <m> <op>\t<msg>` / `HELD <m>\t<msg>` / `REFUSED <code>\t<msg>` — and returns
# (issue #1610: an auto send a machine declined was tried on the next one, the
# asker last — each such machine one stderr line, and the line's optional third
# field `after <m>:<op>:<exit>,…`; every machine declining is REFUSED ALL_DECLINED):
#   0  LOCAL or REMOTE             3  the issue is leased elsewhere
#   4  refused: no machine can take it, or the chosen one would not
#   5  the start was sent and that machine's spawn refused it (<exit> is its
#      code: 2 at capacity, 3 claimed, 1 anything else); the lease is ours again
#   6  sent, but no final state within the wait — unknown, never a success
#   1  the command failed in a way that may have reached the hub (a timeout, an
#      answer that is no placement) — one stderr note; a dispatched start is
#      then NOT opened here (#4392: the hub may have placed it already)
#  11  the hub was never reached (issue T672): no command, no node token —
#      #1491 —, no fleet UUID, or the connection itself failed (DNS, refused,
#      TLS) — one stderr note; the caller opens it here, `@placed fallback-local`
#  10  the hub module is off: nothing ran, nothing printed
# <account_class> (issue #1540) is `local` / `pool` — the kind of subscription the
# session must run on, carried to the machine that opens it as `--account`;
# anything else (`any`, empty) adds nothing to the command.
# The command is FLEET_HUB_PLACE_CMD, else `ccquota place`; it is run as
# `<cmd> --node <node> [--origin-wid <wid>] [--agent <a>] [--account <c>] [--reap <p>] <repo> <issue> <worker_id>`
# — for a scratch `[--name <n>] <repo> scratch <fleet UUID>` —
# with the node token from node.env in ITS environment only (`_fleet_hub_env`).
# Three more ride the caller's environment (issue T672), each one flag, unset ⇒
# the argv as it was: FLEET_PLACE_NOT_HERE (this machine's own admission
# refusal: `--not-here <why>` — the hub places it elsewhere in the same round
# trip, or refuses naming every machine), FLEET_PLACE_AS (`--as <agent file>`,
# a shipped one) and FLEET_PLACE_BODY_FILE (a scratch's seed, `--body-file`).
# Every ask is timed: one `place_ms=<n>` line on stderr and one row in
# $FLEET_CONF_DIR/logs/hub-place.log (`<ts>\t<what>\t<node>\t<rc>\t<place ms>\t<answer>\t<not here 0|1>\t<total ms>`).
fleet_hub_place() {
  local sess="${1:-}" repo="${2:-}" num="${3:-}" node="${4:-auto}" owid="${5:-}" agent="${6:-}" wait="${7:-}" acct="${8:-}" name="${9:-}" reap="${10:-}" cmd u pre='' out rc why ef what wid
  local nh="${FLEET_PLACE_NOT_HERE:-}" pas="${FLEET_PLACE_AS:-}" pbody="${FLEET_PLACE_BODY_FILE:-}" t0 pms
  # the model chosen at creation (task J7BN): deepseek | deepseek-pro, else none
  local pmodel="${FLEET_PLACE_MODEL:-}"
  case "$pmodel" in deepseek|deepseek-pro) ;; *) pmodel='' ;; esac
  fleet_hub_on "$sess" || return 10
  case "$num" in scratch) what='a scratch session' ;; ''|*[!0-9]*) return 1 ;; *) what="#$num" ;; esac
  cmd="${FLEET_HUB_PLACE_CMD:-}"
  if [ -z "$cmd" ]; then
    if cmd=$(_fleet_ccquota); then cmd="$cmd place"
    else printf 'fleet: hub placement unavailable (no FLEET_HUB_PLACE_CMD, no ccquota on PATH) — opening %s here\n' "$what" >&2; return 11; fi
    if why=$(_fleet_hub_creds_missing); then
      printf 'fleet: %s — opening %s here\n' "$why" "$what" >&2; return 11
    fi
  fi
  u=$(fleet_uuid "$sess") && [ -n "$u" ] || {
    printf 'fleet: hub placement unavailable (no fleet UUID for %s on this machine) — opening %s here\n' "$sess" "$what" >&2; return 11; }
  if [ "$num" = scratch ]; then wid="$u"; name=$(printf '%s' "$name" | LC_ALL=C tr -d '[:cntrl:]#')
  else pre=$(fleet_okey_prefix "$sess" "$repo"); wid="$u/${pre}issue-$num"; name=''; fi
  # An alias the operator typed (`mac-b`) is the hub's hostname (`mac-c`).
  [ "$node" != auto ] && node=$(printf '%s\n' ${FLEET_NODE_ALIASES:-} | awk -F= -v n="$node" '$2 == n { print $1; f = 1; exit } END { if (!f) print n }')
  ef=$(mktemp "${TMPDIR:-/tmp}/fleet-hub-err.XXXXXX" 2>/dev/null) || ef=/dev/null
  case "$wait" in *[!0-9]*) wait='' ;; esac
  case "$acct" in local|pool) ;; *) acct='' ;; esac
  nh=$(printf '%s' "$nh" | LC_ALL=C tr -d '[:cntrl:]' | cut -c 1-300)
  case "$pas" in [A-Za-z0-9]*) case "$pas" in *[!A-Za-z0-9_.:-]*) pas='' ;; esac ;; *) pas='' ;; esac
  [ "$num" = scratch ] && [ -n "$pbody" ] && [ -s "$pbody" ] || pbody=''
  t0=$(fleet_now_ms)
  # Over the person's working limit (claude-fleet#5795) the hub answers
  # `REFUSED QUEUED` and keeps this start's place in their line while the SAME
  # key asks again: one key per placement (a dispatch's own request id when it
  # carries one), asked every FLEET_PLACE_QUEUE_POLL s for at most
  # FLEET_PLACE_QUEUE_WAIT s (0 = once), 「排队中（第 N 个）」 on stderr when it moves.
  local qkey='' qend qpoll qsaid='' qwhy
  [ -n "${FLEET_DISPATCH:-}" ] || qkey="place-$(date +%s)-$$-${RANDOM:-0}"
  qpoll=${FLEET_PLACE_QUEUE_POLL:-10}; case "$qpoll" in ''|*[!0-9]*|0) qpoll=10 ;; esac
  qend=${FLEET_PLACE_QUEUE_WAIT:-600}; case "$qend" in ''|*[!0-9]*) qend=600 ;; esac
  qend=$(( $(date +%s) + qend ))
  while :; do
    out=$(_fleet_hub_env; bash -c "$cmd \"\$@\"" place ${qkey:+--key "$qkey"} --node "$node" ${owid:+--origin-wid "$owid"} ${agent:+--agent "$agent"} \
          ${wait:+--wait "$wait"} ${acct:+--account "$acct"} ${name:+--name "$name"} ${reap:+--reap "$reap"} \
          ${nh:+--not-here "$nh"} ${pas:+--as "$pas"} ${pbody:+--body-file "$pbody"} ${pmodel:+--model "$pmodel"} "$repo" "$num" "$wid" </dev/null 2>"$ef"); rc=$?
    case "$rc:${out%%$'\n'*}" in "4:REFUSED QUEUED"*) ;; *) break ;; esac
    [ $(( $(date +%s) + qpoll )) -lt "$qend" ] || break
    qwhy=${out%%$'\n'*}; qwhy=${qwhy#*$'\t'}
    [ "$qwhy" = "$qsaid" ] || { printf 'fleet: %s\n' "$qwhy" >&2; qsaid=$qwhy; }
    sleep "$qpoll"
  done
  pms=$(( $(fleet_now_ms) - t0 ))
  # The hub's time after its decision (a remote start's opening) is not the
  # placement's: place_ms is the wait for the hub's word (T672).
  local ap; ap=$(sed -n 's/^ccquota place: after_pick_ms=\([0-9][0-9]*\)$/\1/p' "$ef" 2>/dev/null | tail -n 1)
  _fleet_place_log "$what" "$node" "$rc" "$(( pms - ${ap:-0} > 0 ? pms - ${ap:-0} : 0 ))" "${out%%$'\n'*}" "${nh:+1}" "$pms"
  out=$(printf '%s\n' "$out" | head -n1 | awk -F'\t' -v al="${FLEET_NODE_ALIASES:-}" '
    BEGIN { n = split(al, a, " "); for (i = 1; i <= n; i++) if ((p = index(a[i], "=")) > 1) m[substr(a[i], 1, p - 1)] = substr(a[i], p + 1) }
    { k = split($1, w, " ")
      if ((w[1] == "LOCAL" || w[1] == "REMOTE" || w[1] == "HELD" || w[1] == "DECLINED" || w[1] == "UNKNOWN") && (w[2] in m)) w[2] = m[w[2]]
      h = w[1]; for (i = 2; i <= k; i++) h = h " " w[i]
      $1 = h
      if (NF >= 3 && $3 ~ /^after /) {            # issue #1610: who declined first
        k = split(substr($3, 7), w, ","); t = ""
        for (i = 1; i <= k; i++) { p = index(w[i], ":"); x = p ? substr(w[i], 1, p - 1) : w[i]
          if (x in m) w[i] = m[x] substr(w[i], p); t = t (i > 1 ? "," : "") w[i] }
        $3 = "after " t }
      print }' OFS='\t')
  case "$rc" in
    0|3|4|5|6)
      # Each machine that declined before the answer (issue #1610), as it was tried.
      [ "$ef" = /dev/null ] || { grep '^ccquota place: .* declined (exit' "$ef" | sed 's/^ccquota place: /fleet: /' >&2; rm -f "$ef"; }
      printf '%s\n' "$out"; return "$rc" ;;
  esac
  why=$(_fleet_hub_fail placement "$cmd" "$rc" "$ef")
  printf 'fleet: %s — placing %s, opening it here\n' "$why" "$what" >&2
  [ "$ef" = /dev/null ] || rm -f "$ef"
  # Never reached (T672): the connection itself failed, nothing was sent.
  case "$why" in 'hub unreachable ('*)
    case "$why" in *'Timeout'*|*'timeout'*|*'deadline'*) ;;
      *'dial tcp'*|*'no such host'*|*'connection refused'*|*'x509:'*|*'tls:'*) return 11 ;; esac ;;
  esac
  return 1
}

# fleet_agent_file_travels <name> — rc 0 when the agent file is one the release
# ships: the core's (conf/agent-defaults/claude/agents/<name>.md: fleet-worker,
# orchestrator) or a plugin's (plugins/<plugin>/agents/<name>.md, `<name>` or
# `<plugin>:<name>` — epic-driver, T742), so every machine has it and a session
# started as it may open on any of them (issue T672; T604 — the template travels
# with the release). A machine whose login lacks the plugin declines the start and
# the hub tries the next one. A file only this machine has (the repo's, the
# login's own) is rc 1.
fleet_agent_file_travels() {
  local n="${1:-}" pl f
  case "$n" in ''|*[!A-Za-z0-9_.:-]*|.*|*:*:*|*/*) return 1 ;; esac
  case "$n" in *:*)
    pl=${n%%:*}; n=${n#*:}
    [ -n "$pl" ] && [ -n "$n" ] && [ -f "$_FLEET_LIB_DIR/../plugins/$pl/agents/$n.md" ]; return ;;
  esac
  [ -f "$_FLEET_LIB_DIR/../conf/agent-defaults/claude/agents/$n.md" ] && return 0
  for f in "$_FLEET_LIB_DIR"/../plugins/*/agents/"$n".md; do [ -f "$f" ] && return 0; done
  return 1
}

# _fleet_place_log <what> <node> <rc> <ms> <answer> [<not here>] [<total ms>] — one
# row per hub placement ask (issue T672): place_ms — the wait for the hub's word,
# a remote start's own opening left out — is what the 1-second target is read
# off; on stderr for whoever asked and in logs/hub-place.log (rotated past 1 MB),
# the whole wait beside it.
_fleet_place_log() {
  local f="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/logs/hub-place.log" a
  a=$(printf '%s' "${5:-}" | awk -F'\t' '{ print $1 }' | cut -c 1-120)
  printf 'fleet: place_ms=%s (%s%s%s)\n' "$4" "${a:-rc $3}" "${6:+, 本机不收}" "${7:+, 共 ${7} ms}" >&2
  mkdir -p "${f%/*}" 2>/dev/null || return 0
  [ -f "$f" ] && [ "$(wc -c < "$f" | tr -d ' ')" -gt 1048576 ] && mv -f "$f" "$f.1" 2>/dev/null
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$2" "$3" "$4" "$a" "${6:-0}" "${7:-$4}" >> "$f" 2>/dev/null || :
}

# fleet_hub_place_ms [<n>] — the last <n> (20) asks' place_ms on this login, and
# their p50 / p90 / max: `n=<k> p50=<ms> p90=<ms> max=<ms>` (issue T672).
fleet_hub_place_ms() {
  local f="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/logs/hub-place.log" n="${1:-20}"
  case "$n" in ''|*[!0-9]*) n=20 ;; esac
  [ -r "$f" ] || { echo 'n=0'; return 1; }
  awk -F'\t' '$5 ~ /^[0-9]+$/ { print $5 }' "$f" | tail -n "$n" | sort -n | awk '
    { v[NR] = $1 } END { if (!NR) { print "n=0"; exit 1 }
      p50 = v[int((NR - 1) * 0.5) + 1]; p90 = v[int((NR - 1) * 0.9 + 0.999)]; if (!p90) p90 = v[NR]
      printf "n=%d p50=%d p90=%d max=%d\n", NR, p50, p90, v[NR] }'
}

# fleet_hub_move plan|send [<flag>…] <repo> <worker_id> — move a session to another
# machine through the hub (issue #1426, EPIC #1419 C7; fleet-move.sh --via hub).
# Off unless CCQUOTA_FLEET=1. A `--node <m>` flag naming an alias (`mac-b`) is turned
# back into the hostname the hub knows; machine names in the answer go through
# FLEET_NODE_ALIASES, as the sidebar's do. Prints the move command's one line:
#   plan → `LOCAL <m>\t<reason>` / `REMOTE <m> movable|old\t<reason>` / `REFUSED <code>\t<msg>`
#   send → `MOVED <m> <window> <pid>\t<new wid>` / `HELD <m>\t<msg>` /
#          `REFUSED <code>\t<msg>` / `FAILED <code>\t<msg>` / `UNKNOWN <op>\t<msg>`
# and returns the command's code (0 / 3 held / 4 refused / 5 failed / 6 unknown),
# 1 when the hub could not be asked (one stderr note: no command, no node token —
# #1491 —, or the command failed), 10 when the module is off.
# The command is FLEET_HUB_MOVE_CMD, else `ccquota move`, run with the node token
# from node.env in ITS environment only (`_fleet_hub_env`).
fleet_hub_move() {
  local cmd out rc a prev='' n why ef
  [ "${CCQUOTA_FLEET:-0}" = 1 ] || return 10
  cmd="${FLEET_HUB_MOVE_CMD:-}"
  if [ -z "$cmd" ]; then
    if cmd=$(_fleet_ccquota); then cmd="$cmd move"
    else printf 'fleet: hub move unavailable (no FLEET_HUB_MOVE_CMD, no ccquota on PATH)\n' >&2; return 1; fi
    if why=$(_fleet_hub_creds_missing); then
      printf 'fleet: %s — the move cannot be asked for\n' "$why" >&2; return 1
    fi
  fi
  # Rotate the argv in place (no arrays: this lib must parse under POSIX sh).
  n=$#
  while [ "$n" -gt 0 ]; do
    a=$1; shift; n=$((n - 1))
    if [ "$prev" = --node ] && [ "$a" != auto ]; then
      a=$(printf '%s\n' ${FLEET_NODE_ALIASES:-} | awk -F= -v n="$a" '$2 == n { print $1; f = 1; exit } END { if (!f) print n }')
    fi
    set -- "$@" "$a"; prev=$a
  done
  ef=$(mktemp "${TMPDIR:-/tmp}/fleet-hub-err.XXXXXX" 2>/dev/null) || ef=/dev/null
  out=$(_fleet_hub_env; bash -c "$cmd \"\$@\"" move "$@" </dev/null 2>"$ef"); rc=$?
  out=$(printf '%s\n' "$out" | head -n1 | awk -F'\t' -v al="${FLEET_NODE_ALIASES:-}" '
    BEGIN { n = split(al, a, " "); for (i = 1; i <= n; i++) if ((p = index(a[i], "=")) > 1) m[substr(a[i], 1, p - 1)] = substr(a[i], p + 1) }
    { k = split($1, w, " ")
      if ((w[1] == "LOCAL" || w[1] == "REMOTE" || w[1] == "MOVED" || w[1] == "HELD") && (w[2] in m)) w[2] = m[w[2]]
      h = w[1]; for (i = 2; i <= k; i++) h = h " " w[i]
      $1 = h; print }' OFS='\t')
  case "$rc" in
    0|3|4|5|6) [ "$ef" = /dev/null ] || rm -f "$ef"; printf '%s\n' "$out"; return "$rc" ;;
  esac
  printf 'fleet: %s — the move\n' "$(_fleet_hub_fail move "$cmd" "$rc" "$ef")" >&2
  [ "$ef" = /dev/null ] || rm -f "$ef"
  return 1
}

# fleet_worker_locate <worker_id | wid:… | key | window> [<sess>] → ONE line:
#   local <window_id> <sess>   live on this machine, in that window of fleet <sess>
#   remote <node>              not here; the hub last saw it on <node>
#   unknown                    neither — never live here, and the hub can't place it
# rc 0 for every verdict above; rc 2 (and `unknown`) for a target that is no
# worker_id, key or window, or is ambiguous locally. A window target (@id / %pane / sess:idx / sess:name)
# is local or unknown, nothing else — which is why a repo-qualified key
# (`<slug>:issue-<N>`, the same shape as `sess:name`) needs its `wid:` prefix. A worker_id of a fleet configured HERE never asks the hub:
# its fleet is this machine, so not-live-here is `unknown`.
# Explicit entry/delivery action, never a side effect of the read-only locator.
# Only an identity of this login's fleet may reopen a cold record; keys cannot
# identify a generation after their old window has been recycled.
fleet_worker_warm() {
  local t="${1#wid:}" fid home
  fid=${t##*/}
  fleet_is_fid "$fid" || return 1
  home=$(fleet_wid_home "wid:$t" "${2:-}") || return 1
  python3 "$_FLEET_LIB_DIR/fleet_park_cold.py" warm --fid "$fid" --session "$home"
}

fleet_worker_locate() {
  local t="${1:-}" sess="${2:-}" sp u k home w node rc
  [ -n "$sess" ] || sess=$(fleet_current_session 2>/dev/null)
  case "$t" in
    wid:*|*/*|issue-*|scratch-*) sp=$(_fleet_wid_split "$t") || { echo unknown; return 2; } ;;
    *) sp='' ;;
  esac
  if [ -n "$sp" ]; then
    u=${sp%%$'\t'*}; k=${sp#*$'\t'}
    if home=$(fleet_wid_home "$t" "$sess"); then
      # The ONE resolver (fleet_win_for_key, issue #1537): a bare issue key in a
      # 2+ repo fleet, or a key two windows answer to, is AMBIGUOUS (rc 2, said on
      # stderr) — `unknown` here, never a first-match pick, and never the hub.
      # An identity (issue #1646) resolves through fleet_win_for_fid, same rails.
      w=$(fleet_win_for_addr "$k" "$(fleet_socket "$home")"); rc=$?
      [ "$rc" -eq 0 ] && [ -n "$w" ] && { printf 'local %s %s\n' "$w" "$home"; return 0; }
      [ "$rc" -eq 2 ] && { echo unknown; return 2; }
      [ -n "$u" ] && { echo unknown; return 0; }
    fi
    if node=$(_fleet_hub_node "$u" "$k"); then printf 'remote %s\n' "$node"; else echo unknown; fi
    return 0
  fi
  case "$t" in
    @*|%*)
      w=$(_fleet_tmux "$sess" display-message -p -t "$t" '#{window_id}' 2>/dev/null)
      if [ -n "$w" ]; then printf 'local %s %s\n' "$w" "$(_fleet_tmux "$sess" display-message -p -t "$w" "$FLEET_SESSION_FMT" 2>/dev/null)"
      else echo unknown; fi
      return 0 ;;
    *:*)
      # `<sess>:<idx>` is a POSITION (renumbered under you) and `<sess>:<name>` a
      # prefix-matched NAME (scratch-1 → scratch-12): neither is an address
      # (issue #1537 ③). A repo-qualified key is spelled `wid:<slug>:issue-<N>`.
      printf 'fleet: %s is a window position or name, not an address — use wid:<key>, @<window-id> or %%<pane-id>\n' "$t" >&2
      echo unknown; return 2 ;;
  esac
  echo unknown; return 2
}

# fleet_hub_reap <worker_id> [<wait-secs>] — reap a worker that lives on ANOTHER
# machine through the hub's worker_reap (issue #1589): the node runs `dash-reap.sh
# <key> --yes` on its own server, by its own rules, and writes back #1586's
# terminal fields (exit / stderr1 / token). Answers exactly as a local
# `dash-reap.sh … --yes` would: the result token on stdout, the reason as one
# `reap: …` line on stderr, the same exit status —
#   reaped:full | reaped:keep        0
#   skip:live | skip:<why>           3   nothing touched there (the node's reason)
#   refused:<slug>                   4   nothing touched; refused:hub = the hub said
#                                        no, or could not be asked (nothing was sent)
#   failed:<slug>                    5   the outcome is UNKNOWN — never counted as
#                                        reaped (an old node, a timeout, a lost write)
# An older node that does not write the fields back is read off its error message.
# The write goes through fleet-hub-write.sh (FLEET_HUB_WRITE_CMD is its test seam).
fleet_hub_reap() {
  local wid="${1:-}" wait="${2:-90}" ef rec rc out
  case "$wid" in */*) ;; *) printf 'refused:hub\n'; printf 'reap: %s is not a worker_id\n' "$wid" >&2; return 4 ;; esac
  case "$wait" in ''|*[!0-9]*) wait=90 ;; esac
  ef=$(mktemp "${TMPDIR:-/tmp}/fleet-hub-reap.XXXXXX" 2>/dev/null) || ef=/dev/null
  rec=$(bash "$_FLEET_LIB_DIR/fleet-hub-write.sh" worker_reap \
        "$(printf '{"worker_id":"%s"}' "$wid")" --wait "$wait" 2>"$ef" </dev/null)
  out=$(printf '%s' "$rec" | FHR_NOTE="$(cat "$ef" 2>/dev/null)" FHR_WAIT="$wait" python3 -c '
import json, os, re, sys
# every line the writer said, not just its last: the reason (a bash error, the
# refusal of the hub) is often above a summary line (issue #2506)
note = " · ".join(l.strip().replace("fleet-hub-write: ", "", 1)
                  for l in os.environ.get("FHR_NOTE", "").splitlines() if l.strip())
def say(token, rc, why):
    print("%d\t%s\t%s" % (rc, token, " ".join(str(why or "no detail").split())[:500]))
    sys.exit(0)
try:
    o = json.loads(sys.stdin.read() or "null")
except ValueError:
    o = None
if not isinstance(o, dict):
    say("refused:hub", 4, "nothing sent — " + (note or "the hub gave no answer"))
if "error" in o and not o.get("operation_id"):
    e = o["error"] if isinstance(o["error"], dict) else {"message": str(o["error"])}
    say("refused:hub", 4, "the hub refused — %s: %s" % (e.get("code", "?"), e.get("message", "")))
st = o.get("status", "?")
res = o.get("result") if isinstance(o.get("result"), dict) else {}
err = res.get("error") if isinstance(res.get("error"), dict) else {}
op = o.get("operation_id", "?")
if st == "succeeded":
    tok = str(res.get("token") or res.get("how") or "")
    if tok.startswith("reaped:"):
        say(tok, 0, res.get("kept", ""))
    say("failed:unconfirmed", 5, "the node answered succeeded without a reap token (op=%s)" % op)
msg = err.get("message", "")
tok = str(err.get("token") or "")
if not tok:
    m = re.search(r"\b((?:skip|refused|failed):[a-z0-9-]+)", msg)
    tok = m.group(1) if m else ""
why = err.get("stderr1") or msg
if st == "failed":
    if err.get("code") == "NOT_FOUND" and not tok:
        tok = "refused:no-target"
    if tok.startswith("skip:"):
        say(tok, 3, why)
    if tok.startswith("refused:"):
        say(tok, 4, why)
    say("refused:" + (err.get("code") or "node").lower().replace("_", "-"), 4, why)
if st == "unknown":
    say(tok if tok.startswith("failed:") else "failed:unknown", 5,
        "outcome unknown — not counted as reaped: %s (op=%s)" % (why, op))
say("failed:unconfirmed", 5, "still %s on the node after %ss — not counted as reaped (op=%s)"
    % (st, os.environ.get("FHR_WAIT", "?"), op))
' 2>/dev/null)
  [ "$ef" = /dev/null ] || rm -f "$ef"
  [ -n "$out" ] || out=$(printf '5\tfailed:unreadable\tthe hub answer could not be read')
  rc=${out%%	*}; out=${out#*	}
  printf '%s\n' "${out%%	*}"
  printf 'reap: %s\n' "${out#*	}" >&2
  return "$rc"
}

# compat-1v: 下一批删 — old hooks may call fleet_stamp_origin_wid; Parent writes are retired.
fleet_stamp_origin_wid() { return 0; }

# fleet_spawn_parent_id <sess> <origin> <origin_wid> [<sock>] → the spawning
# session's ID, the `parent` its child's ID ledger opens with (EPIC T497 C9): the
# tail of a handed-over worker_id (a parent on another machine); else the origin
# itself when it IS an ID — a keyless parent: an orchestrator, an EPIC driver, a
# no-repo session, which is how every `task` dispatch from them arrives; else the
# ID of the one live window answering to the origin key. rc 1 (nothing) for the
# hub, a worker_id whose tail is only a key, or a key no single window answers to.
fleet_spawn_parent_id() {
  local s="${1:-}" o="${2:-}" ow="${3:-}" k="${4:-}" f
  if [ -n "$ow" ]; then
    f=${ow#*/}; fleet_is_fid "$f" || return 1
    printf '%s' "$f"; return 0
  fi
  [ -n "$o" ] && [ "$o" != hub ] || return 1
  if fleet_is_fid "$o"; then printf '%s' "$o"; return 0; fi
  f=$(_fleet_key_fid "$s" "$o" "$k") && fleet_is_fid "$f" || return 1
  printf '%s' "$f"
}

# Compatibility argv for old spawners. Ancestry and agent names no longer pick
# retention defaults; only an explicit test identity asks for probe policy.
fleet_reap_origin() {
  python3 "$_FLEET_LIB_DIR/fleet_reap_policy.py" origin --test-identity "${5:-}" 2>/dev/null
}

# _fleet_key_fid <sess> <key> [<sock>] → the @fleet_id of the ONE live window that
# answers to <key> right now (minted if it has none), rc 1 when none or several do.
_fleet_key_fid() {
  local pw
  pw=$(fleet_win_for_key "${2:-}" "${3:-}" 2>/dev/null) && [ -n "$pw" ] || return 1
  fleet_window_fid "${1:-}" "$pw" "${3:-}"
}

# fleet_key_wid <sess> <key> [<sock>] [<fleet_id>] → the worker_id to NAME the
# session that answers to <key> on this fleet by: `<fleet UUID>/<fleet_id>` when one
# live window does (issue #1646), else the old `<fleet UUID>/<key>`. rc 1 when this
# machine has no fleet UUID. A <fleet_id> already resolved skips the lookup.
fleet_key_wid() {
  local u f="${4:-}"
  u=$(fleet_uuid "${1:-}") && [ -n "$u" ] || return 1
  [ -n "$f" ] || f=$(_fleet_key_fid "${1:-}" "${2:-}" "${3:-}") || f=''
  printf '%s/%s' "$u" "${f:-${2:-}}"
}

# fleet_origin_win <sess> <window> [<sock>] → the live window of <window>'s PARENT:
# by @origin_fid first (issue #1646 — the parent may have changed its key since),
# else by @origin through fleet_win_for_key. rc as the resolver that answered;
# a parent with neither is rc 1.
fleet_origin_win() {
  local s="${1:-}" w="${2:-}" k="${3:-}" row pf po rc
  [ -n "$w" ] || return 1
  if [ -n "$k" ]; then row=$(tmux -L "$k" display-message -p -t "$w" '#{@origin_fid}|#{@origin}' 2>/dev/null)
  else row=$(_fleet_tmux "$s" display-message -p -t "$w" '#{@origin_fid}|#{@origin}' 2>/dev/null); fi
  pf=${row%%|*}; po=${row#*|}
  if fleet_is_fid "$pf"; then
    fleet_win_for_fid "$pf" "$k"; rc=$?
    [ "$rc" -eq 1 ] || return "$rc"
  fi
  [ -n "$po" ] || return 1
  fleet_win_for_addr "$po" "$k"
}

# fleet_parent_addr <sess> <pane> → the fleet-peer-send.sh target of <pane>'s
# PARENT (issue #4337): `wid:<worker_id>` when it lives on another machine (its
# @origin_wid names a fleet not configured here, issue #3439), else its live window
# here (fleet_origin_win: identity first, key second). rc 1 when it has none.
fleet_parent_addr() {
  local s="${1:-}" p="${2:-}" ow w
  [ -n "$p" ] || return 1
  ow=$(_fleet_tmux "$s" display-message -p -t "$p" '#{@origin_wid}' 2>/dev/null)
  if [ -n "$ow" ]; then
    fleet_wid_home "$ow" "$s" >/dev/null 2>&1
    [ "$?" = 1 ] && { printf 'wid:%s' "$ow"; return 0; }
  fi
  w=$(fleet_origin_win "$s" "$p" 2>/dev/null) && [ -n "$w" ] || return 1
  printf '%s' "$w"
}

# fleet_restore_wins <restore.map> → its WIN rows, the way restore() reads them: a
# `FID<TAB><fleet_id>` row (issue #1646, written just before its window's WIN row)
# tags that row, whose column 1 then reads `WIN:<fleet_id>`; every other column is
# byte for byte the map's. A map without FID rows prints exactly `$1=="WIN"`.
fleet_restore_wins() {
  awk -F'\t' 'BEGIN { OFS = "\t" }
    $1 == "FID" { f = $2; next }
    $1 == "WIN" { if (f != "") $1 = "WIN:" f; f = ""; print; next }
    { f = "" }' "${1:-/dev/null}" 2>/dev/null
}

# fleet_restore_map_prune <restore.map> [--retired <live fleet_ids, newline list>]
# → the map as a restore may trust it (issue #3543). One conversation is ONE row:
# a WIN whose session id (column 4, not `-`) a LATER row names again goes, with the
# REAP / FID rows that lead it — the later row is the newer window. On 2026-10-12
# three rows named one id and restore opened two windows resuming it at once.
# --retired also drops a session the fleet closed on purpose (fleet_win_retire)
# that no live window carries now (the list) — the snapshot's shrink guard kept
# reaped sessions in the map for good, ready for the next restore to reopen.
# A 看台's peer window (a row named `@…` in $HOME, issue #3829) goes too: an ssh
# onto another machine that an older snapshot wrote with a conversation guessed
# by mtime. Every other row (FLEET, HUB, DESK, OWID, PIN, AGENTDEF, …) prints byte for byte; a map
# with neither prints exactly itself.
fleet_restore_map_prune() {
  local mf="${1:-}" rl='' rd t
  [ -f "$mf" ] || return 0
  if [ "${2:-}" = --retired ]; then
    rd=$(fleet_retired_dir)
    for t in "$rd"/*; do
      [ -f "$t" ] && fleet_is_fid "${t##*/}" && rl="$rl ${t##*/}"
    done
  fi
  # Space-joined: BSD awk refuses a newline inside a -v value.
  awk -F'\t' -v rl="$(printf '%s' "$rl" | tr '\n' ' ')" -v live="$(printf '%s' "${3:-}" | tr '\n' ' ')" -v home="${HOME:-}" '
    BEGIN { n = split(live, a, " "); for (i = 1; i <= n; i++) up[a[i]] = 1
            n = split(rl, a, " "); for (i = 1; i <= n; i++) if (a[i] != "" && !(a[i] in up)) ret[a[i]] = 1 }
    NR == FNR { if ($1 == "WIN" && $4 != "" && $4 != "-") last[$4] = FNR; next }
    function flush() { if (buf != "") printf "%s", buf; buf = ""; f = "" }
    $1 == "REAP" || $1 == "FID" { if ($1 == "FID") f = $2; buf = buf $0 "\n"; next }
    $1 == "WIN" {
      drop = ($4 != "" && $4 != "-" && last[$4] != FNR) || (f != "" && (f in ret)) \
             || (substr($2, 1, 1) == "@" && home != "" && $3 == home)
      if (drop) { buf = ""; f = ""; next }
      flush(); print; next
    }
    { flush(); print }
    END { flush() }' "$mf" "$mf" 2>/dev/null
}

# compat-1v: 下一批删 — old hooks may call fleet_origin_heal; Parent writes are retired.
fleet_origin_heal() { return 0; }

# A worker whose parent — or whose message's target — lives on another machine
# reaches it through the hub, and the only door to the hub on this machine is the
# ccquota agent's control channel. So nothing here dials the network: a relay is a
# JSON file dropped in the OUTBOX (the agent sends it, and deletes it once the hub
# has stored it), and where a worker lives is the WORKER MAP the agent keeps
# (`<worker_id>\t<node>[:lost]\t<parent worker_id>` per line, pushed by the hub
# about every 10 s). `bin/fleet-hub-node.sh` is the agent's half (paths, deliver).
# All of it is off unless CCQUOTA_FLEET=1; with it off — or the map stale — a
# fleet behaves as the one-machine fleet it always was.

fleet_hub_outbox() { printf '%s/control/hub-outbox' "$FLEET_CONF_DIR"; }
fleet_hub_cache()  { printf '%s/control/hub-workers.tsv' "$FLEET_CONF_DIR"; }
# Where this login's ccquota agent downloads a session's transcript bundle when
# the hub moves one HERE (issue #1426); fleet-control-read.sh movein reads it.
fleet_hub_movein() { printf '%s/control/move-in' "$FLEET_CONF_DIR"; }

# fleet_hub_attach → where this node's agent downloads a writing area's
# attachments before a start (issue #2393): <dir>/<id>/<name>, written into the
# text by fleet_control.py's attached_body — the same $FLEET_CONF_DIR/attachments.
fleet_hub_attach() { printf '%s/attachments' "$FLEET_CONF_DIR"; }

# fleet_hub_wid <uuid> <key> → the FULL worker_id the hub map holds for that
# (uuid may be empty: a bare key, matched only when exactly one row ends in it).
# Reads the cache as fleet_worker_locate does (same freshness rule); rc 1 when
# there is no such worker or no fresh map.
fleet_hub_wid() {
  local u="${1:-}" k="${2:-}" f hits
  _fleet_hub_node "$u" "$k" >/dev/null 2>&1 || return 1
  f=$(fleet_hub_cache)
  if [ -n "$u" ]; then
    awk -F'\t' -v w="$u/$k" '$1 == w { print $1; f = 1; exit } END { exit !f }' "$f" 2>/dev/null
    return
  fi
  hits=$(awk -F'\t' -v s="/$k" 'length($1) > length(s) && substr($1, length($1) - length(s) + 1) == s { print $1 }' "$f" 2>/dev/null)
  [ -n "$hits" ] && [ "$(printf '%s\n' "$hits" | grep -c .)" -eq 1 ] || return 1
  printf '%s' "$hits"
}

# fleet_hub_put <kind> <from_wid> <to_wid> <id-suffix> <payload-json> → drop one
# relay in the outbox (atomically: written aside, then renamed to *.json — the
# agent reads only those). The relay id is `<from_wid>#<id-suffix>`, the hub's
# idempotency key: the same suffix twice is ONE delivery. Prints the file; rc 1
# when the hub is off or the file could not be written.
fleet_hub_put() {
  local kind="${1:-}" from="${2:-}" to="${3:-}" suf="${4:-}" payload="${5:-}" d tmp f
  [ "${CCQUOTA_FLEET:-0}" = 1 ] || return 1
  [ -n "$kind" ] && [ -n "$from" ] && [ -n "$to" ] && [ -n "$suf" ] || return 1
  d=$(fleet_hub_outbox)
  mkdir -p "$d" 2>/dev/null || return 1
  tmp=$(mktemp "$d/.put.XXXXXX" 2>/dev/null) || return 1
  if ! python3 - "$kind" "$from" "$to" "$suf" "$payload" >"$tmp" 2>/dev/null <<'PY'
import json, os, sys
kind, frm, to, suf, payload = sys.argv[1:6]
p = json.loads(payload or "{}")
if not isinstance(p, dict):
    sys.exit(1)
r = dict(id=frm + "#" + suf, kind=kind, **{"from": frm}, to=to, payload=p)
# The session's worker assertion (issue #1810): handed to the sending script by its
# tool service (fleet-mcp.py), in the environment only; the hub checks it and
# audits the session. Absent = the node's own relay, byte for byte as before.
w = os.environ.get("FLEET_WORKER_ASSERT", "").strip()
if w:
    r["worker"] = w
print(json.dumps(r, ensure_ascii=False, separators=(",", ":")))
sys.stdout.flush()
os.fsync(sys.stdout.fileno())
PY
  then rm -f "$tmp"; return 1; fi
  # The name sorts oldest-first (the agent sends in name order); the suffix keeps
  # two relays of one second apart.
  f="$d/$(date -u +%Y%m%dT%H%M%SZ)-$$-${tmp##*.}.json"
  mv -f "$tmp" "$f" 2>/dev/null || { rm -f "$tmp"; return 1; }
  python3 - "$d" <<'PYSYNC' || return 1
import os, sys
fd = os.open(sys.argv[1], os.O_RDONLY)
try:
    os.fsync(fd)
finally:
    os.close(fd)
PYSYNC
  printf '%s' "$f"
}

# fleet_hub_wait_sent <file> [<secs>] — rc 0 once the agent has handed <file> to the
# hub (it deletes it on the hub's ack), rc 1 if it is still queued after <secs> (3;
# the callers pass FLEET_HUB_SENT_WAIT, the selftests' seam — no agent there takes it).
fleet_hub_wait_sent() {
  local f="${1:-}" n="${2:-3}" i=0
  case "$n" in ''|*[!0-9]*) n=3 ;; esac
  while [ -e "$f" ]; do
    [ "$i" -ge $((n * 5)) ] && return 1
    sleep 0.2; i=$((i + 1))
  done
  return 0
}

# fleet_hub_refused <outbox file> → the hub's reason, rc 0, when the agent moved
# that relay to the outbox's refused/ (the hub answered it with an error frame —
# a refusal for good), else rc 1. The agent renames first and writes `<f>.why`
# after, so a missing reason is waited for briefly (issue #2729).
fleet_hub_refused() {
  local f="${1:-}" r i=0
  [ -n "$f" ] || return 1
  r="${f%/*}/refused/${f##*/}"
  [ -e "$r" ] || return 1
  while [ ! -s "$r.why" ] && [ "$i" -lt 10 ]; do sleep 0.1; i=$((i + 1)); done
  if [ -s "$r.why" ]; then head -n1 "$r.why"; else printf 'refused'; fi
  return 0
}

# fleet_remote_children <sess> <parent-key> → `<child-key>\t<node>\t<child wid>`,
# one line per worker on ANOTHER machine whose @origin_wid is this parent's
# worker_id, per the hub map. Nothing (rc 1) when the hub is off, this machine
# has no fleet UUID, or the map is older than FLEET_HUB_RETAIN_SECS (600): a
# hub gone that long is a one-machine fleet again (EPIC #1419 rule 6). A child
# whose node is lost carries `<node>:lost`.
fleet_remote_children() {
  local sess="${1:-}" key="${2:-}" u f m ttl pf al
  fleet_hub_on "$sess" && [ -n "$key" ] || return 1
  f=$(fleet_hub_cache); [ -f "$f" ] || return 1
  ttl="${FLEET_HUB_RETAIN_SECS:-600}"; case "$ttl" in ''|*[!0-9]*) ttl=600 ;; esac
  m=$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null) || m=0
  [ $(( $(date +%s) - ${m:-0} )) -le "$ttl" ] || return 1
  u=$(fleet_uuid "$sess") && [ -n "$u" ] || return 1
  # …or by this parent's IDENTITY (issue #1646): a child spawned since names it
  # `<fleet UUID>/<fleet_id>`, whatever key the parent answers to now. The map
  # lists a child under both its worker_ids; only the key-form row is printed.
  pf=$(_fleet_key_fid "$sess" "$key" "$(fleet_socket "$sess")" 2>/dev/null) || pf=''
  # …or by the bare key it wore before issue #1939 (the one repo's alias).
  al=$(fleet_key_alias "$sess" "$key")
  awk -F'\t' -v me="$u/$key" -v mef="${pf:+$u/$pf}" -v mea="${al:+$u/$al}" -v mine="$u/" '
    ($3 == me || (mef != "" && $3 == mef) || (mea != "" && $3 == mea)) && $2 != "" && index($1, mine) != 1 {
      k = $1; sub(/^[^\/]*\//, "", k)
      if (length(k) == 36 && k !~ /[^0-9a-f-]/) next   # the identity-form row
      print k "\t" $2 "\t" $1; n++ }
    END { exit !n }' "$f" 2>/dev/null
}

# --- the child-report ledger as a PARENT MAP (issue #1352) ----------------------
# A reaped middle window takes its @origin with it, so a grandchild's chain used to
# break there and sink to the dash's orphan bottom. But the parent link is already
# written down: every child report lands in `children/<parent-key>.ndjson` (#937),
# so `{"child":"issue-11101"}` in `issue-10550.ndjson` IS "11101's parent is 10550".
# The close path is untouched; this only READS that book.
#
# fleet_origin_map <sess> → path of `children/.origin-map`, one `<child>\t<parent>`
# line per child, rebuilt only when the ledger changed. The ledger is append-only,
# so the signature is the files' byte sizes (`wc -c`, portable, one fork) kept in
# `.origin-map.sig` — an mtime test can miss an append in the same second. A
# `relayed_from` row (a report forwarded to an ancestor, below) is NOT a parent
# link and is skipped; a child named in two books keeps its first. Prints nothing
# and returns 1 when the fleet has no ledger.
#
# Generations (issue #1538): a row whose child is a key that has been re-allocated
# since (`children/.gen`, below) is the PREVIOUS holder's link — it is skipped, so
# a new scratch-3 never inherits the old one's parent. A row is current when its
# `child_gen` equals the key's current generation (`child_key`, the repo-qualified
# spelling, is looked up first); a row without one is generation 0. No `.gen` ⇒
# every row is current, byte for byte the map it always was.
fleet_origin_map() {
  local d sig old='' f g=''
  [ -n "${1:-}" ] || return 1
  d="$FLEET_CONF_DIR/fleets/$1/children"
  [ -d "$d" ] || return 1
  f="$d/.origin-map"
  [ -f "$d/.gen" ] && g=.gen
  sig=$(cd "$d" 2>/dev/null && wc -c -- *.ndjson $g 2>/dev/null)
  [ -f "$f.sig" ] && old=$(cat "$f.sig" 2>/dev/null)
  if [ ! -f "$f" ] || [ "$sig" != "$old" ]; then
    (cd "$d" 2>/dev/null && awk '
      FILENAME == ".gen" { t = index($0, "\t"); if (t > 1) gen[substr($0, 1, t - 1)] = substr($0, t + 1); next }
      FNR == 1 { p = FILENAME; sub(/\.ndjson$/, "", p) }
      /"relayed_from": *"[^"]/ { next }
      match($0, /"child": *"[^"]*"/) {
        c = substr($0, RSTART, RLENGTH); sub(/^"child": *"/, "", c); sub(/"$/, "", c)
        if (c == "" || c == p || (c in seen)) next
        ck = c
        if (match($0, /"child_key": *"[^"]*"/)) { ck = substr($0, RSTART, RLENGTH); sub(/^"child_key": *"/, "", ck); sub(/"$/, "", ck) }
        cg = ""
        if (match($0, /"child_gen": *"[^"]*"/)) { cg = substr($0, RSTART, RLENGTH); sub(/^"child_gen": *"/, "", cg); sub(/"$/, "", cg) }
        if ((ck in gen) && gen[ck] != cg) next
        seen[c] = 1; print c "\t" p
      }' $g *.ndjson 2>/dev/null) > "$f.$$" && mv -f "$f.$$" "$f"
    printf '%s' "$sig" > "$f.sig.$$" && mv -f "$f.sig.$$" "$f.sig"
  fi
  printf '%s' "$f"
}

# fleet_origin_of <key> [sess] [sock] → the key's parent key, or nothing (exit 1).
# A live window answers with its own @origin; a reaped one with the ledger's
# record. A bare ledger child (`issue-N`, what a report writes) also answers for a
# repo-qualified `<slug>:issue-N` (issue #789), which is what @origin carries.
fleet_origin_of() {
  local key="${1:-}" sess="${2:-}" sock="${3:-}" w o map t m
  [ -n "$key" ] || return 1
  if w=$(fleet_win_for_key "$key" "$sock") && [ -n "$w" ]; then
    if [ -n "$sock" ]; then o=$(tmux -L "$sock" display-message -p -t "$w" '#{@origin}' 2>/dev/null)
    else o=$(tmux display-message -p -t "$w" '#{@origin}' 2>/dev/null); fi
    [ -n "$o" ] && { printf '%s' "$o"; return 0; }
    return 1
  fi
  [ -n "$sess" ] || sess="$sock"
  [ -n "$sess" ] || sess=$(fleet_current_session 2>/dev/null)
  map=$(fleet_origin_map "$sess") || return 1
  t=$'\n'$(cat "$map" 2>/dev/null)$'\n'
  m=${t#*$'\n'"$key"$'\t'}
  if [ "$m" = "$t" ] && [ "${key#*:}" != "$key" ]; then m=${t#*$'\n'"${key#*:}"$'\t'}; fi
  [ "$m" = "$t" ] && return 1
  m=${m%%$'\n'*}
  [ -n "$m" ] || return 1
  printf '%s' "$m"
}

# fleet_live_ancestor <key> [sess] [sock] → `<key>\t<window-id>` of the nearest
# ancestor of <key> (itself excluded) that still has a window, climbing through
# reaped ones by the ledger; nothing (exit 1) when the chain leaves the ledger
# (hub, daemon, cross-fleet) first. ≤16 hops — the dash's CHAIN_MAX.
fleet_live_ancestor() {
  local cur="${1:-}" sess="${2:-}" sock="${3:-}" n=0 w
  while [ "$n" -lt 16 ]; do
    n=$((n + 1))
    cur=$(fleet_origin_of "$cur" "$sess" "$sock") || return 1
    case "$cur" in issue-*|scratch-*|?*:issue-*|?*:scratch-*) ;; *) return 1 ;; esac
    if w=$(fleet_win_for_key "$cur" "$sock") && [ -n "$w" ]; then
      printf '%s\t%s' "$cur" "$w"; return 0
    fi
  done
  return 1
}

# --- generations of a recycled key (issue #1538, EPIC #1529 E9) ----------------
# A scratch NUMBER is recycled: fleet_scratch_free gives scratch-3 back, and the
# next ⌃s allocates it again. Every book keyed by it — the
# child ledger `children/scratch-3.ndjson`, the parent map, a child still out
# there with `@origin scratch-3` — used to carry straight over, so the new
# scratch-3 opened showing the old one's children, and the old one's grandchild
# reported (or relayed) into a session that had never heard of it.
#
# So a key has a GENERATION, minted each time it is allocated:
#   children/.gen          `<key>\t<gen>` per allocation, the last line wins;
#                          <gen> = `<epoch>.<pid>`. No line ≡ generation 0 — every
#                          key before this change, and every issue key (an issue
#                          number is never reused, so it is never minted).
#   children/<key>.ndjson.<gen>
#                          a retired generation's book (`.0` for generation 0),
#                          moved aside when the key is minted again. A late report
#                          from that generation's child is appended here too.
#   @origin_gen            stamped on a child beside @origin: the parent's
#                          generation at spawn. A report whose @origin_gen is not
#                          the key's current generation is archived, never
#                          delivered and never relayed (the old parent's ancestry
#                          is not the new one's). A child with NO @origin_gen
#                          (spawned before this, or re-created by a restore) is
#                          taken as it always was: a live one was already moved
#                          aside at the mint (@origin_retired, below).
#   @origin_retired        `<key>#<old-gen>` on a child that was still running when
#                          its parent's key was minted again (fleet_scratch_gen_new
#                          moves @origin here, so no reader nests it under the new
#                          holder); its report goes to that retired book.
# Ledger rows carry `gen` (the parent generation they were filed under) and
# `child_gen` / `child_key` (the child's own) — fields added, none renamed.

# fleet_key_gen <sess> <key> → the key's current generation; nothing for gen 0.
# A qualified key with no row of its own reads its bare alias's (issue #1939):
# a generation minted before keys always carried the repo is still the current one.
fleet_key_gen() {
  local f="$FLEET_CONF_DIR/fleets/${1:-_}/children/.gen" g a
  [ -n "${2:-}" ] && [ -f "$f" ] || return 0
  g=$(awk -F'\t' -v k="$2" '$1 == k { g = $2 } END { if (g != "") print g }' "$f" 2>/dev/null)
  if [ -z "$g" ] && a=$(fleet_key_alias "${1:-}" "$2") && [ -n "$a" ]; then
    g=$(awk -F'\t' -v k="$a" '$1 == k { g = $2 } END { if (g != "") print g }' "$f" 2>/dev/null)
  fi
  [ -n "$g" ] && printf '%s\n' "$g"
  return 0
}

# fleet_key_gen_new <sess> <key> → mint the next generation of <key> (printed):
# its book and digest cursor are retired to `.<old-gen>` first, so the new holder
# starts with an empty ledger and the old one stays readable.
fleet_key_gen_new() {
  local sess="${1:-}" key d old g a
  key=$(printf '%s' "${2:-}" | LC_ALL=C tr -cd 'A-Za-z0-9._:-')
  case "$key" in ''|.*) return 1 ;; esac
  [ -n "$sess" ] || return 1
  d="$(fleet_state_dir "$sess")/children"
  mkdir -p "$d" 2>/dev/null || return 1
  old=$(fleet_key_gen "$sess" "$key"); [ -n "$old" ] || old=0
  if [ -f "$d/$key.ndjson" ]; then
    cat "$d/$key.ndjson" >> "$d/$key.ndjson.$old" 2>/dev/null && rm -f "$d/$key.ndjson"
  fi
  [ -f "$d/$key.cursor" ] && mv -f "$d/$key.cursor" "$d/$key.cursor.$old" 2>/dev/null
  # …and its bare alias's (issue #1939): readers merge that book into this key's,
  # so a new holder would otherwise inherit the last bare holder's children.
  a=$(fleet_key_alias "$sess" "$key")
  if [ -n "$a" ] && [ -f "$d/$a.ndjson" ]; then
    cat "$d/$a.ndjson" >> "$d/$a.ndjson.$old" 2>/dev/null && rm -f "$d/$a.ndjson"
  fi
  [ -n "$a" ] && [ -f "$d/$a.cursor" ] && mv -f "$d/$a.cursor" "$d/$a.cursor.$old" 2>/dev/null
  g="$(date +%s).$$"
  printf '%s\t%s\n' "$key" "$g" >> "$d/.gen" || return 1
  printf '%s' "$g"
}

# fleet_key_gen_stale <sess> <parent-key> <child's @origin_gen> → rc 0 when the
# child was stamped under a generation of <parent-key> that is no longer current;
# rc 1 when it is this generation's, or unstamped (nothing says otherwise).
fleet_key_gen_stale() {
  [ -n "${3:-}" ] || return 1
  [ "$3" != "$(fleet_key_gen "${1:-}" "${2:-}")" ]
}

# compat-1v: 下一批删 — old hooks may call fleet_stamp_origin_gen; Parent writes are retired.
fleet_stamp_origin_gen() { return 0; }

# fleet_scratch_gen_new <sess> <slug> <worktree> — preserve generation allocation
# and archive an older scratch's ledger. Retired Parent metadata on live windows
# is historical input only and is never repaired or re-pointed here.
fleet_scratch_gen_new() {
  local r key
  [ -n "${1:-}" ] && [ -n "${2:-}" ] || return 0
  r=$(fleet_worktree_repo "$1" "${3:-}"); r=${r%%$'\t'*}
  if [ -n "$r" ]; then key="$(fleet_slug "$r"):$2"
  else key=$(fleet_key_qualify "$1" "$2")       # the window's own fallback: the fleet's one repo
  fi
  # Still bare: 2+ repos and the worktree's unknown ⇒ no key; NO repo ⇒ bare is the key.
  case "$key" in ?*:*) ;; *) [ -z "$(fleet_repos "$1")" ] || return 0 ;; esac
  fleet_key_gen_new "$1" "$key" >/dev/null || return 0
  # Keep generation/history archives, without rewriting any running session.
  return 0
}

# The RECORD half of "record before remove" (issue #384): given a worktree a reaper
# is ABOUT to prune, write the matching /fleet-history ledger row so the finished
# session stays listed + resumable no matter WHICH janitor reaps it. History rows
# used to be written ONLY by fleet-cleanup.sh (landed) and fleet-ledger-watch.sh
# (closed-unlanded), so with the cleanup daemon off, worktree-autoclean.sh reaped
# merged workers that then vanished from /fleet-history. Factoring the record step
# HERE and having BOTH reapers call it means it can never again be wired to only one.
# Idempotent: it drives fleet-history.sh record / record-closed, which BOTH dedup on
# the session/transcript key, so two reapers recording the same reap yield ONE row.
#
#   $1 outcome   reap verdict — merged-pr|merged-PR|merged|landed → a LANDED row;
#                ancestor|ancestor-of-*|unmerged|dirty → a CLOSED-UNLANDED row;
#                anything else no-ops. The unmerged|dirty verdicts index a KEPT (not
#                removed) worktree so a hand-closed worker is browsable + resumable
#                the instant it ends (issue #403's SessionEnd hook — the only reaper
#                that records the resumable worktree it deliberately KEEPS; the other
#                reapers only ever pass a reaped merged-pr/ancestor). record-closed
#                needs the worktree present to resolve its transcript, so a keep-case
#                caller records BEFORE nothing / while the worktree still stands.
#   $2 repo      owner/name (for gh PR resolution + the per-repo ledger)
#   $3 main      base checkout (passed through as --main; record itself ignores it)
#   $4 issue     N — the ledger KEY for a worker row. May be empty for a SCRATCH
#                reap (@raw has no issue): the key is then derived from $9/$5 via
#                fleet_scratch_key, so a scratch session is indexed + resumable
#                like any worker (issue #466). No key at all → a clean no-op.
#   $5 worktree  the issue-<N>/scratch-<N> worktree path (record derives transcript-dir + session from it)
#   $6 win       tmux window id for the summary cache, or "" (autoclean: the window is gone)
#   $7 session   fleet session for the summary cache, or ""
#   $8 pr        merged PR number if the caller already knows it, else "" to resolve from branch
#   $9 branch    issue-<N> / scratch-<N> branch — used to resolve the merged PR when
#                $8 is empty, and to derive the scratch key when $4 is empty
#   $10 title    optional display title for the row — the SessionEnd hook passes the
#                window NAME here (the one human-readable identity it has at exit),
#                so an exit-recorded row is never "(untitled)": before this the hook
#                recorded first with NO title and then DEDUPED away ledger-watch's
#                titled row for the same session. record/record-closed use it as a
#                fallback only (a gh-resolved PR title still wins on the landed path).
#   $11 origin   optional spawn provenance (issue #503) — the window's @origin
#                (issue-<N> | scratch-<N> | autofill | bridge), read by the caller
#                BEFORE the window dies, exactly like $10. Empty ≡ hub-spawned;
#                a caller with no window left to ask (worktree-autoclean) omits it.
# Best-effort: never fails the caller (a missing fleet-history.sh / gh just skips).
# Empty --pr/--win/--session are tolerated by fleet-history.sh (treated as unset),
# so they are passed uniformly rather than juggling optional flags (keeps this POSIX
# — fleet-lib is sourced by /bin/sh callers too, so no bash arrays here).
fleet_reap_record() {
  local outcome="${1:-}" repo="${2:-}" main="${3:-}" issue="${4:-}" \
        wt="${5:-}" win="${6:-}" sess="${7:-}" pr="${8:-}" branch="${9:-}" \
        title="${10:-}" origin="${11:-}"
  # KEY: the issue number for a worker; for a SCRATCH reap (no issue) the
  # `scratch-<N>` slug, derived from the branch first (authoritative — the reaper
  # knows it) and the worktree path second (the SessionEnd hook has no branch).
  # Ledger col 2 holds either shape (issue #466).
  local key="$issue"
  if [ -z "$key" ]; then
    key=$(fleet_scratch_key "$branch")
    [ -z "$key" ] && key=$(fleet_scratch_key "$wt")
  fi
  [ -n "$key" ] || return 0
  local _bin hist
  _bin="${_FLEET_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)}"

  # Resolve the merged PR for the branch when the caller didn't hand us one
  # (worktree-autoclean knows the branch, not the PR number). Hoisted out of the
  # record case below so the lifecycle emit and the ledger row report the same
  # PR number — the emit runs even on installs where fleet-history.sh is absent.
  # A repo with no GitHub (FLEET_FORGE=none) has no PR to ask after (issue #3601).
  local forge=github
  [ -n "$repo" ] && forge=$(fleet_repo_forge "$repo" "$sess")   # no session: the fleet hosting it
  if [ -z "$pr" ] && [ -n "$branch" ] && [ -n "$repo" ] && [ "$forge" != none ] && command -v gh >/dev/null 2>&1; then
    case "$outcome" in
      merged-pr|merged-PR|merged|landed)
        pr="$(gh -R "$repo" pr list --head "$branch" --state merged \
                --json number -q '.[0].number' 2>/dev/null)" ;;
    esac
  fi

  # THE session.end LIFECYCLE FACT (issue #625). This function is the ONE choke
  # point every reaper funnels through — the SessionEnd hook's detached --exec, the
  # dash ⌃x reap, the cleanup daemon, ledger-watch — so hanging the emit here is
  # what keeps "how the work ended" a single source of truth instead of a fifth
  # copy of the reap rules. `via=reap` distinguishes it from the SessionEnd hook's
  # `via=hook` end, which knows the Claude session id and the CLI's reason but not
  # the outcome; together they are the whole picture. Off unless the fleet
  # configured an endpoint, and it can never affect the reap (the row still gets
  # written below, whatever this does).
  local _oc=''
  case "$outcome" in
    merged-pr|merged-PR|merged|landed)      _oc=landed ;;
    ancestor|ancestor-of-*|unmerged|dirty|live)  _oc=closed-unlanded ;;
  esac
  if [ -n "$_oc" ] && [ -n "$_bin" ] && [ -f "$_bin/fleet-emit.sh" ]; then
    bash "$_bin/fleet-emit.sh" session.end --via reap \
      --session "$sess" --repo "$repo" --issue "$issue" --pr "$pr" \
      --branch "${branch:-$key}" --outcome "$_oc" --verdict "$outcome" \
      >/dev/null 2>&1 || :
  fi

  hist="$_bin/fleet-history.sh"
  [ -f "$hist" ] || return 0
  case "$outcome" in
    merged-pr|merged-PR|merged|landed)
      # --branch (issue #3601): with no PR answer, the landing commit and its time
      # come from git (fleet_landed), not from "now".
      bash "$hist" record --repo "$repo" --main "$main" --session "$sess" \
        --pr "$pr" --key "$key" --worktree "$wt" --win "$win" \
        --title "$title" --origin "$origin" ${branch:+--branch "$branch"} >/dev/null 2>&1 || return 0
      ;;
    ancestor|ancestor-of-*|unmerged|dirty|live)
      # No landed PR (clean tip is an ancestor of base; or a KEPT unmerged/dirty
      # worktree the SessionEnd hook indexes on hand-exit, #403) → record it as
      # closed-unlanded so it stays browsable/resumable. record-closed skips a
      # branch with no transcript and dedups on session-id (idempotent).
      bash "$hist" record-closed --repo "$repo" --session "$sess" \
        --key "$key" --worktree "$wt" --win "$win" \
        --title "$title" --origin "$origin" >/dev/null 2>&1 || return 0
      ;;
  esac
  return 0
}

# owner/name → filesystem-safe slug (owner-name).
# Forkless for the common case (issue #888): a value already made only of ASCII
# letters, digits, `.`, `_`, `-` and `/` loses nothing to `tr -cd`, so swapping
# `/` → `-` is the whole job. Anything else keeps the original two `tr`s, so
# their locale's idea of [:alnum:] still decides.
fleet_slug() {
  case "${1:-}" in
    *[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/-]*)
      printf '%s' "$1" | tr '/' '-' | tr -cd '[:alnum:]._-' ;;
    *) printf '%s' "${1//\//-}" ;;
  esac
}
# _fleet_slug_v <owner/name> → the same slug in $_fslug; a plain name costs bash and
# zsh no process. A POSIX sh has no `${v//…}`: there the capture stands, as it was
# (a bad substitution must end that subshell, never the shell that asked).
_fleet_slug_v() {
  if [ -z "${BASH_VERSION:-}${ZSH_VERSION:-}" ]; then _fslug=$(fleet_slug "${1:-}"); return 0; fi
  case "${1:-}" in
    *[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/-]*) _fslug=$(fleet_slug "$1") ;;
    *) _fslug=${1:-}; _fslug=${_fslug//\//-} ;;
  esac
}

# issue title → short kebab window name. Used to name a session's tmux window
# after the issue CONTENT instead of a bare "issue-<N>". Prints empty when the
# title carries no usable LETTER/DIGIT content (emoji-only, punctuation-only) —
# every caller falls back to its own slug (issue-<N> / scratch-<N> / the branch).
#
# UTF-8 AWARE since issue #579. The old filter was `LC_ALL=C tr -c 'a-z0-9\n' '-'`,
# which is BYTE-wise: every byte of a 3-byte CJK codepoint fails the a-z0-9 test,
# so a fully-Chinese title collapsed to hyphens → squeezed → stripped → EMPTY, and
# on a Chinese-language fleet EVERY worker window degraded to `issue-<N>` (the dash
# then showed a column of numbers with no hint of what any worker was doing). The
# rest of the CJK story is already told (#432 column widths, #429/#422 echo, #408
# locale, #534 the dash window cell) — the window NAME was the last place still
# throwing multibyte text away.
#
# The rule now: keep Unicode letters/digits (\p{Alnum}) plus combining marks
# (\p{M}, so Indic/Thai graphemes survive intact); map every other run — spaces,
# punctuation, symbols, EMOJI — to a single '-'. Emoji and punctuation are NOT
# letters, so a `★★★` or 🎉-only title still washes out to empty and still takes
# the caller's slug fallback, exactly as before.
#
# Three invariants this must not break:
#   • DETERMINISTIC — same title in, byte-identical name out, forever and on any
#     machine/locale (perl decodes UTF-8 explicitly; `lc` is Unicode-default, not
#     locale-sensitive). bin/fleet-restore.sh reconciles a snapshot against the
#     live window names with `grep -qxF`, so a name that drifts would make restore
#     fail to recognise a LIVE window and open a SECOND Claude on the same
#     worktree (the reason #455 rejected summary-derived names).
#   • CLIPPED BY DISPLAY WIDTH, never by bytes or codepoints — a CJK glyph is one
#     codepoint but TWO terminal columns, and `cut -c` under LC_ALL=C would slice a
#     3-byte character in half and render tofu (#422's bug class). The budget stays
#     32 but is now read as 32 COLUMNS: that is byte-identical to the old cap for
#     ASCII (width == length), and gives ~16 CJK glyphs — comfortably more than the
#     22-column window cell the dash and /fleet-history clip it to again anyway.
#     The width table is NOT re-implemented here; fleet_clip_display (#432/#534) is
#     the one copy.
#   • NEVER a RESERVED PANEL NAME — fleet_session_count/_for and the dash treat a
#     window named dash/plan/backlog as a panel, so a derived collision would make
#     the window vanish from the dash AND leak out of the session cap. An issue
#     titled exactly "Plan" could already do this in pure ASCII; now that the
#     character set is open it is guarded explicitly, by falling back to the slug.
#
# Degradation: no perl ⇒ the non-ASCII branch yields empty and the caller takes its
# slug — i.e. exactly the pre-#579 behaviour, never a crash or a mangled name.
fleet_win_name() {
  # clip_out/clip_w are fleet_clip_display's OUTPUT globals; shadowing them with
  # locals here (bash scopes dynamically, so the callee writes these) keeps a row
  # producer that is mid-render from having its own clip result stolen.
  local t="${1:-}" s cols=32 clip_out='' clip_w=0
  case "$t" in
    *[![:ascii:]]*)
      # One perl fork, and only for a title that actually carries non-ASCII. The
      # program is a pure function of $S: decode → Unicode-lowercase → keep
      # letters/digits/marks → squeeze the rest to single hyphens → trim. `exit 1
      # unless /\p{Alnum}/` is what keeps an emoji/punctuation-only title empty.
      s=$(S="$t" perl -CO -MEncode -e '
        my $s = decode_utf8($ENV{S});
        $s = lc $s;
        $s =~ s/[^\p{Alnum}\p{M}]+/-/g;
        $s =~ s/^-+//; $s =~ s/-+$//;
        exit 1 unless $s =~ /\p{Alnum}/;
        print $s;' 2>/dev/null) || s=''
      ;;
    *)
      # Pure ASCII keeps the original pipeline verbatim, so every name this fleet
      # has ever derived from an ASCII title still comes out byte-for-byte the same.
      s=$(printf '%s' "$t" \
        | LC_ALL=C tr '[:upper:]' '[:lower:]' \
        | LC_ALL=C tr -c 'a-z0-9\n' '-' \
        | LC_ALL=C tr -s '-' \
        | sed -e 's/^-//' -e 's/-$//')
      ;;
  esac
  [ -n "$s" ] || return 0
  # Clip by display width (ASCII takes fleet_clip_display's fork-free path, so this
  # is still the old `cut -c1-32` for ASCII), then drop a hyphen the cut exposed.
  fleet_clip_display "$cols" "$s"; s="${clip_out:-}"; s="${s%-}"
  # Reserved panel names — keep this set in lockstep with fleet_session_count /
  # fleet_session_count_for / the dash's panel filter.
  case "$s" in dash|plan|backlog|home) s='' ;; esac
  printf '%s' "$s"
}

# ---- EPIC names (issue #2355) ------------------------------------------------
# An EPIC member's window reads `<EPIC 简称>·<its own name>` — 托管·一个节点程序服务…
# — so four batches running at once can be told apart; the batch's driver row
# reads `EPIC·<主题>` on the sidebar. Everything below is a pure function of its
# arguments except fleet_issue_win_name, the ONE place a window name is derived
# from an issue (spawn · bind · reopen); restore / migrate / move carry the live
# name and never re-derive it.

# fleet_epic_theme_v <EPIC title> → $epic_theme: the title without its `EPIC:`
# prefix, cut at the first 「：」 / ` — ` / `: ` — 「EPIC: 托管节点：一条命令…」 →
# 托管节点. Fork-free (the sidebar runs it once a row). A title that would cut
# to nothing keeps itself.
fleet_epic_theme_v() {
  local t="${1:-}" r
  case "$t" in [Ee][Pp][Ii][Cc]:*|[Ee][Pp][Ii][Cc]：*|[Ee][Pp][Ii][Cc]' '*) t=${t#????} ;; esac
  t=${t#：}; t=${t#:}
  while :; do case "$t" in ' '*|'—'*|'-'*) t=${t#?} ;; *) break ;; esac; done
  r=${t%%：*}; r=${r%% — *}; r=${r%%: *}
  while :; do case "$r" in *' ') r=${r% } ;; *) break ;; esac; done
  epic_theme=${r:-${1:-}}
}

# fleet_epic_short <EPIC title> [EPIC body] → the batch's 简称. The body's
# `<!-- fleet:epic … short=托管 … -->` wins (/fleet-epic-plan writes it, the
# person may change it); else the theme's first 4 letters/digits. Letters and
# digits only either way — it becomes part of a window name.
fleet_epic_short() {
  local t="${1:-}" b="${2:-}" m='' epic_theme=''
  case "$b" in *'fleet:epic '*short=*)
    m=$(printf '%s\n' "$b" | sed -n 's/.*<!-- *fleet:epic [^>]*short=\([^ >]*\).*/\1/p' | head -n1) ;;
  esac
  if [ -z "$m" ]; then fleet_epic_theme_v "$t"; m=$epic_theme; fi
  [ -n "$m" ] || return 0
  S="$m" perl -CO -MEncode -e '
    my $s = decode_utf8($ENV{S});
    $s =~ s/[^\p{Alnum}\p{M}]+//g;
    print substr($s, 0, 4);' 2>/dev/null
}

# fleet_epic_member_ref <member body> → `<owner/name>\t<N>` (owner/name empty =
# the member's own repo) off its `<!-- fleet:epic-member epic=<P|owner/name#P> -->`;
# nothing when the body names no EPIC.
fleet_epic_member_ref() {
  local ref
  case "${1:-}" in *'fleet:epic-member '*epic=*) ;; *) return 0 ;; esac
  ref=$(printf '%s\n' "$1" | sed -n 's/.*<!-- *fleet:epic-member [^>]*epic=\([^ >]*\).*/\1/p' | head -n1)
  case "$ref" in
    [0-9]*) case "$ref" in *[!0-9]*) return 0 ;; esac; printf '\t%s\n' "$ref" ;;
    */*'#'[0-9]*) case "${ref##*#}" in *[!0-9]*) return 0 ;; esac
                  printf '%s\t%s\n' "${ref%#*}" "${ref##*#}" ;;
  esac
}

# ---- which agent a worker runs (issue #2562) ---------------------------------
# A spawn's agent is, highest first: an explicit --agent · the issue's
# `agent:codex` / `agent:claude` label · (an EPIC member) its charter row's
# `(codex)` tail · the charter's `<!-- fleet:epic … agent=codex -->` · FLEET_AGENT.
# Never a guess: an issue carrying both labels is refused, and Codex with no
# valid login on this login is refused rather than quietly opened as Claude.

# fleet_labels_agent <label names, one a line> → codex | claude | nothing.
# rc 2 = both agent labels (the issue does not say which).
fleet_labels_agent() {
  local l a=''
  while IFS= read -r l; do
    case "$l" in
      agent:codex|agent:claude)
        [ -n "$a" ] && [ "$a" != "${l#agent:}" ] && return 2
        a=${l#agent:} ;;
    esac
  done <<EOF_LABELS
${1:-}
EOF_LABELS
  [ -n "$a" ] && printf '%s\n' "$a"
  return 0
}

# fleet_cached_labels <repo> <N> → the issue's label names, one a line, off the
# collector's copy ($FLEET_C/fleets/<slug>/labels: `N<TAB>a,b`) — no network,
# nothing when the issue is not in it.
fleet_cached_labels() {
  local f
  f="$FLEET_C/fleets/$(fleet_slug "$(fleet_norm_repo "${1:-}")")/labels"
  [ -f "$f" ] || return 0
  awk -F'\t' -v n="${2:-}" '$1==n {print $2; exit}' "$f" 2>/dev/null | tr ',' '\n' | sed '/^$/d'
}

# fleet_epic_charter_agent <epic-repo> <charter body> <member-repo> <member N> →
# codex | claude | nothing: the member's own Core / Reserve row
# (`- [ ] **C3** #N — 标题 (codex)`) wins over the charter's
# `<!-- fleet:epic … agent=<a> -->`; neither ⇒ nothing (the fleet default).
fleet_epic_charter_agent() {
  local erepo="${1:-}" body="${2:-}" mrepo n line ref got a=''
  mrepo=$(fleet_norm_repo "${3:-}"); n="${4:-}"
  case "$n" in ''|*[!0-9]*) return 0 ;; esac
  while IFS= read -r line; do
    case "$line" in *'- ['?']'*) ;; *) continue ;; esac
    ref=$(printf '%s\n' "$line" | grep -oE '([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#[0-9]+' | head -n1)
    [ -n "$ref" ] || continue
    got=$(fleet_member_ref "$erepo" "$ref") || continue
    [ "$got" = "$mrepo"$'\t'"$n" ] || continue
    line=${line%"${line##*[! ]}"}
    case "$line" in *'(codex)') a=codex ;; *'(claude)') a=claude ;; esac
    break
  done <<EOF_CHARTER
$body
EOF_CHARTER
  if [ -z "$a" ]; then
    case "$body" in *'fleet:epic '*agent=*)
      a=$(printf '%s\n' "$body" | sed -n 's/.*<!-- *fleet:epic [^>]*agent=\([a-z]*\).*/\1/p' | head -n1) ;;
    esac
  fi
  case "$a" in codex|claude) printf '%s\n' "$a" ;; esac
  return 0
}

# fleet_epic_agent <epic-repo> <EPIC N> <member-repo> <member N> → the agent the
# charter names for that member (fleet_epic_charter_agent off one parent read), or
# nothing. rc 1 = the parent could not be read.
fleet_epic_agent() {
  local body
  body=$(gh issue view "${2:-}" --repo "${1:-}" --json body -q .body 2>/dev/null) || return 1
  fleet_epic_charter_agent "${1:-}" "$body" "${3:-}" "${4:-}"
}

# fleet_codex_ready → rc 0 when this login can open a Codex session: `ccquota
# codex list` names a profile whose LOGIN is `valid` (the doctor's onboard row
# reads the same column); with no ccquota on this login, a plain `codex login`'s
# non-empty $CODEX_HOME/auth.json. rc 1 = neither — say `ccquota codex login`.
# FLEET_CODEX_READY_CMD replaces the ccquota read (a test seam).
# A SEPARATED login (credsep.json, issue #1971) is ready (issue #3097): its Codex
# auth.json lives in the role account's store and every launch reaches it through
# the credential proxy (fleet-codex.sh mint), so the login cannot read it —
# `ccquota codex list` says no_credentials there for a login that runs Codex fine.
fleet_codex_ready() {
  local rows
  if [ "${FLEET_CRED_PROXY:-0}" = 1 ] && [ -n "${FLEET_CRED_CENTRAL_URL:-}" ] \
     && [ "$(_fleet_node_env_val CCQUOTA_FLEET_CREDS 2>/dev/null)" = 0 ]; then
    return 0
  fi
  fleet_login_cred_separated && return 0
  if [ -n "${FLEET_CODEX_READY_CMD:-}" ]; then rows=$(eval "$FLEET_CODEX_READY_CMD" 2>/dev/null) || return 1
  elif command -v ccquota >/dev/null 2>&1; then
    rows=$(ccquota codex list 2>/dev/null) || return 1
  else
    [ -s "${CODEX_HOME:-$HOME/.codex}/auth.json" ]; return
  fi
  printf '%s\n' "$rows" | awk 'NR > 1 && $5 == "valid" { ok=1 } END { exit !ok }'
}

# An isolated login uses the machine proxy. Its home has no subscription files.
fleet_login_cred_separated() {
  local state="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/credsep.json"
  [ -f "$state" ] && grep -q '"separated": *true' "$state" 2>/dev/null
}

# fleet_member_win_name <title> <short> → `<short>·<fleet_win_name title>`,
# clipped to fleet_win_name's 32 columns by cutting the TITLE's part — never the
# 简称. No short ⇒ fleet_win_name, byte for byte; an empty title part ⇒ empty
# (the caller takes its slug, as it always has).
fleet_member_win_name() {
  local t="${1:-}" sh="${2:-}" n clip_out='' clip_w=0 room
  n=$(fleet_win_name "$t")
  { [ -n "$sh" ] && [ -n "$n" ]; } || { printf '%s' "$n"; return 0; }
  fleet_clip_display 32 "$sh"; room=$(( 32 - ${clip_w:-0} - 1 ))
  [ "$room" -gt 0 ] || { printf '%s' "$n"; return 0; }
  fleet_clip_display "$room" "$n"; n="${clip_out:-}"; n="${n%-}"
  [ -n "$n" ] || return 0
  printf '%s·%s' "$sh" "$n"
}

# ---- an ordinary worker's name, from the person's side (issue #2545) ---------
# A sidebar row has ~18 cells for a name, and an issue title written from the
# implementation's side (「托管机器上旧版 fleet host on 以登录身份重登记：…」) cut to
# that reads as nothing. So a non-member window takes the title's USE, not its
# whole: the part before the first 「：」/「，」/「；」/「。」/`: `/`; `/` — `,
# parentheses dropped, the technical tokens dropped — a `--flag`, an
# under_score_name or run of underscores, a backtick; a `fleet-` word prefix and a
# `.sh`/`.py`/… suffix come off the word they sit on — and no hyphen between a
# CJK glyph and its neighbour (「入口把home会话放进mac-c上」, not
# 「入口把-home-会话…」). Then fleet_win_name's rules (character set, reserved
# panel names) and a 24-column clip. Deterministic: a
# pure function of the title, one perl fork, spawn / bind / reopen only. A title
# that cleans to nothing keeps fleet_win_name's name of the whole title.

# fleet_title_use <title> → the title's use, cleaned as above (not yet a name).
fleet_title_use() {
  S="${1:-}" perl -CO -Mutf8 -MEncode -e '
    my $s = decode_utf8($ENV{S});
    $s =~ s/（[^）]*）//g; $s =~ s/\([^)]*\)//g;
    $s = $1 if $s =~ /^(.*?)(?:[：，；。]|[:;,](?=\s|$)| — )/s;
    $s =~ s/`//g;
    $s =~ s/(?<!\S)--\S+//g;
    $s =~ s/\S*_\S*//g;
    $s =~ s/(?<![\w-])fleet-(?=\w)//gi;
    $s =~ s/\.(?:sh|py|md|ts|go|json|conf|ya?ml|toml)\b//gi;
    $s =~ s/(?<=\p{Han})\s+|\s+(?=\p{Han})//g;
    $s =~ s/\s+/ /g; $s =~ s/^ //; $s =~ s/ $//;
    print $s;' 2>/dev/null
}

# fleet_issue_plain_name <title> → an ordinary (non-member) worker's window name.
fleet_issue_plain_name() {
  local t="${1:-}" u n cols=24 clip_out='' clip_w=0
  u=$(fleet_title_use "$t")
  n=$(fleet_win_name "$u")
  if [ -n "$n" ]; then
    case "$n" in *[![:ascii:]]*)
      n=$(S="$n" perl -CO -MEncode -e 'my $s = decode_utf8($ENV{S});
        $s =~ s/(?<=\p{Han})-|-(?=\p{Han})//g; print $s;' 2>/dev/null) || n='' ;;
    esac
  fi
  [ -n "$n" ] || { fleet_win_name "$t"; return 0; }
  fleet_clip_display "$cols" "$n"; n="${clip_out:-}"; n="${n%-}"
  printf '%s' "$n"
}

# fleet_issue_win_name <repo> <num> <title> [body] → the window name of a session
# on (repo, num): fleet_member_win_name with the 简称 of the EPIC its body names;
# an issue no EPIC claims takes fleet_issue_plain_name (issue #2545).
# Network only for an EPIC member — one `gh issue view` of the parent, kept
# ($FLEET_C/global/epic_short/<slug>-<N>, an hour) so eight members spawned in a
# row ask once. No body given ⇒ read it. gh down ⇒ the parent's title off this
# machine's issue cache; nothing at all ⇒ the plain name.
fleet_issue_win_name() {
  local repo="${1:-}" num="${2:-}" t="${3:-}" b="${4:-}" ref er en f sh='' et eb js now ts
  if [ -z "$b" ] && [ -n "$repo" ] && [ -n "$num" ] && command -v gh >/dev/null 2>&1; then
    b=$(gh issue view "$num" --repo "$repo" --json body -q .body 2>/dev/null) || b=''
  fi
  ref=$(fleet_epic_member_ref "$b")
  if [ -n "$ref" ]; then
    er=${ref%%$'\t'*}; en=${ref#*$'\t'}; [ -n "$er" ] || er=$repo
    f="$FLEET_C/global/epic_short/$(fleet_slug "$er" 2>/dev/null)-$en"
    now=$(date +%s); ts=0
    [ -f "$f" ] && ts=$(stat -f %m "$f" 2>/dev/null || stat -c %Y "$f" 2>/dev/null || echo 0)
    if [ -s "$f" ] && [ $(( now - ${ts:-0} )) -lt 3600 ]; then
      IFS= read -r sh < "$f"
    else
      js=''
      if command -v gh >/dev/null 2>&1; then
        js=$(gh issue view "$en" --repo "$er" --json title,body 2>/dev/null)
      fi
      if [ -n "$js" ]; then
        et=$(printf '%s' "$js" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("title") or "")' 2>/dev/null)
        eb=$(printf '%s' "$js" | python3 -c 'import json,sys; sys.stdout.write(json.load(sys.stdin).get("body") or "")' 2>/dev/null)
      else
        et=$(awk -F'\t' -v n="#$en" '$2 == n { t = $0; sub(/^[^\t]*\t[^\t]*\t[^\t]*\t/, "", t); print t; exit }' \
             "$FLEET_C/fleets/$(fleet_slug "$er" 2>/dev/null)/issues" 2>/dev/null)
        eb=''
      fi
      sh=$(fleet_epic_short "$et" "$eb")
      if [ -n "$sh" ] && [ -n "$js" ]; then
        mkdir -p "${f%/*}" 2>/dev/null && printf '%s\n' "$sh" > "$f.$$" && mv -f "$f.$$" "$f"
      fi
    fi
  fi
  if [ -z "$sh" ]; then fleet_issue_plain_name "$t"; return 0; fi
  fleet_member_win_name "$t" "$sh"
}

# timestamp → friendly relative span (issue #228). Sets $reltime_out to a short,
# human-readable "time since": "now", "5 mins", "2 hours", "3 days", "2 wks",
# "5 mos", "1 yr". Both the dash live-list activity column and the landed history
# rows/list render last-activity through this, so the two lists read alike.
#
# PURE bash (no forks) so it is safe in the dash rows HOT LOOP (one call per
# window per repaint). Args:
#   $1 = epoch SECONDS (all-digits). Non-numeric / empty → reltime_out='' so the
#        caller can render its own "unknown" marker. (ISO timestamps must be
#        pre-converted with fleet_epoch_from_iso — that path forks `date`, which
#        is fine for the ledger but never for the hot loop.)
#   $2 = now epoch SECONDS. Empty/non-numeric → reltime_out='' (caller supplies a
#        NOW it already computed once, keeping this fork-free).
# Widths stay ≤8 ("23 hours") so callers can budget a fixed column.
# shellcheck disable=SC2034  # reltime_out is a caller-facing OUTPUT global (read
# cross-file by the dash/history producers), so it reads as "unused" in this file.
fleet_reltime() {
  reltime_out=''
  local ts="${1:-}" now="${2:-}"
  case "$ts"  in ''|*[!0-9]*) return 0;; esac
  case "$now" in ''|*[!0-9]*) return 0;; esac
  local d=$(( now - ts )); [ "$d" -lt 0 ] && d=0        # clock-skew guard
  local n
  if   [ "$d" -lt 60 ]; then reltime_out='now'
  elif [ "$d" -lt 3600 ];     then n=$(( d / 60 ));       reltime_out="$n min";  [ "$n" -ne 1 ] && reltime_out="$n mins"
  elif [ "$d" -lt 86400 ];    then n=$(( d / 3600 ));     reltime_out="$n hour"; [ "$n" -ne 1 ] && reltime_out="$n hours"
  elif [ "$d" -lt 604800 ];   then n=$(( d / 86400 ));    reltime_out="$n day";  [ "$n" -ne 1 ] && reltime_out="$n days"
  elif [ "$d" -lt 2592000 ];  then n=$(( d / 604800 ));   reltime_out="$n wk";   [ "$n" -ne 1 ] && reltime_out="$n wks"
  elif [ "$d" -lt 31536000 ]; then n=$(( d / 2592000 ));  reltime_out="$n mo";   [ "$n" -ne 1 ] && reltime_out="$n mos"
  else                             n=$(( d / 31536000 )); reltime_out="$n yr";   [ "$n" -ne 1 ] && reltime_out="$n yrs"
  fi
}

# ISO-8601 UTC (e.g. 2026-01-01T00:00:00Z, as the history ledger stores mergedAt
# and gh returns it) → epoch seconds on stdout, empty on failure. Handles GNU
# date (-d) and BSD/macOS date (-j -f). FORKS `date`, so it is for the ledger
# path (once per landed row), NOT the dash hot loop — feed its output into
# fleet_reltime (issue #228).
fleet_epoch_from_iso() {
  local iso="${1:-}"
  case "$iso" in ''|-) return 0;; esac
  # portability-selftest.sh (issue #696) exempts a both-ways fallback only when it
  # is spelled on ONE logical line (`gnu … || bsd …`) — deliberately, so the
  # exemption stays local instead of scanning a window a later edit could drift
  # out of. This pair is spelled across two lines, so it carries the marker.
  date -u -d "$iso" +%s 2>/dev/null && return 0   # portable-ok: BSD form is the next line
  TZ=UTC date -j -f '%Y-%m-%dT%H:%M:%SZ' "$iso" +%s 2>/dev/null    # BSD/macOS date
}

# EXPENSIVE: resolve a tmux session's repo. Order: per-session conf override
# (fleets/<sess>/conf, or the legacy flat <sess>.conf), else the origin remote of
# the first git checkout among its windows, else the global FLEET_REPO. Prints
# owner/name or empty. Collector-only (runs once per cycle).
fleet_resolve_repo_for_session() {
  local sess="$1" conf repo pth
  conf=$(fleet_conf_file "$sess")
  if [ -f "$conf" ]; then
    repo=$(fleet_repo_first "$sess")   # the conf's own repo, wherever it is put (#1937)
    [ -n "$repo" ] && { fleet_norm_repo "$repo"; return; }
  fi
  while IFS= read -r pth; do
    [ -z "$pth" ] && continue
    git -C "$pth" rev-parse --git-dir >/dev/null 2>&1 || continue
    repo=$(fleet_origin_url "$pth") || continue
    repo=$(fleet_norm_repo "$repo")
    [ -n "$repo" ] && { printf '%s' "$repo"; return; }
    # -L "$sess": each fleet runs on its own named socket (== session name), so a
    # daemon/collector querying from OUTSIDE tmux must name the socket explicitly.
  done <<EOF
$(tmux -L "$(fleet_socket "$sess")" list-windows -t "$sess" -F '#{pane_current_path}' 2>/dev/null | awk '!seen[$0]++')
EOF
  fleet_norm_repo "${FLEET_REPO:-}"
}
# _fleet_resolve_repo_for_session_v <sess> → $_frr: the same answer with no process
# for a fleet whose conf names its repo (every fleet fleet-up made); any other —
# no conf, a conf with no repo — asks fleet_resolve_repo_for_session as before.
_fleet_resolve_repo_for_session_v() {
  local sess="${1:-}"
  _fleet_conf_file_v "$sess"
  if [ -f "$_fcf" ]; then
    fleet_repos_v "$sess"
    if [ -n "${_frv%%
*}" ]; then _fleet_norm_repo_v "${_frv%%
*}"; _frr=$_fnr; return 0; fi
  fi
  _frr=$(fleet_resolve_repo_for_session "$sess")
}

# CHEAP: session → slug from the collector's sessmap (single awk, no forks into
# git/tmux). Prints slug or empty.
fleet_slug_cached() { _fleet_sessmap_field 2 "${1:-}"; }

# CHEAP: session → repo (owner/name) from the sessmap. Prints repo or empty.
fleet_repo_cached() { _fleet_sessmap_field 3 "${1:-}"; }

# _fleet_sessmap_field <2|3> <session> — field N of the first sessmap row whose
# field 1 is <session> (what `awk -F'\t' '$1==s{print $N; exit}'` printed). Pure
# builtins (issue #888): the sessmap is a handful of rows and these are asked per
# window per tick (the dash), so an awk exec each was the cost. Split
# with parameter expansion, not `read`: IFS=<tab> would fold an EMPTY field away.
_fleet_sessmap_field() {
  local sm line rest tab
  sm=$(fleet_sessmap_file)
  [ -f "$sm" ] || return 0
  tab=$(printf '\t')
  while IFS= read -r line || [ -n "$line" ]; do
    [ "${line%%"$tab"*}" = "$2" ] || continue
    case "$line" in *"$tab"*) rest="${line#*"$tab"}" ;; *) rest='' ;; esac
    if [ "$1" = 3 ]; then
      case "$rest" in *"$tab"*) rest="${rest#*"$tab"}" ;; *) rest='' ;; esac
    fi
    printf '%s\n' "${rest%%"$tab"*}"
    return 0
  done < "$sm"
  return 0
}

# CHEAP: list the tmux sessions that are FLEETS — i.e. own a home or panel window
# (@fleet_role via FLEET_ROLE_FMT, issue #1844; by name for an unstamped one) —
# one per line. The single source for "which sessions are fleets"; the
# plan/dash hub rule is otherwise copy-pasted across callers. Fans out across
# every live fleet socket (issue #159), since no single server sees them all now.
fleet_hub_sessions() {
  fleet_list_windows_all "#{session_name} $FLEET_ROLE_FMT" | awk "$FLEET_ROLE_AWK"'
    { r=frole($2); if (r=="home" || r=="panel") f[$1]=1 } END { for (s in f) print s }'
}

# CHEAP: count the live Claude WORKING-session windows across every fleet (the
# system-wide count issue #28's cap measures). Since each fleet now runs on its
# own socket (issue #159), this fans out over fleet_sockets rather than scanning
# one shared server. A fleet session is one that owns a hub window ('plan' or
# 'dash'); inside it, windows named
# dash/plan/backlog are panels — everything else is a Claude working session
# (the same rule the dashboard uses). Pure tmux + awk, no git/tmux-per-window
# forks. Prints an integer (0 if tmux isn't running or no fleets are up).
# A window with NO agent in it holds no slot either (issue #2404): the wrapper gone
# (a launch that never came up fell to the caller's `exec $SHELL`), the pane dead,
# or the session on its recovery page (`exited`) — FLEET_AGENT_FMT's `@A=0`. On
# 2026-10-07 three such shells filled a login's 4/4 and refused the one real
# start.
_fleet_session_tally() {   # [held] → "<awake>" across every fleet; `held`: "<awake> <held>"
  # held = the worker windows the count leaves out — parked, on the recovery page,
  # their wrapper gone: no runtime capacity, yet a login that keeps one is not
  # unused (fleet_machine_sessions_publish's `held-v1` line)
  fleet_list_windows_all "#{session_name} $FLEET_ROLE_FMT @A=$FLEET_RUNNING_FMT" | awk -v held="${1:-}" "$FLEET_ROLE_AWK"'
    { rows[NR]=$0; r=frole($2); if (r=="home" || r=="panel") fleet[$1]=1 }
    END {
      for (i=1; i<=NR; i++) {
        n=split(rows[i], a, " "); s=a[1]; w=frole(a[2]); ag=1
        if (n>=3 && a[n] ~ /^@A=/) ag=substr(a[n], 4)
        if (!fleet[s] || w!="worker") continue
        if (ag!="0") c++; else h++
      }
      if (held == "") print c+0; else print c+0, h+0
    }'
}
fleet_session_count() { _fleet_session_tally; }

# CHEAP: count the live Claude WORKING-session windows in ONE fleet session (the
# per-fleet analogue of fleet_session_count, for issue #70's FLEET_MAX_SESSIONS).
# Only counts if the session is a real fleet (owns a 'plan'/'dash' hub window);
# inside it, dash/plan/backlog are panels, everything else is a working session —
# the same rule the dashboard and the global count use. Prints an integer (0 if
# the session isn't a fleet, doesn't exist, or tmux isn't running).
# NB: the role rule (home/panel = hub, only worker counts; FLEET_ROLE_FMT, #1844)
# AND the agent rule are duplicated in _fleet_session_tally above — keep BOTH in sync, or the global and
# per-fleet caps count different sets.
_fleet_session_tally_for() {   # <sess> → "<awake>" in that fleet
  tmux -L "$(fleet_socket "$1")" list-windows -t "$1" -F "$FLEET_ROLE_FMT @A=$FLEET_RUNNING_FMT" 2>/dev/null | awk "$FLEET_ROLE_AWK"'
    { ag=1; t=$0
      if (match(t, / @A=[^ ]*$/)) { ag=substr(t, RSTART+4); t=substr(t, 1, RSTART-1) }
      role=frole(t)
      if (role=="home" || role=="panel") hub=1; rows[NR]=role; agent[NR]=ag }
    END {
      if (!hub) { print 0; exit }
      for (i=1; i<=NR; i++) {
        if (rows[i]!="worker") continue
        if (agent[i]!="0") c++
      }
      print c+0
    }'
}
fleet_session_count_for() { _fleet_session_tally_for "$1"; }

# fleet_window_has_agent <window> [socket] — rc 0 while an agent runs (or is on
# its way) in <window>, rc 1 when nothing does: the wrapper gone (@wrap_gone, a
# launch that fell to the caller's shell), the pane dead, or the session on its
# recovery page (@claude_state exited) — issue #2404. The ONE rule the caps
# and the idle reap share; runtime tallies additionally exclude confirmed parks. A window that
# does not exist is rc 2.
FLEET_AGENT_FMT='#{?#{pane_dead},0,#{?#{@wrap_gone},0,#{?#{==:#{@claude_state},exited},0,1}}}'
# C7/T939: retention is not runtime capacity. Only an acknowledged parked
# wrapper with no relay or pending wake releases capacity. Exit requests and
# starts still count; unknown/legacy windows remain conservative. Keep the ID
# reader's FLEET_AGENT_FMT unchanged: parking is not a closed/recovery session.
FLEET_RUNNING_FMT="#{?#{&&:#{&&:#{@parked},#{@park_held}},#{&&:#{m/r:^[1-9][0-9]*$,#{@park_wrap_ver}},#{==:#{@park_relay}#{@park_start}#{@park_wake},}}},0,$FLEET_AGENT_FMT}"

fleet_window_has_agent() {
  local a
  # #{window_id} first: tmux answers an unknown target with empty formats, rc 0.
  if [ -n "${2:-}" ]; then a=$(tmux -L "$2" display-message -p -t "$1" "#{window_id} $FLEET_AGENT_FMT" 2>/dev/null)
  else a=$(tmux display-message -p -t "$1" "#{window_id} $FLEET_AGENT_FMT" 2>/dev/null); fi
  case "$a" in @*) a=${a#* } ;; *) return 2 ;; esac
  [ "$a" != 0 ]
}

# fleet_reap_state <window> [socket] — the state every reaper judges a window by
# (issue #2540, EPIC #2535 C5): the agent's own OSC 7501 word (working · blocked ·
# done · exited), else @claude_state; neither, or a working/blocked word, with no
# agent process under the pane → exited. ONE reader, bin/fleet-reap-live.py
# --state — dash-reap's no-repo row, fleet-cleanup and the EPIC backstop call it.
# rc 1 (nothing printed) when it cannot be read.
fleet_reap_state() {
  [ -n "${1:-}" ] || return 1
  python3 "$_FLEET_LIB_DIR/fleet-reap-live.py" "$1" --state ${2:+--socket-name "$2"} 2>/dev/null
}

# fleet_session_slot_holders <sess> → `<window id>\t<fleet_id>\t<name>` for each
# window that holds a slot in that fleet — the refusal names them (issue #2404 ③),
# so 「4/4」 is never a mystery and the way out is one command.
fleet_session_slot_holders() {
  tmux -L "$(fleet_socket "$1")" list-windows -t "$1" -F "#{window_id} $FLEET_RUNNING_FMT	$FLEET_ROLE_FMT	#{@fleet_id}	#{window_name}" 2>/dev/null \
    | awk -F'\t' "$FLEET_ROLE_AWK"'
      { split($1, h, " "); if (frole($2)!="worker") next
        if (h[1] ~ /^@/ && h[2]!="0") print h[1] "\t" $3 "\t" $4 }'
}
# _fleet_holders_note <sess> → ` — 占着名额：@15 #11805 · @44 norepo-2；收掉一个：
# fleet-worker-stop.sh <sess> fid:<id>` (nothing when no window answers).
_fleet_holders_note() {
  local rows fid
  rows=$(fleet_session_slot_holders "$1") || return 0
  [ -n "$rows" ] || return 0
  fid=$(printf '%s\n' "$rows" | awk -F'\t' '$2!=""{print $2; exit}')
  printf ' — 占着名额：%s' "$(printf '%s\n' "$rows" | awk -F'\t' '{ printf "%s%s %s", (NR>1 ? " · " : ""), $1, $3 }')"
  [ -n "$fid" ] && printf '；收掉一个：%s/fleet-worker-stop.sh %s fid:%s' "$_FLEET_LIB_DIR" "$1" "$fid"
  return 0
}

# Cap on concurrent Claude working sessions (issues #28, #70). Returns 0 if a new
# session may be spawned, non-zero if a cap is already reached. Two ceilings:
#   • GLOBAL   FLEET_GLOBAL_MAX_SESSIONS (default 0 = off since #1831 — the machine
#              admission below is the gate; set one to cap hard) — SYSTEM-WIDE
#              across all fleets. Checked whenever it is non-zero.
#   • PER-FLEET FLEET_MAX_SESSIONS (default 0 = unlimited) — checked ONLY when a
#              session name is passed as $1 (so existing no-arg callers keep the
#              global-only behaviour unchanged) AND the cap is a positive number.
# On refusal, prints a human-readable reason on stdout for the caller to surface
# (tmux display-message); prints nothing when allowed. Both ceilings count the
# worker windows consuming runtime capacity (FLEET_RUNNING_FMT); retained parks do not count.
# fleet_fetch_bounded <main> <base> — `git fetch origin <base>`, given at most
# FLEET_POOL_FETCH_SECS seconds (default 20; 0 = no bound) — issue #3999. A remote
# that never answers (a pod with no egress to GitHub) hung the fetch forever — and
# with it every new scratch. The fetch runs in its own process group and the whole group is killed
# at the deadline (git's transport helper / ssh with it); no terminal prompt.
# Exit 124 = timed out: origin/<base> stays what it was, and the caller goes on
# with the base it already has. Silent on both streams.
# One fetch is enough for the starts of a minute (T716): origin/<base> fetched
# within FLEET_FETCH_FRESH_SECS (60; 0 = always fetch) is used as it is, and
# while one start's fetch of a repo runs the others wait for it (a mkdir lock
# beside FETCH_HEAD, taken over once older than the bound) instead of each
# fetching again.
fleet_fetch_bounded() {
  local main="$1" base="$2" secs="${FLEET_POOL_FETCH_SECS:-20}" fresh="${FLEET_FETCH_FRESH_SECS:-60}"
  local gd lk now at rc i=0
  case "$secs" in ''|*[!0-9]*) secs=20 ;; esac
  case "$fresh" in ''|*[!0-9]*) fresh=60 ;; esac
  gd=$(git -C "$main" rev-parse --git-common-dir 2>/dev/null)
  case "$gd" in '') ;; /*) ;; *) gd="$main/$gd" ;; esac
  if [ -n "$gd" ] && [ "$fresh" -gt 0 ] && [ -f "$gd/FETCH_HEAD" ] \
     && git -C "$main" show-ref --verify --quiet "refs/remotes/origin/$base" 2>/dev/null; then
    now=$(date +%s); at=$(stat -f %m "$gd/FETCH_HEAD" 2>/dev/null || stat -c %Y "$gd/FETCH_HEAD" 2>/dev/null)
    case "$at" in ''|*[!0-9]*) ;; *) [ $((now - at)) -lt "$fresh" ] && return 0 ;; esac
    # stale, but origin/<base> is there (T992): a new session does not wait on
    # the network — it starts off the base it has (base-sync's, ≤ a minute or
    # two old) and this fetch goes on behind it for the next one.
    # FLEET_FETCH_BLOCKING=1 is the old wait.
    if [ "${FLEET_FETCH_BLOCKING:-0}" != 1 ]; then
      ( FLEET_FETCH_BLOCKING=1 FLEET_FETCH_FRESH_SECS=0 fleet_fetch_bounded "$main" "$base" ) </dev/null >/dev/null 2>&1 &
      return 0
    fi
  fi
  lk=''
  if [ -n "$gd" ]; then
    lk="$gd/fleet-fetch.lock"
    if ! mkdir "$lk" 2>/dev/null; then
      # another start is fetching this repo: its fetch is ours
      while [ -d "$lk" ] && [ "$i" -lt $(( (secs > 0 ? secs : 20) * 10 + 50 )) ]; do sleep 0.1; i=$((i + 1)); done
      [ -d "$lk" ] || return 0
      rmdir "$lk" 2>/dev/null; mkdir "$lk" 2>/dev/null || lk=''
    fi
  fi
  if [ "$secs" = 0 ] || ! command -v perl >/dev/null 2>&1; then
    git -C "$main" fetch origin "$base" --quiet >/dev/null 2>&1; rc=$?
    [ -n "$lk" ] && rmdir "$lk" 2>/dev/null
    return "$rc"
  fi
  GIT_TERMINAL_PROMPT=0 perl -e '
    my $s = shift; my $p = fork; defined $p or exit 1;
    if (!$p) { setpgrp(0, 0); exec @ARGV or exit 127 }
    $SIG{ALRM} = sub { kill "TERM", -$p; select(undef, undef, undef, 0.5); kill "KILL", -$p; waitpid($p, 0); exit 124 };
    alarm $s; waitpid($p, 0); exit($? & 127 ? 1 : $? >> 8)' \
    "$secs" git -C "$main" fetch origin "$base" --quiet >/dev/null 2>&1; rc=$?
  [ -n "$lk" ] && rmdir "$lk" 2>/dev/null
  return "$rc"
}

# ---- scratch worktree allocation (the ⌃s spawner) ------------------------------
# fleet_scratch_alloc <main> <base> — allocate the next free `scratch-<N>` branch
# and its worktree (fleet_worktree_dir) off origin/<base> (falling back to the local base ref
# when there is no origin). `git worktree add -b` IS the serialization point — it
# FAILS if the branch or dir already exists — so concurrent callers retry with the
# next N rather than trusting a check-then-create gap. Prints "<slug>\t<worktree>".
# With <sess>, the number's next GENERATION is minted (issue #1538): whatever the
# last scratch-<N> left in the child ledger is retired, never inherited.
fleet_scratch_alloc() {
  local main="$1" base="$2" sess="${3:-}" cand cwt n=1 gd ck taken
  fleet_fetch_bounded "$main" "$base"
  # A number is CLAIMED before its worktree is made (T716): concurrent starts
  # (a batch of four, ⌘P pressed again) each take the next free one at once
  # instead of all trying the same N and paying a failed `worktree add` each.
  # The claim is a mkdir beside the repo's refs, gone the moment the add ends;
  # one older than a minute is a crashed start's and is taken over.
  gd=$(git -C "$main" rev-parse --git-common-dir 2>/dev/null)
  case "$gd" in '') ;; /*) ;; *) gd="$main/$gd" ;; esac
  # every scratch branch in ONE read (T992): a probe per N — show-ref, then the
  # worktree dir's basename/cksum/rev-parse — cost ~0.1 s a number, 7.9 s on a
  # repo with 111 of them before its first free one. A number listed here is
  # skipped without a fork; one that is not is checked as before (a racing
  # start's branch since the read is still caught: show-ref, then `-b`).
  taken=" $(git -C "$main" for-each-ref --format='%(refname:lstrip=2)' 'refs/heads/scratch-*' 2>/dev/null | tr '\n' ' ') "
  while [ "$n" -le 999 ]; do
    cand="scratch-$n"
    case "$taken" in *" $cand "*) n=$((n + 1)); continue ;; esac
    cwt="$(fleet_worktree_dir "$main" "$cand")"
    if git -C "$main" show-ref --verify --quiet "refs/heads/$cand" 2>/dev/null || [ -e "$cwt" ]; then
      n=$((n + 1)); continue
    fi
    ck=''
    if [ -n "$gd" ]; then
      ck="$gd/fleet-claim.$cand"
      if ! mkdir "$ck" 2>/dev/null; then
        if [ ! -d "$ck" ]; then
          ck=''   # nowhere to claim (a read-only git dir): the `-b` race alone, as before
        elif [ -n "$(find "$ck" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then
          rmdir "$ck" 2>/dev/null; mkdir "$ck" 2>/dev/null || { n=$((n + 1)); continue; }
        else
          n=$((n + 1)); continue
        fi
      fi
    fi
    # No --reuse: `-b` failing on a branch a racing caller just took is the signal
    # to move on to the next N. Silent on both streams (#446).
    # FLEET_SCRATCH_NOCHECKOUT=1 (T992, dash-raw-session.sh's cold overlap): the
    # worktree and its branch with only what an agent reads as it starts
    # (fleet_worktree_boot) — the caller fills the rest beside the agent's start
    if fleet_worktree_create "$main" "$cand" "$base" ${FLEET_SCRATCH_NOCHECKOUT:+--no-checkout} >/dev/null; then
      [ -n "${FLEET_SCRATCH_NOCHECKOUT:-}" ] && fleet_worktree_boot "$cwt"
      [ -n "$ck" ] && rmdir "$ck" 2>/dev/null
      [ -n "$sess" ] && fleet_scratch_gen_new "$sess" "$cand" "$cwt"
      printf '%s\t%s\n' "$cand" "$cwt"; return 0
    fi
    [ -n "$ck" ] && rmdir "$ck" 2>/dev/null
    n=$((n + 1))
  done
  return 1
}

# fleet_scratch_free <main> <slug> <worktree> — undo an allocation (a failed spawn).
# Never fails the caller.
fleet_scratch_free() {
  git -C "$1" worktree remove --force "$3" >/dev/null 2>&1
  git -C "$1" branch -D "$2" >/dev/null 2>&1
  git -C "$1" worktree prune >/dev/null 2>&1
  return 0
}

# fleet_timing_at <seg> [what] — one stage of the new session's clock (T716,
# bin/fleet_timing.py's `at`, without its Python start): <seg> = now − the ↵ in
# $FLEET_TIMING_T0, one {ts, what, seg, ms} line under that run (<what> defaults
# to $FLEET_TIMING_WHAT, else `session`). No T0 (or not a
# number, or older than an hour) ⇒ nothing; never fails the caller.
fleet_timing_at() {
  case "${FLEET_TIMING_T0:-}" in ''|*[!0-9.]*) return 0 ;; esac
  local d="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/timing"
  mkdir -p "$d" 2>/dev/null || return 0
  perl -MTime::HiRes=time -e '
    my ($t0, $what, $seg) = @ARGV; my $ms = (time() - $t0) * 1000;
    exit 0 if $ms < 0 || $ms > 3600000;
    printf "{\"ts\": %.3f, \"what\": \"%s\", \"seg\": \"%s\", \"ms\": %.1f}\n", $t0, $what, $seg, $ms;
  ' "$FLEET_TIMING_T0" "${2:-${FLEET_TIMING_WHAT:-session}}" "$1" >> "$d/${2:-${FLEET_TIMING_WHAT:-session}}.ndjson" 2>/dev/null
  return 0
}

# Milliseconds since the epoch, portable. BSD `date` has no %N/%3N, so use perl
# (already a fleet dependency — the sub-second spinner needs Time::HiRes), then
# python3, then whole seconds ×1000 as a last-resort coarse fallback. Digits only.
fleet_now_ms() {
  perl -MTime::HiRes=time -e 'printf "%d\n", time()*1000' 2>/dev/null && return
  python3 -c 'import time;print(int(time.time()*1000))' 2>/dev/null && return
  echo $(( $(date +%s 2>/dev/null || echo 0) * 1000 ))
}

# In-flight scratch-spawn markers (issue #531). A spawn's SLOW half — git fetch +
# `git worktree add` + window launch — holds NO session slot until its window
# exists, so a flood of spawns (the paste storm; a wedged Enter/⌃s key) could all
# pass fleet_session_cap_ok and launch hundreds of concurrent `worktree add`s
# before the first one counted (the 2026-09-03 incident: 244 adds, cap=4 bypassed,
# disk 30→6 GB). Each spawn drops a marker for the duration of its slow half; the
# cap check counts fresh markers so concurrent spawns SEE one another. Markers are
# machine-wide like the session cache, keyed <fleet-slug>.<pid>; a crashed spawn's
# marker ages out (FLEET_INFLIGHT_TTL, default 180s) rather than wedging the cap.
FLEET_INFLIGHT_DIR="$FLEET_C/global/spawn-inflight"
fleet_inflight_mark() {   # <sess> → create a marker for THIS process; echo its path
  local sess="${1:-_}" f
  mkdir -p "$FLEET_INFLIGHT_DIR" 2>/dev/null || { printf ''; return; }
  f="$FLEET_INFLIGHT_DIR/$(fleet_slug "$sess").$$"
  : > "$f" 2>/dev/null
  # the first spawn onto a login the node daemon put on its long clocks wakes it
  # (bin/fleet-node-supervisor.py login_idle reads the marker's mtime): a builtin, no fork
  command -v fleet_idle_activity >/dev/null 2>&1 && fleet_idle_activity
  printf '%s' "$f"
}
fleet_inflight_count() {  # [sess] → count FRESH markers (all fleets, or one), reaping stale
  local pat='*'
  [ -n "${1:-}" ] && pat="$(fleet_slug "$1").*"
  _fleet_fresh_markers "$FLEET_INFLIGHT_DIR" "${FLEET_INFLIGHT_TTL:-180}" "$pat"
}
# _fleet_fresh_markers <dir> <ttl-secs> <glob> → how many files matching <glob> in
# <dir> were touched within <ttl>; an older one is deleted on the way (a crashed
# writer ages out instead of holding its slot forever).
_fleet_fresh_markers() {
  local dir="$1" ttl="$2" pat="$3" now cut n=0 f m
  [ -d "$dir" ] || { printf 0; return; }
  case "$ttl" in ''|*[!0-9]*) ttl=180 ;; esac
  now="${EPOCHSECONDS:-}"; [ -n "$now" ] || now=$(date +%s 2>/dev/null || echo 0)
  cut=$((now - ttl))
  while IFS= read -r f; do
    [ -e "$f" ] || continue
    # GNU stat FIRST: `stat -f %m` on GNU means "filesystem status" and exits 0 with
    # non-mtime output, so it must not win — `stat -c %Y` (GNU) errors cleanly on BSD.
    m=$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null || echo 0)
    case "$m" in ''|*[!0-9]*) m=0;; esac
    if [ "$m" -ge "$cut" ]; then n=$((n + 1)); else rm -f "$f" 2>/dev/null; fi
  done <<EOF
$(find "$dir" -maxdepth 1 -type f -name "$pat" 2>/dev/null)
EOF
  printf '%s' "$n"
}

# ---- admission is the ONLY capacity gate by default (issue #1831) --------------
# The count caps (FLEET_GLOBAL_MAX_SESSIONS / FLEET_MACHINE_MAX_SESSIONS) default
# to 0: a per-login number does not add up across logins, and the real limit is
# memory, which differs 4× between two machines. So fleet_machine_admit answers
# "is there room for ONE MORE" from three things it can measure:
#   cost      what one session takes — the median RSS of the live agent processes
#             × FLEET_ADMIT_SESSION_GROWTH (3: a transcript grows), never below
#             FLEET_ADMIT_SESSION_MB_MIN (512). FLEET_ADMIT_SESSION_MB pins it.
#   reserved  sessions admitted but not yet visible in the memory reading: the
#             reservations cap_ok drops at each admission (they live
#             FLEET_ADMIT_SETTLE_SECS, 120 — a window's agent needs that long to
#             boot and show up in `avail`), or the #531 in-flight markers when a
#             slow `worktree add` has outlived that — whichever is more. Without
#             it a burst of N spawns all read the same free memory and all pass.
#   floor     max(FLEET_ADMIT_MEM_FREE_PCT % of RAM, FLEET_ADMIT_RESERVE_MB 2048)
#             is never handed out; after a hold, FLEET_ADMIT_HYST_MB (1024) more
#             must free up before the gate opens again, so one session growing
#             back and forth across the line does not flap it.
# room = (avail − floor [− hyst] − reserved × cost) / cost; admit iff room ≥ 1.
FLEET_ADMIT_RESERVE_DIR="$FLEET_C/global/admit-reserve"
FLEET_ADMIT_HELD_FILE="$FLEET_C/global/admit-held"

# _fleet_session_cost → "<cost_mb>\t<median_mb>\t<agents>" (median 0 with no agent).
_fleet_session_cost() {
  local fixed="${FLEET_ADMIT_SESSION_MB:-0}" lo="${FLEET_ADMIT_SESSION_MB_MIN:-512}" g="${FLEET_ADMIT_SESSION_GROWTH:-3}"
  case "$fixed" in ''|*[!0-9]*) fixed=0 ;; esac
  case "$lo" in ''|*[!0-9]*) lo=512 ;; esac
  case "$g" in ''|*[!0-9.]*) g=3 ;; esac
  # fleet_proc_mem_rows is sorted by RSS descending, so the middle row IS the median.
  fleet_proc_mem_rows 2>/dev/null | awk -F'\t' -v fx="$fixed" -v lo="$lo" -v g="$g" '
    $5 == "agent" { r[n++] = $3 + 0 }
    END { med = (n > 0) ? r[int(n / 2)] : 0
          c = (fx > 0) ? fx : int(med * g + 0.5)
          if (fx <= 0 && c < lo) c = lo
          if (c < 1) c = 1
          printf "%d\t%d\t%d\n", c, med, n }'
}
fleet_session_cost_mb() { local c; c=$(_fleet_session_cost); printf '%s\n' "${c%%$'\t'*}"; }

# A reservation is ONE spawn's, and it lives only as long as that spawn can still
# open its window (issue #2502). Named <slug>.<owner>.<rand>, the owner being the
# admitting process (FLEET_ADMIT_OWNER, else $$ — the same across a `$(…)` and an
# `exec`); once the window exists the spawner calls fleet_admit_confirm and it
# becomes <slug>.ok.<rand>, held for the settle time from then. A reservation whose
# owner is gone and never confirmed is a spawn that opened nothing — a refusal, a
# failed new-window, a warm entry that never came up, a session placed on another
# machine — and is VOID, deleted on sight. Before this one never went away early:
# the warm pool's every failing tick left one, three slots kept 3–5 phantoms
# alive, and mac-d read "room for 0" at 54 % free. And the owner's OWN earlier
# reservation is not counted against it, nor taken twice (dash-new-session's exec
# into dash-issue-session, a re-check in the same process): one spawn, one cost.
_fleet_admit_owner() { printf '%s' "${FLEET_ADMIT_OWNER:-$$}"; }

# _fleet_admit_rows → "<state>\t<owner>\t<age_s>\t<path>" per reservation that still
# holds, state: ok (window opened) | live (its spawn still running) | self (the
# caller's own). Settled and void ones are deleted on the way.
_fleet_admit_rows() {
  local dir="$FLEET_ADMIT_RESERVE_DIR" ttl="${FLEET_ADMIT_SETTLE_SECS:-120}" me now f m n o st
  [ -d "$dir" ] || return 0
  case "$ttl" in ''|*[!0-9]*) ttl=120 ;; esac
  me=${FLEET_ADMIT_OWNER:-$$}   # _fleet_admit_owner's, without its process
  now="${EPOCHSECONDS:-}"; [ -n "$now" ] || now=$(date +%s 2>/dev/null || echo 0)
  local seen='
' k
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    # fleet_admit_confirm renames <sess>.<owner>.<r> to <sess>.ok.<r> OUTSIDE the
    # admission lock: a listing taken before the rename and read after it found the
    # old name gone and counted nothing — one reservation short, and a concurrent
    # burst admitted 4 into room for 3 (fleet-admit-selftest F). Follow it to its
    # confirmed name; count each reservation once.
    m=$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null)   # GNU first, as _fleet_fresh_markers
    if [ -z "$m" ] && [ ! -e "$f" ]; then
      n=${f##*/}; o=${n%.*}; o=${o##*.}
      [ "$o" != ok ] || continue
      f="${f%/*}/${n%%."$o".*}.ok.${n##*.}"
      m=$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null) || continue
    fi
    k=${f##*/}
    case "$seen" in *"
$k
"*) continue ;; esac
    seen="$seen$k
"
    case "$m" in ''|*[!0-9]*) m=0;; esac
    [ "$m" -ge $((now - ttl)) ] || { rm -f "$f" 2>/dev/null; continue; }
    n=${f##*/}; o=${n%.*}; o=${o##*.}
    if [ "$o" = ok ]; then st=ok
    elif [ "$o" = "$me" ]; then st=self
    else
      case "$o" in
        ''|*[!0-9]*) st=live ;;                     # not a pid: never guess it dead
        *) if kill -0 "$o" 2>/dev/null; then st=live
           else rm -f "$f" 2>/dev/null; continue; fi ;;
      esac
    fi
    printf '%s\t%s\t%s\t%s\n' "$st" "$o" $((now - m)) "$f"
  done <<EOF
$(find "$dir" -maxdepth 1 -type f 2>/dev/null)
EOF
}

# One pass that asks the gate AND the room (the capacity read, bin/fleet-control-read.sh)
# takes the books once and hands them down, beside _FLEET_ADMIT_PRE_MEM / _TOTAL /
# _COST (fleet_session_cap_ok): _FLEET_ADMIT_PRE_ROWS is _fleet_admit_rows' output
# (`-` = asked, none hold), _FLEET_ADMIT_PRE_INFLIGHT is fleet_inflight_count's.
# Unset or empty ⇒ read here, every time, as every spawn does: a spawn's own
# reservations are read under its lock, never from a seam. Never exported.
_fleet_admit_rows_now() {
  if [ -n "${_FLEET_ADMIT_PRE_ROWS:-}" ]; then
    [ "$_FLEET_ADMIT_PRE_ROWS" = - ] || printf '%s\n' "$_FLEET_ADMIT_PRE_ROWS"
    return 0
  fi
  _fleet_admit_rows
}
# _fleet_dir_any <dir> → rc 0 when <dir> holds any entry at all, asked with globs
# (no process): the books a read looks into are empty nearly every time, and
# each `find` over an empty one was a subshell and a process.
_fleet_dir_any() {
  local da_f
  [ -d "$1" ] || return 1
  [ -n "${ZSH_VERSION:-}" ] && setopt local_options null_glob
  for da_f in "$1"/* "$1"/.[!.]* "$1"/..?*; do
    { [ -e "$da_f" ] || [ -L "$da_f" ]; } && return 0
  done
  return 1
}
# _fleet_admit_rows_count <self|live> → how many rows are NOT self / ARE live.
_fleet_admit_rows_count() { _fleet_admit_rows_count_v "$1"; printf '%s\n' "$_fleet_arc"; }
# …_v: the same count in _fleet_arc. With the rows seam set (the capacity read)
# it runs no process; without, _fleet_admit_rows is asked here, every time.
_fleet_admit_rows_count_v() {
  local want="$1" n=0 r_st r_more r_rows
  if [ -n "${_FLEET_ADMIT_PRE_ROWS:-}" ]; then
    r_rows=$_FLEET_ADMIT_PRE_ROWS; [ "$r_rows" != - ] || r_rows=''
  else
    r_rows=$(_fleet_admit_rows)
  fi
  while IFS=$'\t' read -r r_st r_more; do
    : "${r_more:-}"
    [ -n "$r_st" ] || continue
    case "$want" in
      live) [ "$r_st" = live ] && n=$((n + 1)) ;;
      *)    [ "$r_st" != self ] && n=$((n + 1)) ;;
    esac
  done <<EOF
$r_rows
EOF
  _fleet_arc=$n
}

# fleet_admit_reserved → sessions admitted and not yet in the memory reading.
fleet_admit_reserved() { _fleet_admit_reserved_v; printf '%s\n' "$_fleet_ar"; }
_fleet_admit_reserved_v() {   # → _fleet_ar
  local r i
  _fleet_admit_rows_count_v self; r=$_fleet_arc
  i=${_FLEET_ADMIT_PRE_INFLIGHT:-$(fleet_inflight_count)}
  [ "${i:-0}" -gt "${r:-0}" ] 2>/dev/null && r=$i
  _fleet_ar=${r:-0}
}
# fleet_admit_pending → of those, the ones whose window is NOT open yet: a spawn
# still running unconfirmed (live), or an in-flight marker (#531) — whichever is
# more. A confirmed reservation (ok) is a window whose agent is booting or already
# in the memory reading, so the advice rule (issue #3487) does not charge it a
# second time: on mac-d (drill 36) the guide and the warm pool's fresh windows
# held three ok reservations — 4751 − 2457 − 3 × 822 < 0 refused a newcomer's
# first session at normal pressure with 29 % free, all three already in `avail`.
fleet_admit_pending() { _fleet_admit_pending_v; printf '%s\n' "$_fleet_ap"; }
_fleet_admit_pending_v() {   # → _fleet_ap
  local r i
  _fleet_admit_rows_count_v live; r=$_fleet_arc
  i=${_FLEET_ADMIT_PRE_INFLIGHT:-$(fleet_inflight_count)}
  [ "${i:-0}" -gt "${r:-0}" ] 2>/dev/null && r=$i
  _fleet_ap=${r:-0}
}
# fleet_admit_reserve [sess] — hold ONE session's cost for the settle time; a
# second admission by the same owner holds nothing more.
fleet_admit_reserve() {
  local me; me=$(_fleet_admit_owner)
  mkdir -p "$FLEET_ADMIT_RESERVE_DIR" 2>/dev/null || return 0
  _fleet_admit_rows | awk -F'\t' '$1 == "self" { f = 1 } END { exit !f }' && return 0
  : > "$FLEET_ADMIT_RESERVE_DIR/$(fleet_slug "${1:-_}").$me.${RANDOM:-0}" 2>/dev/null
  return 0
}
# _fleet_admit_mine <owner> → the paths of that owner's unconfirmed reservations
# (find, not a glob: zsh — a skill's shell — dies on a glob that matches nothing).
_fleet_admit_mine() {
  [ -d "$FLEET_ADMIT_RESERVE_DIR" ] || return 0
  find "$FLEET_ADMIT_RESERVE_DIR" -maxdepth 1 -type f -name "*.$1.*" 2>/dev/null
}
# fleet_admit_confirm — the caller's window is open: its reservation now holds the
# settle time on its own, whatever becomes of the caller. Prints the kept path(s).
fleet_admit_confirm() {
  local me f n k
  me=$(_fleet_admit_owner)
  while IFS= read -r f; do
    [ -e "$f" ] || continue
    n=${f##*/}; k="$FLEET_ADMIT_RESERVE_DIR/${n%%."$me".*}.ok.${n##*.}"
    mv -f "$f" "$k" 2>/dev/null && touch "$k" 2>/dev/null && printf '%s\n' "$k"
  done <<EOF
$(_fleet_admit_mine "$me")
EOF
  return 0
}
# fleet_admit_release [path …] — give a reservation back now: the named ones, or
# with none the caller's own unconfirmed ones (a spawn that will open nothing).
fleet_admit_release() {
  local me f
  if [ "$#" -gt 0 ]; then rm -f "$@" 2>/dev/null; return 0; fi
  me=$(_fleet_admit_owner)
  while IFS= read -r f; do [ -n "$f" ] && rm -f "$f" 2>/dev/null; done <<EOF
$(_fleet_admit_mine "$me")
EOF
  return 0
}
# fleet_admit_holders → one line per reservation still counted: "<state> <age>s <who>"
# — the owner's command line while its spawn runs (ps), `window opened` once
# confirmed. The doctor's admit row lists them (issue #2502).
fleet_admit_holders() {
  local st o age f who
  while IFS=$'\t' read -r st o age f; do
    [ -n "$st" ] || continue
    case "$st" in
      ok) who="window opened (${f##*/})" ;;
      *)  who=$(ps -o command= -p "$o" 2>/dev/null | head -1 | cut -c1-120)
          who="pid $o${who:+ $who}" ;;
    esac
    printf '%s %ss %s\n' "$st" "$age" "$who"
  done <<EOF
$(FLEET_ADMIT_OWNER=- _fleet_admit_rows)
EOF
}

# fleet_machine_headroom [avail_pct] — how many MORE sessions this machine takes
# right now. One line, space-separated, or nothing (rc 1) when memory is unreadable:
#   <room> <cost_mb> <avail_mb> <floor_mb> <reserved> <hyst_mb> <median_mb> <agents> <pending>
# (pending: the reserved ones whose window is not open yet — fleet_admit_pending)
fleet_machine_headroom() {
  _fleet_machine_headroom_v "$@" || return 1
  printf '%s\n' "$_fleet_hr"
}
# _fleet_machine_headroom_v [avail_pct] → _fleet_hr, same rc: the line in a
# variable. The gate and the capacity read take it this way — handed every
# reading through the seams, the whole pass then runs no process at all.
_fleet_machine_headroom_v() {
  local ap="${1:-}" total c cost med agents pct rmb hyst=0 floor avail res pend room
  _fleet_hr=''
  [ -n "$ap" ] || ap=$(fleet_mem_probe 2>/dev/null | awk 'NF>=2{print $2+0; exit}')
  total=${_FLEET_ADMIT_PRE_TOTAL:-$(fleet_mem_total_mb 2>/dev/null)}
  case "$ap" in ''|*[!0-9]*) return 1 ;; esac
  case "$total" in ''|*[!0-9]*) return 1 ;; esac
  [ "$total" -gt 0 ] || return 1
  c=${_FLEET_ADMIT_PRE_COST:-$(_fleet_session_cost)}; cost=${c%%$'\t'*}; c=${c#*$'\t'}; med=${c%%$'\t'*}; agents=${c#*$'\t'}
  case "$cost" in ''|*[!0-9]*) cost=512 ;; esac
  pct="${FLEET_ADMIT_MEM_FREE_PCT:-15}"; case "$pct" in ''|*[!0-9]*) pct=15 ;; esac
  # A person's pod measures its own container (issue #5789): no OS shares that
  # limit, so the default reserve there is none — the % floor still holds.
  rmb=2048; [ "${FLEET_USER_POD:-}" = 1 ] && rmb=0
  rmb="${FLEET_ADMIT_RESERVE_MB:-$rmb}"; case "$rmb" in ''|*[!0-9]*) rmb=2048 ;; esac
  if [ -e "$FLEET_ADMIT_HELD_FILE" ]; then
    hyst="${FLEET_ADMIT_HYST_MB:-1024}"; case "$hyst" in ''|*[!0-9]*) hyst=1024 ;; esac
  fi
  avail=$(( total * ap / 100 ))
  floor=$(( total * pct / 100 )); [ "$rmb" -gt "$floor" ] && floor=$rmb
  _fleet_admit_reserved_v; res=$_fleet_ar
  _fleet_admit_pending_v; pend=$_fleet_ap; [ "${pend:-0}" -gt "$res" ] 2>/dev/null && pend=$res
  room=$(( (avail - floor - hyst - res * cost) / cost ))
  [ "$room" -lt 0 ] && room=0
  _fleet_hr="$room $cost $avail $floor $res $hyst ${med:-0} ${agents:-0} ${pend:-0}"
}

# _fleet_mem_fields <fleet_mem_probe line> → _fleet_mf_lvl / _fleet_mf_avail: the
# level and the available % as awk's `$1+0` / `$2+0` say them (empty when the
# line has no such field). A probe line is plain whole numbers, read here with
# no process; anything else — a sign, a fraction, a leading zero, a second line —
# is asked of awk exactly as before.
_fleet_mem_fields() {
  local f_l f_a f_more
  _fleet_mf_lvl=''; _fleet_mf_avail=''
  [ -n "$1" ] || return 0
  case "$1" in *'
'*) f_l=x ;; *) read -r f_l f_a f_more <<EOF
$1
EOF
  esac
  : "${f_more:-}"
  case "$f_l" in 0|[1-9]|[1-9][0-9]|[1-9][0-9][0-9]) ;; *) f_l=x ;; esac
  case "${f_a:-}" in ''|0|[1-9]|[1-9][0-9]|[1-9][0-9][0-9]) ;; *) f_l=x ;; esac
  if [ "$f_l" = x ]; then
    _fleet_mf_lvl=$(printf '%s\n' "$1" | awk 'NF{print $1+0; exit}')
    _fleet_mf_avail=$(printf '%s\n' "$1" | awk 'NF>=2{print $2+0; exit}')
  else
    _fleet_mf_lvl=$f_l; _fleet_mf_avail=${f_a:-}
  fi
  return 0
}

# _fleet_admit_guide_pass <tight> <headroom line> — rc 0 when the onboarding
# guide may take a room below 1 (issue #3472, see fleet_machine_admit): asked for
# (FLEET_ADMIT_GUIDE=1), not switched off, pressure not already holding, and
# available memory still above the floor.
_fleet_admit_guide_pass() {
  [ "${FLEET_ADMIT_GUIDE:-0}" = 1 ] && [ "${FLEET_ADMIT_GUIDE_PASS:-1}" != 0 ] || return 1
  [ "$1" = 0 ] || return 1
  local g_room g_cost g_avail g_floor g_more
  read -r g_room g_cost g_avail g_floor g_more <<EOF
$2
EOF
  : "${g_room:-}${g_cost:-}${g_more:-}"
  case "$g_avail$g_floor" in ''|*[!0-9]*) return 1 ;; esac
  [ "$g_avail" -gt "$g_floor" ]
}

# _fleet_admit_room_advice <tight> <headroom line> — rc 0 when a room below 1 is
# only ADVICE (issue #3479, see fleet_machine_admit): FLEET_ADMIT_ROOM is not
# `hold`, the kernel's pressure is not holding, and available memory is still
# above the kept-back floor once the spawns still opening their window are paid
# for. The new session's own estimate and the hysteresis are waived; the pending
# spawns are not, so a burst still stops at the floor — but a window already open
# is in the reading and is not charged again (issue #3487, fleet_admit_pending).
_fleet_admit_room_advice() {
  [ "${FLEET_ADMIT_ROOM:-advice}" != hold ] || return 1
  [ "$1" = 0 ] || return 1
  local a_left
  _fleet_admit_advice_left_v "$2" || return 1
  a_left=$_fleet_al
  [ "$a_left" -gt 0 ]
}
# _fleet_admit_advice_left <headroom line> → avail − floor − pending × cost, the
# one number the advice rule admits on (a line with no pending field — an older
# caller's — charges every reserved one, as #3480 did).
_fleet_admit_advice_left() {
  _fleet_admit_advice_left_v "$1" || return 1
  printf '%s\n' "$_fleet_al"
}
_fleet_admit_advice_left_v() {   # → _fleet_al, same rc (no process)
  local l_room l_cost l_avail l_floor l_res l_hyst l_med l_ag l_pend l_more
  _fleet_al=''
  read -r l_room l_cost l_avail l_floor l_res l_hyst l_med l_ag l_pend l_more <<EOF
$1
EOF
  : "${l_room:-}${l_hyst:-}${l_med:-}${l_ag:-}${l_more:-}"
  [ -n "${l_pend:-}" ] || l_pend=$l_res
  case "$l_cost$l_avail$l_floor$l_pend" in ''|*[!0-9]*) return 1 ;; esac
  _fleet_al=$(( l_avail - l_floor - l_pend * l_cost ))
}
# fleet_admit_room_advised <headroom line> — how many more sessions the advice
# rule admits one after another: each pays its own cost as a reservation, so k
# fit while avail − floor − (pending + k − 1) × cost > 0. The capacity read's
# `room` when the gate admits (the hub reads room < 1 as full) — never above
# what the strict room already says. FLEET_ADMIT_ROOM=hold → the strict room.
fleet_admit_room_advised() {
  _fleet_admit_room_advised_v "$1" || return 1
  printf '%s\n' "$_fleet_ra"
}
_fleet_admit_room_advised_v() {   # → _fleet_ra, same rc (no process)
  local v_room v_cost v_avail v_floor v_res v_more v_left
  _fleet_ra=''
  read -r v_room v_cost v_avail v_floor v_res v_more <<EOF
$1
EOF
  : "${v_more:-}"
  case "$v_room$v_cost$v_avail$v_floor$v_res" in ''|*[!0-9]*) return 1 ;; esac
  [ "$v_cost" -gt 0 ] || return 1
  if [ "${FLEET_ADMIT_ROOM:-advice}" != hold ] && _fleet_admit_advice_left_v "$1"; then
    v_left=$_fleet_al
    if [ "$v_left" -gt 0 ] && [ $(( (v_left + v_cost - 1) / v_cost )) -gt "$v_room" ]; then
      v_room=$(( (v_left + v_cost - 1) / v_cost ))
    fi
  fi
  _fleet_ra=$v_room
}
# _fleet_admit_cpu_advice_note <why> — a person's pod admitted over a CPU reading
# that holds elsewhere (issue #4290): one line in the same log.
_fleet_admit_cpu_advice_note() {
  local f="$FLEET_C/global/admit-advice.log"
  mkdir -p "${f%/*}" 2>/dev/null || return 0
  printf '%s %s — admitted on a person'"'"'s own pod (advice)\n' "$(date '+%Y-%m-%dT%H:%M:%S' 2>/dev/null)" "$1" >> "$f" 2>/dev/null
  return 0
}
# _fleet_admit_advice_note <headroom line> — the advice admission, written down:
# one line in global/admit-advice.log (the last 200 kept) for the doctor's row.
# Written by fleet_session_cap_ok (a real admission), never by a read.
_fleet_admit_advice_note() {
  local f="$FLEET_C/global/admit-advice.log" n_room n_cost n_avail n_floor n_res n_hyst n_med n_ag n_pend n_more
  read -r n_room n_cost n_avail n_floor n_res n_hyst n_med n_ag n_pend n_more <<EOF
$1
EOF
  : "${n_hyst:-}${n_med:-}${n_ag:-}${n_more:-}"
  mkdir -p "${f%/*}" 2>/dev/null || return 0
  printf '%s room %s at ~%s MB each, %s MB available, %s MB kept back, %s admitted not yet counted (%s still opening) — admitted at normal pressure (advice)\n' \
    "$(date '+%Y-%m-%dT%H:%M:%S' 2>/dev/null)" "$n_room" "$n_cost" "$n_avail" "$n_floor" "$n_res" "${n_pend:-$n_res}" >> "$f" 2>/dev/null
  if [ "$(wc -l < "$f" 2>/dev/null | tr -d ' ')" -gt 400 ] 2>/dev/null; then
    tail -n 200 "$f" > "$f.tmp" 2>/dev/null && mv -f "$f.tmp" "$f" 2>/dev/null
  fi
  return 0
}

# fleet_machine_admit [--short] — may the machine take ONE MORE session right now
# (issue #1090, EPIC #1291 C4; the only gate by default since #1831)? Exit 0 =
# admit (prints nothing). Exit 1 = hold, and stdout says why — the full line, or
# with --short just the dash/backlog tag (`暂停开新：内存紧张` / `暂停开新：负载过高（CPU 92%）`
# — the load tag names the reading that held: `（CPU n%）` or `（负载 x.yy/核）`).
# Three readings, any one holds:
#   memory pressure  fleet_mem_probe level ≥ FLEET_ADMIT_PRESSURE (warn|critical|off,
#                    default warn = the kernel's own level 2)
#   memory room      fleet_machine_headroom < 1 — the cost of one more session
#                    does not fit above the floor once the reserved ones are paid
#                    for (block above). Unreadable total → the old avail% rule.
#                    At normal pressure it is ADVICE (issue #3479): it holds only
#                    when available memory is at or under the floor plus the
#                    reserved sessions' cost; otherwise it admits and notes it.
#   CPU              the CPU-busy share (_fleet_cpu_busy, issue #4077) >
#                    FLEET_ADMIT_CPU_BUSY (default FLEET_MAX_CPU_BUSY, else 0.8 —
#                    the hub's own ceiling), or the 1-min load/core past the hard
#                    cap FLEET_ADMIT_LOAD_HARD_PER_CORE (5; 0 = no cap). With no
#                    busy reading: load/core > FLEET_ADMIT_LOAD_PER_CORE. That
#                    defaults to FLEET_LOADGEN_LOAD_PER_CORE when the operator set
#                    one, else 1.5 — a healthy 20-session afternoon reads 1.3/core
#                    (measured 2026-10-03); the old 2 meant load 30 on 15 cores,
#                    which never fired (issue #1831). macOS counts waiting
#                    processes in its load: a 15-core Mac read 3.1/core at 40 % CPU
#                    and held every login (#4077). FLEET_ADMIT_LOAD_PER_CORE=0
#                    turns every CPU reading off.
# An unreadable probe admits (no reading is not a reason to stop the fleet).
# The onboarding guide passes the ROOM reading (issue #3472): a newcomer's first
# window is the one thing the login is for, and on mac-d the per-session cost
# (~960 MB × the reserved ones) read «room for 0 more» at 28 % free with the
# kernel calling pressure normal — three refusals and the person never met the
# guide. So with FLEET_ADMIT_GUIDE=1 (dash-raw-session sets it for the pinned
# `guide` window running /fleet-onboard, and only for its own admission) a room
# below 1 admits while the kernel's pressure is under FLEET_ADMIT_PRESSURE AND
# memory is still above the kept-back floor — the floor and the pressure stay
# absolute, only the one-more-session estimate is waived. It is bounded: a login
# has one pinned guide, opened only while none runs. FLEET_ADMIT_GUIDE_PASS=0
# turns the waiver off.
# Every spawn gets most of that since #3479: on mac-d (drill 35) a newcomer's
# SECOND ordinary session read «room for 0 more at ~882 MB each» at 25 % free,
# floor 15 %, pressure normal — and 51 % free right after. The base estimate
# alone left room for one; what took it to 0 was the hysteresis an earlier hold
# had left (+1024 MB) and the reservations of windows the drill had just opened,
# whose agents were already in the reading. A guess about the NEXT session's
# growth is no reason to turn a person away while the kernel says normal and the
# floor holds, so at normal pressure the room estimate is advice: it admits while
# avail − floor − pending × cost > 0 (the spawns still opening their window bind,
# so a burst stops at the floor; one whose window is open is in `avail` already —
# issue #3487), and writes the admission to global/admit-advice.log.
# FLEET_ADMIT_ROOM=hold restores the strict room ≥ 1 rule. The guide's waiver
# above is wider still (no reservation is charged to it).
# FLEET_ADMIT=0 switches it off. A hold is transient by design: every caller of
# fleet_session_cap_ok already treats a refusal as "retry later" (dispatch's next
# tick, the epic run's next refill), so spawns resume when the reading drops.
# _fleet_dec6 <s> → _fleet_d6 = <s> × 10^6 as an integer, rc 0 — only for a plain
# decimal: digits with at most one dot, at most 6 before it and 6 after. Twelve
# significant digits: two different ones are two different doubles, in the same
# order, so comparing the integers is comparing what awk compares. Anything else
# (two dots, a lone dot, a longer number) is rc 1 and the caller asks awk.
_fleet_dec6() {
  local d_i d_f
  case "$1" in ''|*[!0-9.]*|*.*.*|.) return 1 ;; esac
  case "$1" in *.*) d_i=${1%%.*}; d_f=${1#*.} ;; *) d_i=$1; d_f='' ;; esac
  [ "${#d_i}" -le 6 ] && [ "${#d_f}" -le 6 ] || return 1
  d_f="${d_f}000000"; d_f=${d_f%"${d_f#??????}"}
  while :; do case "$d_i" in 0?*) d_i=${d_i#0} ;; *) break ;; esac; done
  while :; do case "$d_f" in 0?*) d_f=${d_f#0} ;; *) break ;; esac; done
  _fleet_d6=$(( ${d_i:-0} * 1000000 + d_f ))
}
fleet_machine_admit() {
  # The drill switch (issue T672): this one call reads «full» whatever the
  # readings — set on ONE spawn to watch the hub hand it to another machine.
  if [ "${FLEET_ADMIT_FORCE_FULL:-0}" = 1 ]; then
    if [ "${1:-}" = --short ]; then printf '暂停开新：演练'; return 1; fi
    printf 'machine held by the drill — 暂停开新：演练 (FLEET_ADMIT_FORCE_FULL=1): this spawn reads the machine as full'
    return 1
  fi
  [ "${FLEET_ADMIT:-1}" = 0 ] && return 0
  local short=0 free_min="${FLEET_ADMIT_MEM_FREE_PCT:-15}" pres="${FLEET_ADMIT_PRESSURE:-warn}"
  local lmax="${FLEET_ADMIT_LOAD_PER_CORE:-${FLEET_LOADGEN_LOAD_PER_CORE:-1.5}}" plim m lvl avail per pname
  local hr='' room=1 tight=0 waived=0 advised=0 advice_held=0 why
  [ "${1:-}" = --short ] && short=1
  case "$free_min" in ''|*[!0-9]*) free_min=15 ;; esac
  case "$lmax" in ''|*[!0-9.]*) lmax=1.5 ;; esac
  case "$pres" in critical|4) plim=4 ;; off|0|none) plim=0 ;; *) plim=2 ;; esac
  m="${_FLEET_ADMIT_PRE_MEM:-$(fleet_mem_probe 2>/dev/null)}"
  _fleet_mem_fields "$m"; lvl=$_fleet_mf_lvl; avail=$_fleet_mf_avail
  if [ -n "$lvl" ]; then
    [ "$plim" -gt 0 ] && [ "$lvl" -ge "$plim" ] && tight=1
    if [ -n "$avail" ]; then
      if _fleet_machine_headroom_v "$avail" && hr=$_fleet_hr; then
        room=${hr%% *}
        if [ "$room" -lt 1 ]; then
          if _fleet_admit_guide_pass "$tight" "$hr"; then waived=1
          elif _fleet_admit_room_advice "$tight" "$hr"; then advised=1
          else
            [ "$tight" = 0 ] && [ "${FLEET_ADMIT_ROOM:-advice}" != hold ] && advice_held=1
            tight=1
          fi
        fi
      elif [ "$free_min" -gt 0 ] && [ "$avail" -lt "$free_min" ]; then
        tight=1
      fi
    fi
  fi
  if [ "$tight" = 1 ]; then
    mkdir -p "${FLEET_ADMIT_HELD_FILE%/*}" 2>/dev/null && : > "$FLEET_ADMIT_HELD_FILE" 2>/dev/null
    if [ "$short" = 1 ]; then printf '暂停开新：内存紧张'; return 1; fi
    case "$lvl" in 4) pname=critical ;; 2) pname=warn ;; *) pname=normal ;; esac
    why=''
    if [ -n "$hr" ]; then   # `read`, not `set -- $hr`: zsh (a skill's shell) does not split
      local h_room h_cost h_avail h_floor h_res h_hyst h_med h_ag h_pend h_more h_left
      read -r h_room h_cost h_avail h_floor h_res h_hyst h_med h_ag h_pend h_more <<EOF
$hr
EOF
      : "${h_med:-}${h_ag:-}${h_more:-}"   # median + agents: the doctor's, not this line's
      why="; room for $h_room more at ~$h_cost MB each: $h_avail MB available, $h_floor MB kept back"
      [ "${h_hyst:-0}" -gt 0 ] && why="$why + $h_hyst MB until it recovers"
      why="$why, $h_res admitted not yet counted (${h_pend:-$h_res} still opening)"
      # the numbers the advice rule actually weighed when it was the one that held
      if [ "$advice_held" = 1 ] && h_left=$(_fleet_admit_advice_left "$hr"); then
        why="$why; at normal pressure it admits while $h_avail − $h_floor − ${h_pend:-$h_res} × $h_cost > 0, and that is $h_left"
      fi
    fi
    printf 'machine memory tight — 暂停开新：内存紧张 (pressure %s, %s%% free, floor %s%%%s): new sessions are held until it drops; running ones are untouched — retry later, or FLEET_ADMIT=0 to override' \
      "$pname" "${avail:-?}" "$free_min" "$why"
    return 1
  fi
  # Inside a container with a cgroup CPU limit the host's loadavg says nothing
  # about this pod (issue #3308): ACK's /proc/loadavg read 6.29/core for the whole
  # ECS node while the pod used a fraction of its 2 cores, so every new session
  # there was held. There the CPU reading is the cgroup's own — throttled at least
  # FLEET_ADMIT_CPU_THROTTLE % of the periods, or more than FLEET_ADMIT_CPU_SHARE of
  # its limit used — and the load rule is skipped. No limit ⇒ the load rule, byte
  # for byte. FLEET_ADMIT_LOAD_PER_CORE=0 turns the CPU reading off either way.
  local cg cthr cused clim cwin over tmax="${FLEET_ADMIT_CPU_THROTTLE:-25}" smax="${FLEET_ADMIT_CPU_SHARE:-0.9}"
  local busy='' bmax="${FLEET_ADMIT_CPU_BUSY:-${FLEET_MAX_CPU_BUSY:-0.8}}" lhard="${FLEET_ADMIT_LOAD_HARD_PER_CORE:-5}"
  local cpu_tag='' cpu_why='' lpos='' cpu_v='' cpu_pct='' d_b d_m d_p=0 d_h=0
  bmax=${bmax//[%]/}; case "$bmax" in ''|*[!0-9.]*) bmax=0.8 ;; esac
  # The two things the ceilings say before any CPU reading is taken: the busy
  # ceiling as a share, and whether the CPU readings are on at all. A ceiling
  # spelled the way awk prints it back (0, 1, 0.8, 0.85) beside a plain load
  # ceiling is read here with no process; any other spelling is the ONE awk.
  lpos=''
  case "$bmax" in 0|1|0.[1-9]|0.[0-9][1-9])
    if _fleet_dec6 "$lmax"; then lpos=0; [ "$_fleet_d6" -gt 0 ] && lpos=1; fi ;;
  esac
  [ -n "$lpos" ] || { IFS= read -r bmax; IFS= read -r lpos; } <<EOF || :
$(awk -v m="$bmax" -v l="$lmax" 'BEGIN{ if (m > 1) m = m / 100; if (m > 1) m = 1; print m + 0; print ((l > 0) ? 1 : 0) }')
EOF
  case "$lhard" in ''|*[!0-9.]*) lhard=5 ;; esac
  case "$tmax" in ''|*[!0-9]*) tmax=25 ;; esac
  case "$smax" in ''|*[!0-9.]*) smax=0.9 ;; esac
  cg=''; if [ "$lpos" = 1 ]; then _fleet_admit_cpu_v; cg=$_fleet_acpu; fi
  if [ -n "$cg" ]; then
    read -r cthr cused clim cwin <<EOF
$cg
EOF
    case "$cwin" in ''|*[!0-9]*) over='' ;; *) over=" over the last ${cwin}s" ;; esac
    case "$cthr" in ''|*[!0-9]*) cthr=0 ;; esac
    if [ "$cthr" -ge "$tmax" ] \
       || awk -v u="${cused:-0}" -v l="${clim:-0}" -v m="$smax" 'BEGIN{ exit !(l > 0 && u / l > m) }'; then
      cpu_tag='暂停开新：负载过高'
      cpu_why=$(printf 'container cpu busy — 暂停开新：负载过高 (%s of %s cores used, %s%% throttled%s; over FLEET_ADMIT_CPU_SHARE=%s or FLEET_ADMIT_CPU_THROTTLE=%s%%)' \
        "$cused" "$clim" "$cthr" "$over" "$smax" "$tmax")
    fi
    per=''
  else
    _fleet_load_per_core_v; per=$_fleet_lpc
    if [ "$lpos" = 1 ]; then _fleet_cpu_busy_v; busy=$_fleet_cb; fi
  fi
  # With a CPU-busy reading it is the verdict, as the hub's cpuVerdict (issue
  # #4077): busy over FLEET_ADMIT_CPU_BUSY holds; the load only holds past the
  # hard cap FLEET_ADMIT_LOAD_HARD_PER_CORE (5/core base, up to 15/core
  # with Darwin population correction). Without one,
  # load/core against FLEET_ADMIT_LOAD_PER_CORE, byte for byte the old rule.
  # The readings against their ceilings, ONE awk (it was one a comparison): which
  # rule holds — busy · hard (past the base hard cap; the population is asked
  # below) · load (no busy reading) · ok — and the busy share as the words say it.
  # Plain decimals (every reading and every default ceiling is one) are compared
  # here as integers × 10^6, exactly what awk compares; the busy share's `%d` of
  # b × 100 + 0.5 too, unless b × 100 ends in exactly .5 — there awk's double
  # decides which way it falls, so awk is asked, as it is for any other spelling.
  if [ -n "$busy" ]; then
    if _fleet_dec6 "$busy" && d_b=$_fleet_d6 && [ "$d_b" -lt 1000000000 ] \
       && [ $(( d_b * 100 % 1000000 )) -ne 500000 ] && _fleet_dec6 "$bmax" && d_m=$_fleet_d6 \
       && { [ -z "$per" ] || { _fleet_dec6 "$per" && d_p=$_fleet_d6 && _fleet_dec6 "$lhard" && d_h=$_fleet_d6; }; }; then
      if [ "$d_m" -gt 0 ] && [ "$d_b" -gt "$d_m" ]; then cpu_v=busy
      elif [ -n "$per" ] && [ "$d_h" -gt 0 ] && [ "$d_p" -gt "$d_h" ]; then cpu_v=hard
      else cpu_v=ok; fi
      cpu_pct="$(( (d_b * 100 + 500000) / 1000000 ))%"
    else
      read -r cpu_v cpu_pct <<EOF || :
$(awk -v b="$busy" -v m="$bmax" -v p="$per" -v hp="${per:+1}" -v h="$lhard" 'BEGIN{
    if (m > 0 && b > m) v = "busy"; else if (hp && h > 0 && p > h) v = "hard"; else v = "ok"
    printf "%s %d%%\n", v, b * 100 + 0.5 }')
EOF
    fi
  elif [ -n "$per" ]; then
    if _fleet_dec6 "$per" && d_p=$_fleet_d6 && _fleet_dec6 "$lmax" && d_m=$_fleet_d6; then
      cpu_v=ok; [ "$d_m" -gt 0 ] && [ "$d_p" -gt "$d_m" ] && cpu_v=load
    else
      cpu_v=$(awk -v p="$per" -v m="$lmax" 'BEGIN{ print ((m > 0 && p > m) ? "load" : "ok") }')
    fi
  fi
  if [ -n "$busy" ]; then
    if [ "$cpu_v" = busy ]; then
      cpu_tag=$(printf '暂停开新：负载过高（CPU %s）' "$cpu_pct")
      cpu_why=$(printf 'machine cpu busy — 暂停开新：负载过高 (CPU busy %s over FLEET_ADMIT_CPU_BUSY=%s; load %s/core)' \
        "$cpu_pct" "$bmax" "${per:-?}")
    elif [ "$cpu_v" = hard ]; then
      local population processes threads popcores hard_base="$lhard"
      population=$(_fleet_load_population)
      read -r processes threads popcores <<EOF
$population
EOF
      lhard=$(_fleet_load_hard_limit "$lhard" "${processes:-0}" "${threads:-0}" "${popcores:-0}" "$(uname -s)")
      if awk -v p="$per" -v m="$lhard" 'BEGIN{ exit !(p > m) }'; then
      cpu_tag=$(printf '暂停开新：负载过高（负载 %s/核，上限 %s）' "$per" "$lhard")
      cpu_why=$(printf 'machine load extreme — 暂停开新：负载过高 (load %s/core over the hard cap FLEET_ADMIT_LOAD_HARD_PER_CORE=%s, CPU busy %s; base %s, processes %s, threads %s)' \
        "$per" "$lhard" "$cpu_pct" "$hard_base" "${processes:-?}" "${threads:-?}")
      fi
    fi
  elif [ "$cpu_v" = load ]; then
    cpu_tag=$(printf '暂停开新：负载过高（负载 %s/核）' "$per")
    cpu_why=$(printf 'machine load high — 暂停开新：负载过高 (%s/core, over FLEET_ADMIT_LOAD_PER_CORE=%s; no CPU-busy reading)' \
      "$per" "$lmax")
  fi
  # A person's own pod (FLEET_USER_POD=1, issue #4290) has one person's sessions
  # on it and nobody else's to protect: a busy CPU only slows that person down,
  # while a hold turns their own request away. Its fleet container runs at a
  # 1-core limit and rolls to a new image on every release, so the first minutes
  # after a roll (the image applied, the guide, each Claude's MCP servers) read
  # 1.51 of 1.00 cores / 59 % throttled and refused the guide and every new
  # session the hub placed there. There the CPU reading is advice — it admits and
  # the admission notes it (global/admit-advice.log); memory still holds (that
  # one ends in an OOM kill). FLEET_ADMIT_POD_CPU=hold restores the hold.
  _fleet_admit_cpu_advised=''
  if [ -n "$cpu_why" ]; then
    if [ "${FLEET_USER_POD:-}" = 1 ] && [ "${FLEET_ADMIT_POD_CPU:-advice}" != hold ]; then
      _fleet_admit_cpu_advised=$cpu_why
    else
      if [ "$short" = 1 ]; then printf '%s' "$cpu_tag"; return 1; fi
      printf '%s: new sessions are held until it drops; running ones are untouched — retry later, or FLEET_ADMIT=0 to override' "$cpu_why"
      return 1
    fi
  fi
  # a waived guide or an advised room is no recovery: the hold (and its
  # hysteresis) stays for the strict reading
  [ -n "$hr" ] && [ "$waived" = 0 ] && [ "$advised" = 0 ] \
    && { [ -e "$FLEET_ADMIT_HELD_FILE" ] || [ -L "$FLEET_ADMIT_HELD_FILE" ]; } && rm -f "$FLEET_ADMIT_HELD_FILE" 2>/dev/null
  # the advice is noted by the admission that took it (fleet_session_cap_ok),
  # never by a read (the doctor, the capacity beat)
  _fleet_admit_advised=''; [ "$advised" = 1 ] && _fleet_admit_advised=$hr
  return 0
}

# ---- machine-wide session total across LOGINS (issue #1301, EPIC #1312 C4) ------
# Every login on a shared box runs its own fleets with its own caps, and none of
# them can see the others: five logins at 36 each is 180 sessions on one 64 GB
# machine, with nothing adding them up. Each login's collector publishes its own
# count (live session windows + in-flight spawns) once a tick to a MACHINE-level
# dir shared by every login — never under a $HOME, same convention as the heavy
# queue (#1295): dir 1777, one file per login, `<count> <epoch>`. A file older than
# FLEET_MACHINE_SESSIONS_STALE (300s) reads as 0: a login whose collector stopped
# is not holding sessions we can see. FLEET_MACHINE_SESSIONS_DIR overrides (the
# selftest seam). The login key is the basename of $HOME (= the account name on
# macOS), so a test can simulate several logins by switching HOME.
#
# Each login's file is its OWN (issue #2299): written 0644 through a mktemp in the
# dir (never a predictable temp a symlink could be planted on), and a reader
# counts `<login>` only when that account owns it (fleet_machine_sessions_owned) —
# a file planted under another login's name, or a dozen made-up logins, count
# nothing; root's `shared-dirs` task (bin/fleet-shared-dirs.py) sweeps them.
# FLEET_MACHINE_SESSIONS_OWNER_CHECK=0 is the selftest seam for "several logins
# are several HOMEs of one uid".
fleet_machine_sessions_dir() {
  if [ -n "${FLEET_MACHINE_SESSIONS_DIR:-}" ]; then printf '%s\n' "$FLEET_MACHINE_SESSIONS_DIR"
  elif [ "$(uname -s 2>/dev/null)" = Darwin ]; then printf '/Users/Shared/claude-fleet/sessions\n'
  else printf '/var/tmp/claude-fleet/sessions\n'
  fi
}
fleet_machine_login() {
  local l="${HOME%/}"; l="${l##*/}"
  [ -n "$l" ] || l="$(id -un 2>/dev/null)"
  printf '%s\n' "${l:-unknown}"
}
# fleet_machine_sessions_publish [count] — write THIS login's row (count defaults
# to the live awake sessions + in-flight spawns, what the caps count). Atomic:
# a hidden temp in the same dir, then rename. Creates the dir chain 1777 when it
# is the first login there. Never fails a caller that ignores its rc.
# The row is `<count> <epoch>`; the third field (#4231, a login's ASLEEP
# workers) is no longer written since hibernation went (T548, C8) — a reader
# reads a missing one as none asleep.
# A computed row also carries `held-v1 <n>` after the working-state line: the
# worker windows the count leaves out (parked, recovery page — _fleet_session_tally
# held). The node daemon puts a login on its long clocks only when its row SAYS
# `held-v1 0` (bin/fleet-node-supervisor.py login_idle): an explicit count, an
# older publisher or a failed scan writes none, and that login keeps its clocks.
fleet_machine_sessions_publish() {
  local n="${1:-}" d f tmp p aw activity held=''
  if [ -z "$n" ]; then
    aw=$(_fleet_session_tally held)
    case "$aw" in *' '*) held="${aw#* }"; aw="${aw%% *}" ;; esac
    case "$held" in *[!0-9]*) held='' ;; esac
    case "$aw" in ''|*[!0-9]*) aw=0; held='' ;; esac
    n=$(( aw + $(fleet_inflight_count) ))
  fi
  case "$n" in ''|*[!0-9]*) return 1 ;; esac
  d="$(fleet_machine_sessions_dir)"
  for p in "${d%/*}" "$d"; do
    [ -d "$p" ] || (umask 0; mkdir "$p") 2>/dev/null
    [ -O "$p" ] && chmod 1777 "$p" 2>/dev/null
  done
  [ -d "$d" ] || return 1
  f="$d/$(fleet_machine_login)"
  tmp=$(mktemp "$d/.$(fleet_machine_login).XXXXXX" 2>/dev/null) || return 1
  # Keep the first line byte-compatible with the session-cap readers.
  # The optional second line is the idle observer's working-state snapshot. An
  # older publisher (or a failed scan) is UNKNOWN to that observer, never idle.
  activity=$(fleet_idle_probe snapshot 2>/dev/null) || activity=''
  if { printf '%s %s\n' "$n" "$(date +%s)"; [ -z "$activity" ] || printf 'idle-v1 %s\n' "$activity"; [ -z "$held" ] || printf 'held-v1 %s\n' "$held"; } > "$tmp" 2>/dev/null && chmod 644 "$tmp" 2>/dev/null \
     && mv -f "$tmp" "$f" 2>/dev/null; then return 0; fi
  rm -f "$tmp" 2>/dev/null; return 1
}
# --- whose client is it: a PERSON's, or the fleet's own -----------------------------
# A fleet server may carry a client nobody sits behind: the resident control-mode
# client of bin/fleet-render-watch.py (`Control`: `tmux -C … attach-session -f
# no-output,ignore-size`, one per fleet, held by tmux-spinner.py). Read as "a
# client is attached ⇒ a person is watching", it suppresses whatever waits for
# nobody to be there and holds whatever waits for somebody to leave.
#
# THE RULE (one — fleet-render-watch.py's own `attached()` / `internal_clients()`):
# a client is INTERNAL when it is in control mode AND a `<socket>.render-<pid>`
# marker names its (client_pid, client_created) on THIS socket (st_dev, st_ino);
# every other client is a PERSON's — a terminal, and an UNMARKED control-mode
# client too (an iTerm2 `tmux -CC` user is a person). What cannot be read (no
# marker, a torn one, a row of another shape) is a person: unknown never hides
# somebody. The Python half is bin/fleet_clients.py (`persons`); the two are held
# to one answer by bin/person-clients-selftest.sh.
#
# fleet_person_clients [-t <target>] <format> <tmux command words…>
#   ONE tmux call (`<words…> list-clients [-t <target>] -F …`, the rule's four
#   fields in front of the caller's format). The people's rows — the caller's
#   format only — land in _FLEET_PC (one a line), their count in _FLEET_PC_N.
#   rc 0 somebody · 1 nobody · 2 tmux could not be asked (_FLEET_PC empty: a
#   caller that used to test `[ -n "$(tmux list-clients)" ]` reads 2 as nobody,
#   exactly as before). A row without the four fields (a selftest's canned line)
#   passes through as it is.
#   No process but that tmux — plus ONE `stat` (the socket's dev,ino) when a
#   control-mode client is named by a marker, i.e. only when there is an
#   internal client to tell apart.
fleet_person_clients() {
  local tgt='' fmt rows rc row cpid ccr cfl csp rest us=$'\t' nl=$'\n' _fleet_pc_sock='' _fleet_pc_id=''
  _FLEET_PC=''; _FLEET_PC_N=0
  if [ "${1:-}" = -t ]; then tgt="${2:-}"; shift 2; fi
  fmt="${1:-}"; shift
  fmt="#{client_pid}${us}#{client_created}${us}#{client_flags}${us}#{socket_path}${us}${fmt}"
  if [ -n "$tgt" ]; then rows=$("$@" list-clients -t "$tgt" -F "$fmt" 2>/dev/null); rc=$?
  else rows=$("$@" list-clients -F "$fmt" 2>/dev/null); rc=$?; fi
  [ "$rc" = 0 ] || return 2
  [ -n "$rows" ] || return 1
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    case "$row" in
      *"$us"*"$us"*"$us"*"$us"*)
        cpid=${row%%"$us"*}; rest=${row#*"$us"}
        ccr=${rest%%"$us"*}; rest=${rest#*"$us"}
        cfl=${rest%%"$us"*}; rest=${rest#*"$us"}
        csp=${rest%%"$us"*}
        # the rule's four fields lead the row only when the first two are numbers
        # (TAB, not a C0 byte: an older tmux prints \037 as four characters)
        case "$cpid$ccr" in
          ''|*[!0-9]*) ;;
          *) row=${rest#*"$us"}
             case ",$cfl," in
               *,control-mode,*) _fleet_client_internal "$csp" "$cpid" "$ccr" && continue ;;
             esac ;;
        esac ;;
    esac
    [ "$_FLEET_PC_N" = 0 ] || _FLEET_PC="${_FLEET_PC}${nl}"
    _FLEET_PC="${_FLEET_PC}${row}"; _FLEET_PC_N=$((_FLEET_PC_N + 1))
  done <<EOF
$rows
EOF
  [ "$_FLEET_PC_N" -gt 0 ]
}
# _fleet_client_internal <socket path> <client pid> <client created> — rc 0 when a
# `<socket path>.render-*` marker names exactly this client on exactly this socket
# (fleet-render-watch.py's internal_clients). The marker is one JSON object,
# `{"pid": …, "created": …, "socket": [dev, ino]}`, read with no process; the
# socket's own dev,ino is asked of `stat` once per fleet_person_clients call and
# only after a marker matched the client (its caller's _fleet_pc_sock/_fleet_pc_id).
_fleet_client_internal() {
  local sp="$1" m s v mp mc ms
  [ -n "$sp" ] || return 1
  [ -n "${ZSH_VERSION:-}" ] && setopt local_options null_glob
  for m in "$sp".render-*; do
    [ -f "$m" ] || continue
    s=''
    while IFS= read -r v || [ -n "$v" ]; do s="$s$v"; done < "$m" 2>/dev/null
    _fleet_json_word "$s" pid || continue;     mp=$_fleet_jw
    _fleet_json_word "$s" created || continue; mc=$_fleet_jw
    [ "$mp" = "$2" ] && [ "$mc" = "$3" ] || continue
    v=${s#*\"socket\"}; [ "$v" != "$s" ] || continue
    v=${v#"${v%%[![:space:]]*}"}; case "$v" in :*) v=${v#:} ;; *) continue ;; esac
    v=${v#"${v%%[![:space:]]*}"}; case "$v" in \[*\]*) v=${v#\[}; v=${v%%\]*} ;; *) continue ;; esac
    ms=''
    while [ -n "$v" ]; do case "$v" in [[:space:]]*) ;; *) ms="$ms${v%"${v#?}"}" ;; esac; v=${v#?}; done
    if [ "${_fleet_pc_sock:-}" != "$sp" ] || [ -z "${_fleet_pc_id:-}" ]; then
      _fleet_pc_sock=$sp
      case "${OSTYPE:-}" in   # the BSD spelling first where it is the one that works: one process, not two
        darwin*|*bsd*) _fleet_pc_id=$(stat -L -f '%d,%i' "$sp" 2>/dev/null || stat -L -c '%d,%i' "$sp" 2>/dev/null) || _fleet_pc_id='' ;;
        *) _fleet_pc_id=$(stat -L -c '%d,%i' "$sp" 2>/dev/null || stat -L -f '%d,%i' "$sp" 2>/dev/null) || _fleet_pc_id='' ;;
      esac
    fi
    [ -n "$_fleet_pc_id" ] && [ "$ms" = "$_fleet_pc_id" ] && return 0
  done
  return 1
}
# _fleet_json_word <one JSON object> <key> → _fleet_jw: the key's scalar value, a
# string's quotes dropped (what Python's str() makes of it); rc 1 when the key is
# not there. Enough for a marker's flat object, not a JSON parser.
_fleet_json_word() {
  local v
  _fleet_jw=''
  v=${1#*\""$2"\"}; [ "$v" != "$1" ] || return 1
  v=${v#"${v%%[![:space:]]*}"}; case "$v" in :*) v=${v#:} ;; *) return 1 ;; esac
  v=${v#"${v%%[![:space:]]*}"}; v=${v#\"}
  v=${v%%[\",\}]*}; v=${v%"${v##*[![:space:]]}"}
  _fleet_jw=$v
  [ -n "$v" ]
}
# fleet_escalate_watched <socket label> — rc 0 when the detached-attention
# escalation (tmux-dash-collect.sh ph_escalate) must skip this fleet because
# somebody is attached to it. Which "somebody" is FLEET_ESCALATE_PERSON_ONLY:
#   0 (default)  ANY client — the fleet's own resident control client included.
#                That is what every tick has done since the spinner began to hold
#                one per fleet: while it is attached nothing is ever escalated.
#                Kept as the default so no login starts receiving notifications
#                it has not been receiving; byte for byte the old test.
#   1            only a PERSON's client (fleet_person_clients): a fleet nobody
#                looks at escalates again, the resident client or not.
fleet_escalate_watched() {
  if [ "${FLEET_ESCALATE_PERSON_ONLY:-0}" = 1 ]; then
    fleet_person_clients '' tmux -L "$1"
    return
  fi
  [ -n "$(tmux -L "$1" list-clients 2>/dev/null)" ]
}
# fleet_login_unused [<socket label>...] — rc 0 when nobody uses THIS login right
# now (issue #4261): its published row (fleet_machine_sessions_publish, at most
# 300 s old) says 0 sessions awake and 0 asleep, and none of the given fleet
# sockets has a PERSON's client attached. tmux keeps a socket u+x while ANY client
# is attached — a builtin test, no fork — and that is the whole answer unless the
# socket carries a `.render-<pid>` marker (a builtin glob): then the fleet's own
# resident control client may be the only one there, and the clients are asked
# (fleet_person_clients: one tmux, one stat). A row it cannot read, a stale one,
# or a tmux that will not answer is "in use": never a reason to stop something.
# FLEET_HUBSESS_IDLE_SKIP=0 ⇒ always in use.
fleet_login_unused() {
  local f n ts z s d m marked
  [ -n "${ZSH_VERSION:-}" ] && setopt local_options null_glob
  [ "${FLEET_HUBSESS_IDLE_SKIP:-1}" != 0 ] || return 1
  f="$(fleet_machine_sessions_dir)/$(fleet_machine_login)"
  { read -r n ts z < "$f"; } 2>/dev/null || return 1
  [ "$n" = 0 ] || return 1
  [ -z "${z:-}" ] || [ "$z" = 0 ] || return 1
  case "$ts" in ''|*[!0-9]*) return 1 ;; esac
  [ $(( $(date +%s) - ts )) -le 300 ] || return 1
  d="${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)"
  for s in "$@"; do
    [ -x "$d/$s" ] || continue
    marked=''
    for m in "$d/$s".render-*; do [ -f "$m" ] && { marked=1; break; }; done
    [ -n "$marked" ] || return 1
    fleet_person_clients '' tmux -L "$s"
    [ "$?" = 1 ] || return 1
  done
  return 0
}
# ---- the same row, from a caller that already holds the socket list ---------------
# The collector publishes this login's row every tick and asks fleet_login_unused
# right after; between them the two cost about fifty processes a tick a login, most
# of them captures around a builtin answer. These are the same readings for a caller
# that has just enumerated the live sockets itself: one tmux read a socket, the
# idle observer's python, and what a file's mode and name need (mktemp, chmod, mv).
# The printing functions above are untouched and stay the reference — the
# collector's differential selftest compares the row byte for byte.
# _fleet_machine_sessions_dir_v → $_fmsd (uname asked once a process).
_fleet_machine_sessions_dir_v() {
  if [ -n "${FLEET_MACHINE_SESSIONS_DIR:-}" ]; then _fmsd=$FLEET_MACHINE_SESSIONS_DIR; return 0; fi
  if [ "${_FLEET_UNAME_PID:-}" != "$$" ]; then _FLEET_UNAME_S=$(exec uname -s 2>/dev/null); _FLEET_UNAME_PID=$$; fi
  if [ "$_FLEET_UNAME_S" = Darwin ]; then _fmsd=/Users/Shared/claude-fleet/sessions
  else _fmsd=/var/tmp/claude-fleet/sessions; fi
}
# _fleet_machine_login_v → $_fml.
_fleet_machine_login_v() {
  _fml="${HOME%/}"; _fml="${_fml##*/}"
  [ -n "$_fml" ] || _fml="$(id -un 2>/dev/null)"
  _fml=${_fml:-unknown}
}
# fleet_machine_sessions_publish_socks <live sockets> [<fleet_each_conf rows>] —
# fleet_machine_sessions_publish with no argument, for the sockets given: the same
# row (count + epoch, `idle-v1`, `held-v1`), the same temp-then-rename, the same
# dir repair. A caller inside a pane keeps the old road (its probe names itself).
fleet_machine_sessions_publish_socks() {
  if [ -n "${TMUX_PANE:-}" ] || [ -z "${BASH_VERSION:-}" ]; then fleet_machine_sessions_publish; return $?; fi
  local socks="${1:-}" configs sock l aw=0 held=0 fleets=' ' rows='' n d f tmp p own='' activity nl='
'
  local IFS=$' \t\n'
  if [ $# -ge 2 ]; then configs=$2; else configs=$(fleet_each_conf); fi
  # _fleet_session_tally held, in builtins: a fleet is a session with a home or a
  # panel; its worker windows count awake unless @A=0 (parked, recovery page,
  # wrapper gone), and those are the held ones.
  for sock in $socks; do
    fleet_lw_v "#{session_name} $FLEET_ROLE_FMT @A=$FLEET_RUNNING_FMT" tmux -L "$sock" || continue
    [ -n "$FLEET_LW_OUT" ] || continue
    rows="$rows$FLEET_LW_OUT$nl"
  done
  # awk's own field rule (runs of blanks and tabs), globbing off for the split; no
  # array — this file is also read by dash, which cannot parse one
  local gflag=0 s ag last workers=''
  case "$-" in *f*) gflag=1 ;; esac
  set -f
  while IFS= read -r l; do
    # shellcheck disable=SC2086  # the split IS the point
    set -- $l
    [ $# -gt 0 ] || continue
    s=$1; ag=1
    _fleet_role_v "${2:-}"
    if [ $# -ge 3 ]; then
      for last in "$@"; do :; done
      case "$last" in @A=*) ag=${last#@A=} ;; esac
    fi
    case "$_frole" in
      home|panel) fleets="$fleets$s " ;;
      worker) workers="$workers$s $ag$nl" ;;
    esac
  done <<EOF_ROWS
$rows
EOF_ROWS
  [ "$gflag" = 1 ] || set +f
  while read -r s ag; do
    [ -n "$s" ] || continue
    case "$fleets" in *" $s "*)
      if [ "$ag" != 0 ]; then aw=$((aw + 1)); else held=$((held + 1)); fi ;;
    esac
  done <<EOF_WORKERS
$workers
EOF_WORKERS
  # in-flight spawns: an empty book is 0 with no process; any entry asks the counter
  n=0
  if [ -d "$FLEET_INFLIGHT_DIR" ]; then
    for f in "$FLEET_INFLIGHT_DIR"/* "$FLEET_INFLIGHT_DIR"/.[!.]* "$FLEET_INFLIGHT_DIR"/..?*; do
      if [ -e "$f" ] || [ -L "$f" ]; then n=$(fleet_inflight_count); break; fi
    done
  fi
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  n=$(( aw + n ))
  _fleet_machine_sessions_dir_v; d=$_fmsd
  for p in "${d%/*}" "$d"; do
    [ -d "$p" ] || (umask 0; mkdir "$p") 2>/dev/null
  done
  # one chmod for the dirs this login owns (it was one each, every tick)
  [ -O "${d%/*}" ] && own=1
  if [ -O "$d" ]; then
    if [ -n "$own" ]; then chmod 1777 "${d%/*}" "$d" 2>/dev/null; else chmod 1777 "$d" 2>/dev/null; fi
  elif [ -n "$own" ]; then chmod 1777 "${d%/*}" 2>/dev/null
  fi
  [ -d "$d" ] || return 1
  _fleet_machine_login_v; f="$d/$_fml"
  tmp=$(exec mktemp "$d/.$_fml.XXXXXX" 2>/dev/null) || return 1
  # fleet_idle_probe snapshot, its arguments already in hand (KEEP IN SYNC with it)
  activity=$(exec python3 "$_FLEET_LIB_DIR/fleet-idle-cost.py" snapshot \
    --configs "$configs" --conf-dir "$FLEET_CONF_DIR" \
    --sessions-dir "$d" --login "$_fml" \
    --self-window "${FLEET_IDLE_SELF_WIN:-}" --self-socket "${FLEET_IDLE_SELF_SOCKET:-}" \
    --window-format "#{window_id}:#{session_id}:#{session_name} #{socket_path}|#{window_id}|$FLEET_ROLE_FMT|#{@claude_state}|#{@claude_state_ts}" 2>/dev/null) || activity=''
  if command -v _fleet_now_v >/dev/null 2>&1; then _fleet_now_v; else _fv_now=$(date +%s); fi
  if { printf '%s %s\n' "$n" "$_fv_now"; [ -z "$activity" ] || printf 'idle-v1 %s\n' "$activity"; printf 'held-v1 %s\n' "$held"; } > "$tmp" 2>/dev/null && chmod 644 "$tmp" 2>/dev/null \
     && mv -f "$tmp" "$f" 2>/dev/null; then return 0; fi
  rm -f "$tmp" 2>/dev/null; return 1
}
# fleet_login_unused_v [<socket label>...] — fleet_login_unused, same answer, no
# process (the clock is the caller's pinned one when it has pinned it).
fleet_login_unused_v() {
  local n ts z s d
  [ -n "${BASH_VERSION:-}" ] || { fleet_login_unused "$@"; return $?; }
  [ "${FLEET_HUBSESS_IDLE_SKIP:-1}" != 0 ] || return 1
  _fleet_machine_sessions_dir_v; _fleet_machine_login_v
  { read -r n ts z < "$_fmsd/$_fml"; } 2>/dev/null || return 1
  [ "$n" = 0 ] || return 1
  [ -z "${z:-}" ] || [ "$z" = 0 ] || return 1
  case "$ts" in ''|*[!0-9]*) return 1 ;; esac
  if command -v _fleet_now_v >/dev/null 2>&1; then _fleet_now_v; else _fv_now=$(date +%s); fi
  [ $(( _fv_now - ts )) -le 300 ] || return 1
  d="${TMUX_TMPDIR:-/tmp}/tmux-${EUID:-$(id -u)}"
  for s in "$@"; do [ -x "$d/$s" ] && return 1; done
  return 0
}
# fleet_idle_now — the ONE "nobody is working" predicate (issue #4355, EPIC #4354
# 共同约定 1): rc 0 = idle, rc 1 = busy with one reason line on stdout. Busy is a
# worker window on this login's sockets, another login's published working
# state, or a CI job anywhere on the box. Missing/stale/unreadable state refuses
# to certify idle. The sampler runs this SAME predicate throughout its window,
# in-process, so every observer subprocess is counted and subtracted exactly.
# Caller exclusion is (socket path, window id), never a bare @id.
fleet_idle_now() {
  fleet_idle_probe idle
}
# The shell owns discovery and tmux's common format; Python owns the repeated
# read, shared-file validation and ps sample. No shell fork loop in a reading.
fleet_idle_probe() {
  local mode="${1:-idle}" self sock configs; shift
  self="${FLEET_IDLE_SELF_WIN:-}"; sock="${FLEET_IDLE_SELF_SOCKET:-}"
  [ -n "$self" ] || self=$(fleet_pane_fmt '#{window_id}' 2>/dev/null)
  [ -n "$sock" ] || sock=$(fleet_pane_fmt '#{socket_path}' 2>/dev/null)
  configs=$(fleet_each_conf) || { printf 'unknown: fleet configuration unreadable\n'; return 1; }
  python3 "$_FLEET_LIB_DIR/fleet-idle-cost.py" "$mode" \
    --configs "$configs" --conf-dir "$FLEET_CONF_DIR" \
    --sessions-dir "$(fleet_machine_sessions_dir)" --login "$(fleet_machine_login)" \
    --self-window "${self:-}" --self-socket "${sock:-}" \
    --window-format "$(fleet_lw_fmt "#{socket_path}|#{window_id}|$FLEET_ROLE_FMT|#{@claude_state}|#{@claude_state_ts}")" "$@"
}
# fleet_machine_sessions_owned <dir> — the login files in <dir> their login owns,
# one path a line: a regular file named after the account that owns it (or after
# that account's home basename — fleet_machine_login's key). fleet-doctor.sh is
# /bin/sh and carries the same filter inline — KEEP IN SYNC.
fleet_machine_sessions_owned() {
  local d="$1" o l h
  if [ "${FLEET_MACHINE_SESSIONS_OWNER_CHECK:-1}" = 0 ]; then
    for l in "$d"/*; do [ -f "$l" ] && [ ! -L "$l" ] && printf '%s\n' "$l"; done
    return 0
  fi
  ls -l "$d" 2>/dev/null | awk '/^-/ { print $3, $NF }' | while read -r o l; do
    [ -n "$l" ] || continue
    if [ "$o" != "$l" ]; then
      case "$o" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
      h=$(eval "printf '%s' ~$o" 2>/dev/null); [ "${h##*/}" = "$l" ] || continue
    fi
    printf '%s\n' "$d/$l"
  done
}
# fleet_machine_sessions_rows [self-count] — one line per login:
#   `<login> <count> <age-secs> <self|fresh|stale>`
# THIS login first and LIVE (its file may be a tick old; a burst of our own spawns
# must count at once); every other login from its file, a stale or garbled one as
# 0. Dotfiles (an in-progress publish) are skipped by the glob.
fleet_machine_sessions_rows() {
  local self="${1:-}" d me stale now f l n ts age
  d="$(fleet_machine_sessions_dir)"; me="$(fleet_machine_login)"
  stale="${FLEET_MACHINE_SESSIONS_STALE:-300}"; case "$stale" in ''|*[!0-9]*) stale=300 ;; esac
  [ -n "$self" ] || self=$(( $(fleet_session_count) + $(fleet_inflight_count) ))
  now=$(date +%s)
  printf '%s %s 0 self\n' "$me" "$self"
  [ -d "$d" ] || return 0
  fleet_machine_sessions_owned "$d" | while read -r f; do
    l="${f##*/}"; [ "$l" = "$me" ] && continue
    n=''; ts=''; read -r n ts _ < "$f" 2>/dev/null
    case "$n" in ''|*[!0-9]*) n=0; ts=0 ;; esac
    case "$ts" in ''|*[!0-9]*) ts=0 ;; esac
    age=$((now - ts))
    if [ "$age" -gt "$stale" ]; then printf '%s 0 %s stale\n' "$l" "$age"
    else printf '%s %s %s fresh\n' "$l" "$n" "$age"; fi
  done
}
# fleet_machine_sessions_summary [self-count] → "<total>\t<login n · login n · …>"
# (a stale login reads `alice 0 (stale)`), for the refusal and the doctor line.
fleet_machine_sessions_summary() {
  fleet_machine_sessions_rows "${1:-}" | awk '
    { t += $2; s = $1 " " $2; if ($4 == "stale") s = s " (stale)"
      out = (NR == 1) ? s : out " · " s }
    END { printf "%d\t%s\n", t, out }'
}

# fleet_admit_make_room — memory held a spawn (fleet_machine_admit): fold sessions
# to make room before it is refused (T695, 回收 C). How much: what the room
# estimate lacks for ONE more session (fleet_machine_headroom: the floor, the
# hysteresis and the reserved ones' cost above what is available), else
# FLEET_ADMIT_MAKE_ROOM_MB (1024). `fleet-cleanup-idle.sh --make-room` folds the
# done ones first through the normal final-result reaper, then safe idle parks
# (pin/keep preserve the window). Legacy wrappers retain their close gates; each close is resumable, its
# worktree kept. Says what it did on stdout; rc 0 when something was folded (the
# caller asks again), rc 1 when nothing was (or FLEET_ADMIT_MAKE_ROOM=0, or it
# ran past FLEET_ADMIT_MAKE_ROOM_SECS, 90).
fleet_admit_make_room() {
  [ "${FLEET_ADMIT_MAKE_ROOM:-1}" != 0 ] || return 1
  local need="${FLEET_ADMIT_MAKE_ROOM_MB:-1024}" secs="${FLEET_ADMIT_MAKE_ROOM_SECS:-90}" m avail hr out
  local h_room h_cost h_avail h_floor h_res h_hyst _r
  case "$need" in ''|*[!0-9]*) need=1024 ;; esac
  case "$secs" in ''|*[!0-9]*) secs=90 ;; esac
  m="$(fleet_mem_probe 2>/dev/null)"
  avail=$(printf '%s\n' "$m" | awk 'NF>=2{print $2+0; exit}')
  if [ -n "$avail" ] && hr=$(fleet_machine_headroom "$avail" 2>/dev/null) && [ -n "$hr" ]; then
    read -r h_room h_cost h_avail h_floor h_res h_hyst _r <<EOF
$hr
EOF
    : "${h_room:-}${_r:-}"
    case "$h_cost$h_avail$h_floor$h_res$h_hyst" in *[!0-9]*) ;; *)
      need=$(( h_floor + h_hyst + (h_res + 1) * h_cost - h_avail ))
      [ "$need" -ge "$h_cost" ] || need=$h_cost ;;
    esac
  fi
  out=$(fleet_timebox "$secs" bash "$_FLEET_LIB_DIR/fleet-cleanup-idle.sh" --make-room "$need" 2>/dev/null)
  [ -n "$out" ] && printf '%s\n' "$out" | sed 's/^/making room: /'
  case "$out" in *folded:*|*parked-room:*) sleep "${FLEET_ADMIT_MAKE_ROOM_SETTLE:-1}" 2>/dev/null; return 0 ;; esac
  return 1
}

fleet_session_cap_ok() {
  local sess="${1:-}"
  local gmax="${FLEET_GLOBAL_MAX_SESSIONS:-0}" fmax="${FLEET_MAX_SESSIONS:-0}" n
  case "$gmax" in ''|*[!0-9]*) gmax=0;; esac   # tolerate a garbled conf value
  case "$fmax" in ''|*[!0-9]*) fmax=0;; esac
  if [ "$gmax" -ne 0 ]; then                   # 0 ⇒ unlimited
    # count LIVE session windows PLUS spawns still building their window (#531), so
    # a burst of concurrent spawns cannot all slip past before any lands a window.
    n=$(( $(fleet_session_count) + $(fleet_inflight_count) ))
    if [ "$n" -ge "$gmax" ]; then
      printf 'fleet at capacity: %s/%s Claude sessions running (global) — raise FLEET_GLOBAL_MAX_SESSIONS or close one first' \
        "$n" "$gmax"
      return 1
    fi
  fi
  if [ -n "$sess" ] && [ "$fmax" -ne 0 ]; then
    n=$(( $(fleet_session_count_for "$sess") + $(fleet_inflight_count "$sess") ))
    if [ "$n" -ge "$fmax" ]; then
      printf 'fleet at capacity: %s/%s Claude sessions in this fleet — raise FLEET_MAX_SESSIONS or close one first%s' \
        "$n" "$fmax" "$(_fleet_holders_note "$sess")"
      return 1
    fi
  fi
  # The machine-wide total across EVERY login (issue #1301) — only when the
  # operator set a ceiling; the default 0 never reads a file. Same RC_CAP path.
  local mmax="${FLEET_MACHINE_MAX_SESSIONS:-0}" msum
  case "$mmax" in ''|*[!0-9]*) mmax=0;; esac
  if [ "$mmax" -ne 0 ]; then
    msum=$(fleet_machine_sessions_summary)
    n=${msum%%$'\t'*}
    if [ "$n" -ge "$mmax" ]; then
      printf 'machine at capacity — 全机会话已满: %s/%s Claude sessions across all logins (%s) — raise FLEET_MACHINE_MAX_SESSIONS or close one first' \
        "$n" "$mmax" "${msum#*$'\t'}"
      return 1
    fi
  fi
  # The machine's own headroom (issue #1090) — after the counts, so a full fleet
  # still reads as "at capacity". Crash restore, quota migration and a handoff's
  # continuation never come through here: they re-house a RUNNING session.
  # An admission RESERVES its session's cost until the memory reading can see it
  # (issue #1831), and the read + reserve is one step under a lock, so N
  # concurrent spawns cannot all read the same free memory and all pass.
  [ "${FLEET_ADMIT:-1}" = 0 ] && return 0
  local lk="$FLEET_C/global/admit.lock" i=0 rc
  mkdir -p "${lk%/*}" 2>/dev/null
  # The machine's readings that do not move in a second — memory, its total, a
  # session's cost (a ps over every process) — are taken BEFORE the lock (T716):
  # held inside, one spawn kept the next ones waiting ~1 s each on a busy Mac.
  # What concurrent spawns change, the reservations, is still read under it.
  local _FLEET_ADMIT_PRE_MEM _FLEET_ADMIT_PRE_TOTAL _FLEET_ADMIT_PRE_COST
  _FLEET_ADMIT_PRE_MEM=$(fleet_mem_probe 2>/dev/null)
  _FLEET_ADMIT_PRE_TOTAL=$(fleet_mem_total_mb 2>/dev/null)
  _FLEET_ADMIT_PRE_COST=$(_fleet_session_cost 2>/dev/null)
  _fleet_admit_lock "$lk"
  _fleet_admit_advised='' _fleet_admit_cpu_advised=''
  fleet_machine_admit >"$lk.why.$$"; rc=$?
  # Memory held it: fold what can go first (T695), outside the lock — a fold
  # takes seconds, and a waiter past 10 s would break the lock — then ask again.
  if [ "$rc" != 0 ] && grep -q '^machine memory tight' "$lk.why.$$" 2>/dev/null \
     && fleet_admit_make_room >&2; then
    rm -f "$lk.why.$$"; _fleet_admit_unlock "$lk"
    _FLEET_ADMIT_PRE_MEM='' _FLEET_ADMIT_PRE_COST=''   # sessions were folded: read again
    _fleet_admit_lock "$lk"
    _fleet_admit_advised='' _fleet_admit_cpu_advised=''
    fleet_machine_admit >"$lk.why.$$"; rc=$?
  fi
  cat "$lk.why.$$" 2>/dev/null; rm -f "$lk.why.$$"
  [ "$rc" = 0 ] && fleet_admit_reserve "$sess"
  [ "$rc" = 0 ] && [ -n "${_fleet_admit_advised:-}" ] && _fleet_admit_advice_note "$_fleet_admit_advised"
  [ "$rc" = 0 ] && [ -n "${_fleet_admit_cpu_advised:-}" ] && _fleet_admit_cpu_advice_note "$_fleet_admit_cpu_advised"
  _fleet_admit_unlock "$lk"
  return "$rc"
}

# _fleet_admit_lock <dir> — the admission's read + reserve lock (issue #1831). Its
# holder's pid is <dir>/pid. A waiter takes it over only from a holder that is GONE
# (its pid no longer runs), from one that never said who it is after 10 s (a holder
# killed between mkdir and its pid, or an older release's), or after 60 s whatever
# the holder — never merely because it has waited 10 s itself: eight spawns at once
# on a slow runner queued longer than that behind LIVE holders, and the last walked
# in beside one (fleet-admit-selftest F: 4 admitted into room for 3).
_fleet_admit_lock() {
  local lk=$1 i=0 o un=${FLEET_ADMIT_LOCK_UNKNOWN_TICKS:-250} cap=${FLEET_ADMIT_LOCK_MAX_TICKS:-1500}
  while ! mkdir "$lk" 2>/dev/null; do
    i=$((i + 1))
    if [ $((i % 25)) = 0 ]; then   # about once a second (a tick is 0.04 s)
      o=$(cat "$lk/pid" 2>/dev/null)
      if { [ -n "$o" ] && ! kill -0 "$o" 2>/dev/null; } || { [ -z "$o" ] && [ "$i" -ge "$un" ]; } || [ "$i" -ge "$cap" ]; then
        rm -f "$lk/pid" 2>/dev/null; rmdir "$lk" 2>/dev/null
        mkdir "$lk" 2>/dev/null && break
      fi
    fi
    sleep 0.04 2>/dev/null || sleep 1
  done
  printf '%s\n' "$$" > "$lk/pid" 2>/dev/null
  return 0
}
_fleet_admit_unlock() { rm -f "$1/pid" 2>/dev/null; rmdir "$1" 2>/dev/null; return 0; }

# Compact "slots N/max" chip (issue #331; its backlog header went with #4902): the
# GLOBAL session cap (FLEET_GLOBAL_MAX_SESSIONS, default 0 = off) silently blocks EVERY
# spawn path, but nothing surfaces fullness today — so a cap refusal is an ambush.
# This makes it expected: reuse fleet_session_count (the SAME cross-fleet count the
# cap measures — pure tmux+awk, no network) and render an ANSI-truecolor chip:
# dim with headroom, orange at the last free slot, red at/over the cap. Pass a
# precomputed count as $1 to avoid a second scan (and for hermetic tests). With the
# cap disabled (gmax=0 ⇒ unlimited) it shows a bare "slots N" (no denominator/color).
fleet_slots_chip() {
  local n="${1:-}" gmax="${FLEET_GLOBAL_MAX_SESSIONS:-0}" col reset
  reset=$(printf '\033[0m')                          # POSIX ESC[0m — $'…' is a bashism dash ignores
  case "$gmax" in ''|*[!0-9]*) gmax=0;; esac
  [ -n "$n" ] || n=$(_fleet_session_tally)
  case "$n" in ''|*[!0-9]*) n=0;; esac
  if [ "$gmax" -eq 0 ]; then                     # unlimited → no denominator, no color
    printf 'slots %s' "$n"; return
  fi
  if   [ "$n" -ge "$gmax" ];       then col='247;118;142'   # full      → red    (P0)
  elif [ "$n" -ge $((gmax - 1)) ]; then col='224;175;104'   # last slot → orange (P1)
  else                                  col='86;95;137'     # headroom  → dim    (GY)
  fi
  printf '\033[38;2;%sm slots %s/%s %s' "$col" "$n" "$gmax" "$reset"
}

# Pick the cache file for <base> (prmap|issues) for a session: the slug'd file if
# the session resolved AND its fetch has COMPLETED (the .ts marker exists, even if
# the repo has 0 rows). Keying off .ts — not file size — so a fleet whose repo
# genuinely has 0 issues/PRs shows empty rather than reading a stale file. This is
# the SINGLE slug-resolution truth every reader uses. Layout (#181): the fetch
# lives at fleets/<slug>/<base>; for the land→migrate transition we also accept the
# legacy flat <base>_<slug> file (the collector regenerates into the new dir within
# a tick). A cold start / unresolved session returns a NON-EXISTENT path so the
# reader treats absent as "loading".
fleet_cache() {
  local base="$1" slug new old
  slug=$(fleet_slug_cached "$2")
  if [ -n "$slug" ]; then
    new="$FLEET_C/fleets/$slug/$base"
    [ -f "$new.ts" ] && { printf '%s' "$new"; return; }
    old="$FLEET_C/${base}_${slug}"          # legacy flat slug-suffixed (pre-#181)
    [ -f "$old.ts" ] && { printf '%s' "$old"; return; }
    printf '%s' "$new"; return              # cold start → new path (won't exist yet)
  fi
  printf '%s' "$FLEET_C/$base"              # unresolved session: degenerate fallback
}

# ── display-width clip (shared by the live dash + /fleet-history producers) ────
# Clip <string> to at most <avail> TERMINAL COLUMNS and report the width it really
# occupies → $clip_out / $clip_w. A CJK or emoji glyph is ONE ${#} char but TWO
# columns, so a code-point clip lets through ~2x the intended width AND under-counts
# the pad computed from it — which shoved the right-pinned columns off the line
# (32 of 256 rows on a Chinese-language ledger, up to 142 cols against a 116 target).
# Both row producers used to carry their own copy of this reasoning and only one of
# them had the fix; the single implementation here is what stops the drift.
#
# Fast path: a pure-ASCII string has width == ${#}, so it stays fork-free and renders
# byte-identical to the old builtin clip (this is a 4Hz hot path for the live dash).
# Only a string carrying non-ASCII pays one perl/wcwidth fork.
# shellcheck disable=SC2034  # clip_out/clip_w are caller-facing OUTPUT globals
# (read cross-file by the dash + history row producers), like reltime_out above.
clip_out=""; clip_w=0
fleet_clip_display() {
  local avail="${1:-0}" s="${2:-}" res
  case "$avail" in ''|*[!0-9]*) avail=0 ;; esac
  case "$s" in
    *[![:ascii:]]*) ;;
    *) [ "${#s}" -gt "$avail" ] && s="${s:0:$avail}"
       clip_out="$s"; clip_w=${#s}; return 0 ;;
  esac
  res=$(S="$s" A="$avail" perl -CO -MEncode -e '
    my $s = decode_utf8($ENV{S}); my $a = $ENV{A} + 0;
    my ($w, $out) = (0, "");
    for my $c (split //, $s) {
      my $o = ord $c;
      my $cw = ($o >= 0x1100 && (
          $o <= 0x115F || $o == 0x2329 || $o == 0x232A ||
          ($o >= 0x2E80 && $o <= 0x303E) || ($o >= 0x3041 && $o <= 0x33FF) ||
          ($o >= 0x3400 && $o <= 0x4DBF) || ($o >= 0x4E00 && $o <= 0x9FFF) ||
          ($o >= 0xA000 && $o <= 0xA4CF) || ($o >= 0xAC00 && $o <= 0xD7A3) ||
          ($o >= 0xF900 && $o <= 0xFAFF) || ($o >= 0xFE10 && $o <= 0xFE19) ||
          ($o >= 0xFE30 && $o <= 0xFE6F) || ($o >= 0xFF00 && $o <= 0xFF60) ||
          ($o >= 0xFFE0 && $o <= 0xFFE6) || ($o >= 0x1F000 && $o <= 0x1FAFF) ||
          ($o >= 0x20000 && $o <= 0x3FFFD))) ? 2 : 1;
      last if $w + $cw > $a;
      $w += $cw; $out .= $c;
    }
    print "$w\t$out";' 2>/dev/null)
  if [ -n "$res" ]; then
    clip_w=${res%%$'\t'*}; clip_out=${res#*$'\t'}
  else
    # no perl: clip to avail/2 glyphs (each <=2 cols => never exceeds avail) and
    # OVER-estimate the width so any pad computed from it only shrinks — degrades,
    # never overruns.
    clip_out="${s:0:$(( avail / 2 ))}"
    # shellcheck disable=SC2034  # output global, read by the row producers
    clip_w=$(( ${#clip_out} * 2 ))
  fi
}

# ============================================================================
# --- Claude Code process + session-registry probes (issues #511/#512/#513) ---
# Every running `claude` registers itself under ~/.claude/sessions/<pid>.json
# (sessionId, cwd, messagingSocketPath, …) with a sibling <pid>.<sha>.key holding
# the peer token its local inbox (/tmp/cc-socks/<pid>.sock) authenticates with.
# That registry is the SAME substrate the SendMessage/ListAgents tools ride, so
# reading it gives the fleet exact per-window truth — which session id a pane
# runs, which subscription token it was launched with — instead of the stamps
# (@cc_account) that #511 showed can be missing or stale. FLEET_CC_SESSIONS_DIR
# overrides the registry location so selftests can point it at a scratch tree.
FLEET_CC_SESSIONS_DIR="${FLEET_CC_SESSIONS_DIR:-$HOME/.claude/sessions}"

# fleet_pane_claude_pids <pane-pid>… — batch pane→Claude lookup (#706, #4474).
# Prints "<pane-pid> <claude-pid>" per match, skipping zombies. The canonical
# BFS now lives in fleet_pending_tool.py: shell callers use one Python + one ps;
# in-process consumers share one ps across the entire observation, with no awk.
# The single-pane function below wraps this exact walk. FLEET_CLAUDE_COMM is the
# explicit fake-shell override; native npm/node/bun matching is unchanged.
fleet_pane_claude_pids() {
  [ "$#" -gt 0 ] || return 0
  # The importable pending oracle owns the ONE process walk (#4474).
  # No shell/awk copy: CLI callers and an in-process batch use the same parser.
  python3 "${BASH_SOURCE[0]%/*}/fleet_pending_tool.py" --pids "$@" 2>/dev/null
}

# fleet_pane_claude_pid <tmux-target> [socket] — pid of the Claude process running
# under the target's pane (any descendant of pane_pid whose command is `claude`, or
# a node/bun running the npm-installed cli), or nothing (exit 1). THIS is the "is
# Claude alive here" gate (issue #511): `pane_current_command` reads the `zsh -c`
# runner for the whole life of a session on macOS, so it says "shell" while Claude
# is alive. Portable: `ps -axo` on macOS + Linux. [socket] = -L label for headless
# callers; bare tmux (the $TMUX socket) otherwise. FLEET_CLAUDE_COMM widens the
# command-name match (a selftest's fake `claude` is a bash script, whose comm is
# `bash` on macOS). The walk itself lives in fleet_pane_claude_pids above (#706).
fleet_pane_claude_pid() {
  local tgt="$1" sock="${2:-}" pp out
  if [ -n "$sock" ]; then pp=$(tmux -L "$sock" display-message -p -t "$tgt" '#{pane_pid}' 2>/dev/null)
  else                    pp=$(tmux display-message -p -t "$tgt" '#{pane_pid}' 2>/dev/null); fi
  [ -n "$pp" ] || return 1
  # The single-pane helper is an action/ownership gate (stop, move, transfer).
  # Keep it live; periodic bulk observations use fleet_pane_claude_pids's cache.
  out=$(fleet_pane_claude_pids --live "$pp") || return 1
  [ -n "$out" ] || return 1
  printf '%s\n' "${out##* }"
}

# fleet_child_busy <session> <win> [branch] — is a child whose turn ENDED still
# working (issue #864)? Prints the reason and exits 0 when it is; prints nothing
# and exits 1 when it is not (or there is no repo/branch to ask GitHub about):
#   bg       its agent still owns a Bash-tool job — a run_in_background test, a
#            PR-gate waiter (`tools/await-pr.sh`). fleet_worker_life.py `busy`: the walk
#            hibernation vetoes on, minus the MCP contract and the calling hook.
#   tool     a fleet tool call it made is still running (fleet_window_tool_busy,
#            issue #1880) — an `await`, a `pr_verdict --wait` Claude Code moved to
#            a background task past 120 s, the turn over before it answered.
#   pr-open  its branch has an open PR — shipped and waiting on the gate.
#   pr-unknown  gh missing, failing or slow (5s) for a known repo + branch: the
#            report has never once been right on a shipped child, so an unread
#            gate counts as busy — quiet, never an error.
# A Stop that is only a turn boundary must not tell the parent the child STOPPED:
# in two monorepo EPICs that report was 15/15 false, every one a worker waiting
# on its PR gate. [branch] defaults to the @worktree's branch, else issue-<@issue>.
fleet_child_busy() {
  local sess="${1:-}" win="${2:-}" br="${3:-}" raw wt iss repo n
  [ -n "$win" ] || return 1
  [ -n "$sess" ] || sess=$(fleet_current_session)
  [ -n "$sess" ] || return 1
  fleet_window_bg_busy "$sess" "$win" && { printf 'bg\n'; return 0; }
  fleet_window_tool_busy "$sess" "$win" && { printf 'tool\n'; return 0; }
  if [ -z "$br" ]; then
    raw=$(_fleet_tmux "$sess" display-message -p -t "$win" '#{@issue}|#{@worktree}' 2>/dev/null)
    iss=${raw%%|*}; wt=${raw#*|}
    [ -n "$wt" ] && [ -d "$wt" ] && br=$(git -C "$wt" branch --show-current 2>/dev/null)
    case "$iss" in ''|*[!0-9]*) ;; *) [ -n "$br" ] || br="issue-$iss" ;; esac
  fi
  [ -n "$br" ] || return 1
  repo=$(fleet_window_repo "$sess" "$win"); [ -n "$repo" ] || repo="${FLEET_REPO:-}"
  case "$repo" in ?*/?*) ;; *) return 1 ;; esac
  command -v gh >/dev/null 2>&1 || { printf 'pr-unknown\n'; return 0; }
  # REST, not `gh pr list`: the core budget is separate from the GraphQL one the
  # prmap spends, and this runs on every unreported Stop.
  n=$(fleet_timebox 5 gh api "repos/$repo/pulls?state=open&head=${repo%%/*}:$br" \
        --jq length 2>/dev/null)
  case "$n" in
    0) return 1 ;;
    ''|*[!0-9]*) printf 'pr-unknown\n' ;;
    *) printf 'pr-open\n' ;;
  esac
}

# --- is a session's configuration current? (issue #1783, EPIC #1776 C7) ----------
# A session's launcher stamps @agent_cfg — the fingerprint of the configuration it
# was started with (fleet-claude.sh / fleet-codex.sh, #1782); fleet-agent-team.py
# `expected --write` caches the one a fresh session would get NOW, per agent, in
# $FLEET_CONF_DIR/global/agent-cfg.expected (`<agent> <fp> <src>` lines; rewritten
# by every install-apply and every team apply). The two differ ⇒ the session runs
# an old configuration: the sidebar marks it 配置旧, the doctor counts it, and
# fleet-cfg-restart.sh reopens it once it has been idle long enough.
# The file's `ver <sha12>` line (issue #1895, EPIC #1906 C2) is the fleet version a
# fresh session gets — the version directory ~/.claude/fleet points at (C1), else
# the install's git HEAD; the launcher stamps the one it ran as @agent_ver.
# fleet_cfg_expected_load — read that file ONCE into FCFG_EXP_CLAUDE /
# FCFG_EXP_CODEX / FCFG_EXP_VER (no fork: the rows producer runs it per frame).
fleet_cfg_expected_load() {
  FCFG_EXP_CLAUDE=''; FCFG_EXP_CODEX=''; FCFG_EXP_VER=''
  local f="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/global/agent-cfg.expected" ag fp _rest
  [ -f "$f" ] || return 0
  while read -r ag fp _rest; do
    case "$ag" in claude) FCFG_EXP_CLAUDE=$fp ;; codex) FCFG_EXP_CODEX=$fp ;; ver) FCFG_EXP_VER=$fp ;; esac
  done < "$f"
  return 0
}
# FLEET_CFG_SWEEP_FMT — the one window row bin/fleet-oldcfg-check.sh --sweep reads
# (and fleet_cfg_stale_any below, so the two can never split a row differently).
FLEET_CFG_SWEEP_FMT="#{window_id}|$FLEET_ROLE_FMT|#{window_name}|#{@cc_agent}|#{@agent_cfg}|#{@agent_ver}|#{@agent_cfg_manifest}|#{@claude_state}|#{@loop}|#{@issue}|#{@repo}"
# fleet_cfg_stale_any <fleet session>… → rc 0 when the sweep would have a window to
# judge: some session window of the named fleets reads stale / renew
# (fleet_cfg_state — the sweep's own selection, row for row). rc 1: none, so a
# sweep would write the empty list it wrote last time. One tmux a fleet and
# builtins; the collector asks it every tick before paying for the sweep.
fleet_cfg_stale_any() {
  local sess rows wid role name ag fp av _rest x=''
  fleet_cfg_expected_load
  declare -F tmux >/dev/null 2>&1 || { type -P tmux >/dev/null 2>&1 && x='exec'; }
  for sess in "$@"; do
    rows=$($x tmux -L "$sess" list-windows -t "=$sess" -F "$FLEET_CFG_SWEEP_FMT" 2>/dev/null) || continue
    [ -n "$rows" ] || continue
    while IFS='|' read -r wid role name ag fp av _rest; do
      [ -n "$wid" ] || continue
      _fleet_role_v "$role"
      case "$_frole" in home|panel) continue ;; esac
      fleet_cfg_state "$ag" "$fp" "$av"
      case "$FCFG_STATE" in stale|renew) return 0 ;; esac
    done <<EOF_CFG
$rows
EOF_CFG
  done
  return 1
}
# fleet_cfg_broken_load — read $FLEET_CONF_DIR/global/agent-cfg.broken ONCE into
# FCFG_BROKEN (issue #2076, EPIC #2074 C3): one `<session>\t<window id>\t<manifest
# sha>\t<what>` row per open window whose START names something the live install
# no longer has — a hook script, a mod tool's handler, an MCP server's script —
# judged off its @agent_cfg_manifest by bin/fleet-oldcfg-check.sh --sweep (the
# collector's agentcfg phase every tick, install-apply's oldcfg: step right after a
# move) with the release gate's own rule (fleet-oldcfg-replay.py). Pair with
# fleet_cfg_expected_load. No file ⇒ nothing broken, byte for byte as before.
fleet_cfg_broken_load() {
  FCFG_BROKEN=''
  local f="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/global/agent-cfg.broken" s w _rest
  [ -f "$f" ] || return 0
  while IFS=$'\t' read -r s w _rest; do
    [ -n "$s" ] && [ -n "$w" ] && FCFG_BROKEN="$FCFG_BROKEN|$s/$w|"
  done < "$f"
  return 0
}
# fleet_cfg_state <agent> <fp> <ver> [<session> <window id>] → FCFG_STATE =
# broken | stale | renew | ok | unknown (no fork, nothing printed). <agent> is
# @cc_agent (`codex`, `codex:…` as the rows format spells it, else Claude); <fp>
# the window's @agent_cfg, <ver> its @agent_ver. No fingerprint on the window (a
# session from before #1782, FLEET_AGENT_CFG=0, a plain shell) or none expected ⇒
# unknown — never stale: a window we cannot judge is never reopened. A different
# fingerprint ⇒ stale (配置旧: the definition changed). The same one on an older
# fleet version ⇒ renew (待换新, issue #1895) — a window with no @agent_ver was
# launched before #1895, so it is older than any expected ver; no `ver` line
# expected ⇒ never renew. A stale / renew window that fleet_cfg_broken_load listed
# (<session> <window id> given, issue #2076) ⇒ broken (会坏·需重开: it WILL fail,
# not merely lack a feature) — never from ok / unknown, and never without the
# list: a window with no manifest stays stale, the yellow it always was.
fleet_cfg_state() {
  local exp
  case "${1:-}" in codex|codex:*) exp=${FCFG_EXP_CODEX:-} ;; *) exp=${FCFG_EXP_CLAUDE:-} ;; esac
  if [ -z "${2:-}" ] || [ -z "$exp" ]; then FCFG_STATE=unknown
  elif [ "$2" != "$exp" ]; then FCFG_STATE=stale
  elif [ -n "${FCFG_EXP_VER:-}" ] && [ "${3:-}" != "$FCFG_EXP_VER" ]; then FCFG_STATE=renew
  else FCFG_STATE=ok; fi
  case "$FCFG_STATE" in stale|renew)
    [ -n "${4:-}" ] && [ -n "${5:-}" ] && case "${FCFG_BROKEN:-}" in *"|$4/$5|"*) FCFG_STATE=broken ;; esac ;;
  esac
  return 0
}
# fleet_cfg_restart_why <session> <win> [idle-secs] — may <win> be reopened onto
# the current configuration NOW (issue #1783)? Exit 0 = yes. Else exit 1 and ONE
# word on stdout says why not: gone · panel · remote · unknown · ok ·
# state:<s> · recent · reap · handoff · looping · bg · tool · human. The ONE judge — fleet-cfg-restart.sh
# picks with it and fleet-migrate.sh --cfg-stale asks it again right before /exit,
# so a session that started a turn in between is never interrupted. Only a
# session — Claude or Codex alike (issue #1896) — whose @agent_cfg differs from
# the expected one — or whose @agent_ver does (待换新, issue #1895: the two are
# reopened alike) — `done` for <idle-secs> (FLEET_CFG_RESTART_IDLE, 600), with no
# /loop round held (its @loop, else its transcript — issue #2189), no Bash-tool
# job and no fleet tool call (issue #1880) still
# running. needs/blocked never
# qualify: a pending question is the operator's, and a reopen would drop it; a
# Codex loop between rounds reads `looping`, never `done`. A finished session its
# own @reap_policy hands to the idle reaper (done / loop-end / an `at:` reached —
# fleet_reap_policy.py idle-owned, issue #4764) reads `reap`: a reopen would
# restart the very idle clock that closes it, so `done:10m` never came due.
# So does one whose work is over — its ticket CLOSED (#4822), its ID's result
# done / failed or its task record closed (fleet_cfg_work_over, T569).
# So does one a reaper is already counting down (@reap_due, T695).
fleet_cfg_restart_why() {
  local sess="${1:-}" win="${2:-}" idle="${3:-${FLEET_CFG_RESTART_IDLE:-600}}" o ag fp av st ts lp hub nm bin h rp iss wrepo tsk fid rdue rseen
  # FLEET_CFG_RESTART_NOTE=<file> (the reopen tick's hold, FLEET_CFG_RESTART_JUDGED):
  # this run says there what it did — the backfill's own words and the transcript
  # it replayed, then `end` when it got to the last line having written nothing.
  local note="${FLEET_CFG_RESTART_NOTE:-}"
  case "$idle" in ''|*[!0-9]*) idle=600 ;; esac
  o=$(_fleet_tmux "$sess" display-message -p -t "$win" \
        '#{@cc_agent}|#{@agent_cfg}|#{@agent_ver}|#{@claude_state}|#{@claude_state_ts}|#{@loop}|#{@hub}|#{@reap_policy}|#{@issue}|#{@task}|#{@fleet_id}|#{@reap_due}|#{@reap_seen}|#{window_name}' 2>/dev/null) \
    && [ -n "$o" ] || { echo gone; return 1; }
  # parameter expansion, not a here-string: this lib is sourced by plain sh too
  ag=${o%%|*}; o=${o#*|}; fp=${o%%|*}; o=${o#*|}; av=${o%%|*}; o=${o#*|}; st=${o%%|*}; o=${o#*|}
  ts=${o%%|*}; o=${o#*|}; lp=${o%%|*}; o=${o#*|}
  hub=${o%%|*}; o=${o#*|}; rp=${o%%|*}; o=${o#*|}
  iss=${o%%|*}; o=${o#*|}; tsk=${o%%|*}; o=${o#*|}; fid=${o%%|*}; o=${o#*|}
  rdue=${o%%|*}; o=${o#*|}; rseen=${o%%|*}; nm=${o#*|}
  case "$nm" in dash|plan|backlog|home) echo panel; return 1 ;; esac
  [ "$hub" != 1 ] || { echo remote; return 1; }
  fleet_cfg_expected_load; fleet_cfg_broken_load; fleet_cfg_state "$ag" "$fp" "$av" "$sess" "$win"
  # broken (#2076) is a stale session that will fail too: reopened the same way
  case "$FCFG_STATE" in stale|renew|broken) ;; *) echo "$FCFG_STATE"; return 1 ;; esac
  [ "$st" = "done" ] || { echo "state:${st:-none}"; return 1; }
  bin="${_FLEET_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)}"
  if [ -n "$rp" ] && [ -f "$bin/fleet_reap_policy.py" ] \
     && python3 "$bin/fleet_reap_policy.py" idle-owned "$rp" >/dev/null 2>&1; then
    echo reap; return 1
  fi
  # A finished session whose ticket is CLOSED is the reaper's too (issue #4822):
  # the idle pass's done-no-pr road counts from its last turn, and a reopen's
  # resume nudge is a new turn — every release restarted that clock, so a session
  # finished on a closed ticket never came due. One timed gh read; unreadable
  # or not CLOSED ⇒ reopened as before.
  case "$iss" in ''|*[!0-9]*) ;; *)
    wrepo=$(fleet_window_repo "$sess" "$win" 2>/dev/null)
    if [ -n "$wrepo" ] && command -v gh >/dev/null 2>&1 \
       && [ "$(fleet_timebox 10 gh issue view "$iss" --repo "$wrepo" --json state 2>/dev/null \
               | python3 -c 'import json,sys; print(json.load(sys.stdin).get("state",""))' 2>/dev/null)" = CLOSED ]; then
      echo reap; return 1
    fi ;;
  esac
  # …and so is one whose WORK is over (claude-fleet T569): its ID has a result
  # (merged / succeeded / failed — the ID switch reads a session by its ID), or
  # its hub task record is closed (the old road, kept beside it). A reopen
  # brought T477's and T372's finished windows back the very tick the reaper
  # closed the old one, and nothing closed the new one. Unknown ⇒ reopened as before.
  # (with a note: which of the two said so — `id`, this machine's ledger of the ID;
  # `record`, the hub's task record)
  fleet_cfg_work_over "$tsk" "$fid" && {
    [ -z "$note" ] || printf 'reap %s\n' "${_FCWO:-}" > "$note" 2>/dev/null
    echo reap; return 1; }
  # …and one a reaper is already counting down (T695, 回收 C: 闲置待收起) — its
  # @reap_due a time, seen by a pass in the last 180 s (fleet_reap_notice.py's
  # freshness): it is about to be folded, and a reopen would restart the idle
  # clock that folds it. A held reap (`hold`) or a stale countdown ⇒ as before.
  case "$rdue$rseen" in *[!0-9]*|'') ;; *)
    [ -n "$rdue" ] && [ -n "$rseen" ] && [ $(( $(date +%s) - rseen )) -le 180 ] && { echo reap; return 1; } ;;
  esac
  case "$ts" in ''|*[!0-9]*) ts=0 ;; esac
  [ $(( $(date +%s) - ts )) -ge "$idle" ] || { echo recent; return 1; }
  # A handoff cycle is about to /clear it (issue #2937): the reopen would race it.
  fleet_handoff_cycle_live "$sess" "$win" && { echo handoff; return 1; }
  if [ -n "$lp" ] && [ -f "$bin/fleet_loop_mark.py" ] \
     && python3 "$bin/fleet_loop_mark.py" status --value "$lp" >/dev/null 2>&1; then
    echo looping; return 1
  fi
  # No @loop is not proof of no Loop (issue #2189): a ScheduleWakeup the hook never
  # saw (scheduled before the hook was synced, a hook that failed) lives only in the
  # process, and a reopen drops it without a word. Ask the transcript before the
  # reopen — the same replay backfill does, which also writes the missing @loop.
  if [ -z "$lp" ] && [ "$ag" != codex ] && [ -f "$bin/fleet_loop_mark.py" ]; then
    lp=''; [ -n "${TMUX:-}" ] || lp=$(fleet_socket "$sess")
    if [ -n "$note" ]; then
      python3 "$bin/fleet_loop_mark.py" backfill "$win" ${lp:+--socket-name "$lp"} --say-transcript > "$note" 2>/dev/null \
        && { echo looping; return 1; }
    else
      python3 "$bin/fleet_loop_mark.py" backfill "$win" ${lp:+--socket-name "$lp"} >/dev/null 2>&1 \
        && { echo looping; return 1; }
    fi
  fi
  fleet_window_bg_busy "$sess" "$win" 1 && { echo bg; return 1; }
  fleet_window_tool_busy "$sess" "$win" && { echo tool; return 1; }
  # A person is mid-step on what it put up (issue #2869): a `done` stamped before
  # the reason existed, or one the reeval has not turned to `looping` yet.
  if h=$(fleet_window_human "$sess" "$win"); then
    fleet_human_hold_note "$sess" "$win" reopen "$h"; echo human; return 1
  fi
  [ -z "$note" ] || printf 'end\n' >> "$note" 2>/dev/null
  return 0
}

# fleet_cfg_work_over <T<n>|''> <fleet_id|''> — is this session's work over
# (claude-fleet T569)? rc 0 when its ID's ledger here says done / failed (the
# newest result: fleet_id.py status), or its hub task record is closed
# (fleet_task_closed rc 0); else rc 1 — open, unknown or nothing to ask.
fleet_cfg_work_over() {
  local t="${1:-}" f="${2:-}" w
  _FCWO=''   # which one said «over»: id | record (fleet_cfg_restart_why's note)
  if fleet_is_fid "$f"; then
    python3 "$_FLEET_LIB_DIR/fleet_reap_policy.py" completion-ready "$f" "$t" || return 1
  fi
  if fleet_is_fid "$f" && [ -f "${FLEET_ID_DIR:-${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/ids}/$f.ndjson" ]; then
    w=$(env -u FLEET_ID_LIVE python3 "$_FLEET_LIB_DIR/fleet_id.py" status "$f" 2>/dev/null \
          | python3 -c 'import json,sys; print(json.load(sys.stdin).get("state",""))' 2>/dev/null)
    case "$w" in done|failed) _FCWO=id; return 0 ;; esac
  fi
  case "$t" in T[1-9]*) fleet_task_closed "$t" >/dev/null && { _FCWO=record; return 0; } ;; esac
  return 1
}

# fleet_reap_soon <fleet_id> <state> — a result just landed on this ID (T680): a
# final one (merged / succeeded / failed — fleet_cfg_work_over's «做完») starts the
# window's watcher, `fleet-cleanup-idle.sh --now <ID> --after
# FLEET_REAP_NOW_AFTER` (60 s), detached, which closes the window about a minute
# after its turn ends through the reaper's own gates. Any other state, a non-ID or
# FLEET_REAP_NOW=0 starts nothing. Never fails its caller.
fleet_reap_soon() {
  local fid="${1:-}" st="${2:-}" after="${FLEET_REAP_NOW_AFTER:-60}"
  fleet_is_fid "$fid" || return 0
  case "$st" in merged|succeeded|failed) ;; *) return 0 ;; esac
  [ "${FLEET_REAP_NOW:-1}" != 0 ] || return 0
  case "$after" in ''|*[!0-9]*) after=60 ;; esac
  bash "$_FLEET_LIB_DIR/fleet-cleanup-idle.sh" --now "$fid" --after "$after" </dev/null >/dev/null 2>&1 || :
  return 0
}

# fleet_handoff_cycle_live <session> <win> — is a fleet-handoff-cycle.sh pending on
# <win> (issue #2937)? The cycle stamps @handoff_cycle <epoch>:<pid> once armed and
# unsets it on exit; exit 0 = its pid is alive and the stamp younger than the
# cycle's own hard timeout (+60 s), so a stamp a SIGKILLed cycle left never holds a
# window forever. Every reopener of a live window asks it first — the cfg-restart
# (fleet_cfg_restart_why): a reopen
# mid-cycle resumes the conversation being handed off and the /clear never lands.
fleet_handoff_cycle_live() {
  local sess="${1:-}" win="${2:-}" v ts pid hard
  [ -n "$win" ] || return 1
  v=$(_fleet_tmux "$sess" display-message -p -t "$win" '#{@handoff_cycle}' 2>/dev/null)
  ts=${v%%:*}; pid=${v#*:}
  case "$ts" in ''|*[!0-9]*) return 1 ;; esac
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  hard=${FLEET_HANDOFF_HARD_TIMEOUT:-300}
  case "$hard" in ''|*[!0-9]*) hard=300 ;; esac
  [ $(( $(date +%s) - ts )) -le $(( hard + 60 )) ] || return 1
  kill -0 "$pid" 2>/dev/null
}

# fleet_window_bg_busy <session> <win> [quick] [reap] — does <win>'s agent still own a
# Bash-tool job (a run_in_background test, a PR-gate waiter) after its turn ended?
# fleet_child_busy's `bg` half (issue #864), shared with the Stop hook's and the
# reapers' "still waiting" answer (issue #1370). Exit 0 = busy. [quick]=1 first asks
# the cheap necessary condition — a Claude agent counts ONLY a Bash-tool shell
# (`…/shell-snapshots/snapshot-…` in its argv) among its direct children, exactly
# fleet_worker_life.py's non-strict walk — so a pane with none never pays the python walk.
# [reap]=1 additionally requires native idle and retains unknown native identity.
# A Stop hook must only ask about jobs: its own native turn is still in progress.
# How the leftover work is asked is the adapter table's `bg_probe` (T631, EPIC T580
# C8): `pid` walks the agent process's Bash-tool children; `native` asks the agent's
# own inventory, and at reap anything but a clean «idle» keeps the window (#4318).
fleet_window_bg_busy() {
  local sess="${1:-}" win="${2:-}" quick="${3:-}" reap="${4:-}" bin sock='' agent probe pid='' rc out
  [ -n "$win" ] || return 1
  [ "$reap" = 1 ] || reap=''
  [ -n "$sess" ] || sess=$(fleet_current_session)
  [ -n "$sess" ] || return 1
  [ -n "${TMUX:-}" ] || sock=$(fleet_socket "$sess")
  bin="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"
  agent=$(_fleet_tmux "$sess" display-message -p -t "$win" '#{@cc_agent}' 2>/dev/null)
  probe=$(fleet_agent_get "$(fleet_agent_or_default "$agent" 2>/dev/null)" bg_probe 2>/dev/null)
  if [ -z "$probe" ]; then   # no table beside this lib: a reap is never authorized blind
    [ "$reap" = 1 ] && [ -n "$agent" ] && return 0
    probe=pid
  fi
  if ! { [ -f "$bin/fleet_worker_life.py" ] && command -v python3 >/dev/null 2>&1; }; then
    [ "$probe" = native ] && [ "$reap" = 1 ] && return 0
    return 1
  fi
  # An acknowledged park is idle by construction: the parker never parks a window
  # that is answering, asking, holding a job or has words waiting, and the agent
  # it parked has exited. A `native` probe then has no endpoint left to ask, so
  # its inventory can only answer «cannot tell» (rc 2) — which kept every parked
  # Codex window past its policy forever (retained:bg; 100+ finished scheduled
  # runs on one machine). The schedule runner's busy() already reads a park this
  # way. A wake or start in flight is not idle; the wrapper clears @parked /
  # @park_held before any agent comes back (fleet-session-wrap.sh), and a Claude
  # pid under the pane is asked as usual.
  if [ "$reap" = 1 ] && [ "$probe" = native ]; then
    case "$(_fleet_tmux "$sess" display-message -p -t "$win" '#{@parked}|#{@park_held}|#{@park_wake}|#{@park_start}' 2>/dev/null)" in
      ?*'|'?*'||') fleet_pane_claude_pid "$win" "$sock" >/dev/null 2>&1 || return 1 ;;
    esac
  fi
  [ "$probe" = native ] || pid=$(fleet_pane_claude_pid "$win" "$sock" 2>/dev/null) || pid=''
  [ "$probe" = native ] || [ -n "$pid" ] || return 1
  if [ "$quick" = 1 ] && [ -n "$pid" ]; then
    _fleet_ps_probe ppid=,command= || { _fleet_probe_blind 1; return $?; }
    <<EOF awk -v p="$pid" '$1 == p && index($0, "/shell-snapshots/snapshot-") { f = 1 } END { exit !f }' \
      || return 1
$_FLEET_PS_TABLE
EOF
  fi
  if out=$(python3 "$bin/fleet_worker_life.py" busy --session "$sess" ${pid:+--pid "$pid"} ${reap:+--reap} "$win" \
      2>&1 </dev/null); then return 0; else rc=$?; fi
  # busy: 1 alone proves idle. In particular a missing/stale native identity,
  # lost native endpoint or failed inventory (2) must never authorize disposal.
  if [ "$probe" = native ] && [ "$reap" = 1 ]; then
    # An interpreter/import crash can also exit 1, with a diagnostic. The normal
    # idle result is exactly exit 1 with no output, never an exception traceback.
    [ "$rc" = 1 ] && [ -z "$out" ] || return 0
  fi
  return "$rc"
}

# fleet_window_tool_busy <session> <win> — is a FLEET TOOL CALL <win>'s agent made
# still running after its turn ended (issue #1880, EPIC #2074 C4)? Exit 0 = busy;
# nothing printed. Claude Code moves an MCP call that runs past 120 s to a
# background task and hands the model a "still running" result; the turn goes on
# and usually ENDS there — Stop → `done` — while the call (an `await`, a
# `pr_verdict --wait`) is still in flight, its answer a task notification minutes
# later. #1876's worker read `done` for 2m44s that way (2026-10-06 20:15Z), and
# every idle judge — cfg-restart, install-sync's busy gate, the EPIC backstop,
# auto-sleep, the idle reap — would have taken it mid-wait. The fact is in the
# process tree, no stamp and no transcript needed: the fleet's MCP server
# (bin/fleet-mcp.py, a child of the agent; the mod's one-shot `fleet-mcp.py --call`
# too) runs every tool as a subprocess, so a server with a live child IS a call in
# flight, and an idle server has none. Walked from the pane pid, so a Codex
# session's server counts the same. The server's own `--probe` of a new version
# (a few seconds, no call) and the wrapper's `--cred` are not calls. The fourth
# fleet_window_wait reason beside loop / bg; `looping` + @claude_wait=tool
# at the Stop, back to `done` on the first re-ask after the call returns. One ps.
# FLEET_TOOL_WAIT=0 turns the reason off (never busy) — and is how the BREAK-IT
# drill `tool-wait-idle` shows the red it was written against.
fleet_window_tool_busy() {
  local sess="${1:-}" win="${2:-}" pp table
  [ "${FLEET_TOOL_WAIT:-1}" != 0 ] || return 1
  [ -n "$win" ] || return 1
  [ -n "$sess" ] || sess=$(fleet_current_session)
  pp=$(_fleet_tmux "$sess" display-message -p -t "$win" '#{pane_pid}' 2>/dev/null)
  case "$pp" in ''|*[!0-9]*) return 1 ;; esac
  _fleet_ps_probe pid=,ppid=,stat=,command= || { _fleet_probe_blind 0; return $?; }
  table=$_FLEET_PS_TABLE
  printf '%s\n' "$table" | awk -v root="$pp" '
    {
      pid = $1; ppid = $2; st = $3
      if (index(st, "Z") > 0) next                  # a zombie is no process (#1734)
      $1 = ""; $2 = ""; $3 = ""
      par[pid] = ppid; cmd[pid] = substr($0, 4); kids[ppid] = kids[ppid] " " pid
    }
    # is p under the pane? (its own pid never counts; 64 hops bound a cycle)
    function under(p,   n) { n = 0; while (p != root && (p in par) && n++ < 64) p = par[p]; return p == root }
    # The script word of a fleet-mcp.py argv — word 1 run directly, word 2 under a
    # python — else 0. The SHAPE, never a substring: a Bash-tool shell (bash -c …)
    # whose command text mentions fleet-mcp.py is under the pane too, with children.
    function mcpw(c,   w, n) {
      n = split(c, w, " ")
      if (n >= 1 && w[1] ~ /(^|\/)fleet-mcp\.py$/) return 1
      if (n >= 2 && w[2] ~ /(^|\/)fleet-mcp\.py$/ && w[1] ~ /(^|\/)[Pp]ython[0-9.]*$/) return 2
      return 0
    }
    # a server, or the mod one-shot (--call); never --probe / --cred / --spec
    function server(c,   w, n, s, i) {
      s = mcpw(c); if (!s) return 0
      n = split(c, w, " ")
      for (i = s + 1; i <= n; i++) if (w[i] == "--probe" || w[i] == "--cred" || w[i] == "--spec") return 0
      return 1
    }
    function probe(c,   w, n, s, i) {
      s = mcpw(c); if (!s) return 0
      n = split(c, w, " ")
      for (i = s + 1; i <= n; i++) if (w[i] == "--probe") return 1
      return 0
    }
    END {
      found = 0
      for (p in cmd) {
        if (found || p == root || !server(cmd[p]) || !under(p)) continue
        nk = split(kids[p], k, " ")
        for (i = 1; i <= nk && !found; i++) {
          if (k[i] == "" || !(k[i] in cmd) || probe(cmd[k[i]])) continue
          found = 1
        }
      }
      exit !found
    }'
}

# fleet_window_human <session> <win> — is <win> waiting on a PERSON's hand (issue
# #2869)? Exit 0 + ONE word on stdout: `report` — its agent ran `report waiting`
# with a page / code for someone to scan or click (@human_wait, the epoch,
# stamped by fleet-report-parent.sh) — or `browser` — a browser Playwright opened
# is still up under its pane (the playwright-mcp server's Chrome,
# `--remote-debugging-pipe`, not one of its `--type=` helpers). Both hold
# FLEET_HUMAN_WAIT_SECS (1800) from the stamp / the agent's last activity
# (@claude_state_ts; mid-turn: now), then let go. Any other report of its own
# writes @human_wait `off` — the step is done — and from then on the report
# decides, never the browser (a login it keeps open is no person waiting).
# Exit 1 otherwise. On 2026-10-10 a worker had its first confirmation code out
# for the person to scan when the ver-stale idle reopen (fleet-cfg-restart.sh)
# took it: the browser and its login died with the process, the person scanned
# three times over. The fifth fleet_window_wait reason, so a Stop writes
# `looping` and every idle judge (cfg-restart, auto-sleep, the idle reap, park)
# leaves it alone. One tmux read; the
# ps only when no stamp answers. FLEET_HUMAN_WAIT=0 turns it off.
fleet_window_human() {
  local sess="${1:-}" win="${2:-}" secs o hw st ts pp now
  [ "${FLEET_HUMAN_WAIT:-1}" != 0 ] || return 1
  [ -n "$win" ] || return 1
  [ -n "$sess" ] || sess=$(fleet_current_session)
  secs=${FLEET_HUMAN_WAIT_SECS:-1800}; case "$secs" in ''|*[!0-9]*) secs=1800 ;; esac
  o=$(_fleet_tmux "$sess" display-message -p -t "$win" \
        '#{@human_wait}|#{@claude_state}|#{@claude_state_ts}|#{pane_pid}' 2>/dev/null) || return 1
  hw=${o%%|*}; o=${o#*|}; st=${o%%|*}; o=${o#*|}; ts=${o%%|*}; pp=${o#*|}
  now=$(date +%s)
  case "$hw" in
    off) return 1 ;;
    ''|*[!0-9]*) ;;
    *) [ $(( now - hw )) -lt "$secs" ] && { echo report; return 0; }; return 1 ;;
  esac
  case "$st" in done|looping) ;; *) ts=$now ;; esac
  case "$ts" in ''|*[!0-9]*) ts=$now ;; esac
  [ $(( now - ts )) -lt "$secs" ] || return 1
  case "$pp" in ''|*[!0-9]*) return 1 ;; esac
  _fleet_ps_probe pid=,ppid=,command= || { _fleet_probe_blind 1; return $?; }
  <<EOF awk -v root="$pp" '
    {
      pid = $1; par[pid] = $2; $1 = ""; $2 = ""; cmd[pid] = substr($0, 3)
    }
    function under(p,   n) { n = 0; while (p != root && (p in par) && n++ < 64) p = par[p]; return p == root }
    END {
      for (p in cmd) {
        c = cmd[p]
        if (index(c, "--type=") || !index(c, "--remote-debugging-pipe")) continue
        if (!index(c, "playwright")) continue
        if (under(p)) exit 0
      }
      exit 1
    }' || return 1
$_FLEET_PS_TABLE
EOF
  echo browser
}

# fleet_human_hold_note <session> <win> <what> <why> — one line in
# logs/attention.ndjson that an automatic <what> (handoff · reopen · sleep · park)
# was put off because <win> waits on a person (issue #2869).
# Once per window per <what> in 10 minutes (@human_hold_<what>): a tick re-asks.
fleet_human_hold_note() {
  local sess="${1:-}" win="${2:-}" what="${3:-}" why="${4:-}" d now last
  now=$(date +%s)
  last=$(_fleet_tmux "$sess" display-message -p -t "$win" "#{@human_hold_$what}" 2>/dev/null)
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $(( now - last )) -ge 600 ] || return 0
  _fleet_tmux "$sess" set-option -w -t "$win" "@human_hold_$what" "$now" 2>/dev/null
  d="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/logs"
  mkdir -p "$d" 2>/dev/null || return 0
  printf '{"ts": %s, "hold": "%s", "session": "%s", "wid": "%s", "why": "human:%s"}\n' \
    "$now" "$what" "$sess" "$win" "$why" >> "$d/attention.ndjson" 2>/dev/null || :
}

# fleet_window_okey <session> <win> → <win>'s own ledger key — `<slug>:issue-<N>` /
# `<slug>:scratch-<N>` (issue #1939: in every fleet) — the key its children's
# @origin carries; nothing when it has none. fleet_origin_key's rule, for any
# window rather than only the caller's pane.
fleet_window_okey() {
  local sess="${1:-}" t="${2:-}" o iss owt pth k pre fid
  [ -n "$t" ] || return 0
  o=$(_fleet_tmux "$sess" display-message -p -t "$t" \
        '#{@fleet_id}|#{@fleet_role}|#{@issue}|#{@worktree}|#{pane_current_path}' 2>/dev/null)
  [ -n "$o" ] || return 0
  fid=${o%%|*}; o=${o#*|}
  # No key of its own ⇒ its identity — fleet_origin_key's rule (issue #4341); home
  # and the panels have none.
  case "${o%%|*}" in home|panel) fid='' ;; esac
  fleet_is_fid "$fid" || fid=''
  o=${o#*|}
  iss=${o%%|*}; o=${o#*|}; owt=${o%%|*}; pth=${o#*|}
  pre=$(_fleet_key_prefix "$sess" "$t") || { printf '%s' "$fid"; return 0; }
  case "$iss" in
    ''|*[!0-9]*) : ;;
    *) printf '%sissue-%s' "$pre" "$iss"; return 0 ;;
  esac
  k=$(fleet_scratch_key "$owt")
  [ -z "$k" ] && k=$(fleet_scratch_key "$pth")
  if [ -n "$k" ]; then printf '%s%s' "$pre" "$k"; else printf '%s' "$fid"; fi
  return 0
}

# compat-1v: 下一批删 — old installed callers may still ask these names.
# Fleet Parent relationships no longer represent this session's native work.
# Keep the entry points inert: do not scan windows, remote maps or child ledgers.
fleet_window_waiting_children() { return 1; }
_fleet_remote_tally() { return 1; }

# fleet_window_wait <session> <win> — WHY an idle <win> is not finished (issue
# #1370). Prints the reasons it holds, comma-separated, in a fixed order, and
# exits 0 when there is at least one; prints nothing and exits 1 otherwise:
#   loop      a Loop is pending (fleet_window_loop: @loop / a fleet-loop ledger)
#   bg        its agent still owns a Bash-tool job (fleet_window_bg_busy, quick)
#   tool      a fleet tool call it made is still running (fleet_window_tool_busy,
#             issue #1880) — an MCP call Claude Code backgrounded past 120 s
#   human     a person is to scan / click something it put up (fleet_window_human,
#             issue #2869) — a `report waiting` with a page, or its Playwright
#             browser still open — for FLEET_HUMAN_WAIT_SECS
# The Stop hook writes `looping` + @claude_wait from this; fleet-reap-live.py
# retains on its native work. Old Parent trees and child-report ledgers are not
# consulted; each Task owns only its own observed activity.
#
# bg / tool / human are read off the machine's process snapshot, and a snapshot
# that cannot be read says nothing about the window. Each of the three reads it
# settled (fleet_ps_settled: asked again for up to ~2 s, 3 s a window unless the
# pass set its own deadline); one that still cannot tell (rc 3) leaves its reason
# AS IT STANDS — [<held>], the window's @claude_wait now, given by the re-ask
# (fleet_window_reeval): kept when held, not added when not. With no <held> (the
# Stop hook: the edge, nothing stands yet) it answers as it always did — `tool`
# counts as running, bg / human as not. Until 2026-11-30 an unreadable snapshot was
# «a tool call is running» to the re-ask too, and «no job, no browser»: every idle
# window whose turn in the pass fell into the refresh flipped done ↔ looping (tool)
# a minute later, and a window with a real job could read done.
fleet_window_wait() {
  local sess="${1:-}" t="${2:-}" out='' held=",${3-}," keep='' rc
  local _FLEET_PROBE_TRI=1
  [ -n "$t" ] || return 1
  [ "$#" -lt 3 ] || keep=1
  [ -n "$sess" ] || sess=$(fleet_current_session)
  [ -n "${_FLEET_PS_SETTLE_BY:-}" ] || local _FLEET_PS_SETTLE_BY=$((SECONDS + 3))
  fleet_window_loop "$sess" "$t" >/dev/null 2>&1 && out=loop
  fleet_window_bg_busy "$sess" "$t" 1; rc=$?
  [ "$rc" != 3 ] || case "$held" in *,bg,*) rc=0 ;; esac
  [ "$rc" != 0 ] || out="${out:+$out,}bg"
  fleet_window_tool_busy "$sess" "$t"; rc=$?
  if [ "$rc" = 3 ]; then
    if [ -z "$keep" ]; then rc=0; else case "$held" in *,tool,*) rc=0 ;; esac; fi
  fi
  [ "$rc" != 0 ] || out="${out:+$out,}tool"
  fleet_window_human "$sess" "$t" >/dev/null; rc=$?
  [ "$rc" != 3 ] || case "$held" in *,human,*) rc=0 ;; esac
  [ "$rc" != 0 ] || out="${out:+$out,}human"
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

# fleet_stop_wait <win> [transcript] — the Stop hook's one question (issue #1370):
# fleet_window_wait's reasons, after first backfilling a missing @loop from the
# tail of this session's own transcript (fleet_loop_mark.py backfill) — a session
# whose wakeup was scheduled before the PostToolUse hook was installed. Only when
# the window has no @loop, no live mod heartbeat (the mod writes @loop itself) and
# the transcript's last FLEET_LOOP_BACKFILL_BYTES even mention a Loop tool; bounded
# by a 5s timebox, so a Stop is never held up by it.
fleet_stop_wait() {
  local t="${1:-}" tp="${2:-}" bin n="${FLEET_LOOP_BACKFILL_BYTES:-262144}"
  [ -n "$t" ] || return 1
  case "$n" in ''|*[!0-9]*) n=262144 ;; esac
  bin="${_FLEET_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)}"
  if [ -n "$tp" ] && [ -f "$tp" ] \
     && [ -z "$(tmux display-message -p -t "$t" '#{@loop}' 2>/dev/null)" ] \
     && ! fleet_mod_alive "$t" \
     && tail -c "$n" "$tp" 2>/dev/null | grep -qE '"(ScheduleWakeup|CronCreate)"'; then
    fleet_timebox 5 python3 "$bin/fleet_loop_mark.py" backfill "$t" --transcript "$tp" \
      --max-bytes "$n" >/dev/null 2>&1 </dev/null
  fi
  fleet_window_wait '' "$t"
}

# fleet_window_reeval <session> <win> [dry] — ask an IDLE window the Stop hook's
# question again, now (issue #1376). The Stop hook decides `looping` + @claude_wait
# once, at the edge; a background job that ends, or a window with an old
# children-only reason stays as that edge left it until its next
# Stop. This re-asks fleet_window_wait and rewrites ONLY the two things the Stop
# decision owns: `done` ↔ `looping` and @claude_wait. It never touches
# working/needs, or a `looping` with no
# @claude_wait (the classifier's screen read of a loop — not a reason it can
# re-ask); it never backfills @loop (fleet_loop_mark.py sweep does) and leaves
# @claude_state_ts alone — nothing ran in the pane. The write re-checks the state
# server-side, so a prompt that lands between the read and the write wins.
# Prints `<old>[ (<wait>)] -> <new>[ (<wait>)]` and exits 0 when it changed (or,
# with dry=1, would change); exits 1 otherwise.
fleet_window_reeval() {
  local sess="${1:-}" t="${2:-}" dry="${3:-}" raw st cw sp nw ns cmd
  [ -n "$t" ] || return 1
  [ -n "$sess" ] || sess=$(fleet_current_session)
  raw=$(_fleet_tmux "$sess" display-message -p -t "$t" \
          '#{@claude_state}|#{@claude_wait}|#{socket_path}' 2>/dev/null) || return 1
  st=${raw%%|*}; raw=${raw#*|}; cw=${raw%%|*}; sp=${raw#*|}
  case "$st" in
    'done') ;;
    looping) [ -n "$cw" ] || return 1 ;;
    *) return 1 ;;
  esac
  nw=$(fleet_window_wait "$sess" "$t" "$cw" 2>/dev/null) || nw=''
  # A native-probe agent (Codex) answers `bg` for a browser beneath an MCP service
  # until its turn is proven settled; this window is idle, so ask with that proof
  # (the reap form) before keeping it looping — never on a Stop, which is too early.
  case ",$nw," in
    *,bg,*) if [ "$(fleet_agent_get "$(fleet_agent_or_default \
                 "$(_fleet_tmux "$sess" display-message -p -t "$t" '#{@cc_agent}' 2>/dev/null)" 2>/dev/null)" \
                 bg_probe 2>/dev/null)" = native ] && ! fleet_window_bg_busy "$sess" "$t" '' 1; then
              nw=$(printf '%s' ",$nw," | sed 's/,bg,/,/; s/^,//; s/,$//')
            fi ;;
  esac
  if [ -n "$nw" ]; then ns=looping; else ns='done'; fi
  [ "$ns" = "$st" ] && [ "$nw" = "$cw" ] && return 1
  printf '%s%s -> %s%s\n' "$st" "${cw:+ ($cw)}" "$ns" "${nw:+ ($nw)}"
  [ "$dry" = 1 ] && return 0
  if [ -n "$nw" ]; then cmd="set-option -w -t $t @claude_wait $nw"
  else cmd="set-option -wu -t $t @claude_wait"; fi
  _fleet_tmux "$sess" if-shell -F -t "$t" "#{==:#{@claude_state},$st}" \
    "set-option -w -t $t @claude_state $ns ; $cmd" 2>/dev/null || return 1
  [ "$(_fleet_tmux "$sess" display-message -p -t "$t" '#{@claude_state}' 2>/dev/null)" = "$ns" ] || return 1
  # Wake the spinner (issue #887), the same marker the Stop hook touches.
  [ -n "$sp" ] && : > "$sp.dirty" 2>/dev/null
  fleet_hub_nudge   # …and the hub (issue #1481)
  # A task session whose stale wait cleared has ended its turn after all: its
  # dispatcher hears it now, as from a Stop that wrote `done` (task T9AQ).
  if [ "$ns" = 'done' ] && [ -f "${BASH_SOURCE[0]%/*}/fleet_task_notify.py" ]; then
    ( python3 "${BASH_SOURCE[0]%/*}/fleet_task_notify.py" turn --pane "$t" --state "done" ${sp:+--socket "$sp"} \
        </dev/null >/dev/null 2>&1 & )
  fi
  return 0
}

# fleet_pr_merge_state <repo> <pr> — what GitHub says a PR's merge state IS, for a
# child about to report MERGED (issue #1247). Prints one token:
#   merged   .merged is true — the only token that makes a MERGED report true
#   armed    open, auto-merge armed — checks still running, NOT landed yet
#   open     open, nothing armed
#   closed   closed without merging
#   unknown  gh missing / failed / timed out — undetermined, never "merged"
# REST (the core budget), not GraphQL: a GraphQL-exhausted account still answers.
# [<branch>] (issue #3601): when GitHub cannot answer — no PR, gh missing or failing,
# or a repo with no GitHub at all (FLEET_FORGE=none: gh is never run) — git does:
# fleet_landed finds the branch's work on the base ⇒ merged; not there ⇒ open for a
# repo with no GitHub (unknown on GitHub); the remote unreachable ⇒ unknown. No branch ⇒ the answers above, byte for byte.
fleet_pr_merge_state() {
  local repo="${1:-}" n="${2//[^0-9]/}" br="${3:-}" raw st=unknown forge=github s
  case "$repo" in ?*/?*) ;; *) printf 'unknown\n'; return 0 ;; esac
  if [ -n "$br" ]; then
    for s in ${FLEET_SESSION:-} $(fleet_each_conf | cut -f1); do
      fleet_repo_hosted "$s" "$repo" && { forge=$(fleet_repo_forge "$repo" "$s"); break; }
    done
  fi
  if [ -n "$n" ] && [ "$forge" != none ] && command -v gh >/dev/null 2>&1; then
    raw=$(fleet_timebox 10 gh api "repos/$repo/pulls/$n" \
            --jq '"\(.merged) \(.state) \(.auto_merge != null)"' 2>/dev/null)
    case "$raw" in
      'true '*)          st=merged ;;
      'false open true') st=armed ;;
      'false open '*)    st=open ;;
      'false closed '*)  st=closed ;;
    esac
  fi
  if [ "$st" = unknown ] && [ -n "$br" ]; then
    fleet_landed "$repo" "$br" >/dev/null
    # git's `open` can only stand for a repo with no GitHub: on GitHub a squash
    # merge followed by one more commit still reads open here, so it stays unknown
    case $? in 0) st=merged ;; 1) [ "$forge" = none ] && st=open ;; esac
  fi
  printf '%s\n' "$st"
}

# fleet_cc_session_json <pid> — path of the registry record for a Claude pid.
fleet_cc_session_json() { local f="$FLEET_CC_SESSIONS_DIR/$1.json"; [ -f "$f" ] && printf '%s' "$f"; }
# fleet_cc_session_field <pid> <field> — one string field off the registry record.
fleet_cc_session_field() {
  local f; f=$(fleet_cc_session_json "$1") || return 1
  sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" "$f" | head -n1
}
# fleet_cc_session_id <pid> — the session id (transcript uuid) the pid runs.
fleet_cc_session_id() { fleet_cc_session_field "$1" sessionId; }
# fleet_cc_peer_sock <pid> — the inbox socket path (registry value, else the default).
fleet_cc_peer_sock() { local s; s=$(fleet_cc_session_field "$1" messagingSocketPath); printf '%s' "${s:-/tmp/cc-socks/$1.sock}"; }
# fleet_cc_peer_token <pid> — the peer token off <pid>.<sha>.key (exit 1 = none).
fleet_cc_peer_token() {
  local f
  for f in "$FLEET_CC_SESSIONS_DIR/$1".*.key; do
    [ -f "$f" ] || continue
    sed -n 's/.*"peerToken"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$f" | head -n1
    return 0
  done
  return 1
}
# fleet_cc_pid_for_session <session-uuid> — the registry pid running that session.
fleet_cc_pid_for_session() {
  local f
  for f in "$FLEET_CC_SESSIONS_DIR"/*.json; do
    [ -f "$f" ] || continue
    grep -q "\"sessionId\"[[:space:]]*:[[:space:]]*\"$1\"" "$f" 2>/dev/null || continue
    f=${f##*/}; printf '%s' "${f%.json}"; return 0
  done
  return 1
}

# fleet_same_window <marker-file> <epoch> — 0 iff the marker file holds an epoch
# within 15 minutes of <epoch>, i.e. the same reset window (issue #513's once-per-
# window quota episodes). Tolerant, not exact: ccquota's resets_at jitters by a
# second or so between polls (…599 vs …600), and an exact compare re-armed the
# episode every tick — the 70% warning reached one session seven times. A missing
# or non-numeric marker is "not the same window".
fleet_same_window() {
  local m d; m=$(cat "$1" 2>/dev/null); case "$m" in ''|*[!0-9]*) return 1;; esac
  case "$2" in ''|*[!0-9]*) return 1;; esac
  d=$(( m - $2 )); [ "$d" -lt 0 ] && d=$(( -d )); [ "$d" -le 900 ]
}

# fleet_sha12 — stdin → first 12 hex of its sha256 (shasum on macOS, sha256sum on Linux).
fleet_sha12() { if command -v shasum >/dev/null 2>&1; then shasum -a 256 | cut -c1-12; else sha256sum | cut -c1-12; fi; }
# fleet_claude_token_sha <pid> — sha12 of CLAUDE_CODE_OAUTH_TOKEN in the process's
# environment; exit 1 when it carries none (ambient Keychain login). This is the
# TRUTH about which pool account a running session spends (issue #511) — a
# `claude` bakes the token in at launch and cannot change it. macOS: `ps -E`;
# Linux: /proc/<pid>/environ (own-uid processes only, which is all the fleet has).
# FLEET_TOKEN_PROBE=<cmd> is the selftest seam: `<cmd> <pid>` prints the token
# (macOS strips the environment of Apple-signed binaries — a selftest's perl fake
# — from `ps -E`, so a hermetic test cannot read it the production way).
fleet_claude_token_sha() {
  local pid="$1" tok="" env_words="" hubdir=""
  if [ -n "${FLEET_TOKEN_PROBE:-}" ]; then
    tok=$("$FLEET_TOKEN_PROBE" "$pid" 2>/dev/null | head -n1)
  elif [ -r "/proc/$pid/environ" ]; then
    tok=$(tr '\0' '\n' < "/proc/$pid/environ" | sed -n 's/^CLAUDE_CODE_OAUTH_TOKEN=//p' | head -n1)
  else
    env_words=$(ps -E -ww -o command= -p "$pid" 2>/dev/null | tr ' ' '\n')
    tok=$(printf '%s\n' "$env_words" | sed -n 's/^CLAUDE_CODE_OAUTH_TOKEN=//p' | head -n1)
  fi
  # A hub-managed account (#1415) carries no token in its environment, only the
  # directory of its short-lived one: <accounts>/<label>.hub. Its pool file holds
  # `hub:<label>`, so that string is the "token" the shas are compared on.
  if [ -z "$tok" ] && [ -z "${FLEET_TOKEN_PROBE:-}" ]; then
    if [ -r "/proc/$pid/environ" ]; then
      env_words=$(tr '\0' '\n' < "/proc/$pid/environ")
    fi
    hubdir=$(printf '%s\n' "${env_words:-}" | sed -n 's/^CLAUDE_SECURESTORAGE_CONFIG_DIR=//p' | head -n1)
    case "$hubdir" in */*.hub) hubdir=${hubdir##*/}; tok="hub:${hubdir%.hub}" ;; esac
  fi
  [ -n "$tok" ] || return 1
  printf '%s' "$tok" | fleet_sha12
}

# fleet_peer_send <pid> <text> [from-name] — deliver <text> to a running Claude
# session as a cross-session message: the SendMessage tool's LOCAL channel. An
# auth frame with the session's peer token, then a user frame, newline-delimited
# JSON over its inbox socket. The session sees it as a message from another
# session on its next turn (queued while it is busy). This is the sanctioned way
# for fleet tooling to talk to a live session — NOT tmux send-keys into its
# prompt (#437: bracketed paste eats the Enter, and a keystroke lands in whatever
# the TUI is showing).
#
# The body rides the CLI's own canonical envelope, `<cross-session-message
# from-name="…" from-mode="…">`, because of the recipient's inbound policy: a
# session running bypassPermissions HOLDS a peer message whose sender did not
# attest its permission mode (a blocking approve/deny dialog in the pane —
# exactly the stall this tooling exists to prevent), and a "prompting" sender
# into a bypass session is a mode mismatch (also held). Fleet sessions run
# bypassPermissions (settings.json defaultMode), so the envelope attests
# FLEET_PEER_MODE (default bypass); an operator whose sessions prompt sets it to
# `prompting`. The envelope must be byte-canonical (attribute order fixed:
# from, from-session, hop-chain, from-name, from-mode; the receiver re-serializes
# and compares) — do not reorder or pad it. [from-name] must not contain " < > or
# a newline. python3 writes the socket (pure bash has no unix-socket client);
# `nc -U` is the fallback. Exit 0 iff the frame was written.
fleet_peer_send() {
  local pid="$1" text="$2" from="${3:-fleet}" tok sock
  tok=$(fleet_cc_peer_token "$pid") || return 1
  [ -n "$tok" ] || return 1
  sock=$(fleet_cc_peer_sock "$pid")
  [ -S "$sock" ] || return 1
  from=$(printf '%s' "$from" | tr -d '"<>\n\r'); [ -n "$from" ] || from=fleet
  text="<cross-session-message from-name=\"$from\" from-mode=\"${FLEET_PEER_MODE:-bypass}\">"$'\n'"$text"$'\n'"</cross-session-message>"
  if command -v python3 >/dev/null 2>&1; then
    FPS_TOK="$tok" FPS_TEXT="$text" FPS_SOCK="$sock" python3 - <<'PY'
import json, os, socket, sys, time
frame = (json.dumps({"type": "auth", "token": os.environ["FPS_TOK"]}) + "\n"
         + json.dumps({"type": "user", "message": {"role": "user", "content": os.environ["FPS_TEXT"]}}) + "\n")
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.settimeout(5)
try:
    s.connect(os.environ["FPS_SOCK"]); s.sendall(frame.encode())
    time.sleep(0.2)                      # let the server read before the FIN (as the CLI does)
except OSError as e:
    print("fleet_peer_send: %s" % e, file=sys.stderr); sys.exit(1)
finally:
    s.close()
PY
  elif command -v nc >/dev/null 2>&1; then
    local esc
    # minimal JSON string escaping: backslash, quote, tab, newline
    esc=$(printf '%s' "$text" | sed 's/\\/\\\\/g; s/"/\\"/g; s/\t/\\t/g' | awk 'NR>1{printf "\\n"} {printf "%s", $0}')
    { printf '{"type":"auth","token":"%s"}\n' "$tok"
      printf '{"type":"user","message":{"role":"user","content":"%s"}}\n' "$esc"
      sleep 0.2; } | nc -U "$sock" 2>/dev/null
  else
    return 1
  fi
}

# fleet_agent_deliver <window|pane> <socket> <text> [from-name] [delivery-id] — THE one road a
# message takes into a live session of ANY agent (T626, EPIC T580 C6): a child
# report, a peer message, the peer queue's replay, a digest. What is common is
# written here once — the journaled route of a window whose Stop hook left
# @sleep_evidence (fleet_worker_life.py deliver), one outcome code, the note — and
# only «how it is put in» comes from the adapter table's `deliver` column:
#   inbox  the Claude under the pane, over its peer inbox (fleet_peer_send)
#   queue  the window's app-server thread (fleet-codex-session.py send), HELD while
#          the window has not followed a /clear (T540)
# Returns 0 handed over · $FLEET_DELIVER_HELD (3) held — nobody there to take it
# now, the caller queues it for the window's identity · 1 refused. Sets
# FLEET_DELIVER_NOTE: who took it (`pid <n>` / `codex <thread>` / `<win> via
# delivery`), else why not — so call it bare, never in $( ).
_fad_tm() { if [ -n "$1" ]; then _fad_s=$1; shift; tmux -L "$_fad_s" "$@"; else shift; tmux "$@"; fi; }

# Until relocation can carry a matching exit proof, the legacy move/transfer
# roads must not detach a controlled session from its persistent execution fence.
# This does not restrict the person's stop action or an unbound legacy session.
fleet_task_relocation_allowed() {
  local fid="${1:-}" marker="${2:-}" snapshot lib="${_FLEET_LIB_DIR:-}"
  local control_db="${FLEET_CONF_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/claude-fleet}/control/state.sqlite3"
  [ -n "$marker" ] || [ -f "$control_db" ] || return 0
  if [ -z "$marker" ] && ! fleet_is_fid "$fid"; then return 0; fi
  snapshot=$(python3 "$lib/fleet_task_execution.py" check-session --session-fid "$fid" \
    ${marker:+--expected "$marker"}) || return 1
  if [ "$snapshot" != null ]; then
    printf 'fleet: this task requires execution exit confirmation before move or agent transfer; its current session is retained\n' >&2
    return 1
  fi
}

# shellcheck disable=SC2034  # FLEET_DELIVER_NOTE is read by the caller
fleet_agent_deliver() {
  local tgt="${1:-}" sock="${2:-}" text="${3:-}" from="${4:-fleet}" agent ev pid out rc sess
  local delivery="${5:-}" fid parked seed why gate_root
  local held="${FLEET_DELIVER_HELD:-3}" lib="${_FLEET_LIB_DIR:-}"
  FLEET_DELIVER_NOTE=""
  [ -n "$tgt" ] || { FLEET_DELIVER_NOTE="no target"; return 1; }
  # HHV0/C1 parking is a retained window, not a missing agent. Wake by identity
  # before the inbox/PID road. A receipt directory is checked even after wake:
  # the original request may have timed out while the wrapper owned its seed.
  fid=$(_fad_tm "$sock" display-message -p -t "$tgt" '#{@fleet_id}' 2>/dev/null)
  parked=$(_fad_tm "$sock" display-message -p -t "$tgt" '#{@parked}#{@park_held}#{@park_start}' 2>/dev/null)
  gate_root="${FLEET_GATE_DIR:-${FLEET_CONF_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/claude-fleet}/session-gate}"
  if fleet_is_fid "$fid" && { [ -n "$parked" ] || {
      [ -n "$delivery" ] && [ -d "$gate_root/$fid" ] &&
      python3 "$lib/fleet_session_gate.py" wake-known --fid "$fid" --delivery "$delivery"; }; }; then
    seed=$(mktemp "${TMPDIR:-/tmp}/fleet-deliver.XXXXXX") || { FLEET_DELIVER_NOTE="cannot preserve wake words"; return "$held"; }
    if ! printf '%s' "$text" > "$seed"; then
      rm -f "$seed"; FLEET_DELIVER_NOTE="cannot preserve wake words"; return "$held"
    fi
    why=消息; [ "$from" != fleet-report ] || why=回报
    out=$(fleet_park_wake "$fid" --why "$why" --seed-file "$seed" ${delivery:+--delivery "$delivery"} 2>/dev/null); rc=$?
    rm -f "$seed"
    if [ "$rc" = 0 ]; then
      rc=$(printf '%s' "$out" | python3 -c 'import json,sys
r=json.load(sys.stdin)
print(4 if r.get("ok") and r.get("already") else 0 if r.get("ok") else 3)' 2>/dev/null)
    else rc=3; fi
    case "$rc" in
      0) FLEET_DELIVER_NOTE="$tgt via park wake"; return 0 ;;
      4) ;; # another wake won before us; this message still needs its own turn
      *) FLEET_DELIVER_NOTE="wake pending for $tgt"; return "$held" ;;
    esac
  fi
  if fleet_is_fid "$fid"; then
    out=$(printf '%s' "$text" | python3 "$lib/fleet_session_gate.py" legacy-deliver --fid "$fid" \
      --sender "$from" ${delivery:+--delivery "$delivery"} 2>/dev/null); rc=$?
    FLEET_DELIVER_NOTE="${out:-message admission unavailable}"
    [ "$rc" = 0 ] && return 0
    return "$held"
  fi
  _fleet_agent_deliver_native "$tgt" "$sock" "$text" "$from"
}

# Kept for pre-gate clients: only the surrounding identity admission changed.
# shellcheck disable=SC2034  # FLEET_DELIVER_NOTE is the caller's output
_fleet_agent_deliver_native() {
  local tgt="$1" sock="$2" text="$3" from="$4" agent ev pid out rc sess
  local held="${FLEET_DELIVER_HELD:-3}" lib="${_FLEET_LIB_DIR:-}"
  ev=$(_fad_tm "$sock" display-message -p -t "$tgt" '#{@sleep_evidence}' 2>/dev/null)
  if [ -n "$ev" ] && [ -f "$lib/fleet_worker_life.py" ]; then
    sess=$(_fad_tm "$sock" display-message -p -t "$tgt" "$FLEET_SESSION_FMT" 2>/dev/null)
    out=$(printf '%s' "$text" | FLEET_REPORT_FROM="$from" python3 "$lib/fleet_worker_life.py" deliver --session "$sess" "$tgt" 2>&1 >/dev/null); rc=$?
    if [ "$rc" -eq 0 ]; then FLEET_DELIVER_NOTE="$tgt via delivery"; return 0; fi
    out=${out#fleet-sleep: }; FLEET_DELIVER_NOTE="${out#held: }"
    [ -n "$out" ] || FLEET_DELIVER_NOTE="delivery to $tgt failed (exit $rc)"
    [ "$rc" -eq "$held" ] && return "$held"
    return 1
  fi
  agent=$(fleet_agent_or_default "$(_fad_tm "$sock" display-message -p -t "$tgt" '#{@cc_agent}' 2>/dev/null)" 2>/dev/null)
  case "$(fleet_agent_get "$agent" deliver 2>/dev/null)" in
    queue)
      out=$(printf '%s' "$text" | python3 "$lib/fleet-codex-session.py" send --pane "$tgt" --socket "$sock" 2>&1); rc=$?
      case "$rc" in
        0) FLEET_DELIVER_NOTE="codex ${out##* }"; return 0 ;;
        "$held"|4)   # 4: the held code before T626 — compat-1v: 下一批删
          out=${out#fleet-codex-session: }; FLEET_DELIVER_NOTE=${out#held, not delivered: }; return "$held" ;;
      esac
      FLEET_DELIVER_NOTE="${out:-Codex queue to $tgt failed (exit $rc)}"; return 1 ;;
    *)
      pid=$(fleet_pane_claude_pid "$tgt" "$sock" 2>/dev/null)
      [ -n "$pid" ] || { FLEET_DELIVER_NOTE="no live Claude session for '$tgt'"; return "$held"; }
      if fleet_peer_send "$pid" "$text" "$from"; then FLEET_DELIVER_NOTE="pid $pid"; return 0; fi
      FLEET_DELIVER_NOTE="pid $pid has no reachable inbox (not a registered session, or no key/socket)"
      return "$held" ;;
  esac
}

# ============================================================================
# --- per-fleet window handles: `@wid` (issue #566) --------------------------
# ============================================================================
# A window's tmux `window_id` (`@382`) is NOT a name the operator can use: it is
# re-minted every time the window is re-created, and that happens constantly —
# `fleet-migrate.sh` re-created 21 windows in one night, and every
# `dash-restore-session.sh` / warm-pool claim mints another. So the fleet stamps
# its own SHORT handle on each window: `@wid` = letter + digit, `a1`…`z9` (234),
# lowercase and digit-1-up so nothing reads as `0`/`O` or `1`/`l` on a soft
# keyboard. It is rendered in the dash's leftmost `id` column and accepted
# wherever a window target is (`fleet_wid_target`), so "reap a1" / "migrate b3"
# are things the operator can actually type.
#
# SCOPE: unique among the LIVE windows on this fleet's socket — that is all the
# operator asked for. A handle is REUSED once its window is gone, which is what
# keeps it two characters forever instead of growing. Durable identity for the
# history ledger stays the session/transcript id; `@wid` never appears there.
#
# ALLOCATION IS STATELESS — derived from tmux, never from a counter file. To
# allocate: read `@wid` off every window on the socket and take the lowest unused.
# Nothing to corrupt, self-healing after any crash, and correct across
# fleet-up/fleet-down. A short mkdir-lock in the fleet's state dir serialises
# concurrent spawns; on lock timeout the caller FAILS OPEN (no handle) and the
# dash's render-time backfill assigns one on the next tick.
FLEET_WID_ALPHA=abcdefghijklmnopqrstuvwxyz
FLEET_WID_DIGITS=123456789

# fleet_wid_valid <handle> — 0 iff it is a well-formed handle. The sets are spelled
# out rather than written `[a-z][1-9]`: a RANGE in a glob follows the locale's
# collation, and under en_US.UTF-8 `[a-z]` happily matches `A` — which would let
# `A1` through as a handle and, worse, let fleet_wid_target shadow a window
# legitimately named `A1`.
fleet_wid_valid() {
  case "${1:-}" in
    [abcdefghijklmnopqrstuvwxyz][123456789]) return 0 ;;
    *) return 1 ;;
  esac
}

# fleet_wid_next <taken> — the lowest handle NOT in <taken> (whitespace/newline
# separated). Pure bash, no forks, no tmux: this is the allocator's whole policy,
# so bin/dash-wid-selftest.sh can pin it without a server. Exit 1 = all 234 taken.
# (POSIX `while` loops, not `for (( … ))`: fleet-lib.sh must PARSE under a strict
# /bin/sh — the conf sources it under `sh` for the ⌂ hub tap, and a C-style for is
# a syntax error in dash, which would leave every later function undefined. That
# is the #414 class, and bin/portability-selftest.sh is its net.)
fleet_wid_next() {
  local taken=" ${1//$'\n'/ } " i=0 j h la ld
  la=${#FLEET_WID_ALPHA}; ld=${#FLEET_WID_DIGITS}
  while [ "$i" -lt "$la" ]; do
    j=0
    while [ "$j" -lt "$ld" ]; do
      h="${FLEET_WID_ALPHA:$i:1}${FLEET_WID_DIGITS:$j:1}"
      case "$taken" in
        *" $h "*) : ;;
        *) printf '%s' "$h"; return 0 ;;
      esac
      j=$((j + 1))
    done
    i=$((i + 1))
  done
  return 1
}

# fleet_wid_taken <handle> <taken> — 0 iff <handle> appears in the list. Pure.
fleet_wid_taken() {
  case " ${2//$'\n'/ } " in *" $1 "*) return 0;; *) return 1;; esac
}

# fleet_wid_used [socket] — every handle stamped on the socket, one per line
# (blank lines for unstamped windows are harmless — fleet_wid_next ignores them).
# `-a`: the scope is the SERVER.
fleet_wid_used() {
  if [ -n "${1:-}" ]; then fleet_lw '#{@wid}' tmux -L "$1"
  else                     fleet_lw '#{@wid}'; fi
}

# fleet_wid_get <window-target> [socket] — the handle stamped on that window ('').
fleet_wid_get() {
  if [ -n "${2:-}" ]; then tmux -L "$2" display-message -p -t "$1" '#{@wid}' 2>/dev/null
  else                     tmux display-message -p -t "$1" '#{@wid}' 2>/dev/null; fi
}

# fleet_wid_sess [socket] — the fleet whose state dir holds the allocation lock.
# The socket LABEL is the session name (fleet_socket is identity), so a socket is
# already the answer; with none, ask the caller's own server.
fleet_wid_sess() {
  local s="${1:-}"
  [ -n "$s" ] || s=$(tmux display-message -p "$FLEET_SESSION_FMT" 2>/dev/null)
  printf '%s' "$s"
}

# fleet_wid_lock <dir> / fleet_wid_unlock <dir> — mkdir-lock (portable; macOS has
# no flock). A lock whose holder pid is gone is STOLEN, so a crash mid-allocation
# cannot wedge handle assignment forever. ~2s ceiling, then exit 1 = fail open.
fleet_wid_lock() {
  local d="$1" i=0 p alive
  mkdir -p "${d%/*}" 2>/dev/null
  while [ "$i" -lt 40 ]; do
    if mkdir "$d" 2>/dev/null; then printf '%s' "$$" > "$d/pid" 2>/dev/null; return 0; fi
    i=$((i + 1))
    # No pid file yet = a holder mid-mkdir; give it a few ticks before stealing.
    p=$(cat "$d/pid" 2>/dev/null); alive=1
    case "$p" in
      ''|*[!0-9]*) [ "$i" -ge 5 ] && alive=0 ;;
      *)           kill -0 "$p" 2>/dev/null || alive=0 ;;
    esac
    if [ "$alive" = 0 ]; then rm -rf "$d" 2>/dev/null; else sleep 0.05; fi
  done
  return 1
}
fleet_wid_unlock() { rm -rf "$1" 2>/dev/null; return 0; }

# fleet_wid_stamp <window-target> [socket] [wanted] — THE allocator. Prints the
# window's handle, assigning the lowest free one when it has none. Idempotent: a
# window that already carries a handle keeps it (so the dash's backfill is a
# no-op after the first tick, and a double-stamped spawn is harmless).
#
# <wanted> is the RE-STAMP path (fleet-migrate.sh closes a window and opens a new
# one for the same session): keep that handle if it is still free, else take the
# next one rather than letting two windows answer to `b3`.
#
# Exit 1 + no output = no handle this time (lock timeout, or all 234 in use) —
# deliberately non-fatal for every caller: a spawn proceeds without one and the
# dash backfills it on the next repaint.
fleet_wid_stamp() {
  local win="$1" sock="${2:-}" want="${3:-}" cur used lk
  cur=$(fleet_wid_get "$win" "$sock")
  [ -n "$cur" ] && { printf '%s' "$cur"; return 0; }
  lk="$(fleet_state_dir "$(fleet_wid_sess "$sock")")/wid.lock"
  fleet_wid_lock "$lk" || return 1
  cur=$(fleet_wid_get "$win" "$sock")        # re-read UNDER the lock
  if [ -z "$cur" ]; then
    used=$(fleet_wid_used "$sock")
    cur=''
    if [ -n "$want" ] && fleet_wid_valid "$want" && ! fleet_wid_taken "$want" "$used"; then
      cur=$want
    else
      cur=$(fleet_wid_next "$used") || cur=''
    fi
    if [ -n "$cur" ]; then
      if [ -n "$sock" ]; then tmux -L "$sock" set-window-option -t "$win" @wid "$cur" 2>/dev/null
      else                    tmux set-window-option -t "$win" @wid "$cur" 2>/dev/null; fi
    fi
  fi
  fleet_wid_unlock "$lk"
  [ -n "$cur" ] || return 1
  printf '%s' "$cur"
}

# fleet_wid_resolve <handle> [socket] — handle → `window_id` (`@382`). Empty +
# exit 1 when no live window carries it. Space-separated -F, never a control byte:
# tmux ≤3.4 vis-escapes 0x1f/0x09 in format output (the `\037` trap from #208).
fleet_wid_resolve() {
  local h="${1:-}" sock="${2:-}" w v
  fleet_wid_valid "$h" || return 1
  while read -r w v; do
    [ -n "$w" ] || continue
    if [ "$v" = "$h" ]; then printf '%s' "$w"; return 0; fi
  done <<EOF
$(if [ -n "$sock" ]; then fleet_lw '#{window_id} #{@wid}' tmux -L "$sock"
  else                    fleet_lw '#{window_id} #{@wid}'; fi)
EOF
  return 1
}

# fleet_wid_target <target> [socket] — the window-target normaliser every
# target-taking script runs its argument through. A handle resolves to its
# `window_id`; ANYTHING else (an `@id`, an index, `sess:idx`, a window name) is
# passed back untouched, so every form that works today keeps working. Handles
# win the tie by design — a window merely NAMED `a1` is addressable by index.
# A well-formed handle NO live window carries is refused (nothing printed, rc 1,
# one stderr line; issue #1537 ⑤): passed through, tmux would read `a1` as a
# window NAME — prefix-matched — and the reap / migrate / rename would land on a
# stranger. Callers must check the rc: an empty target is `-t ""`, the current
# window.
fleet_wid_target() {
  local t="${1:-}" sock="${2:-}" w
  if fleet_wid_valid "$t"; then
    w=$(fleet_wid_resolve "$t" "$sock") && [ -n "$w" ] && { printf '%s' "$w"; return 0; }
    printf 'fleet: no live window carries handle %s\n' "$t" >&2
    return 1
  fi
  printf '%s' "$t"
}

# --- fleet commands: bare vs. plugin-namespaced (issue #611) ------------------
# The fleet's slash commands reach a session by ONE of two install paths:
#
#   copy install   `commands/*.md` → ~/.claude/commands/   → typed `/fleet-handoff`
#   plugin install fleet@claude-fleet via /plugin          → typed `/fleet:fleet-handoff`
#
# Claude Code NAMESPACES every plugin-provided command as `/<plugin>:<command>`
# (that is why the built-ins show up as `superpowers:brainstorming`,
# `frontend-design:frontend-design`, …). A bare `/fleet-handoff` therefore does NOT
# resolve in a plugin-only install — and the spawn seed is exactly that bare slash
# (bin/dash-issue-session.sh, issue #299), so every spawn would land on an
# unexpanded literal. `fleet_cmd` is the one place that knows which form to type.
#
# Resolution order, cheapest first — a filesystem probe, no `claude` round-trip:
#   1. FLEET_CMD_PREFIX set   → honour it verbatim ('' = bare; 'fleet' = /fleet:…)
#   2. ~/.claude/commands/<name>.md exists → BARE. The copy install wins because
#      it is what every pre-#611 fleet has, and a bare command still resolves when
#      BOTH are installed (they coexist — different invocation paths).
#   3. the plugin ships <name>.md in its cache → `/<plugin>:<name>`
#   4. neither → BARE (unchanged behaviour; a missing command is the operator's
#      problem to see, not something to paper over with a wrong prefix)
FLEET_PLUGIN_NAME="${FLEET_PLUGIN_NAME:-fleet}"

# fleet_plugin_installed [<file>] — 0 when the fleet plugin is installed, and (with
# <file>) ships that path. Probes the plugin cache directly: `claude plugin list`
# costs a node startup and this runs on the spawn path.
fleet_plugin_installed() {
  local want="${1:-}" cdir base d
  cdir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
  base="$cdir/plugins/cache"   # release-tree-ok: the login's Claude Code plugin cache, not the repo's plugins/
  [ -d "$base" ] || return 1
  # cache/<marketplace>/<plugin>/<version>/ — the version dir moves on every
  # update, so glob it rather than remembering one.
  for d in "$base"/*/"$FLEET_PLUGIN_NAME"/*/; do
    [ -d "$d" ] || continue
    [ -n "$want" ] && { [ -e "$d$want" ] || continue; }
    return 0
  done
  return 1
}

# fleet_cmd <name> [<args…>] — the slash command to TYPE for fleet command <name>.
# Echoes it with any args appended, so a caller can seed it verbatim.
fleet_cmd() {
  local name="${1:-}" pfx
  [ -n "$name" ] || return 1
  shift
  if [ -n "${FLEET_CMD_PREFIX+x}" ]; then
    pfx="$FLEET_CMD_PREFIX"
  elif [ -f "${CLAUDE_COMMANDS_DIR:-$HOME/.claude/commands}/$name.md" ]; then
    pfx=''
  elif fleet_plugin_installed "commands/$name.md"; then
    pfx="$FLEET_PLUGIN_NAME"
  else
    pfx=''
  fi
  printf '/%s%s' "${pfx:+$pfx:}" "$name"
  [ "$#" -gt 0 ] && printf ' %s' "$*"
  return 0
}

# ------------------------------------------------------------ heavy queue (#1295)
# Defaults for bin/fleet-heavy.sh (the machine-wide heavy-job semaphore) and the
# hooks/bash-guard.py rail that prefixes it onto matching Bash statements. The hook
# is python and cannot source this file, so it carries the same regex literal;
# fleet-heavy-selftest.sh holds the two in lockstep. The regex is a PYTHON `re`,
# matched at a statement's command position (after VAR=val / `time` / `nohup` /
# `timeout N` prefixes). FLEET_HEAVY_RE in the global settings replaces it.
# shellcheck disable=SC2034  # read by bin/fleet-heavy.sh + its selftest
FLEET_HEAVY_SLOTS_DEFAULT=3
# shellcheck disable=SC2034
FLEET_HEAVY_WAIT_DEFAULT=1800
# shellcheck disable=SC2034
FLEET_HEAVY_RE_DEFAULT='git\b(?:\s+(?:-[Cc]\s+\S+|-\S+))*\s+push\b|(?:python3?\s+-m\s+)?pytest\b|npm\s+(?:run\s+)?test\b|(?:(?:npm\s+exec|npx|pnpm\s+(?:exec|dlx)|yarn\s+(?:exec|dlx))\s+(?:--\s+)?)?(?:\S*/)?(?:vitest|jest)\b|(?:(?:ba|z)?sh\s+)?(?:\S*/)?(?:run-selftests|local-prod-gate|pre-pr)\.sh\b'
# Matched BEFORE the heavy regex (issue #1313): a hit is a LIGHT test run — one
# file, one node (::), a -k / -t name filter, run-selftests.sh <name> — and is
# never queued. Still heavy: bare pytest, any xdist fan-out (-n/--dist/-p xdist),
# a glob or option to run-selftests.sh. FLEET_HEAVY_LIGHT_RE replaces it; `(?!)`
# turns the light list off. Mirrored in hooks/bash-guard.py (lockstep selftest).
# shellcheck disable=SC2034
FLEET_HEAVY_LIGHT_RE_DEFAULT='(?:python3?\s+-m\s+)?pytest\b(?!.*\s(?:-n|--numprocesses|--dist)(?![A-Za-z-])|.*\s-p\s*xdist\b)(?=.*\s(?:-k|\S*::|\S+\.py(?:\s|$)))|npm\s+(?:run\s+)?test\b(?=.*\s--\s(?:.*\s)?(?:-t\b|--testNamePattern\b|\S+\.[cm]?[jt]sx?(?:\s|$)))|(?:(?:ba|z)?sh\s+)?(?:\S*/)?run-selftests\.sh(?:\s+[A-Za-z][^\s*?\[<>&]*)+(?=\s*(?:\d*[<>&]|$))'

# fleet_heavy_dir — the MACHINE-level slot dir shared by every login (EPIC #1291
# convention 6): never under a $HOME. FLEET_HEAVY_DIR overrides (selftest seam).
fleet_heavy_dir() {
  if [ -n "${FLEET_HEAVY_DIR:-}" ]; then printf '%s\n' "$FLEET_HEAVY_DIR"
  elif [ "$(uname -s 2>/dev/null)" = Darwin ]; then printf '/Users/Shared/claude-fleet/heavy\n'
  else printf '/var/tmp/claude-fleet/heavy\n'
  fi
}

# --- where a recovery map lives (issue #1318) -------------------------------------
# fleet_recovery_map_path [<pane>] [<cwd>] — the file bin/precompact-hook.sh writes
# a session's recovery map to before a compaction, and the one
# bin/refocus-hook.sh reads back after it. A worker's or scratch's
# worktree ⇒ `<git-dir>/fleet-recovery-map.md` (per worktree, never committed — the
# #1269 rule, unchanged); a scratch with no git dir (opened in $HOME, a 2+ repo hub
# dir) ⇒ `$FLEET_CONF_DIR/fleets/<sess>/recovery/w<window-id>.md` — one file per
# window, keyed by tmux's window id (stable for the window's life; a reused id after
# a server restart just overwrites a stale map, which every save does anyway). The
# directory is NOT created here: the writer does that. Prints nothing and returns
# 1 when neither resolves (no git dir, no fleet session or window).
fleet_recovery_map_path() {
  local pane="${1:-${TMUX_PANE:-}}" cwd="${2:-}" gd sess wid
  [ -n "$cwd" ] || cwd=$(pwd -P 2>/dev/null)
  gd=$(git -C "$cwd" rev-parse --absolute-git-dir 2>/dev/null)
  if [ -n "$gd" ]; then printf '%s/fleet-recovery-map.md\n' "$gd"; return 0; fi
  [ -n "$pane" ] || return 1
  sess=$(tmux display-message -p -t "$pane" "$FLEET_SESSION_FMT" 2>/dev/null)
  wid=$(tmux display-message -p -t "$pane" '#{window_id}' 2>/dev/null | tr -cd '0-9')
  [ -n "$sess" ] && [ -n "$wid" ] || return 1
  printf '%s/fleets/%s/recovery/w%s.md\n' "$FLEET_CONF_DIR" "$sess" "$wid"
}
