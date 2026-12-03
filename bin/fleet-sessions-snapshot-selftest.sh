#!/bin/bash
# fleet-sessions-snapshot-selftest.sh — pin, kill-server, restore (issue #2484).
#
# Against a REAL tmux server on an isolated socket (never a fleet's), with
# bin/fleet-sessions-snapshot.sh and the fleet-restore.sh it drives running from a
# sandbox install (fleet-up.sh a stub that builds the session the way the real one
# leaves it, `claude` a stub that records its argv):
#   A  save pins every session still open — a `done` one and a no-repo `done`
#      one too (issue #3511), never an `exited` one — with their reap policy, in
#      global/sessions.snapshot + a per-fleet map copy
#   B  kill-server → restore: every pinned session is back, same name, same cwd,
#      resumed on its own transcript — the `done` ones and the no-repo one (in
#      $HOME) included; one whose issue was CLOSED meanwhile is not
#      reopened; restore exits 0 and prints `back` / `closed` per session
#   B  …and a session started as an agent file (@agent_def, issue #4760) is
#      resumed through the wrapper with `--as <name>`; one without stays bare
#   B  …and a session whose model was fixed at creation (@cc_model_fixed, task
#      J7BN P1) rides a MODEL row and is resumed with `--model <m>`, fixed again
#   C  restore again → nothing duplicated
#   D  a worktree deleted while the server was down is never woken (`gone`)
#   E  a fleet fleet-down took down on purpose stays down (`down`)
#   G  nothing skipped → still restored (issue #3289)
#   H  a fleet with NO session open (issue #4199: a China login can run none):
#      save keeps its map copy, kill-server → restore brings its home back; a
#      fleet-down one stays down. FSS_ONLY=H runs only this leg (BREAK-IT
#      empty-fleet-not-restored)
#   H2 below the load floor (FLEET_DISK_FLOOR_GB) but above the ENOSPC one
#      (FLEET_DISK_HOME_FLOOR_GB) an empty fleet's home still comes back — restore
#      and --auto alike; a fleet with sessions is still held (issue #4266, BREAK-IT
#      empty-fleet-disk-floor; FSS_ONLY=H runs it with H)
#   F  no snapshot → exit 3
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
REAL_TMUX="$(command -v tmux 2>/dev/null)"
[ -n "$REAL_TMUX" ] || { echo "selftest: tmux not installed — SKIP" >&2; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo "selftest: python3 absent — SKIP" >&2; exit 0; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/fss-selftest.XXXXXX")" || exit 2
WORK="$(cd "$WORK" && pwd -P)"
SOCK="$WORK/sock"
cleanup() { "$REAL_TMUX" -S "$SOCK" kill-server 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
fail() { printf 'selftest FAIL: %s\n' "$1" >&2; exit 1; }

mkdir -p "$WORK/tbin" "$WORK/inst/bin" "$WORK/home" "$WORK/main" "$WORK/conf/fleets/oc"
cat > "$WORK/tbin/tmux" <<EOF
#!/bin/sh
exec "$REAL_TMUX" -S "$SOCK" "\$@"
EOF
cat > "$WORK/tbin/claude" <<EOF
#!/bin/sh
printf '%s|%s\n' "\$PWD" "\$*" >> "$WORK/claude-argv"
printf '────────\n❯ \n────────\n'; exec sleep 600
EOF
cat > "$WORK/state-cmd" <<EOF
#!/bin/sh
grep -qx "\$2" "$WORK/closed" 2>/dev/null && echo CLOSED || echo OPEN
EOF
chmod +x "$WORK/tbin/tmux" "$WORK/tbin/claude" "$WORK/state-cmd"
for f in "$BIN"/* "$BIN"/.*.py; do [ -e "$f" ] && ln -s "$f" "$WORK/inst/bin/${f##*/}"; done
rm -f "$WORK/inst/bin/fleet-up.sh"
cat > "$WORK/inst/bin/fleet-up.sh" <<EOF
#!/bin/bash
bash "$WORK/inst/bin/fleet-diskguard.sh" --gate || exit 1   # the real fleet-up's gate
tmux new-session -d -s oc -n home -c "$WORK/main" 'exec sleep 600'
EOF
# the gate, free GB read from a file (none = room): the real --gate's compare
rm -f "$WORK/inst/bin/fleet-diskguard.sh"
cat > "$WORK/inst/bin/fleet-diskguard.sh" <<EOF
#!/bin/bash
[ "\$1" = --gate ] || exit 0
[ -f "$WORK/free" ] || exit 0
[ "\$(cat "$WORK/free")" -lt "\${2:-\${FLEET_DISK_FLOOR_GB:-12}}" ] && { echo "LOW DISK" >&2; exit 3; }
exit 0
EOF
chmod +x "$WORK/inst/bin/fleet-up.sh" "$WORK/inst/bin/fleet-diskguard.sh"
printf 'FLEET_REPO=acme/widgets\nFLEET_MAIN=%s\nFLEET_BASE_BRANCH=main\n' "$WORK/main" > "$WORK/conf/oc.conf"

nt() { "$REAL_TMUX" -S "$SOCK" "$@"; }
ss() {
  env PATH="$WORK/tbin:$PATH" HOME="$WORK/home" FLEET_CONF_DIR="$WORK/conf" FLEET_SKIP_GLOBAL_CONF=1 \
    SHELL=/bin/sh FLEET_RESTORE_PROBE_SECS=2 FLEET_SESSIONS_STATE_CMD="$WORK/state-cmd" \
    bash "$WORK/inst/bin/fleet-sessions-snapshot.sh" "$@"
}
until_ok() { local secs="$1" _; shift; for _ in $(seq 1 $((secs * 10))); do "$@" && return 0; sleep 0.1; done; "$@"; }

# ---- H. a fleet with no session: its home still comes back (issue #4199) -------
nt -f /dev/null new-session -d -s oc -n home -x 120 -y 30 -c "$WORK/main" 'exec sleep 600' || fail "H: no isolated server"
out=$(ss save) || fail "H: save exited non-zero ($out)"
grep -q $'^FLEET\toc\t' "$WORK/conf/global/sessions.snapshot.d/oc.map" 2>/dev/null \
  || fail "H: an empty fleet left no map copy — restore would bring nothing back ($out)"
nt kill-server
out=$(ss restore); rc=$?
[ "$rc" = 0 ] || fail "H: restore of an empty fleet exit $rc ($out)"
until_ok 10 nt has-session -t oc 2>/dev/null || fail "H: an empty fleet did not come back up ($(tail -3 "$WORK/conf/restore/restore.log" 2>/dev/null))"
ss save >/dev/null
nt kill-server
: > "$WORK/conf/fleets/oc/restore.down"
ss restore >/dev/null
nt has-session -t oc 2>/dev/null && fail "H: a fleet-down empty fleet was brought back"
rm -f "$WORK/conf/fleets/oc/restore.down"

# ---- H2. below the load floor, an empty fleet's home still comes back (#4266) ---
# A pod roll on a shared node dips free space under FLEET_DISK_FLOOR_GB (12) for
# minutes; a home adds no load, so only the ENOSPC floor (FLEET_DISK_HOME_FLOOR_GB,
# 1) holds it — on the boot restore and on the diskguard tick's --auto alike.
echo 5 > "$WORK/free"
out=$(ss restore); rc=$?
[ "$rc" = 0 ] || fail "H2: restore at 5 GB free exit $rc ($out)"
until_ok 10 nt has-session -t oc 2>/dev/null \
  || fail "H2: at 5 GB free (load floor 12) an empty fleet's home stayed down ($(tail -3 "$WORK/conf/restore/restore.log" 2>/dev/null))"
nt kill-server
echo 0 > "$WORK/free"
ss restore >/dev/null
nt has-session -t oc 2>/dev/null && fail "H2: at 0 GB free (below the home floor) the home was brought up"
cp "$WORK/conf/global/sessions.snapshot.d/oc.map" "$WORK/conf/fleets/oc/restore.map"
echo 5 > "$WORK/free"
auto() {
  env PATH="$WORK/tbin:$PATH" HOME="$WORK/home" FLEET_CONF_DIR="$WORK/conf" FLEET_SKIP_GLOBAL_CONF=1 \
    SHELL=/bin/sh FLEET_RESTORE_PROBE_SECS=2 FLEET_PULLBACK=0 bash "$WORK/inst/bin/fleet-restore.sh" --auto
}
auto >/dev/null 2>&1
until_ok 10 nt has-session -t oc 2>/dev/null \
  || fail "H2: --auto at 5 GB free held an empty fleet below the load floor ($(tail -3 "$WORK/conf/restore/restore.log" 2>/dev/null))"
nt kill-server
printf 'WIN\tw1\t%s\t-\t7\tworking\n' "$WORK/main" >> "$WORK/conf/fleets/oc/restore.map"
auto >/dev/null 2>&1
sleep 1
nt has-session -t oc 2>/dev/null && fail "H2: --auto at 5 GB free brought back a fleet WITH sessions (the load floor holds it)"
rm -f "$WORK/free" "$WORK/conf/fleets/oc/restore.map"
rm -f "$WORK/conf/global/sessions.snapshot" "$WORK/conf/global/sessions.snapshot.d/oc.map"
if [ "${FSS_ONLY:-}" = H ]; then
  echo "selftest PASS: fleet-sessions-snapshot H — an empty fleet comes back up after kill-server, below the load floor too; a fleet-down one stays down"; exit 0
fi

# a live fleet: home + four sessions mid-work, one finished
nt -f /dev/null new-session -d -s oc -n home -x 120 -y 30 -c "$WORK/main" 'exec sleep 600' || fail "no isolated server"
win() {  # win <name> <issue> <state> <sid> <fid>
  mkdir -p "$WORK/wt-$1"
  nt new-window -d -t oc: -n "$1" -c "$WORK/wt-$1" 'exec sleep 600'
  nt set-window-option -t "oc:$1" @repo acme/widgets
  [ "$2" != - ] && nt set-window-option -t "oc:$1" @issue "$2"
  nt set-window-option -t "oc:$1" @claude_state "$3"
  nt set-window-option -t "oc:$1" @cc_session_id "$4"
  nt set-window-option -t "oc:$1" @fleet_id "$5"
  # the resolver resumes a hook-recorded id only when its transcript is on disk
  local pd
  pd="$WORK/home/.claude/projects/$(printf '%s' "$WORK/wt-$1" | sed 's/[^A-Za-z0-9]/-/g')"
  mkdir -p "$pd"; printf '{"type":"user","message":{"content":"work"}}\n' > "$pd/$4.jsonl"
}
win issue-1 1 working sid-1 f0000000-0000-4000-8000-000000000001
win issue-2 2 idle    sid-2 f0000000-0000-4000-8000-000000000002
win issue-4 4 "done"  sid-4 f0000000-0000-4000-8000-000000000004
win issue-5 5 working sid-5 f0000000-0000-4000-8000-000000000005
win scratch-3 - idle  sid-3 f0000000-0000-4000-8000-000000000003
win issue-6 6 exited  sid-6 f0000000-0000-4000-8000-000000000006
# a newcomer's no-repo session (issue #3511): it answered (`done`), lives in $HOME
nt new-window -d -t oc: -n 我的会话 -c "$WORK/home" 'exec sleep 600'
nt set-window-option -t oc:我的会话 @norepo 1
nt set-window-option -t oc:我的会话 @claude_state "done"
nt set-window-option -t oc:我的会话 @cc_session_id 70000000-0000-4000-8000-000000000007
nt set-window-option -t oc:我的会话 @norepo_sid 70000000-0000-4000-8000-000000000007
nt set-window-option -t oc:我的会话 @fleet_id f0000000-0000-4000-8000-000000000007
nt set-window-option -t oc:我的会话 @reap_policy done:15m
NPD="$WORK/home/.claude/projects/$(printf '%s' "$WORK/home" | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$NPD"; printf '{"type":"user","message":{"content":"work"}}\n' > "$NPD/70000000-0000-4000-8000-000000000007.jsonl"
nt set-window-option -t oc:issue-1 @reap_policy merged:48h
# a pinned session (issue #3517): its pin comes back with it
nt set-window-option -t oc:issue-2 @pin 1
# A custom agent session (issue #4760): use a real user definition, not a
# retired Fleet role (orchestrator/steward/epic-driver deliberately refuse).
mkdir -p "$WORK/home/.claude/agents"
cat > "$WORK/home/.claude/agents/snapshot-reviewer.md" <<'EOF'
---
name: snapshot-reviewer
description: Snapshot restore selftest agent
model: inherit
---
Review the current task.
EOF
nt set-window-option -t oc:scratch-3 @agent_def snapshot-reviewer
# A model fixed at creation (task J7BN P1, dash-raw-session.sh --model): its
# MODEL row rides the map and the resume starts `--model <m>` again
nt set-window-option -t oc:issue-4 @cc_model_fixed 1
nt set-window-option -t oc:issue-4 @cc_model deepseek
# A Claude model picked at creation (an MCP session_new's, @cc_model_pick):
# the same MODEL row, resumed `--model <m>` again — picked, never fixed
nt set-window-option -t oc:issue-2 @cc_model_pick sonnet
nt set-window-option -t oc:issue-2 @cc_model sonnet

# ---- A. save ---------------------------------------------------------------
out=$(ss save) || fail "A: save exited non-zero ($out)"
SNAP="$WORK/conf/global/sessions.snapshot"
[ -s "$SNAP" ] || fail "A: no snapshot written"
rows=$(grep -v '^#' "$SNAP")
[ "$(printf '%s\n' "$rows" | grep -c .)" = 6 ] || fail "A: want 6 pinned sessions (got: $rows)"
printf '%s\n' "$rows" | grep -q $'\tissue-4\t' || fail "A: a done session was not pinned ($rows)"
printf '%s\n' "$rows" | grep -q $'^oc\t我的会话\t'"$WORK/home"$'\t70000000-0000-4000-8000-000000000007\tdone:15m\t' \
  || fail "A: the no-repo done session was not pinned ($rows)"
printf '%s\n' "$rows" | grep -q $'\tissue-6\t' && fail "A: an exited session was pinned ($rows)"
printf '%s\n' "$rows" | grep -q $'^oc\tissue-1\t'"$WORK/wt-issue-1"$'\tsid-1\tmerged:48h\t' \
  || fail "A: issue-1's row lacks cwd / sid / reap policy ($rows)"
grep -q $'^WIN\tissue-2\t' "$WORK/conf/global/sessions.snapshot.d/oc.map" || fail "A: no map copy"
grep -qx $'PIN\tf0000000-0000-4000-8000-000000000002' "$WORK/conf/global/sessions.snapshot.d/oc.map" \
  || fail "A: the pinned session has no PIN row in the map ($(grep -v '^WIN' "$WORK/conf/global/sessions.snapshot.d/oc.map"))"
[ "$(grep -c '^PIN' "$WORK/conf/global/sessions.snapshot.d/oc.map")" = 1 ] || fail "A: an unpinned session got a PIN row"
grep -qx $'AGENTDEF\tf0000000-0000-4000-8000-000000000003\tsnapshot-reviewer' "$WORK/conf/global/sessions.snapshot.d/oc.map" \
  || fail "A: the template session has no AGENTDEF row in the map (#4760)"
[ "$(grep -c '^AGENTDEF' "$WORK/conf/global/sessions.snapshot.d/oc.map")" = 1 ] || fail "A: a plain session got an AGENTDEF row"
grep -qx $'MODEL\tf0000000-0000-4000-8000-000000000004\tdeepseek' "$WORK/conf/global/sessions.snapshot.d/oc.map" \
  || fail "A: the fixed-model session has no MODEL row in the map (J7BN)"
grep -qx $'MODEL\tf0000000-0000-4000-8000-000000000002\tsonnet' "$WORK/conf/global/sessions.snapshot.d/oc.map" \
  || fail "A: the picked-model session has no MODEL row in the map"
[ "$(grep -c '^MODEL' "$WORK/conf/global/sessions.snapshot.d/oc.map")" = 2 ] || fail "A: a plain session got a MODEL row"

# ---- B. kill-server → restore ------------------------------------------------
echo 5 > "$WORK/closed"
nt kill-server
: > "$WORK/claude-argv"
out=$(ss restore); rc=$?
[ "$rc" = 0 ] || fail "B: restore exit $rc ($out)"
for k in issue-1 issue-2 scratch-3 issue-4; do
  printf '%s\n' "$out" | grep -q "^back	oc	$k	" || fail "B: $k not reported back ($out)"
  cwd=$(nt display-message -p -t "oc:$k" '#{pane_current_path}' 2>/dev/null)
  [ "$cwd" = "$WORK/wt-$k" ] || fail "B: $k came back in '$cwd', not $WORK/wt-$k"
done
printf '%s\n' "$out" | grep -q "^closed	oc	issue-5	" || fail "B: closed issue-5 not reported closed ($out)"
nt list-windows -t oc -F '#{window_name}' | grep -qxE 'issue-5|issue-6' && fail "B: a closed / exited session was reopened"
printf '%s\n' "$out" | grep -q "^back	oc	我的会话	" || fail "B: the no-repo done session not reported back ($out)"
cwd=$(nt display-message -p -t "oc:我的会话" '#{pane_current_path}' 2>/dev/null)
[ "$cwd" = "$WORK/home" ] || fail "B: the no-repo session came back in '$cwd', not \$HOME"
[ "$(nt show-window-options -v -t oc:我的会话 @fleet_id)" = f0000000-0000-4000-8000-000000000007 ] \
  || fail "B: the no-repo session came back as another session (@fleet_id)"
[ "$(nt show-window-options -v -t oc:issue-1 @reap_policy)" = merged:48h ] || fail "B: reap policy not stamped back"
[ "$(nt show-window-options -v -t oc:issue-2 @pin 2>/dev/null)" = 1 ] || fail "B: the pinned session came back unpinned (#3517)"
[ -z "$(nt show-window-options -v -t oc:issue-1 @pin 2>/dev/null)" ] || fail "B: an unpinned session came back pinned"
until_ok 15 grep -q -- '--resume sid-1' "$WORK/claude-argv" || fail "B: issue-1 not resumed on sid-1 ($(cat "$WORK/claude-argv"))"
until_ok 15 grep -q -- '--resume sid-3' "$WORK/claude-argv" || fail "B: scratch-3 not resumed on sid-3"
nt display-message -p -t oc:scratch-3 '#{pane_start_command}' | grep -q -- "--as 'snapshot-reviewer' --resume 'sid-3'" \
  || fail "B: the template session was resumed without --as (#4760): $(nt display-message -p -t oc:scratch-3 '#{pane_start_command}')"
grep -- '--resume sid-3' "$WORK/claude-argv" | grep -q -- '--agent snapshot-reviewer' \
  || fail "B: the custom agent definition was not passed to Claude"
nt display-message -p -t oc:issue-1 '#{pane_start_command}' | grep -q -- '--as' \
  && fail "B: a plain session was resumed with --as"
nt display-message -p -t oc:issue-4 '#{pane_start_command}' | grep -q -- "--model deepseek --resume 'sid-4'" \
  || fail "B: the fixed-model session was resumed without --model (J7BN): $(nt display-message -p -t oc:issue-4 '#{pane_start_command}')"
[ "$(nt show-window-options -v -t oc:issue-4 @cc_model_fixed 2>/dev/null)" = 1 ] || fail "B: the fixed-model session came back unfixed (J7BN)"
nt display-message -p -t oc:issue-2 '#{pane_start_command}' | grep -q -- "--model sonnet --resume 'sid-2'" \
  || fail "B: the picked-model session was resumed without --model sonnet: $(nt display-message -p -t oc:issue-2 '#{pane_start_command}')"
[ "$(nt show-window-options -v -t oc:issue-2 @cc_model_pick 2>/dev/null)" = sonnet ] || fail "B: the picked-model session came back unpicked"
[ -z "$(nt show-window-options -v -t oc:issue-2 @cc_model_fixed 2>/dev/null)" ] || fail "B: a picked Claude model came back fixed"
nt display-message -p -t oc:issue-1 '#{pane_start_command}' | grep -q -- '--model' \
  && fail "B: a plain session was resumed with --model"
until_ok 15 grep -q -- '--resume 70000000-0000-4000-8000-000000000007' "$WORK/claude-argv" || fail "B: the no-repo session not resumed on its sid ($(cat "$WORK/claude-argv"))"

# ---- C. idempotent -----------------------------------------------------------
ss restore >/dev/null || fail "C: second restore not all back"
[ "$(nt list-windows -t oc -F '#{window_name}' | grep -cxF issue-1)" = 1 ] || fail "C: issue-1 duplicated"

# ---- D. a deleted worktree is never woken ---------------------------------------
ss save >/dev/null
nt kill-server
rm -rf "$WORK/wt-issue-2"
out=$(ss restore)
printf '%s\n' "$out" | grep -q "^gone	oc	issue-2	" || fail "D: issue-2 not reported gone ($out)"
nt list-windows -t oc -F '#{window_name}' | grep -qxF issue-2 && fail "D: issue-2 woke up in a deleted directory"
printf '%s\n' "$out" | grep -q "^back	oc	issue-1	" || fail "D: issue-1 not back ($out)"

# ---- E. a fleet taken down on purpose stays down ------------------------------------
ss save >/dev/null
nt kill-server
: > "$WORK/conf/fleets/oc/restore.down"
out=$(ss restore)
printf '%s\n' "$out" | grep -q "^down	oc	issue-1	" || fail "E: issue-1 not reported down ($out)"
nt has-session -t oc 2>/dev/null && fail "E: a fleet-down fleet was brought back"
rm -f "$WORK/conf/fleets/oc/restore.down"

# ---- G. nothing to skip: every pinned session still comes back (issue #3289) ---------
# B–E each carry a closed / gone / down row; with none the skip list is empty, and
# restore once read the whole map as that list — all `missing`, exit 1.
ss save >/dev/null
nt kill-server 2>/dev/null
M="$WORK/conf/global/sessions.snapshot.d/oc.map"
awk -F'\t' 'NR == 1 || $2 == "issue-1"' "$SNAP" > "$SNAP.g" && mv -f "$SNAP.g" "$SNAP"
awk -F'\t' '$1 == "FLEET" { print; next } $1 == "REAP" || $1 == "FID" { p = p $0 "\n"; next }
  $1 == "WIN" { if ($2 == "issue-1") printf "%s%s\n", p, $0; p = ""; next }' "$M" > "$M.g" && mv -f "$M.g" "$M"
[ "$(grep -vc '^#' "$SNAP")" = 1 ] || fail "G: want one pinned session ($(cat "$SNAP"))"
out=$(ss restore); rc=$?
[ "$rc" = 0 ] || fail "G: restore with nothing skipped exit $rc ($out)"
printf '%s\n' "$out" | grep -q "^back	oc	issue-1	" || fail "G: issue-1 not back ($out)"

# ---- F. no snapshot ---------------------------------------------------------------
rm -f "$SNAP"
ss restore >/dev/null 2>&1; rc=$?
[ "$rc" = 3 ] || fail "F: restore with no snapshot exit $rc, want 3"

echo "selftest PASS: fleet-sessions-snapshot — save pins every open session (done + no-repo too, never exited); kill-server → restore brings each back (same name, cwd, transcript, reap policy); closed / gone / down stay closed; nothing skipped still restores; an empty fleet comes back; idempotent"
