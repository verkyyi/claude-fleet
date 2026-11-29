#!/bin/bash
# compact-resume-selftest.sh — /fleet-compact-resume, the manual read after a
# compaction (issue #1441): bin/fleet-compact-resume.sh --brief prints the seat's
# check line, the recovery map on disk and git state. The detached sender that
# submitted the command by itself after a compaction the FLEET had typed is retired
# with the automatic context layer. Driven against a STATEFUL fake tmux (window
# options in a file) and a fake bin/fleet-session-command.sh (the mod's inbox: it
# records the command).
#
#   NO SENDER  SessionStart(compact) (bin/refocus-hook.sh) sends nothing and writes
#              no `resumed` row — after Claude Code's own compaction, and on a
#              window that still carries a stale `@compact_stage compacting` from
#              an older release; the charter block is still emitted
#   RETIRED    `fleet-compact-resume.sh <pane>` (the old sender's argv) exits 0,
#              posts nothing, types nothing, writes no row
#   BRIEF      --brief prints the worker's check line + the map; a scratch gets its own
# No real tmux server, no gh, no live Claude.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
. "$BIN/selftest-repo-fixture.sh"
FILES="refocus-hook.sh fleet-compact-resume.sh fleet-hook-conf.sh fleet-lib.sh fleet-client-core.sh fleet-lang.sh fleet-ladder-log.sh"
for f in $FILES; do
  [ -f "$BIN/$f" ] || { printf 'selftest: %s not found\n' "$BIN/$f" >&2; exit 2; }
done
[ -f "$BIN/../commands/fleet-compact-resume.md" ] || { printf 'selftest: commands/fleet-compact-resume.md not found\n' >&2; exit 2; }

st_sandbox "${TMPDIR:-/tmp}/compact-resume-selftest.XXXXXX"
mkdir -p "$WORK/fakepath" "$WORK/inst/bin" "$WORK/conf/logs" "$WORK/conf/fleets/s1" "$WORK/tmp" \
  "$WORK/widgets-issue-12" "$WORK/widgets-scratch-3"
for f in $FILES; do cp "$BIN/$f" "$WORK/inst/bin/$f"; done
REFOCUS="$WORK/inst/bin/refocus-hook.sh"
RESUME="$WORK/inst/bin/fleet-compact-resume.sh"
OPTS="$WORK/opts"; SENDLOG="$WORK/send.log"; INBOX="$WORK/inbox.log"
LOG="$WORK/conf/logs/context-ladder.log"
OVERLAY="$WORK/conf/fleets/s1/conf"
git -C "$WORK/widgets-issue-12" init -q -b issue-12 2>/dev/null || git -C "$WORK/widgets-issue-12" init -q
MAP="$(git -C "$WORK/widgets-issue-12" rev-parse --absolute-git-dir)/fleet-recovery-map.md"
printf 'RECOVERY MAP: next step = push the branch\n' > "$MAP"
git -C "$WORK/widgets-scratch-3" init -q -b scratch-3 2>/dev/null || git -C "$WORK/widgets-scratch-3" init -q
SMAP="$(git -C "$WORK/widgets-scratch-3" rev-parse --absolute-git-dir)/fleet-recovery-map.md"
printf 'SCRATCH MAP: next step = draft the issue\n' > "$SMAP"

# the mod's inbox, faked: record the command, exit what the leg asks for
cat > "$WORK/inst/bin/fleet-session-command.sh" <<'SC'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_INBOX"
exit "${FAKE_SC_RC:-0}"
SC

# --- stateful fake tmux: options in $OPTS ("key<TAB>value"), send-keys logged ----
st_fake_tmux_opts "$WORK/fakepath" session-S

fail() { printf 'FAIL %s\n' "$1" >&2; [ -n "${2:-}" ] && printf -- '--- detail ---\n%s\n' "$2" >&2
         printf -- '--- opts ---\n' >&2; cat "$OPTS" >&2 2>/dev/null
         printf -- '--- inbox ---\n' >&2; cat "$INBOX" >&2 2>/dev/null
         printf -- '--- send log ---\n' >&2; cat "$SENDLOG" >&2 2>/dev/null
         printf -- '--- ladder ---\n' >&2; cat "$LOG" >&2 2>/dev/null; exit 1; }

