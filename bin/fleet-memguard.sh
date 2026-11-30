#!/bin/bash
# fleet-memguard.sh — stop a session's command that is eating the machine's
# memory, within seconds; report a long-lived orphan holding memory the same day
# (issue #1292, EPIC #1291).
#
# WHY: 2026-10-03 the Mac mini froze and rebooted with every session on it. One
# inspection `git` went from nothing to ~40 GB in about two seconds; beside it,
# three headless-browser orphans had been holding ~50 GB for five days. Nothing
# in the fleet watched memory. The diskguard tick is 60s — that git was over in
# 2 — so this is its own KeepAlive daemon sampling every FLEET_MEM_INTERVAL (2s).
# A sample is ONE `ps` (fleet_proc_mem_rows, ~40ms); the pressure probe and any
# lsof run only when a row has already crossed a line.
#
# Three rules, every one scoped to OUR processes (fleet_proc_mem_rows' class:
# a command an agent or a fleet pane started, or an orphan whose cwd is a fleet
# anchor) — never the operator's own apps, never a machine-wide hunt:
#
#   A  spike   all THREE at once → kill (FLEET_MEM_SPIKE_ACTION, default kill):
#              ① RSS grew ≥ FLEET_MEM_SPIKE_GROW_MB (4096) within the last
#                FLEET_MEM_SPIKE_WINDOW seconds (10; a process younger than the
#                window grew from nothing);
#              ② the machine is already under pressure (fleet_mem_probe ≥ warn);
#              ③ it is not an agent (claude / codex — losing a session is the
#                outage this guards against, so a session is only ever RECORDED)
#                and not FLEET_MEM_EXEMPT_RE.
#              A build that grows slowly to 12 GB never meets ①; a fast spike on
#              a relaxed machine meets ① but not ② — both are recorded, not killed.
#   A' hard    a non-agent, non-exempt fleet process at ≥ FLEET_MEM_PROC_HARD_PCT
#              (50) % of physical memory → kill, whatever its growth or the
#              pressure (same ACTION knob).
#   B  orphan  PPID=1, cwd a fleet anchor, RSS > FLEET_MEM_ORPHAN_MB (2048), alive
#              > FLEET_MEM_ORPHAN_SECS (6h) → FLEET_MEM_ORPHAN_ACTION (default
#              report). Swept every FLEET_MEM_ORPHAN_EVERY (60s).
#   C  fat     at ≥ FLEET_CLAUDE_RSS_WARN_MB (4096), park eligible idle sessions
#              through the ordinary gate; refused/busy sessions keep the warning:
#              its window gets `@claude_mem_warn` (e.g. `4.3G`; dash `⚠ mem 4.3G`)
#              and FLEET_NOTIFY_CMD one message per process naming the window, with
#              the ready `fleet-peer-send.sh … /fleet-handoff` line that moves it to
#              a fresh session (issue #1297). NEVER a restart — the operator decides.
#              Cleared once it falls under 90% of the line (hysteresis, so a session
#              sitting on the line does not flicker). Same `ps` sample, judged every
#              FLEET_CLAUDE_RSS_EVERY (30s) — the tmux pane map is read only when a
#              session is over the line or a badge is up.
#   T  trial   a trial login's processes together at ≥ its memory share
#              (claude-fleet WACK C4): bin/fleet-trial-guard.py writes the lines,
#              <FLEET_TRIAL_DIR>/mem.tsv (uid · limit MB · login), from the hub's
#              fleet.trial.limits; this kills that login's largest process that is
#              not its agent (claude / codex), tmux or sshd, and appends the stop to
#              mem-events.tsv — the guard's next pass raises trial_runaway. No
#              mem.tsv (not a managed machine, no trial login) = no ps, nothing.
#
# A kill is SIGKILL to that ONE pid — not its group, not its session: the shell
# that ran it sees exit 137 and the session carries on. The pane's window gets
# `@mem_killed` (what was stopped, how big, when) for the dash, FLEET_NOTIFY_CMD
# gets one message, and diskguard/incident-mem-<ts>.log keeps the evidence.
# Every pid is notified ONCE, whatever happens to it next.
#
# Modes:
#   --daemon            the KeepAlive loop (com.claude-fleet.memguard)
#   --once [--dry-run]  one pass, printing every candidate and the action it gets
#                       (`--dry-run`: act on nothing, write nothing). A single pass
#                       has no history, so growth counts only for a process younger
#                       than the window. Also prints diskguard's CPU orphans, so the
#                       two watchdogs' views sit side by side.
#   --help
#
# Config (fleet.conf / fleet.settings; all optional):
#   FLEET_MEMGUARD            0 = the daemon idles (default 1)
#   FLEET_MEM_INTERVAL        seconds between samples        (default 2)
#   FLEET_MEM_SPIKE_GROW_MB   growth that counts as a spike  (default 4096)
#   FLEET_MEM_SPIKE_WINDOW    seconds the growth is measured over (default 10)
#   FLEET_MEM_SPIKE_ACTION    kill | report                  (default kill; rules A and A')
#   FLEET_MEM_PROC_HARD_PCT   % of physical memory for rule A' (default 50; 0 = off)
#   FLEET_MEM_EXEMPT_RE       ERE of argv never killed (recorded as exempt)
#   FLEET_MEM_ORPHAN_MB       orphan RSS floor               (default 2048)
#   FLEET_MEM_ORPHAN_SECS     orphan minimum age             (default 21600 = 6h)
#   FLEET_MEM_ORPHAN_ACTION   report | kill                  (default report)
#   FLEET_MEM_ORPHAN_EVERY    seconds between orphan sweeps  (default 60)
#   FLEET_MEM_KILLED_TTL      seconds the dash keeps `@mem_killed` (default 3600)
#   FLEET_CLAUDE_RSS_WARN_MB  one session's RSS that earns @claude_mem_warn (default 4096; 0 = off)
#   FLEET_CLAUDE_RSS_EVERY    seconds between those checks   (default 30)
#   FLEET_METRICS             0 = no 10s machine-metrics rows under pressure (default 1;
#                             the rows land beside diskguard's in machine/metrics-*.tsv, #1294)
#   FLEET_NOTIFY_CMD          notifier run as `$CMD "<markdown>"`
#   FLEET_TRIAL_DIR           the trial guard's dir (default <FLEET_NODE_STATE>/trial)
# Stubs (selftests): FLEET_MEM_PS_CMD, FLEET_MEM_PROBE_CMD, FLEET_MEM_TOTAL_MB,
# FLEET_MEM_TRIAL_PS_CMD (rule T's `uid pid rssKB comm` rows).
#
# What a pass costs: `--once` is what a managed machine's node daemon runs every
# 10 s, as root, and a pass that finds nothing was ~65 processes — two thirds of
# them `$(…)` subshells and pipeline stages that exec nothing. It reads the process
# table ONCE now and asks it its three questions (the candidates, the fat sessions,
# the old orphans) and the report's top five in one awk; the settings are set with
# no subshell. The rules are the same lines of awk and the actions the same code:
# only how the rows reach them changed. FLEET_MEM_FAST=0 runs every step the way
# it ran before (bin/fleet-memguard-fast-selftest.sh holds the two against each
# other: output, files, tmux options, signals).
set -uo pipefail
# its own directory with no process when $0 is already what `cd … && pwd` prints
# — absolute, no `//`, `/./`, `/../`: how the node daemon and launchd spell it
BIN=${0%/*}; case "$BIN/" in */./*|*/../*|*//*) BIN= ;; /*) [ -d "$BIN" ] || BIN= ;; *) BIN= ;; esac
[ -n "$BIN" ] || BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/fleet-job-lib.sh" || exit 1
fleet_job_guard memguard "$@"
# shellcheck source=/dev/null
[ -f "$BIN/../fleet.conf" ] && . "$BIN/../fleet.conf"
_fs="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}"; [ -f "$_fs/fleet.settings" ] && . "$_fs/fleet.settings"; [ -f "$_fs/fleet.conf" ] && . "$_fs/fleet.conf"   # the login's settings win (#979); the machine's one file (#1623)
# shellcheck source=/dev/null
. "$BIN/fleet-lib.sh"
# shellcheck source=/dev/null
[ -f "$BIN/fleet-daemon-lib.sh" ] && . "$BIN/fleet-daemon-lib.sh"

# FLEET_MEM_FAST=0: every step below as it was before the one-read pass (see the header)
FAST=1; [ "${FLEET_MEM_FAST:-1}" != 0 ] || FAST=0
num() { case "${1:-}" in ''|*[!0-9]*) printf '%s' "$2" ;; *) printf '%s' "$1" ;; esac; }
# setnum <var> <value> <default> — var=$(num value default), without the subshell
setnum() {
  if [ "$FAST" = 1 ]; then case "${2:-}" in ''|*[!0-9]*) printf -v "$1" '%s' "$3" ;; *) printf -v "$1" '%s' "$2" ;; esac
  else printf -v "$1" '%s' "$(num "$2" "$3")"; fi
}
setnum INTERVAL "${FLEET_MEM_INTERVAL:-}" 2; [ "$INTERVAL" -ge 1 ] || INTERVAL=1
METRICS_EVERY=$(( 10 / INTERVAL )); [ "$METRICS_EVERY" -ge 1 ] || METRICS_EVERY=1   # samples per ~10s metrics row
setnum GROW_MB "${FLEET_MEM_SPIKE_GROW_MB:-}" 4096
setnum WINDOW "${FLEET_MEM_SPIKE_WINDOW:-}" 10
setnum HARD_PCT "${FLEET_MEM_PROC_HARD_PCT:-}" 50
SPIKE_ACTION="${FLEET_MEM_SPIKE_ACTION:-kill}"
setnum ORPHAN_MB "${FLEET_MEM_ORPHAN_MB:-}" 2048
setnum ORPHAN_SECS "${FLEET_MEM_ORPHAN_SECS:-}" 21600
ORPHAN_ACTION="${FLEET_MEM_ORPHAN_ACTION:-report}"
setnum ORPHAN_EVERY "${FLEET_MEM_ORPHAN_EVERY:-}" 60
EXEMPT_RE="${FLEET_MEM_EXEMPT_RE:-}"
GDIR="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/diskguard"
SEEN="$GDIR/memguard-seen"          # "<pid>:<argv-cksum>" per line — notify once per process
MARKS="$GDIR/memguard-marks"        # "<epoch>\t<socket>\t<window_id>" — @mem_killed to clear
setnum MARK_TTL "${FLEET_MEM_KILLED_TTL:-}" 3600
setnum WARN_MB "${FLEET_CLAUDE_RSS_WARN_MB:-}" 4096
setnum WARN_EVERY "${FLEET_CLAUDE_RSS_EVERY:-}" 30
WARNS="$GDIR/memguard-warns"        # "<socket>\t<window_id>\t<pid>" — windows carrying @claude_mem_warn
if [ "$FAST" = 1 ]; then TAB=$'\t'; else TAB="$(printf '\t')"; fi

now() { date +%s; }

notify() {   # $1 = markdown — best-effort, never fails the caller
  [ -n "${FLEET_NOTIFY_CMD:-}" ] || return 0
  "$FLEET_NOTIFY_CMD" "$1" >/dev/null 2>&1 || true
}

# pressure → 1|2|4 (1 when the probe says nothing: never kill on a missing reading)
pressure() {
  local l; l="$(fleet_mem_probe | awk 'NF{print $1+0; exit}')"
  case "$l" in 2|4) printf '%s' "$l" ;; *) printf '1' ;; esac
}

# seen <key> — 0 if already notified; mark <key> seen otherwise (unless dry).
seen() {
  grep -qxF -- "$1" "$SEEN" 2>/dev/null && return 0
  [ "$DRY" = 1 ] && return 1
  mkdir -p "$GDIR" 2>/dev/null && printf '%s\n' "$1" >> "$SEEN"
  if [ "$(wc -l < "$SEEN" 2>/dev/null || echo 0)" -gt 500 ]; then
    tail -n 200 "$SEEN" > "$SEEN.t" 2>/dev/null && mv "$SEEN.t" "$SEEN"
  fi
  return 1
}

# The pane a pid runs under, as "<socket>\t<window_id>", from the tick's own ps
# table (ancestry) and each fleet socket's pane pids. Nothing when none is.
pane_of() {   # $1=pid $2=rows
  local pid="$1" rows="$2" chain s
  chain="$(printf '%s\n' "$rows" | awk -F'\t' -v p="$pid" '
    { par[$1] = $2 } END { q = p; h = 0; while (q > 1 && h++ < 64) { print q; q = par[q] } }')"
  command -v fleet_sockets >/dev/null 2>&1 || return 0
  for s in $(fleet_sockets 2>/dev/null); do
    tmux -L "$s" list-panes -a -F '#{pane_pid}	#{window_id}' 2>/dev/null \
      | awk -F'\t' -v s="$s" -v c="$(printf '%s' "$chain" | tr '\n' ' ')" '
        BEGIN { n = split(c, a, / +/); for (i = 1; i <= n; i++) if (a[i] != "") w[a[i]] = 1 }
        ($1 in w) { print s "\t" $2; f = 1; exit } END { exit !f }' && return 0
  done
  return 0
}

incident() {   # $1=title $2=body → path on stdout
  local ts inc
  mkdir -p "$GDIR" 2>/dev/null || return 0
  ts=$(date '+%Y%m%dT%H%M%S'); inc="$GDIR/incident-mem-$ts-$$.log"
  {
    echo "# fleet-memguard — $1 — $ts"
    echo "host:     $(hostname 2>/dev/null)"
    echo "pressure: $(fleet_mem_probe) (level avail% compressor% swapMB) of $(fleet_mem_total_mb) MB"
    echo
    printf '%s\n' "$2"
    echo
    echo "## top processes by RSS (pid ppid rssMB age_s class argv)"
    printf '%s\n' "$ROWS" | head -15 | awk -F'\t' '{ printf "%-7s %-7s %7s %8s %-6s %s\n", $1, $2, $3, $4, $5, substr($6, 1, 160) }'
  } >> "$inc" 2>/dev/null
  printf '%s' "$inc"
}

# act <rule> <pid> <rssMB> <grewMB> <age> <class> <argv> <action>
#   action: kill | report | record (record = log only, no notify)
act() {
  local rule="$1" pid="$2" rss="$3" grew="$4" age="$5" cls="$6" cmdline="$7" action="$8"
  local key short verdict="" pane="" inc gb
  # once per PROCESS: the pid plus its argv, so a reused pid is a new process
  key="$pid:$(printf '%s' "$cmdline" | cksum | tr -c '0-9\n' '_')"
  short="$(printf '%s' "$cmdline" | awk '{ print substr($0, 1, 100) }')"
  gb="$(awk -v m="$rss" 'BEGIN{ printf "%.1f", m/1024 }')"
  if [ "$ONCE" = 1 ]; then
    printf '%s\t%s\t%s\t%sMB\t+%sMB\t%s\t%s\n' "$rule" "$([ "$DRY" = 1 ] && echo "would-$action" || echo "$action")" \
      "$pid" "$rss" "$grew" "$cls" "$short"
  fi
  [ "$DRY" = 1 ] && return 0
  if [ "$action" = kill ]; then
    # The kill is NOT gated on "seen": a process that survived an earlier pass
    # (a report-only window, a failed kill) and still crosses the line goes now.
    [ "$pid" -gt 1 ] 2>/dev/null && [ "$pid" != "$$" ] || return 0
    pane="$(pane_of "$pid" "$ROWS")"
    if kill -KILL "$pid" 2>/dev/null; then verdict="killed (SIGKILL; its shell sees exit 137)"
    else verdict="kill FAILED (gone already, or not ours)"; fi
    if [ -n "$pane" ]; then
      tmux -L "${pane%%"$TAB"*}" set-option -w -t "${pane#*"$TAB"}" @mem_killed \
        "$(date '+%H:%M') $rule pid $pid ${gb}G exit 137: $short" 2>/dev/null \
        && { mkdir -p "$GDIR" 2>/dev/null; printf '%s\t%s\n' "$(now)" "$pane" >> "$MARKS"; }
    fi
  fi
  seen "$key" && return 0
  case "$action" in
    report) verdict="reported (not killed: action=report)" ;;
    record) verdict="recorded only" ;;
  esac
  inc="$(incident "$rule pid $pid" "rule:    $rule
action:  $verdict
pid:     $pid (class $cls, up ${age}s)
rss:     ${rss} MB (grew ${grew} MB in ${WINDOW}s)
argv:    $cmdline
window:  ${pane:-none}")"
  [ "$action" = record ] && return 0
  notify "# ⚠ fleet memguard: $([ "$action" = kill ] && echo "stopped" || echo "flagged") pid $pid at ${gb} GB
\`$short\`
Rule **$rule** — $verdict.$([ -n "$pane" ] && printf ' Window %s:%s has `@mem_killed`.' "${pane%%"$TAB"*}" "${pane#*"$TAB"}")
Forensics: \`$inc\`"
  return 0
}

# The dash badge is news, not history: clear @mem_killed once it is MARK_TTL old.
clear_marks() {
  [ -s "$MARKS" ] || return 0
  local t keep='' ts sock win; t=$(now)
  while IFS="$TAB" read -r ts sock win; do
    [ -n "$win" ] || continue
    if [ $(( t - ${ts:-0} )) -ge "$MARK_TTL" ]; then
      tmux -L "$sock" set-option -wu -t "$win" @mem_killed 2>/dev/null || :
    else keep="$keep$ts$TAB$sock$TAB$win
"; fi
  done < "$MARKS"
  printf '%s' "$keep" > "$MARKS.t" 2>/dev/null && mv "$MARKS.t" "$MARKS"
}

# fat_pass — rule C. A session (class agent) at ≥ WARN_MB, or one already badged
# still ≥ 90% of it, keeps/gets @claude_mem_warn on its window; every other badge
# this pass put up is cleared. One `list-panes` per fleet socket, and only when
# there is something to badge or to clear.
fat_pass() {
  local low=$(( WARN_MB * 9 / 10 )) prev='' fat pmap s hits sock win pid rss name issue gb key short fid parked_reply
  if [ "$PRE" = 1 ]; then prev=$PRE_PREV; fat=$PRE_F   # the one pass's answer (pre_pass)
  else
  [ -s "$WARNS" ] && prev="$(cat "$WARNS" 2>/dev/null)"
  fat="$(printf '%s\n' "$ROWS" | awk -F'\t' -v m="$WARN_MB" -v lo="$low" -v pv="$(printf '%s\n' "$prev" | awk -F'\t' '{printf "%s ", $3}')" '
    BEGIN { n = split(pv, a, / +/); for (i = 1; i <= n; i++) if (a[i] != "") was[a[i]] = 1 }
    $5 == "agent" && ($3 >= m || (($1 in was) && $3 >= lo))')"
  fi
  [ -n "$fat" ] || [ -n "$prev" ] || return 0
  pmap=''
  if command -v fleet_sockets >/dev/null 2>&1; then
    for s in $(fleet_sockets 2>/dev/null); do
      pmap="$pmap$(tmux -L "$s" list-panes -a -F '#{pane_pid}	#{window_id}	#{window_name}	#{@issue}' 2>/dev/null \
        | awk -F'\t' -v s="$s" 'NF { print s "\t" $0 }')
"
    done
  fi
  # each fat session → its window by ancestry (the session may BE the pane pid,
  # or sit under the pane's shell); several sessions in one window → the biggest.
  hits="$( { printf '%s\n' "$pmap" | sed 's/^/P\t/'; printf '%s\n' "$ROWS" | sed 's/^/R\t/'; printf '%s\n' "$fat" | sed 's/^/F\t/'; } | awk -F'\t' '
    $1 == "P" && $2 != "" { pane[$3] = $2 "\t" $4 "\t" $5 "\t" $6; next }
    $1 == "R" { par[$2] = $3; next }
    $1 == "F" && $2 != "" { q = $2; h = 0
      while (q > 1 && h++ < 64) { if (q in pane) break; q = par[q] }
      if (!(q in pane)) next
      split(pane[q], w, "\t"); k = w[1] "\t" w[2]
      if (!(k in best) || $4 > rs[k]) { best[k] = $2; rs[k] = $4; nm[k] = w[3]; is[k] = w[4] } }
    END { for (k in best) printf "%s\t%s\t%s\t%s\t%s\n", k, best[k], rs[k], nm[k], is[k] }')"
  [ "$DRY" = 1 ] || { mkdir -p "$GDIR" 2>/dev/null && : > "$WARNS.t"; }
  while IFS="$TAB" read -r sock win pid rss name issue; do
    [ -n "$pid" ] || continue
    gb="$(awk -v m="$rss" 'BEGIN{ printf "%.1f", m/1024 }')"
    if [ "$ONCE" = 1 ] && [ "$DRY" = 1 ]; then
      printf 'fat\t%s\t%s\t%sMB\t-\tagent\t%s:%s %s\n' "$([ "$DRY" = 1 ] && echo would-warn || echo warn)" \
        "$pid" "$rss" "$sock" "$win" "$name"
    fi
    [ "$DRY" = 1 ] && continue
    # C7: the ordinary park gate owns every refusal (asking, watched,
    # drafts, background work, old wrappers and failed wakes). Never force.
    if [ "$rss" -ge "$WARN_MB" ]; then
      fid=$(tmux -L "$sock" display-message -p -t "$win" '#{@fleet_id}' 2>/dev/null)
      if [ -n "$fid" ]; then
        parked_reply=$(python3 "$BIN/fleet_session_gate.py" park --fid "$fid" --why memory 2>/dev/null)
        case "$parked_reply" in *'"ok":true'*)
          tmux -L "$sock" set-option -wu -t "$win" @claude_mem_warn 2>/dev/null || :
          [ "$ONCE" != 1 ] || printf 'fat\tpark\t%s\t%sMB\t-\tagent\t%s:%s\n' "$pid" "$rss" "$sock" "$win"
          continue ;;
        esac
      fi
    fi
    if [ "$ONCE" = 1 ]; then
      printf 'fat\twarn\t%s\t%sMB\t-\tagent\t%s:%s %s\n' "$pid" "$rss" "$sock" "$win" "$name"
    fi
    tmux -L "$sock" set-option -w -t "$win" @claude_mem_warn "${gb}G" 2>/dev/null || continue
    printf '%s\t%s\t%s\n' "$sock" "$win" "$pid" >> "$WARNS.t"
    key="fat:$pid:$(printf '%s' "$name" | cksum | tr -c '0-9\n' '_')"
    seen "$key" && continue
    short="$name${issue:+ (issue #$issue)}"
    notify "# 🐘 fleet session \`$short\` holds ${gb} GB
Over FLEET_CLAUDE_RSS_WARN_MB=${WARN_MB} — window $sock:$win now shows \`⚠ mem ${gb}G\` on the dash. Nothing is restarted.
To carry on in a fresh session, run:
\`$BIN/fleet-peer-send.sh -L $sock $pid 'Run /fleet-handoff now (cycle mode, no arguments): memguard says this session holds ${gb} GB.'\`"
  done <<EOF
$hits
EOF
  [ "$DRY" = 1 ] && { rm -f "$WARNS.t"; return 0; }
  # clear every badge this pass did not renew (the session shrank, exited, or its window closed)
  printf '%s\n' "$prev" | while IFS="$TAB" read -r sock win pid; do
    [ -n "$win" ] || continue
    grep -q "^$sock$TAB$win$TAB" "$WARNS.t" 2>/dev/null && continue
    tmux -L "$sock" set-option -wu -t "$win" @claude_mem_warn 2>/dev/null || :
  done
  mv "$WARNS.t" "$WARNS" 2>/dev/null || :
  return 0
}

TRIAL_DIR="${FLEET_TRIAL_DIR:-${FLEET_NODE_STATE:-/var/db/fleet-node}/trial}"

# trial_pass — rule T. One ps only when a trial line is there.
trial_pass() {
  [ -s "$TRIAL_DIR/mem.tsv" ] || return 0
  local rows hits uid login pid rss tot
  if [ -n "${FLEET_MEM_TRIAL_PS_CMD:-}" ]; then rows="$(/bin/sh -c "$FLEET_MEM_TRIAL_PS_CMD" 2>/dev/null)"
  else rows="$(fleet_ps uid=,pid=,rss=,comm= 2>/dev/null)"; fi
  hits="$( { sed 's/^/L	/' "$TRIAL_DIR/mem.tsv"; printf '%s\n' "$rows" | awk '{ print "R\t" $1 "\t" $2 "\t" $3 "\t" $4 }'; } | awk -F'\t' '
    $1 == "L" && $3 > 0 { lim[$2] = $3; who[$2] = $4; next }
    $1 == "R" && ($2 in lim) { tot[$2] += $4
      n = $5; sub(/.*\//, "", n)
      if (n ~ /^(claude|codex|tmux|sshd|sshd-session|login|launchd)$/) next
      if ($4 > big[$2]) { big[$2] = $4; bp[$2] = $3 } }
    END { for (u in lim) if (tot[u] / 1024 >= lim[u] && bp[u] > 1)
      printf "%s\t%s\t%s\t%d\t%d\n", u, who[u], bp[u], big[u] / 1024, tot[u] / 1024 }')"
  while IFS="$TAB" read -r uid login pid rss tot; do
    [ -n "$pid" ] || continue
    if [ "$ONCE" = 1 ]; then
      printf 'trial\t%s\t%s\t%sMB\t-\t%s\t%s holds %s MB\n' "$([ "$DRY" = 1 ] && echo would-kill || echo kill)" \
        "$pid" "$rss" "$login" "$login" "$tot"
    fi
    [ "$DRY" = 1 ] && continue
    kill -KILL "$pid" 2>/dev/null || continue
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$(now)" "$uid" "$login" "$pid" "$rss" "$tot" >> "$TRIAL_DIR/mem-events.tsv" 2>/dev/null
  done <<EOF
$hits
EOF
  return 0
}

exempt() { [ -n "$EXEMPT_RE" ] && printf '%s' "$1" | grep -Eq -- "$EXEMPT_RE"; }

# Is an orphan row ours? Only asked for a row that has already crossed a line.
orphan_ours() { [ -n "$(fleet_listen_anchor "$(fleet_proc_cwd "$1")")" ]; }

# the machine's memory, asked once: TOTAL_RAW is what fleet_mem_total_mb printed
if [ "$FAST" = 1 ]; then
  case "${FLEET_MEM_TOTAL_MB:-}" in ''|*[!0-9]*) TOTAL_RAW="$(fleet_mem_total_mb)" ;; *) TOTAL_RAW=$FLEET_MEM_TOTAL_MB ;; esac
  setnum TOTAL_MB "$TOTAL_RAW" 0
else TOTAL_MB=$(num "$(fleet_mem_total_mb)" 0); fi
HIST=''          # "<ts>\t<pid>\t<rssMB>" samples inside the window (daemon only)
LAST_ORPHAN=0
LAST_WARN=0
PRIMED=0         # 1 once the ring holds a sample (see tick)
ROWS=''
# pre_pass's answers (--once, FAST): PRE=1 ⇒ PRE_C the candidates, PRE_F the fat
# sessions, PRE_O the old orphans, PRE_T the report's top five, PRE_PREV the badges
PRE=0; PRE_C=''; PRE_F=''; PRE_O=''; PRE_T=''; PRE_PREV=''

# pre_pass — the --once pass's ONE look at its table. tick, fat_pass, the orphan
# rule and the report each piped $ROWS through an awk of their own (and the
# candidates through two seds first): four `printf | …` pipelines, twenty
# processes, over rows that do not change in between. Here each row is asked the
# same questions by the same expressions, in one awk, and the four answers come
# back in one string cut at a byte no row may hold (\036 — a row that holds one,
# or an awk that says anything else, leaves PRE=0 and every reader asks for itself
# as before). --once keeps no ring (HIST is empty, PRIMED 0), so a candidate's
# growth has no history term: that is the daemon's, and the daemon does not come here.
# The rows go down a pipe, never a here-document: nothing here may need the disk.
pre_pass() {
  local hard=0 low=$(( WARN_MB * 9 / 10 )) pv=' ' all rest sep=$'\036\n'
  PRE=0
  [ -n "$ROWS" ] || return 0
  [ "$HARD_PCT" -gt 0 ] && [ "$TOTAL_MB" -gt 0 ] && hard=$(( TOTAL_MB * HARD_PCT / 100 ))
  PRE_PREV=''
  [ -s "$WARNS" ] && PRE_PREV="$(cat "$WARNS" 2>/dev/null)"
  # no badge up: the old `printf '%s\n' "" | awk '{printf "%s ", $3}'` printed one blank
  [ -z "$PRE_PREV" ] || pv="$(printf '%s\n' "$PRE_PREV" | awk -F'\t' '{printf "%s ", $3}')"
  all="$(printf '%s\n' "$ROWS" | awk -F'\t' -v w="$WINDOW" -v g="$GROW_MB" -v hard="$hard" -v primed=0 \
      -v m="$WARN_MB" -v lo="$low" -v pv="$pv" -v om="$ORPHAN_MB" -v os="$ORPHAN_SECS" '
    BEGIN { n = split(pv, pa, / +/); for (i = 1; i <= n; i++) if (pa[i] != "") was[pa[i]] = 1 }
    index($0, "\036") { bad = 1 }
    # C (fat_pass): a session at the line, or one already badged still at 90% of it
    $5 == "agent" && ($3 >= m || (($1 in was) && $3 >= lo)) { F = F $0 "\n" }
    # B (tick): an orphan over the line for long enough
    $5 == "orphan" && $3 > om && $4 > os { O = O $0 "\n" }
    # the report: the first five rows that are not `other`
    $5 != "other" && nt < 5 { nt++; T = T sprintf("%s\t%s\t%s\t%s\t%s\n", $1, $3, $4, $5, substr($6, 1, 100)) }
    # A (tick): the candidates: the program tick runs, on the row as tick sees it (R first), no ring
    { $0 = "R\t" $0 }
    $1 == "R" { pid = $2; rss = $4; age = $5; cls = $6
      if (cls == "other") next
      base = (age <= w ? 0 : ((pid in mn) ? mn[pid] : (primed && age > w ? 0 : rss))); grew = rss - base
      if (grew < 0) grew = 0
      r = ""
      if (hard > 0 && rss >= hard) r = "hard"
      else if (grew >= g) r = "spike"
      if (r != "") { a = ""; for (i = 7; i <= NF; i++) a = a (i > 7 ? "\t" : "") $i
        C = C sprintf("%s\t%s\t%s\t%s\t%s\t%s\t%s\n", r, pid, rss, grew, age, cls, a) } }
    END { if (bad) { printf "!"; exit }
          printf "%s\036\n%s\036\n%s\036\n%s\036\n=", C, F, O, T }')"
  # four cuts and the closing mark, or it is not the answer of this awk
  case "$all" in *"$sep"*"$sep"*"$sep"*"$sep"=) ;; *) return 0 ;; esac
  PRE_C=${all%%"$sep"*}; rest=${all#*"$sep"}
  PRE_F=${rest%%"$sep"*}; rest=${rest#*"$sep"}
  PRE_O=${rest%%"$sep"*}; rest=${rest#*"$sep"}
  PRE_T=${rest%"$sep"=}
  case "$PRE_T" in *"$sep"*) return 0 ;; esac
  # each answer as its `$(…)` had it: no closing newline
  PRE_C=${PRE_C%$'\n'}; PRE_F=${PRE_F%$'\n'}; PRE_O=${PRE_O%$'\n'}; PRE_T=${PRE_T%$'\n'}
  PRE=1
}

tick() {
  local t
  if [ "$PRE" = 1 ]; then
    # --once with the table read and asked already (pre_pass). Its clock is compared
    # with nothing — no ring row, and both throttles pass on ONCE — so the second
    # the job's lock was handed over stands in for a `date`.
    case "${FLEET_JOB_AT:-}" in ''|*[!0-9]*) t=$(now) ;; *) t=$FLEET_JOB_AT ;; esac
  else
    t=$(now)
    ROWS="$(fleet_proc_mem_rows)"
  fi
  # T — a trial login over its memory share (claude-fleet WACK C4): its own ps,
  # whoever's processes fleet_proc_mem_rows counts
  trial_pass
  [ -n "$ROWS" ] || return 0
  local hard=0
  [ "$HARD_PCT" -gt 0 ] && [ "$TOTAL_MB" -gt 0 ] && hard=$(( TOTAL_MB * HARD_PCT / 100 ))
  # growth per pid: now − min(sample in window); a process younger than the window
  # grew from nothing. The history keeps only rows ≥ 256 MB (a busy box has ~600
  # processes), so once a sample exists (PRIMED) a pid ABSENT from it was small a
  # moment ago and counts from 0 — a 100 MB node that jumps to 5 GB is a spike.
  # Before the first sample (a fresh daemon, --once) absence means nothing.
  local cands
  if [ "$PRE" = 1 ]; then cands=$PRE_C
  else
  cands="$( { printf '%s\n' "$HIST" | sed 's/^/H\t/'; printf '%s\n' "$ROWS" | sed 's/^/R\t/'; } | awk -F'\t' \
    -v t="$t" -v w="$WINDOW" -v g="$GROW_MB" -v hard="$hard" -v primed="$PRIMED" '
    $1 == "H" && $2 != "" { if ($2 >= t - w) { if (!($3 in mn) || $4 < mn[$3]) mn[$3] = $4 }; next }
    $1 == "R" { pid = $2; rss = $4; age = $5; cls = $6
      if (cls == "other") next
      base = (age <= w ? 0 : ((pid in mn) ? mn[pid] : (primed && age > w ? 0 : rss))); grew = rss - base
      if (grew < 0) grew = 0
      r = ""
      if (hard > 0 && rss >= hard) r = "hard"
      else if (grew >= g) r = "spike"
      if (r != "") { a = ""; for (i = 7; i <= NF; i++) a = a (i > 7 ? "\t" : "") $i
        printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", r, pid, rss, grew, age, cls, a } }')"
  fi
  if [ "$ONCE" = 0 ]; then
    HIST="$( { printf '%s\n' "$HIST"; printf '%s\n' "$ROWS" | awk -F'\t' -v t="$t" '$3 >= 256 { print t "\t" $1 "\t" $3 }'; } \
      | awk -F'\t' -v c="$(( t - WINDOW - INTERVAL ))" 'NF == 3 && $1 >= c')"
    PRIMED=1
  fi

  local rule pid rss grew age cls cmdline lvl=''
  while IFS="$TAB" read -r rule pid rss grew age cls cmdline; do
    [ -n "$pid" ] || continue
    [ "$pid" = "$$" ] && continue
    if [ "$cls" = orphan ]; then orphan_ours "$pid" || continue; cls="orphan@fleet"; fi
    if [ "$cls" = agent ]; then act "$rule" "$pid" "$rss" "$grew" "$age" "$cls" "$cmdline" record; continue; fi
    if exempt "$cmdline"; then act "$rule-exempt" "$pid" "$rss" "$grew" "$age" "$cls" "$cmdline" record; continue; fi
    if [ "$rule" = spike ]; then
      [ -n "$lvl" ] || lvl="$(pressure)"
      if [ "$lvl" -lt 2 ]; then act spike-relaxed "$pid" "$rss" "$grew" "$age" "$cls" "$cmdline" record; continue; fi
    fi
    case "$SPIKE_ACTION" in kill) act "$rule" "$pid" "$rss" "$grew" "$age" "$cls" "$cmdline" kill ;;
      *) act "$rule" "$pid" "$rss" "$grew" "$age" "$cls" "$cmdline" report ;; esac
  done <<EOF
$cands
EOF

  # C — idle sessions park through the gate; others get the existing warning
  if [ "$WARN_MB" -gt 0 ] && { [ "$ONCE" = 1 ] || [ $(( t - LAST_WARN )) -ge "$WARN_EVERY" ]; }; then
    LAST_WARN=$t
    fat_pass
  fi

  # B — long-lived orphans holding memory (throttled; lsof only for the few over the line)
  if [ "$ONCE" = 1 ] || [ $(( t - LAST_ORPHAN )) -ge "$ORPHAN_EVERY" ]; then
    LAST_ORPHAN=$t

    # pre_pass found no orphan over the line: the loop below would read nothing
    if [ "$PRE" = 1 ] && [ -z "$PRE_O" ]; then return 0; fi
    { if [ "$PRE" = 1 ]; then printf '%s\n' "$PRE_O"
      else printf '%s\n' "$ROWS" | awk -F'\t' -v m="$ORPHAN_MB" -v s="$ORPHAN_SECS" \
      '$5 == "orphan" && $3 > m && $4 > s'; fi; } | while IFS="$TAB" read -r pid _ rss age cls cmdline; do
      [ -n "$pid" ] || continue
      orphan_ours "$pid" || continue
      exempt "$cmdline" && continue
      case "$ORPHAN_ACTION" in kill) act orphan "$pid" "$rss" 0 "$age" "$cls" "$cmdline" kill ;;
        *) act orphan "$pid" "$rss" 0 "$age" "$cls" "$cmdline" report ;; esac
    done
  fi
  return 0
}

DRY=0; ONCE=0; MODE=''
for a in "$@"; do
  case "$a" in
    --daemon) MODE=daemon ;;
    --once) MODE=once ;;
    --dry-run) DRY=1 ;;
    -h|--help) sed -n '2,87p' "$0"; exit 0 ;;
    *) printf 'fleet-memguard: unknown argument %s (see --help)\n' "$a" >&2; exit 2 ;;
  esac
done

case "$MODE" in
  once)
    ONCE=1
    if [ "$FAST" = 1 ]; then
      dryw=''; [ "$DRY" != 1 ] || dryw=' --dry-run'
      printf '# fleet-memguard --once%s — %s · pressure %s · %s MB physical · spike ≥+%sMB/%ss · hard ≥%s%% · orphan >%sMB >%ss\n' \
        "$dryw" "$(date '+%Y-%m-%dT%H:%M:%S')" "$(fleet_mem_probe)" "$TOTAL_RAW" \
        "$GROW_MB" "$WINDOW" "$HARD_PCT" "$ORPHAN_MB" "$ORPHAN_SECS"
      printf '# rule\taction\tpid\trss\tgrew\tclass\targv\n'
      # the pass's one table, read where tick read it (before rule T) and asked once
      ROWS="$(fleet_proc_mem_rows)"
      pre_pass
    else
    printf '# fleet-memguard --once%s — %s · pressure %s · %s MB physical · spike ≥+%sMB/%ss · hard ≥%s%% · orphan >%sMB >%ss\n' \
      "$([ "$DRY" = 1 ] && echo ' --dry-run')" "$(date '+%Y-%m-%dT%H:%M:%S')" "$(fleet_mem_probe)" "$(fleet_mem_total_mb)" \
      "$GROW_MB" "$WINDOW" "$HARD_PCT" "$ORPHAN_MB" "$ORPHAN_SECS"
    printf '# rule\taction\tpid\trss\tgrew\tclass\targv\n'
    fi
    out="$(tick)"; [ -n "$out" ] && printf '%s\n' "$out" || printf '(no candidates)\n'
    printf '# top fleet processes by RSS (pid rssMB age_s class argv)\n'
    if [ "$PRE" = 1 ] && [ -z "$out" ]; then
      # the pass printed no row, so it stopped, parked and badged nothing (every
      # action prints its row first): the table it read is the table to report
      [ -z "$PRE_T" ] || printf '%s\n' "$PRE_T"
    else
    ROWS="$(fleet_proc_mem_rows)"
    printf '%s\n' "$ROWS" | awk -F'\t' '$5 != "other"' | head -5 \
      | awk -F'\t' '{ printf "%s\t%s\t%s\t%s\t%s\n", $1, $3, $4, $5, substr($6, 1, 100) }'
    fi
    if [ -f "$BIN/fleet-diskguard.sh" ]; then
      printf '# diskguard --orphans (CPU: pid %%cpu etime rssMB argv)\n'
      dg="$(bash "$BIN/fleet-diskguard.sh" --orphans 2>/dev/null)"
      [ -n "$dg" ] && printf '%s\n' "$dg" || printf '(none)\n'
    fi
    ;;
  daemon)
    self="$(cksum < "$0" 2>/dev/null)"; n=0
    while :; do
      if [ "${FLEET_MEMGUARD:-1}" != 0 ]; then tick; fi
      n=$((n + 1))
      # Liveness for bin/fleet-daemon-watch.sh, and a self re-exec when the install
      # sync rewrote this script (a KeepAlive loop would otherwise run the old copy
      # until the next reboot). Every ~10s / ~60s, not every sample.
      if [ $((n % 5)) = 0 ] && command -v fleet_daemon_stamp_tick >/dev/null 2>&1; then
        fleet_daemon_stamp_tick memguard "$BIN/.."
      fi
      # FLEET_MEM_MAX_TICKS: stop after N samples (the selftest drives the ring with it)
      [ -n "${FLEET_MEM_MAX_TICKS:-}" ] && [ "$n" -ge "$FLEET_MEM_MAX_TICKS" ] && exit 0
      # Under pressure, a machine-metrics row every ~10s beside diskguard's per-minute
      # one (issue #1294): the minutes before a freeze are the ones worth resolving.
      if [ $((n % METRICS_EVERY)) = 0 ] && [ "${FLEET_METRICS:-1}" != 0 ] && [ "$(pressure)" -ge 2 ]; then
        fleet_metrics_append memguard
      fi
      [ $((n % 30)) = 0 ] && clear_marks
      if [ $((n % 30)) = 0 ] && [ "$(cksum < "$0" 2>/dev/null)" != "$self" ]; then
        exec /bin/bash "$0" --daemon
      fi
      sleep "$INTERVAL"
    done
    ;;
  *) sed -n '2,87p' "$0"; exit 0 ;;
esac
exit 0
