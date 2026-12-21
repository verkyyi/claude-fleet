#!/bin/bash
# resume-model-selftest.sh — a resumed conversation keeps the model it was left
# on. A person's `/model fable` lives only in the transcript; a park's wake, the
# recovery page's ↵ and a restore resume it on that model, not FLEET_MODEL's.
#
#   A  bin/fleet-transcript-model.py: the last main-thread word wins — an
#      assistant row's model, or a `/model` answer (a display name back to its
#      id); sidechain and <synthetic> rows never count; a `/model` answer
#      outside the grammar ("Default …") ⇒ rc 1; no word / no file ⇒ rc 1; a
#      transcript longer than the read budget still reads its tail
#   B  bin/fleet-claude.sh on `--resume <sid>`: the transcript's model replaces
#      FLEET_MODEL; the same family keeps FLEET_MODEL as spelled; a caller's own
#      --model wins unless the wrapper marks FLEET_RESUME_MODEL_FOLLOW=1; found
#      in another project dir too; FLEET_RESUME_MODEL=0, no --resume, no
#      transcript ⇒ byte for byte as before
#   C  bin/fleet-session-wrap.sh marks both resume roads (park wake, ↵) and
#      clears the mark after every launch
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_tally
WORK=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/resume-model-st.XXXXXX")" && pwd)
trap 'rm -rf "$WORK"' EXIT
eq() { [ "$2" = "$3" ] && st_ok "$1" || st_miss "$1 — got [$2], want [$3]"; }
TM="$BIN/fleet-transcript-model.py"

asst() { printf '{"type":"assistant","isSidechain":%s,"message":{"role":"assistant","model":"%s","content":[]}}\n' "${2:-false}" "$1"; }
said() { printf '{"type":"user","isSidechain":false,"message":{"role":"user","content":"<local-command-stdout>%s</local-command-stdout>"}}\n' "$1"; }

# --- A the reader -----------------------------------------------------------------
t="$WORK/a.jsonl"
{ asst claude-opus-5-5; said 'Set model to `Fable 5.2` and saved as your default for new sessions'
  asst claude-haiku-5-5 true; asst '<synthetic>'; } > "$t"
eq "A: a /model answer after the last turn" "$(python3 "$TM" "$t")" "claude-fable-5-2"
asst claude-sonnet-5-5 >> "$t"
eq "A: an assistant row after it" "$(python3 "$TM" "$t")" "claude-sonnet-5-5"
said 'Kept model as `Opus 5.5 (1M context)`' >> "$t"
eq "A: a kept 1M model" "$(python3 "$TM" "$t")" "claude-opus-5-5[1m]"
said 'Set model to Default (recommended)' >> "$t"
python3 "$TM" "$t" >/dev/null; eq "A: a default /model ⇒ rc 1" "$?" 1
printf '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"Set model to `Fable 5.2`"}]}}\n' > "$WORK/q.jsonl"
python3 "$TM" "$WORK/q.jsonl" >/dev/null; eq "A: quoted text is no /model answer" "$?" 1
python3 "$TM" "$WORK/none.jsonl" >/dev/null 2>&1; eq "A: no file ⇒ rc 1" "$?" 1
{ asst claude-fable-5-2; i=0; while [ $i -lt 200 ]; do said 'x'; i=$((i + 1)); done; } > "$WORK/long.jsonl"
eq "A: only the tail is read" "$(FLEET_TRANSCRIPT_MODEL_BYTES=4096 python3 "$TM" "$WORK/long.jsonl"; echo "rc=$?")" "rc=1"
eq "A: within the budget" "$(python3 "$TM" "$WORK/long.jsonl")" "claude-fable-5-2"

# --- B the launcher ---------------------------------------------------------------
cat > "$WORK/claude" <<'EOF'
#!/bin/sh
if [ "$1" = --help ]; then echo 'Options:  --agent <agent>'; exit 0; fi
for a in "$@"; do printf '%s\n' "$a"; done
EOF
chmod +x "$WORK/claude"
SID=11111111-2222-3333-4444-555555555555
mkdir -p "$WORK/proj" "$WORK/cwd"
CWD=$(cd "$WORK/cwd" && pwd)
PD="$WORK/proj/$(printf '%s' "$CWD" | LC_ALL=C tr -c 'A-Za-z0-9' '-')"
mkdir -p "$PD"
{ asst claude-opus-5-5; said 'Set model to `Fable 5.2` and saved as your default for new sessions'; } > "$PD/$SID.jsonl"
fc() { ( cd "$CWD" && env -u TMUX -u TMUX_PANE -u FLEET_CRED_SID -u FLEET_CRED_PROXY -u FLEET_RESUME_MODEL_FOLLOW \
           CLAUDE_PROJECTS_DIR="$WORK/proj" FLEET_CLAUDE_BIN="$WORK/claude" FLEET_MCP=0 FLEET_AGENT_CFG=0 FLEET_MOD=0 \
           FLEET_STATUS_7501=0 FLEET_AGENT=claude FLEET_PRETRUST=0 FLEET_MODEL=opus "$@" 2>/dev/null | paste -sd' ' - ); }
eq "B: a resume keeps its /model" "$(fc bash "$BIN/fleet-claude.sh" --resume "$SID")" "--resume $SID --model claude-fable-5-2"
eq "B: no --resume ⇒ as before" "$(fc bash "$BIN/fleet-claude.sh" x)" "--model opus x"
eq "B: FLEET_RESUME_MODEL=0 ⇒ as before" "$(fc env FLEET_RESUME_MODEL=0 bash "$BIN/fleet-claude.sh" --resume "$SID")" "--model opus --resume $SID"
eq "B: a caller's --model wins" "$(fc bash "$BIN/fleet-claude.sh" --model sonnet --resume "$SID")" "--model sonnet --resume $SID"
eq "B: …unless the wrapper marks it its kept policy" \
  "$(fc env FLEET_RESUME_MODEL_FOLLOW=1 bash "$BIN/fleet-claude.sh" --model sonnet --resume "$SID")" "--resume $SID --model claude-fable-5-2"
eq "B: the same family keeps FLEET_MODEL as spelled" \
  "$(fc env FLEET_MODEL='fable[1m]' bash "$BIN/fleet-claude.sh" --resume "$SID")" "--model fable[1m] --resume $SID"
OTHER=22222222-2222-3333-4444-555555555555
mkdir -p "$WORK/proj/-elsewhere"; asst claude-sonnet-5-5 > "$WORK/proj/-elsewhere/$OTHER.jsonl"
eq "B: a transcript in another project dir" "$(fc bash "$BIN/fleet-claude.sh" --resume "$OTHER")" "--resume $OTHER --model claude-sonnet-5-5"
NONE=33333333-2222-3333-4444-555555555555
eq "B: no transcript ⇒ as before" "$(fc bash "$BIN/fleet-claude.sh" --resume "$NONE")" "--model opus --resume $NONE"

# --- C the wrapper's marks --------------------------------------------------------
W="$BIN/fleet-session-wrap.sh"
eq "C: both resume roads mark FLEET_RESUME_MODEL_FOLLOW" "$(grep -c 'export FLEET_RESUME_MODEL_FOLLOW=1' "$W")" 2
grep -q 'unset FLEET_PARK_RESUME FLEET_RESUME_MODEL_FOLLOW' "$W" \
  && st_ok "C: the mark is cleared after every launch" || st_miss "C: the mark is not cleared after a launch"

st_done