# reset [k=v …] — worker window #12, idle.
reset() {
  printf 'session_name\ts1\nwindow_name\tw12\n@issue\t12\n@claude_state\tdone\nwindow_id\t@1\n@ctx_pct\t72\n' > "$OPTS"
  for kv in "$@"; do printf '%s\t%s\n' "${kv%%=*}" "${kv#*=}" >> "$OPTS"; done
  : > "$SENDLOG"; : > "$INBOX"; rm -f "$LOG"
  : > "$OVERLAY"; rm -rf "$WORK/conf/fleets/s1/repos"
  fx_repo "$WORK/conf" s1 acme/widgets FLEET_MAIN="$WORK/main"
}
getopt() { awk -F'\t' -v k="$1" '$1 == k { print $2 }' "$OPTS"; }
penv() { env -i PATH="$WORK/fakepath:/usr/bin:/bin" HOME="$WORK" TMPDIR="$WORK/tmp" \
           TMUX="$WORK/sock,1,0" TMUX_PANE='%9' FLEET_CONF_DIR="$WORK/conf" \
           FAKE_OPTS="$OPTS" FAKE_SENDLOG="$SENDLOG" FAKE_INBOX="$INBOX" \
           FAKE_SC_RC=0 "$@"; }
# compact_start — SessionStart(source=compact) in the worktree: the refocus hook.
compact_start() {
  OUT=$(cd "${CWD:-$WORK/widgets-issue-12}" && printf '{"hook_event_name":"SessionStart","source":"compact"}' \
        | penv bash "$REFOCUS" 2>&1)
}
resumed() { [ -f "$LOG" ] || { echo 0; return; }; awk -F'\t' '$3 == "resumed" { n++ } END { print n + 0 }' "$LOG"; }

# ===== NO SENDER =================================================================
for stamp in "@compact_native=$(date +%s)" '@compact_stage=compacting' '@compact_stage=restored'; do
  reset "$stamp"
  compact_start
  case "$OUT" in *'[fleet charter] #12'*) : ;; *) fail "NO SENDER ($stamp): the refocus block must still be emitted" "$OUT" ;; esac
  sleep 1.5
  [ "$(resumed)" = 0 ] || fail "NO SENDER ($stamp): no resumed row may be written"
  [ -s "$INBOX" ] || [ -s "$SENDLOG" ] && fail "NO SENDER ($stamp): nothing may be sent after a compaction"
  [ -z "$(getopt @compact_restored_ts)$(getopt @compact_resume_ts)" ] || fail "NO SENDER ($stamp): a resume stamp was written"
  r=$(awk -F'\t' '$3 == "restored"' "$LOG")
  [ "$(printf '%s' "$r" | cut -f7)" = - ] && [ "$(printf '%s' "$r" | cut -f9)" = auto ] \
    || fail "NO SENDER ($stamp): the restored row must log ctx '-' and reason auto" "$r"
done
reset "@compact_native=$(date +%s)"
compact_start
case "$OUT" in *'fleet-recovery-map.md'*'CHECK FIRST'*) : ;; *) fail "NO SENDER: a map saved before the compaction must be pointed at" "$OUT" ;; esac
st_ok "NO SENDER: a compaction logs one `restored auto` row and submits nothing — a stale compacting stamp too"

# ===== RETIRED: the old sender's argv ============================================
reset '@compact_stage=restored' "@compact_restored_ts=$(date +%s)"
penv bash "$RESUME" '%9'; rc=$?
[ "$rc" = 0 ] || fail "RETIRED: fleet-compact-resume.sh <pane> must exit 0, got $rc"
[ -s "$INBOX" ] || [ -s "$SENDLOG" ] && fail "RETIRED: the old sender's argv must send nothing"
[ "$(resumed)" = 0 ] && [ -z "$(getopt @compact_resume_ts)" ] || fail "RETIRED: the old sender's argv must write nothing"
st_ok "RETIRED: fleet-compact-resume.sh <pane> exits 0 and does nothing"

# ===== BRIEF =====================================================================
reset
out=$(cd "$WORK/widgets-issue-12" && penv bash "$RESUME" --brief 2>&1)
case "$out" in *'[fleet compact-resume] worker #12'*'CHECK FIRST'*'next step = push the branch'*'git status'*) : ;;
  *) fail "BRIEF: a worker gets its check line, the map and git state" "$out" ;; esac
printf 'session_name\ts1\n@raw\t1\nwindow_id\t@3\n' > "$OPTS"
out=$(cd "$WORK/widgets-scratch-3" && penv bash "$RESUME" --brief 2>&1)
case "$out" in *'[fleet compact-resume] scratch'*'CHECK FIRST'*'next step = draft the issue'*) : ;;
  *) fail "BRIEF: a scratch gets its own check line + its map" "$out" ;; esac
grep -q 'mcp__fleet__brief.*kind: resume' "$BIN/../commands/fleet-compact-resume.md" \
  || fail "BRIEF: the command must call the brief tool with kind: resume (it runs fleet-compact-resume.sh --brief, #1811)"
st_ok "BRIEF: --brief restates the worker / scratch check line with the recovery map"

printf 'compact-resume-selftest: all legs PASS\n'
