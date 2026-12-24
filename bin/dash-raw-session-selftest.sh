#!/bin/bash
# dash-raw-session-selftest.sh — hermetic tests for the RAW (non-issue-bound)
# scratch session (issues #214, #290). Two surfaces:
#   1. bin/dash-raw-session.sh spawns a plain claude window — marked @raw=1, NO
#      @issue, carrying @worktree, named `scratch-N`/custom — in its OWN
#      `scratch-<N>` git worktree off the base branch (issue #290), and cap-checked.
#   2. bin/.fleet-restore-resolve.py keeps independent raw scratch paths (#680),
#      excluding shared-base rows while keeping normal WIN rows + old maps.
#
# No network: a REAL local git repo stands in for $FLEET_MAIN (git worktree add
# runs for real, creating sibling `main-scratch-N` worktrees under the temp dir),
# `origin` is absent so the spawner falls back to the local base branch. A fake
# `tmux` logs new-window/set-window-option/display-message so we can assert what it
# spawns; fleet-claude.sh is never executed (new-window is faked).
#
#   A. happy spawn        → worktree scratch-1 off base; new-window(-n scratch-1,
#                           -c <worktree>, -d), @raw=1 + @worktree set, no @issue
#   B. cap refusal        → per-fleet cap reached → NO new-window, NO worktree
#   C. N allocation        → an existing scratch-1 branch → next worktree is scratch-2
#   D. restore excludes    → resolver drops a @raw=1 row, keeps a normal WIN row
#   E. old-map back-compat → a 6-field WIN row (pre-#214, no @raw) is still kept
#
# Optional --name at creation — the name also prefills an unsent draft; the @raw=1
# / no-@issue / @worktree invariants hold regardless:
#   F. --name foo          → window named `foo`, still @raw=1 + @worktree + no @issue
#   G. empty --name        → auto `scratch-N`
#   H. custom collision    → a live `foo` window → the next one is `foo-2`
#   I. reserved name       → --name plan/dash/backlog → fallback `scratch-N` + note
#   J. empties-after-sanitize → --name '###' → fallback `scratch-N` + note
#   K. sanitization        → control chars / `#` stripped, case/spacing kept, ≤24 chars
#   L. positional target   → --name foo <sess> still spawns `foo` into <sess>
#   M. dash ⌃s (--bg, #444) → spawns instantly with NO prompt: the slow half is
#                           dispatched via run-shell -b (SILENCED — stdout would
#                           become a view-mode overlay on the dash, #446) and still
#                           lands scratch-N (a --bg --name flows through --name-file)
#
# Exit 0 = pass; non-zero = fail (prints the failing assertion + captured output).
set -uo pipefail
# The fixture owns its dispatch authority; never inherit a live worker's Hub.
export CCQUOTA_FLEET=0 FLEET_TASK_AUTHORITY='' FLEET_SKIP_GLOBAL_CONF=1
unset FLEET_DISPATCH

BIN="$(cd "$(dirname "$0")" && pwd)"
RAW="$BIN/dash-raw-session.sh"
LIB="$BIN/fleet-lib.sh"
RESOLVE="$BIN/.fleet-restore-resolve.py"
for f in "$RAW" "$LIB" "$RESOLVE"; do
  [ -f "$f" ] || { echo "selftest: $f missing" >&2; exit 2; }
done
command -v python3 >/dev/null 2>&1 || { echo "selftest: python3 absent — SKIP" >&2; exit 0; }
command -v git >/dev/null 2>&1 || { echo "selftest: git absent — SKIP" >&2; exit 0; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/raw-selftest.XXXXXX")" || exit 2
trap 'rm -rf "$WORK"' EXIT

pass=0
ok()   { pass=$((pass+1)); printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1" >&2; [ -n "${2:-}" ] && printf -- '--- output ---\n%s\n' "$2" >&2; exit 1; }

mkdir -p "$WORK/bin" "$WORK/fakebin" "$WORK/conf" "$WORK/tmp/.claude-dash"
NEWWIN_LOG="$WORK/newwin"; OPTS_LOG="$WORK/opts"; DISPLAY_LOG="$WORK/display"; SELECT_LOG="$WORK/select"; RS_LOG="$WORK/runshell"
PREFILL_LOG="$WORK/prefill"

ln -s "$RAW" "$WORK/bin/dash-raw-session.sh"
ln -s "$LIB" "$WORK/bin/fleet-lib.sh"
ln -s "$BIN/fleet_dispatch.py" "$WORK/bin/fleet_dispatch.py"
ln -s "$BIN/fleet-ui-lang.sh" "$WORK/bin/fleet-ui-lang.sh"   # fleet_ui_fail (issue #1618)
ln -s "$BIN/fleet-codex-session.py" "$WORK/bin/fleet-codex-session.py"
# Record the async prefill handoff; scratch-prefill-selftest.sh tests delivery.
cat > "$WORK/bin/scratch-prefill.py" <<'PY'
import json, os, sys
from pathlib import Path
socket, pane, filename, warm = sys.argv[1:]
path = Path(filename)
Path(os.environ['PREFILL_LOG']).write_text(json.dumps({
    'socket': socket, 'pane': pane, 'warm': warm, 'draft': path.read_text(),
    'file': filename,
}, ensure_ascii=False))
path.unlink()
PY

# --- a real base checkout stands in for $FLEET_MAIN (issue #290) ---------------
MAIN="$WORK/main"
git init -q "$MAIN"
git -C "$MAIN" config user.email t@t; git -C "$MAIN" config user.name t
printf 'seed\n' > "$MAIN/f"; git -C "$MAIN" add f; git -C "$MAIN" commit -qm seed
BASE_BR="$(git -C "$MAIN" branch --show-current)"
. "$BIN/selftest-repo-fixture.sh"
fx_repo "$WORK/conf" testsess acme/widgets FLEET_MAIN="$MAIN" FLEET_BASE_BRANCH="$BASE_BR"

reset_scratch() {   # drop every scratch-* worktree + branch so N is predictable per case
  local d b
  for d in "$WORK"/main-scratch-*; do
    [ -e "$d" ] && git -C "$MAIN" worktree remove --force "$d" >/dev/null 2>&1
  done
  for b in $(git -C "$MAIN" for-each-ref --format='%(refname:short)' 'refs/heads/scratch-*' 2>/dev/null); do
    git -C "$MAIN" branch -D "$b" >/dev/null 2>&1
  done
  git -C "$MAIN" worktree prune >/dev/null 2>&1
}

# --- fake tmux: strip -L/-S <sock>; answer session_name; LOG + EXECUTE run-shell
# (so the backgrounded ⌃s spawn, issue #304, actually runs and its new-window/
# worktree are observable, mirroring real `run-shell -b`); log the mutations. ----
cat > "$WORK/fakebin/tmux" <<'TMUXFAKE'
#!/bin/bash
if [ "${1:-}" = "-L" ] || [ "${1:-}" = "-S" ]; then shift 2; fi
cmd="${1:-}"; [ "$#" -gt 0 ] && shift
case "$cmd" in
  run-shell)
    [ "${1:-}" = "-b" ] && shift
    printf '%s\n' "$1" >> "$RS_LOG"          # prove the spawn was backgrounded
    [ "${TMUX_DISPATCH_FAIL:-0}" = 1 ] && exit 1
    sh -c "$1" ;;                            # mirror real run-shell: actually run it
  display-message)
    case "$*" in
      *-p*) case "$*" in
              *session_name*) echo "${SESS_NAME:-testsess}";;
              *pane_id*)      echo '%9';;
              *@issue*)       echo "${ORIGIN_PROBE:-}";;   # fleet_origin_key's caller-pane probe (case N)
              *) echo "";; esac ;;
      *)    printf '%s\n' "$*" >> "$DISPLAY_LOG" ;;
    esac ;;
  list-windows)     printf '%s\n' "${WINS:-}" ;;                 # -F window_name (ignored: WINS is the name set)
  new-window)       printf 'NEWWIN %s\n' "$*" >> "$NEWWIN_LOG"; echo '@9' ;;   # -P -F window_id
  set-window-option) printf 'SETOPT %s\n' "$*" >> "$OPTS_LOG" ;;
  select-window)    printf 'SELECT %s\n' "$*" >> "$SELECT_LOG" ;;
  *) : ;;
esac
exit 0
TMUXFAKE
chmod +x "$WORK/fakebin/tmux"

# run the raw spawner. The per-case env (WINS, FLEET_MAX_SESSIONS,
# FLEET_SPAWN_FOCUS) is set as a prefix on the `run_raw` call — bash exports those
# into the function's command environment, so the child `bash` inherits them. Any
# args passed to run_raw are forwarded to the script (--name / --bg / positional
# <target-session>).
run_raw() {
  : > "$NEWWIN_LOG"; : > "$OPTS_LOG"; : > "$DISPLAY_LOG"; : > "$SELECT_LOG"; : > "$RS_LOG"; : > "$PREFILL_LOG"
  PATH="$WORK/fakebin:$PATH" TMPDIR="$WORK/tmp" FLEET_CONF_DIR="$WORK/conf" \
  FLEET_REPO="acme/widgets" FLEET_MAIN="$MAIN" FLEET_BASE_BRANCH="$BASE_BR" \
  FLEET_GLOBAL_MAX_SESSIONS="${GMAX:-0}" \
  DISPLAY_LOG="$DISPLAY_LOG" NEWWIN_LOG="$NEWWIN_LOG" OPTS_LOG="$OPTS_LOG" SELECT_LOG="$SELECT_LOG" RS_LOG="$RS_LOG" PREFILL_LOG="$PREFILL_LOG" \
    bash "$WORK/bin/dash-raw-session.sh" "$@" >"$WORK/out" 2>"$WORK/err"
}

# ============================ A: happy spawn =================================
reset_scratch
WINS=$'plan\ndash' FLEET_MAX_SESSIONS=0 FLEET_SPAWN_FOCUS=1 run_raw
grep -q 'NEWWIN' "$NEWWIN_LOG"             || fail "A a raw window was not created" "$(cat "$WORK/err")"
grep -q -- '-n scratch-1\b' "$NEWWIN_LOG"  || fail "A window not named 'scratch-1'" "$(cat "$NEWWIN_LOG")"
grep -q -- "-c $WORK/main-scratch-1" "$NEWWIN_LOG" || fail "A window not opened in the scratch worktree" "$(cat "$NEWWIN_LOG")"
grep -q -- '-d' "$NEWWIN_LOG"              || fail "A raw spawn should be -d (non-invasive)" "$(cat "$NEWWIN_LOG")"
grep -q 'SETOPT .*@raw 1' "$OPTS_LOG"      || fail "A @raw=1 marker not set" "$(cat "$OPTS_LOG")"
grep -q "SETOPT .*@worktree $WORK/main-scratch-1" "$OPTS_LOG" || fail "A @worktree not set to the worktree path" "$(cat "$OPTS_LOG")"
grep -q '@issue' "$OPTS_LOG"               && fail "A a raw window must NOT get an @issue" "$(cat "$OPTS_LOG")"
grep -q 'SELECT .*@9' "$SELECT_LOG"        || fail "A FLEET_SPAWN_FOCUS=1 should jump to the new window" "$(cat "$SELECT_LOG")"
[ -d "$WORK/main-scratch-1" ]              || fail "A a real scratch-1 worktree must exist" "$(git -C "$MAIN" worktree list)"
git -C "$MAIN" show-ref --verify -q refs/heads/scratch-1 || fail "A a scratch-1 branch must exist"
# worktree is off the base branch (its HEAD == base tip)
[ "$(git -C "$WORK/main-scratch-1" rev-parse HEAD)" = "$(git -C "$MAIN" rev-parse "$BASE_BR")" ] \
  || fail "A scratch worktree must be created off the base branch"
# SILENCE (issue #446): a spawn must print NOTHING on stdout. Under `run-shell -b`
# (the ⌃s path) tmux turns a backgrounded job's stdout into a VIEW-MODE overlay on
# the invoking pane — i.e. one stray line (`git worktree add`'s "HEAD is now at …")
# covers the dash until the user presses Esc.
[ -s "$WORK/out" ] && fail "A the spawn must be silent on stdout (run-shell would overlay it on the dash)" "$(cat "$WORK/out")"
[ -s "$PREFILL_LOG" ] && fail "A an unnamed scratch must keep an empty input"
[ -s "$DISPLAY_LOG" ] && fail "A a spawn that works draws NO line — the window is the answer (issue #1618)" "$(cat "$DISPLAY_LOG")"
ok "A raw spawn creates a @raw scratch-1 WORKTREE off base, @worktree set, no @issue"

# ============================ B: cap refusal ================================
# per-fleet cap of 1 with one live non-panel worker window ⇒ refuse before spawning.
reset_scratch
WINS=$'plan\nworker-1' FLEET_MAX_SESSIONS=1 run_raw; rc_b=$?
[ -s "$NEWWIN_LOG" ] && fail "B a cap refusal must NOT create a window" "$(cat "$NEWWIN_LOG")"
[ -e "$WORK/main-scratch-1" ] && fail "B a cap refusal must NOT create a worktree" "$(git -C "$MAIN" worktree list)"
grep -qi 'capacity' "$DISPLAY_LOG"       || fail "B cap refusal should surface a capacity message" "$(cat "$DISPLAY_LOG")"
[ "$(wc -l < "$DISPLAY_LOG" | tr -d ' ')" = 1 ] || fail "B a refusal is EXACTLY one line (issue #1618)" "$(cat "$DISPLAY_LOG")"
grep -q '^✗ \|✗ ' "$DISPLAY_LOG"        || fail "B the refusal goes through fleet_ui_fail ('✗ <reason>', issue #1618)" "$(cat "$DISPLAY_LOG")"
grep -qi 'capacity' "$WORK/err"          || fail "B the cap reason must reach STDERR — a headless (cross-fleet) caller never sees the toast (issue #683)" "$(cat "$WORK/err")"
[ "$rc_b" = 2 ]                          || fail "B a cap refusal exits 2 (retry-later class), matching dash-issue-session.sh (issue #683)" "rc=$rc_b"
ok "B raw spawn honours the session cap (refuses, no window, no worktree)"

# ============================ C: N allocation ===============================
# a pre-existing scratch-1 branch/worktree ⇒ the next spawn allocates scratch-2.
reset_scratch
git -C "$MAIN" worktree add -q -b scratch-1 "$WORK/main-scratch-1" >/dev/null 2>&1
WINS=$'plan\ndash' FLEET_MAX_SESSIONS=0 run_raw
grep -q -- '-n scratch-2\b' "$NEWWIN_LOG" || fail "C an existing scratch-1 should push the next to scratch-2" "$(cat "$NEWWIN_LOG")"
[ -d "$WORK/main-scratch-2" ]             || fail "C a real scratch-2 worktree must exist" "$(git -C "$MAIN" worktree list)"
ok "C an existing scratch-1 branch makes the next worktree 'scratch-2'"

# ==================== F: --name names the window (issue #225) ================
reset_scratch
WINS=$'plan\ndash' FLEET_MAX_SESSIONS=0 run_raw --name foo
grep -q -- '-n foo\b' "$NEWWIN_LOG"    || fail "F --name foo should name the window foo" "$(cat "$NEWWIN_LOG")"
grep -q -- "-c $WORK/main-scratch-1" "$NEWWIN_LOG" || fail "F a named raw window still lives in a scratch worktree" "$(cat "$NEWWIN_LOG")"
grep -q 'SETOPT .*@raw 1' "$OPTS_LOG"  || fail "F a named raw window must still be @raw=1" "$(cat "$OPTS_LOG")"
grep -q 'SETOPT .*@worktree' "$OPTS_LOG" || fail "F a named raw window must still carry @worktree" "$(cat "$OPTS_LOG")"
grep -q '@issue' "$OPTS_LOG"           && fail "F a named raw window must NOT get an @issue" "$(cat "$OPTS_LOG")"
ok "F --name foo → window 'foo', still @raw=1 + @worktree and no @issue"

# ==================== G: empty --name keeps the auto name ====================
reset_scratch
WINS=$'plan\ndash' FLEET_MAX_SESSIONS=0 run_raw --name ''
grep -q -- '-n scratch-1\b' "$NEWWIN_LOG" || fail "G empty --name should fall back to auto scratch-N" "$(cat "$NEWWIN_LOG")"
ok "G an empty --name keeps the auto 'scratch-N' name"

# ==================== H: custom-name dedup ==================================
reset_scratch
WINS=$'plan\nfoo' FLEET_MAX_SESSIONS=0 run_raw --name foo
grep -q -- '-n foo-2\b' "$NEWWIN_LOG" || fail "H a taken custom name should get a -2 suffix" "$(cat "$NEWWIN_LOG")"
ok "H a live 'foo' window makes the next --name foo → 'foo-2'"

# ==================== I: reserved panel names fall back ======================
for r in plan dash backlog; do
  reset_scratch
  WINS=$'other' FLEET_MAX_SESSIONS=0 run_raw --name "$r"
  grep -q -- '-n scratch-1\b' "$NEWWIN_LOG" || fail "I reserved --name $r should fall back to scratch-N" "$(cat "$NEWWIN_LOG")"
  grep -qi 'reserved' "$DISPLAY_LOG"        || fail "I reserved --name $r should surface a note" "$(cat "$DISPLAY_LOG")"
done
ok "I --name plan/dash/backlog → fallback 'scratch-N' + a reserved note"

# ==================== J: empties-after-sanitize falls back ===================
reset_scratch
WINS=$'other' FLEET_MAX_SESSIONS=0 run_raw --name '###'
grep -q -- '-n scratch-1\b' "$NEWWIN_LOG"       || fail "J a name that sanitizes empty should fall back to scratch-N" "$(cat "$NEWWIN_LOG")"
grep -qi 'empty after sanitize' "$DISPLAY_LOG"  || fail "J empties-after-sanitize should surface a note" "$(cat "$DISPLAY_LOG")"
ok "J --name '###' (empties after sanitize) → fallback 'scratch-N' + note"

# ==================== K: sanitization (strip / preserve / cap) ===============
# tab (control char) + '#' stripped; internal space + casing preserved.
reset_scratch
WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw --name $'A\tB C#D'
grep -qF -- '-n AB CD -c' "$NEWWIN_LOG" || fail "K control chars + '#' stripped, space/case kept" "$(cat "$NEWWIN_LOG")"
# length cap: a 36-char name is truncated to 24.
reset_scratch
WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw --name 'ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789'
grep -q -- '-n ABCDEFGHIJKLMNOPQRSTUVWX\b' "$NEWWIN_LOG" || fail "K a long name should be capped at ~24 chars" "$(cat "$NEWWIN_LOG")"
ok "K sanitize strips control chars + '#', preserves case/spacing, caps at ~24"

# ==================== K2: the cap is DISPLAY width, locale-proof (#534) ======
# The dash prompt line now hands its text over as the window NAME, so a Chinese
# name is the common case. The cap must count TERMINAL COLUMNS (a CJK glyph is 2),
# not code points or bytes: 24 cols = 24 ASCII or 12 CJK. And it must not depend on
# the locale of the process that runs the spawn: under C, a byte-wise `cut -c` split
# the last glyph in half (a lone lead byte = mojibake in the tmux status line).
# "修复 仪表盘 粘贴问题 这是一个很长的名字" → cells: 修复(4)+sp 仪表盘(6)+sp 粘贴问题(8)+sp 这(2)
# = 23; 是 would be 25 > 24, so the clip is `修复 仪表盘 粘贴问题 这`.
reset_scratch
WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw --name '修复 仪表盘 粘贴问题 这是一个很长的名字'
grep -qF -- '-n 修复 仪表盘 粘贴问题 这 -c' "$NEWWIN_LOG" || fail "K2 a CJK name must be capped at 24 display COLUMNS (12 glyphs), spaces kept" "$(cat "$NEWWIN_LOG")"
reset_scratch
LC_ALL=C LANG=C WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw --name '修复 仪表盘 粘贴问题 这是一个很长的名字'
grep -qF -- '-n 修复 仪表盘 粘贴问题 这 -c' "$NEWWIN_LOG" || fail "K2 the same clip under LC_ALL=C — never a half glyph" "$(cat "$NEWWIN_LOG")"
reset_scratch
WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw --name '  a b  c  '
grep -qF -- '-n a b  c -c' "$NEWWIN_LOG" || fail "K2 internal spaces (even doubled) are kept; only the ends are trimmed" "$(cat "$NEWWIN_LOG")"
ok "K2 the name cap is 24 display columns (CJK=2), locale-proof, spaces kept (#534)"

# ==================== L: positional target alongside --name ==================
reset_scratch
WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw --name foo othersess
grep -q -- '-n foo\b' "$NEWWIN_LOG"       || fail "L --name foo <sess> should still name the window foo" "$(cat "$NEWWIN_LOG")"
grep -q -- '-t othersess:' "$NEWWIN_LOG"  || fail "L a positional <target-session> should still be honored" "$(cat "$NEWWIN_LOG")"
ok "L --name foo <target-session> spawns 'foo' into the target"

# ==================== N: spawn provenance, and no spawning across fleets ======
# A raw scratch spawned FROM a scratch pane (@worktree=…-scratch-5; the probe is
# `@issue|@worktree|pane_current_path`) creates no Parent relationship.
# Spawning INTO another fleet from a fleet pane (the old cross-fleet handoff move,
# #516) is refused since #980 — one fleet per login holds every repo. A caller whose
# session is no fleet (no conf: an ad-hoc tmux) is headless and may name one.
reset_scratch
TMUX=fake TMUX_PANE=%5 SESS_NAME=srcfleet ORIGIN_PROBE="|$WORK/main-scratch-5|$WORK/main-scratch-5"   WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw --name same srcfleet
grep -qE '@origin(_fid|_wid|_gen)? ' "$OPTS_LOG" && fail "N a new session must not inherit Parent ancestry" "$(cat "$OPTS_LOG")"
reset_scratch
TMUX=fake TMUX_PANE=%5 SESS_NAME=srcfleet ORIGIN_PROBE="|$WORK/main-scratch-5|$WORK/main-scratch-5"   WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw --name adhoc dstfleet
grep -q 'NEWWIN' "$NEWWIN_LOG" || fail "N a caller in a NON-fleet session (no conf) is headless — it may name a fleet" "$(cat "$WORK/err")"
mkdir -p "$WORK/conf/fleets/srcfleet"; : > "$WORK/conf/fleets/srcfleet/conf"
for extra in '' '--origin issue-77'; do
  reset_scratch
  # shellcheck disable=SC2086
  TMUX=fake TMUX_PANE=%5 SESS_NAME=srcfleet ORIGIN_PROBE="|$WORK/main-scratch-5|$WORK/main-scratch-5"   WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw --name cross $extra dstfleet
  rc_x=$?
  [ "$rc_x" -eq 1 ] || fail "N a spawn into ANOTHER fleet from a fleet pane must be refused (exit 1) [$extra], got $rc_x" "$(cat "$WORK/err")"
  grep -q 'NEWWIN' "$NEWWIN_LOG" && fail "N a refused cross-fleet spawn must create no window [$extra]" "$(cat "$NEWWIN_LOG")"
  grep -q 'one fleet per login' "$WORK/err" || fail "N the refusal must say why on stderr [$extra]" "$(cat "$WORK/err")"
done
[ -e "$WORK/main-scratch-1" ] && fail "N a refused cross-fleet spawn must create no worktree"
reset_scratch
TMUX=fake TMUX_PANE=%5 SESS_NAME=srcfleet ORIGIN_PROBE="|$WORK/main-scratch-5|$WORK/main-scratch-5"   WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw --name own srcfleet
grep -q 'NEWWIN' "$NEWWIN_LOG" || fail "N naming the caller's OWN fleet still spawns" "$(cat "$WORK/err")"
rm -rf "$WORK/conf/fleets/srcfleet"
reset_scratch
# A caller that read the header and passed its worktree BASENAME (the live
# `--origin cd-conductor-scratch-52` that left #4591 ungrouped on the monorepo
# dash): canonicalized to the scratch KEY, never stamped verbatim.
TMUX=fake TMUX_PANE=%5 SESS_NAME=srcfleet ORIGIN_PROBE="|$WORK/main-scratch-5|$WORK/main-scratch-5"   WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw --name typo --origin cd-conductor-scratch-5 --origin-wid old/11111111-1111-4111-8111-111111111111 --id-parent 11111111-1111-4111-8111-111111111111 srcfleet
grep -qE '@origin(_fid|_wid|_gen)? ' "$OPTS_LOG" && fail "N a new session must not inherit Parent ancestry" "$(cat "$OPTS_LOG")"
reset_scratch
# An UNSTAMPED scratch caller (no @worktree — a fleet-restore-recreated window;
# the live #4594 case): detected from the pane cwd alone.
TMUX=fake TMUX_PANE=%5 SESS_NAME=srcfleet ORIGIN_PROBE="||$WORK/main-scratch-5"   WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw --name bare srcfleet
grep -qE '@origin(_fid|_wid|_gen)? ' "$OPTS_LOG" && fail "N a new session must not inherit Parent ancestry" "$(cat "$OPTS_LOG")"
ok "N legacy Parent inputs are inert; cross-fleet refusal remains"

# ==================== M: dash ⌃s spawns instantly (--bg) =====================
# ⌃s has NO name popup any more (issue #444): the keypress runs the cheap refusals
# inline and hands the fetch + worktree add + window launch to run-shell -b (#304),
# so the dash returns instantly and the scratch lands in the background. --bg with
# a --name still stages the (arbitrary user) text through a --name-file re-exec
# rather than interpolating it into the run-shell string.
reset_scratch
WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw --bg
grep -q -- '-n scratch-1\b' "$NEWWIN_LOG" || fail "M --bg should still land an auto scratch-N window" "$(cat "$NEWWIN_LOG")"
grep -q 'dash-raw-session.sh' "$RS_LOG"    || fail "M the ⌃s spawn must be dispatched via run-shell -b" "$(cat "$RS_LOG")"
grep -q -- '--name-file=' "$RS_LOG"        && fail "M an unnamed --bg spawn should stage no name file" "$(cat "$RS_LOG")"
grep -q -- '>/dev/null 2>&1' "$RS_LOG"     || fail "M the backgrounded spawn must be redirected (run-shell stdout = view-mode overlay on the dash, #446)" "$(cat "$RS_LOG")"
[ -s "$WORK/out" ]                         && fail "M --bg must print nothing on stdout" "$(cat "$WORK/out")"
[ -d "$WORK/main-scratch-1" ]              || fail "M --bg must create the real scratch worktree" "$(git -C "$MAIN" worktree list)"
reset_scratch
WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw --bg --name mybox
grep -q -- '-n mybox\b' "$NEWWIN_LOG" || fail "M --bg --name should carry the name through" "$(cat "$NEWWIN_LOG")"
grep -q -- '--name-file=' "$RS_LOG"   || fail "M a named --bg spawn must pass the name via --name-file" "$(cat "$RS_LOG")"
# a cap refusal is still synchronous (visible), and never reaches the background.
reset_scratch
WINS=$'plan\nworker-1' FLEET_MAX_SESSIONS=1 run_raw --bg
[ -s "$RS_LOG" ]      && fail "M a cap refusal must NOT dispatch a background spawn" "$(cat "$RS_LOG")"
[ -s "$NEWWIN_LOG" ]  && fail "M a cap refusal must NOT create a window" "$(cat "$NEWWIN_LOG")"
grep -qi 'capacity' "$DISPLAY_LOG" || fail "M a --bg cap refusal should still surface a message" "$(cat "$DISPLAY_LOG")"
ok "M dash ⌃s (--bg) spawns instantly — backgrounded, no prompt, refusals stay sync"

TMUX_DISPATCH_FAIL=1 WINS=plan FLEET_MAX_SESSIONS=0 run_raw --bg --name failed --prompt 'must not start'; rc_m=$?
[ "$rc_m" = 1 ] || fail "M failed background dispatch must exit 1 (#683)" "rc=$rc_m"
grep -q 'dash-raw-session: background dispatch failed' "$WORK/err" || fail "M dispatch failure must reach stderr" "$(cat "$WORK/err")"
[ -s "$NEWWIN_LOG" ] && fail "M dispatch failure must not create a window"
[ -e "$WORK/main-scratch-1" ] && fail "M dispatch failure must not create a worktree"
for staged in "$WORK/tmp"/dash-raw.*; do
  [ -e "$staged" ] && fail "M failed dispatch must clean up staged name/prompt files"
done
ok "M failed background dispatch reports rc1 + stderr and cleans up staged inputs (#683)"

# ==================== N: --prompt seeds the scratch (CLI / handoff) ============
# A CLI or cross-fleet-handoff caller hands its text over as --prompt (the dash
# prompt line did too until #534; it now sends --name-file — K2 above). The seed rides in a task file read at launch — `fleet-claude.sh
# "$(cat <tf>)"`, the worker-seed handoff — never inline in the command string; a
# --bg --prompt stages it through --prompt-file (never into the run-shell string);
# a whitespace-only prompt is a plain scratch.
reset_scratch; rm -rf "$WORK/tmp/.claude-dash/fleets" "$WORK/tmp/.claude-dash/global"
WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw --prompt $'audit the dash binds for "$(injection)" risks'
grep -q -- '-n scratch-1\b' "$NEWWIN_LOG"  || fail "N --prompt must still land a scratch-N window" "$(cat "$NEWWIN_LOG")"
grep -q 'SETOPT .*@raw 1' "$OPTS_LOG"      || fail "N a seeded scratch is still @raw=1" "$(cat "$OPTS_LOG")"
grep -q '@issue' "$OPTS_LOG"               && fail "N a seeded scratch must NOT get an @issue" "$(cat "$OPTS_LOG")"
grep -qF -- "fleet-session-wrap.sh' --agent claude \"\$(cat '" "$NEWWIN_LOG" || fail "N the seed must ride in a task file read at launch (\"\$(cat <tf>)\")" "$(cat "$NEWWIN_LOG")"
grep -qF -- 'injection' "$NEWWIN_LOG"      && fail "N the prompt text must NEVER be interpolated into the new-window command" "$(cat "$NEWWIN_LOG")"
tf="$(grep -o "cat '[^']*task_scratch-1.txt'" "$NEWWIN_LOG" | head -1 | sed "s/^cat '//; s/'$//")"
[ -n "$tf" ] && [ -f "$tf" ]               || fail "N the task file task_scratch-1.txt must exist" "$(cat "$NEWWIN_LOG")"
[ "$(cat "$tf")" = $'audit the dash binds for "$(injection)" risks' ] || fail "N the task file must hold the prompt verbatim" "$(cat "$tf")"
[ -s "$DISPLAY_LOG" ]                      && fail "N a seeded spawn that works draws NO line (issue #1618)" "$(cat "$DISPLAY_LOG")"
# --bg --prompt: staged through --prompt-file, lands, and the text never touches run-shell
reset_scratch
WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw --bg --prompt 'bg seeded task'
grep -q -- '-n scratch-1\b' "$NEWWIN_LOG"  || fail "N --bg --prompt must land the scratch" "$(cat "$NEWWIN_LOG")"
grep -q -- '--prompt-file=' "$RS_LOG"      || fail "N a --bg --prompt spawn must stage the prompt via --prompt-file" "$(cat "$RS_LOG")"
grep -qF 'bg seeded task' "$RS_LOG"        && fail "N the prompt text must not be interpolated into the run-shell string" "$(cat "$RS_LOG")"
tf="$(grep -o "cat '[^']*task_scratch-1.txt'" "$NEWWIN_LOG" | head -1 | sed "s/^cat '//; s/'$//")"
[ "$(cat "$tf" 2>/dev/null)" = 'bg seeded task' ] || fail "N the --bg seed must reach the task file" "$(cat "$NEWWIN_LOG")"
# whitespace-only prompt → plain scratch (no task file, plain launch)
reset_scratch
WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw --prompt '   '
grep -q -- '-n scratch-1\b' "$NEWWIN_LOG"  || fail "N a blank --prompt must still spawn" "$(cat "$NEWWIN_LOG")"
grep -qF -- '$(cat' "$NEWWIN_LOG"          && fail "N a blank --prompt is a PLAIN scratch — no task-file launch" "$(cat "$NEWWIN_LOG")"
ok "N --prompt seeds the scratch via a task file (never inline), --bg stages it"

# ==================== N2: legacy charter is context, never a driver ==========
# Preserve its body and arguments, but the leading retired command cannot
# instruct the new ordinary session to recreate EPIC orchestration.
reset_scratch
WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw --prompt $'/fleet-epic-run --task T9\n\n<!-- fleet:epic repo=o/r short=x cap=4 -->\n# EPIC: x'
tf="$(grep -o "cat '[^']*task_scratch-1.txt'" "$NEWWIN_LOG" | head -1 | sed "s/^cat '//; s/'$//")"
want_line=$(sed -n "s/^FLEET_EPIC_RUN_LINE='\(.*\)'$/\1/p" "$BIN/dash-raw-session.sh")
[ -n "$want_line" ] || fail "N2 dash-raw-session.sh must define FLEET_EPIC_RUN_LINE"
[ "$(cat "$tf" 2>/dev/null)" = "${want_line}（参数：--task T9）"$'\n\n<!-- fleet:epic repo=o/r short=x cap=4 -->\n# EPIC: x' ] \
  || fail "N2 a legacy /fleet-epic-run first line must become the plain words, the charter kept" "$(cat "$tf" 2>/dev/null)"
printf '%s' "$want_line" | grep -qF 'EPIC_RETIRED' \
  || fail "N2 the legacy charter must identify retired orchestration"
reset_scratch
WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw --prompt '/fleet-epic-runner x'
tf="$(grep -o "cat '[^']*task_scratch-1.txt'" "$NEWWIN_LOG" | head -1 | sed "s/^cat '//; s/'$//")"
[ "$(cat "$tf" 2>/dev/null)" = '/fleet-epic-runner x' ] || fail "N2 any other seed is byte for byte" "$(cat "$tf" 2>/dev/null)"
ok "N2 an older charter remains readable with explicit retirement, never a driver instruction"

# ============================ D: restore includes scratch @raw ==============
out=$(printf 'scratch|%s|-|done|-|-|1\nissue-7|%s|7|working|#12|✓|\n__HUB__|%s|-\nlegacy-raw|%s|-|done|-|-|1\n' \
        "$WORK/main-scratch-1" "$WORK/main-issue-7" "$WORK/main" "$WORK/main" | python3 "$RESOLVE" "$WORK/main")
printf '%s\n' "$out" | grep -q $'^WIN\tissue-7\t'  || fail "D a normal WIN row must survive" "$out"
printf '%s\n' "$out" | grep -q $'^HUB\t'           || fail "D the HUB row must survive" "$out"
printf '%s\n' "$out" | awk -F'\t' '$2=="scratch" && $14=="1"{found=1} END{exit !found}' \
  || fail "D independent scratch must survive with the raw marker" "$out"
printf '%s\n' "$out" | grep -q 'legacy-raw' && fail "D shared-base raw must stay excluded" "$out"
ok "D the restore resolver keeps independent raw scratch, normal + hub rows"

# ============================ E: old-map back-compat ========================
# a pre-#214 WIN row has only 6 fields (no @raw) — raw defaults to '' → kept.
out=$(printf 'issue-9|%s|9|done|-|-\n' "$WORK/main-issue-9" | python3 "$RESOLVE")
printf '%s\n' "$out" | grep -q $'^WIN\tissue-9\t'  || fail "E a 6-field (pre-#214) WIN row must still parse+survive" "$out"
ok "E an old 6-field map row (no @raw) is unaffected"

# ==================== O: in-flight spawns count toward the cap (#531) ========
# A spawn's slow half (worktree add + window launch) holds no session slot until
# its window exists, so a FLOOD (the multi-line paste storm, a wedged key) could
# all pass the global cap before any landed a window — the 2026-09-03 incident:
# 244 concurrent `git worktree add`s, cap=4 bypassed, disk 30→6 GB. Each in-flight
# spawn now drops a marker that the cap counts. A fresh marker + a global cap of 1
# ⇒ the next spawn is refused BEFORE it creates a worktree.
reset_scratch
INFLIGHT="$WORK/tmp/.claude-dash/global/spawn-inflight"
mkdir -p "$INFLIGHT"; : > "$INFLIGHT/otherfleet.99999"     # one FRESH in-flight spawn elsewhere
GMAX=1 WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw
[ -s "$NEWWIN_LOG" ] && fail "O an in-flight spawn must count toward the cap (no window)" "$(cat "$NEWWIN_LOG")"
[ -e "$WORK/main-scratch-1" ] && fail "O a cap refusal from an in-flight marker must create no worktree" "$(git -C "$MAIN" worktree list)"
grep -qi 'capacity' "$DISPLAY_LOG" || fail "O the refusal should surface a capacity message" "$(cat "$DISPLAY_LOG")"
# …and a STALE marker (mtime older than the TTL) must NOT hold the slot — it ages
# out. Age the marker by mtime (a fixed past date, portable) rather than TTL=0,
# which second-granular mtimes defeat for a marker written this same second.
reset_scratch; : > "$DISPLAY_LOG"
touch -t 202001010000 "$INFLIGHT/otherfleet.99999"
GMAX=1 WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw
grep -q 'NEWWIN' "$NEWWIN_LOG" || fail "O a stale in-flight marker (past its TTL) must not wedge the cap" "$(cat "$WORK/err")"
rm -rf "$INFLIGHT"
ok "O in-flight spawn markers count toward the cap (fresh blocks, stale ages out)"

# ==================== O: --agent picks the agent CLI for THIS scratch (#547) ====
# `--agent codex` rides into the launcher's argv inside the new-window command
# (`fleet-claude.sh --agent codex`), survives the --bg re-exec, and an unknown
# token is dropped (fleet default) rather than embedded.
reset_scratch; : > "$NEWWIN_LOG"
WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw --agent codex
grep -qF -- "fleet-session-wrap.sh' --agent codex" "$NEWWIN_LOG" || fail "O --agent codex must reach the launcher inside the new-window command" "$(cat "$NEWWIN_LOG")"
[ -s "$DISPLAY_LOG" ]                      && fail "O a codex spawn that works draws NO line (issue #1618)" "$(cat "$DISPLAY_LOG")"
reset_scratch; : > "$NEWWIN_LOG"
WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw --bg --agent=codex --prompt 'seeded on codex'
grep -qF -- "fleet-session-wrap.sh' --agent codex \"\$(cat '" "$NEWWIN_LOG" || fail "O --bg --agent must survive the re-exec and precede the seed" "$(cat "$NEWWIN_LOG")"
reset_scratch; : > "$NEWWIN_LOG"
WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw --agent gemini
[ ! -s "$NEWWIN_LOG" ] || fail "O an unknown --agent must open nothing" "$(cat "$NEWWIN_LOG")"
[ ! -s "$NEWWIN_LOG" ] || fail "O unknown provider opened a window" "$(cat "$NEWWIN_LOG")"
reset_scratch; : > "$NEWWIN_LOG"
WINS=$'plan' FLEET_MAX_SESSIONS=0 run_raw
grep -q -- '--agent claude' "$NEWWIN_LOG" || fail "O default provider is frozen" "$(cat "$NEWWIN_LOG")"
ok "O --agent codex reaches the launcher (cold path, survives --bg); unknown refused; default frozen (#4392)"

# ==================== P: names prefill an unsent draft =======================
check_draft() {
  python3 - "$PREFILL_LOG" "$1" "$2" <<'PY' || fail "P wrong draft handoff" "$(cat "$PREFILL_LOG")"
import json, sys
from pathlib import Path
row = json.loads(Path(sys.argv[1]).read_text())
assert row['draft'] == sys.argv[2], row
assert row['warm'] == sys.argv[3], row
assert row['socket'] == 'testsess' and row['pane'] == '%9', row
assert not Path(row['file']).exists(), row
PY
}
reset_scratch
draft='修复 Scratch 首行预填：保留完整名称 #tag "$(injection)"'
WINS=plan FLEET_MAX_SESSIONS=0 run_raw --bg --agent codex --name "$draft"
check_draft "$draft" 0
grep -qF 'injection' "$RS_LOG" && fail "P a draft must never be interpolated into run-shell"
grep -qF '$(cat' "$NEWWIN_LOG" && fail "P a name must never become a submitted launch prompt"
grep -qF ' --agent codex;' "$NEWWIN_LOG" || fail "P a named Codex scratch must launch without a seed"

reset_scratch
WINS=plan FLEET_MAX_SESSIONS=0 run_raw --name label --prompt 'explicit seed'
[ -s "$PREFILL_LOG" ] && fail "P an explicit --prompt takes precedence over the name draft"

# A resumed conversation (a cold park's wake: fleet-id.sh reopen hands --resume +
# its title as --name) is never prefilled — the title is not words to type (MB2A).
reset_scratch
sid=33333333-4444-4555-8666-777777777777
export CLAUDE_PROJECTS_DIR="$WORK/claude-projects-p"
hproj=$(bash -c '. "$1/fleet-lib.sh"; fleet_transcript_dir "$HOME"' _ "$BIN")
mkdir -p "$hproj"; printf '{"sessionId":"%s"}\n' "$sid" > "$hproj/$sid.jsonl"
WINS=plan FLEET_MAX_SESSIONS=0 run_raw --no-repo --agent claude --resume "$sid" --strict-resume --name '活页日报引流产品'
grep -q -- "--resume $sid" "$NEWWIN_LOG" || fail "P the resumed window did not open" "$(cat "$NEWWIN_LOG") $(cat "$WORK/err")"
[ -s "$PREFILL_LOG" ] && fail "P a resumed conversation must not get its title typed in" "$(cat "$PREFILL_LOG")"
unset CLAUDE_PROJECTS_DIR

# ============== A2: the finish gate reserves nothing ==========================
# A repo under task authority: --finish asks the person's mode only (EPIC T497
# C8) — whatever an older hub answers, no reservation rides the launch line.
cat > "$WORK/fakebin/fake-authority" <<'SH'
#!/bin/bash
[ "$2" = --finish ] && printf '{"mode": "legacy", "reservation": "1111-it'"'"'s"}\n' || printf '{"mode": "legacy"}\n'
SH
chmod +x "$WORK/fakebin/fake-authority"
reset_scratch
FLEET_TASK_AUTHORITY=legacy FLEET_HUB_AUTHORITY_CMD="$WORK/fakebin/fake-authority" \
  WINS=plan FLEET_MAX_SESSIONS=0 run_raw || fail "A2 the start was refused" "$(cat "$WORK/err")"
grep -q 'FLEET_AUTHORITY_START' "$NEWWIN_LOG" && fail "A2 a reservation rode the launch line" "$(cat "$NEWWIN_LOG")"
ok "A2 the finish gate reserves nothing; the launch line carries no reservation"

ok "P cold/--bg/Codex names prefill the full draft; unnamed, seeded and resumed spawns do not"

reset_scratch
# Q: a Claude `--worktree` creation was admitted by the launch proof / the start
# reservation; both are retired (EPIC T497 C8), and so is the flag — refused
# before any window, never a silent ordinary scratch.
WINS=plan FLEET_MAX_SESSIONS=0 run_raw --native-worktree --node local --agent claude
[ ! -s "$NEWWIN_LOG" ] || fail "Q a retired --native-worktree opened a window"
grep -q 'native-worktree is retired' "$WORK/err" || fail "Q missing the retired-flag refusal" "$(cat "$WORK/err")"
ok "Q --native-worktree is refused as retired, no window"

# R: Codex resumes use the native home rollout, never Claude's project path.
reset_scratch
sid=11111111-2222-4333-8444-555555555555
codex_home="$WORK/codex home"
mkdir -p "$codex_home/sessions/2026/10/22"
rollout="$codex_home/sessions/2026/10/22/rollout-test-$sid.jsonl"
printf '{"type":"session_meta","payload":{"id":"%s"}}\n' "$sid" > "$rollout"
WINS=plan FLEET_MAX_SESSIONS=0 FLEET_CODEX_HOME="$codex_home" run_raw --no-repo --agent codex --resume "$sid"
grep -q -- "--resume $sid" "$NEWWIN_LOG" || fail "R Codex history silently became a new conversation" "$(cat "$NEWWIN_LOG")"
grep -q -- "@norepo_sid '$sid'" "$NEWWIN_LOG" || fail "R resumed native identity was not stamped"
# A matching filename is not enough: metadata must identify this conversation.
printf '{"type":"session_meta","payload":{"id":"different"}}\n' > "$rollout"
WINS=plan FLEET_MAX_SESSIONS=0 FLEET_CODEX_HOME="$codex_home" run_raw --no-repo --agent codex --resume "$sid"
grep -q -- "--resume $sid" "$NEWWIN_LOG" && fail "R resumed unrelated rollout metadata"
ok "R Codex resumes its exact native rollout; unrelated metadata never resumes"

# R2: a CLAUDE session reopened on a fleet whose FLEET_AGENT is codex (fleet-id.sh
# reopen hands --agent claude): its transcript is looked for in Claude's project
# dir and the window resumes it. Without the agent the fleet's codex is asked, the
# strict resume refuses before any window — exit 5, the node's NOT_RESUMABLE.
reset_scratch
sid=22222222-3333-4444-8555-666666666666
export CLAUDE_PROJECTS_DIR="$WORK/claude-projects"
hproj=$(bash -c '. "$1/fleet-lib.sh"; fleet_transcript_dir "$HOME"' _ "$BIN")
mkdir -p "$hproj"; printf '{"sessionId":"%s"}\n' "$sid" > "$hproj/$sid.jsonl"
WINS=plan FLEET_MAX_SESSIONS=0 FLEET_AGENT=codex run_raw --no-repo --agent claude --resume "$sid" --strict-resume; rc=$?
[ "$rc" = 0 ] || fail "R2 a Claude session on a codex fleet was refused (rc $rc)" "$(cat "$WORK/err")"
grep -q -- "--agent claude --resume $sid" "$NEWWIN_LOG" \
  || fail "R2 the Claude session did not resume as Claude" "$(cat "$NEWWIN_LOG")"
WINS=plan FLEET_MAX_SESSIONS=0 FLEET_AGENT=codex run_raw --no-repo --resume "$sid" --strict-resume; rc=$?
[ "$rc" = 5 ] || fail "R2 a strict resume with no transcript should exit 5, got $rc" "$(cat "$WORK/err")"
[ ! -s "$NEWWIN_LOG" ] || fail "R2 a refused strict resume opened a window" "$(cat "$NEWWIN_LOG")"
grep -q '^dash-raw-session: exact codex transcript .* resume refused' "$WORK/err" \
  || fail "R2 the refusal is not the spawner's own line" "$(cat "$WORK/err")"
unset CLAUDE_PROJECTS_DIR
ok "R2 a Claude session on a codex fleet resumes as Claude; a strict refusal is rc 5, no window"

# R3 (issue #5716): with a home base ~/home, a NEW no-repo session opens there; a
# conversation whose transcript is in $HOME's project dir (opened before the home
# base existed) still resumes in $HOME, where Claude looks for it.
reset_scratch
mkdir -p "$HOME/home"; hb=$(cd "$HOME/home" && pwd -P)
WINS=plan FLEET_MAX_SESSIONS=0 run_raw --no-repo --agent claude
grep -qF -- "-c $hb " "$NEWWIN_LOG" || fail "R3 a new no-repo session did not open in ~/home" "$(cat "$NEWWIN_LOG") $(cat "$WORK/err")"
reset_scratch
sid=44444444-5555-4666-8777-888888888888
export CLAUDE_PROJECTS_DIR="$WORK/claude-projects-r3"
hproj=$(bash -c '. "$1/fleet-lib.sh"; fleet_transcript_dir "$HOME"' _ "$BIN")
mkdir -p "$hproj"; printf '{"sessionId":"%s"}\n' "$sid" > "$hproj/$sid.jsonl"
WINS=plan FLEET_MAX_SESSIONS=0 run_raw --no-repo --agent claude --resume "$sid" --strict-resume
grep -qF -- "-c $HOME " "$NEWWIN_LOG" && grep -q -- "--resume $sid" "$NEWWIN_LOG" \
  || fail "R3 a conversation from \$HOME did not resume in \$HOME" "$(cat "$NEWWIN_LOG") $(cat "$WORK/err")"
unset CLAUDE_PROJECTS_DIR
rm -rf "${HOME:?}/home"
ok "R3 a new no-repo session opens in ~/home; an older one resumes in \$HOME"

# S: a cancellation while setup ran must not open a window or leave the new
# scratch tree behind. The authenticated reader is replaced only in this fixture.
reset_scratch
cat > "$WORK/bin/fleet-task-record.sh" <<'SH'
#!/bin/sh
printf '%s\n' '{"task":{"id":"T17","authority_version":1,"generation":2,"attempt_id":"task:T17:g1","resolved_agent":"codex","cancel_request":"cancel:T17:g2","state":"cancelled"}}'
SH
dispatch='{"version":1,"request_id":"cancel-test","requested_agent":"codex","resolved_agent":"codex","agent_source":"explicit","task":"T17","generation":1,"attempt_id":"task:T17:g1"}'
FLEET_DISPATCH="$dispatch" WINS=plan FLEET_MAX_SESSIONS=0 run_raw --node local
[ ! -s "$NEWWIN_LOG" ] || fail "S cancelled dispatch opened a window"
grep -q 'authorization changed or cancelled' "$WORK/err" || fail "S did not reach the current authorization check" "$(cat "$WORK/err")"
[ ! -d "$WORK/main-scratch-1" ] || fail "S cancelled dispatch left its newly allocated worktree"
git -C "$MAIN" show-ref --verify -q refs/heads/scratch-1 && fail "S cancelled dispatch left its newly allocated branch"
ok "S cancelled dispatch opens nothing and releases its newly allocated scratch tree"
rm -f "$WORK/bin/fleet-task-record.sh"

# T: --model (task J7BN P1) — a DeepSeek profile chosen at creation reaches the
# launcher's argv (fleet-session-wrap.sh … --model <m>, read by fleet-claude.sh),
# is Claude even on a codex fleet, and stamps @cc_model_fixed 1 + @cc_model; any
# other model is refused, exit 2, one line, no window.
reset_scratch
WINS=plan FLEET_MAX_SESSIONS=0 FLEET_AGENT=codex run_raw --model DeepSeek-Pro; rc=$?
[ "$rc" = 0 ] || fail "T a --model deepseek-pro scratch was refused (rc $rc)" "$(cat "$WORK/err")"
grep -q -- "fleet-session-wrap.sh' --agent claude --model deepseek-pro" "$NEWWIN_LOG" \
  || fail "T --model did not reach the launcher as Claude" "$(cat "$NEWWIN_LOG")"
cat "$NEWWIN_LOG" "$OPTS_LOG" | grep -q "@cc_model_fixed '1'\|@cc_model_fixed 1" \
  || fail "T the window was not stamped @cc_model_fixed" "$(cat "$NEWWIN_LOG" "$OPTS_LOG")"
cat "$NEWWIN_LOG" "$OPTS_LOG" | grep -q "@cc_model 'deepseek-pro'\|@cc_model deepseek-pro" \
  || fail "T the window was not stamped @cc_model deepseek-pro" "$(cat "$NEWWIN_LOG" "$OPTS_LOG")"
reset_scratch
WINS=plan FLEET_MAX_SESSIONS=0 run_raw --model gpt-5; rc=$?
[ "$rc" = 2 ] && [ ! -s "$NEWWIN_LOG" ] && [ "$(grep -c 'must be deepseek, deepseek-pro, opus, sonnet or haiku' "$WORK/err")" = 1 ] \
  || fail "T --model gpt-5 should be refused, exit 2, one line, no window (rc $rc)" "$(cat "$WORK/err")"
ok "T --model deepseek-pro: Claude on a codex fleet, --model in the launch, @cc_model_fixed; --model gpt-5 refused"

# T2: --mcp <names|none> (a scheduled task's list) rides the wrapper's environment, so a
# resume in the window keeps it; anything but names is refused before a window.
WINS=plan FLEET_MAX_SESSIONS=0 run_raw --mcp space,github; rc=$?
[ "$rc" = 0 ] && grep -q "FLEET_MCP_ONLY=space,github '.*fleet-session-wrap.sh'" "$NEWWIN_LOG" \
  || fail "T2 --mcp did not reach the launcher (rc $rc)" "$(cat "$NEWWIN_LOG" "$WORK/err")"
WINS=plan FLEET_MAX_SESSIONS=0 run_raw; ! grep -q FLEET_MCP_ONLY "$NEWWIN_LOG" || fail "T2 no --mcp still set a list" "$(cat "$NEWWIN_LOG")"
WINS=plan FLEET_MAX_SESSIONS=0 run_raw --mcp 'a;b'; rc=$?
[ "$rc" = 2 ] && [ ! -s "$NEWWIN_LOG" ] || fail "T2 --mcp 'a;b' should be refused, exit 2, no window (rc $rc)" "$(cat "$WORK/err")"
ok "T2 --mcp: the list in the wrapper's environment; none ⇒ nothing; a non-name refused"

# U: --model sonnet (an MCP session_new / schedule's model) — a Claude Code model
# by name: it reaches the launcher's argv (fleet-session-wrap.sh … --model sonnet,
# which the wrapper keeps for every resume and fleet-claude.sh launches), is
# Claude even on a codex fleet, stamps @cc_model_pick + @cc_model (restore's
# MODEL row) and NEVER @cc_model_fixed (no DeepSeek road: switchable, movable);
# with --agent codex it is refused, exit 2, no window.
reset_scratch
: > "$OPTS_LOG"
WINS=plan FLEET_MAX_SESSIONS=0 FLEET_AGENT=codex run_raw --model Sonnet; rc=$?
[ "$rc" = 0 ] || fail "U a --model sonnet scratch was refused (rc $rc)" "$(cat "$WORK/err")"
grep -q -- "fleet-session-wrap.sh' --agent claude --model sonnet" "$NEWWIN_LOG" \
  || fail "U --model sonnet did not reach the launcher as Claude" "$(cat "$NEWWIN_LOG")"
cat "$NEWWIN_LOG" "$OPTS_LOG" | grep -q "@cc_model_pick 'sonnet'\|@cc_model_pick sonnet" \
  || fail "U the window was not stamped @cc_model_pick sonnet" "$(cat "$NEWWIN_LOG" "$OPTS_LOG")"
cat "$NEWWIN_LOG" "$OPTS_LOG" | grep -q "@cc_model_fixed" \
  && fail "U a Claude model must not be fixed for life (@cc_model_fixed)" "$(cat "$NEWWIN_LOG" "$OPTS_LOG")"
reset_scratch
WINS=plan FLEET_MAX_SESSIONS=0 run_raw --model haiku --agent codex; rc=$?
[ "$rc" = 2 ] && [ ! -s "$NEWWIN_LOG" ] && [ "$(grep -c 'is a Claude Code model; --agent codex cannot run it' "$WORK/err")" = 1 ] \
  || fail "U --model haiku --agent codex should be refused, exit 2, one line, no window (rc $rc)" "$(cat "$WORK/err")"
ok "U --model sonnet: Claude on a codex fleet, --model in the launch, @cc_model_pick, not fixed; with codex refused"

# V: a bare PATH (a non-login ssh: `fleet claude` from another computer reaches the
# home over fleet-thin.py --run with sshd's /usr/bin:/bin, tmux only under
# /opt/homebrew/bin) — the spawner finds tmux itself (fleet_path_fill over
# FLEET_TOOL_DIRS, here a sandbox «brew» dir) and opens the window. With no tmux
# anywhere the refusal carries tmux's own words, never a bare «new-window failed».
mkdir -p "$WORK/sysbin" "$WORK/brew" "$WORK/notools"
for f in /usr/bin/* /bin/*; do
  n=${f##*/}; [ "$n" = tmux ] && continue
  [ -e "$WORK/sysbin/$n" ] || ln -s "$f" "$WORK/sysbin/$n" 2>/dev/null
done
cp "$WORK/fakebin/tmux" "$WORK/brew/tmux"
PATH="$WORK/sysbin" command -v tmux >/dev/null 2>&1 && fail "V the bare PATH still finds a tmux"
run_bare() {   # <tool dirs> [args…]
  local td=$1; shift
  : > "$NEWWIN_LOG"; : > "$OPTS_LOG"; : > "$DISPLAY_LOG"; : > "$SELECT_LOG"; : > "$RS_LOG"; : > "$PREFILL_LOG"
  env -i HOME="$HOME" PATH="$WORK/sysbin" FLEET_TOOL_DIRS="$td" TMPDIR="$WORK/tmp" FLEET_CONF_DIR="$WORK/conf" \
    CCQUOTA_FLEET=0 FLEET_TASK_AUTHORITY='' FLEET_SKIP_GLOBAL_CONF=1 \
    FLEET_REPO="acme/widgets" FLEET_MAIN="$MAIN" FLEET_BASE_BRANCH="$BASE_BR" FLEET_GLOBAL_MAX_SESSIONS=0 \
    WINS=plan FLEET_MAX_SESSIONS=0 \
    DISPLAY_LOG="$DISPLAY_LOG" NEWWIN_LOG="$NEWWIN_LOG" OPTS_LOG="$OPTS_LOG" SELECT_LOG="$SELECT_LOG" RS_LOG="$RS_LOG" PREFILL_LOG="$PREFILL_LOG" \
    "$WORK/sysbin/bash" "$WORK/bin/dash-raw-session.sh" "$@" >"$WORK/out" 2>"$WORK/err"
}
reset_scratch
run_bare "$WORK/brew" testsess; rc=$?
[ "$rc" = 0 ] && grep -q 'NEWWIN' "$NEWWIN_LOG" \
  || fail "V a bare PATH did not find the brew tmux (rc $rc)" "$(cat "$WORK/err")"
reset_scratch
run_bare "$WORK/notools" testsess; rc=$?
[ "$rc" != 0 ] || fail "V with no tmux anywhere the spawn must refuse" "$(cat "$WORK/err")"
grep -q 'new-window failed in testsess.*tmux.*not found' "$WORK/err" \
  || fail "V the refusal must carry tmux's words (not found)" "$(cat "$WORK/err")"
ok "V bare PATH (/usr/bin:/bin, no tmux): the spawner finds the brew tmux; none at all → the refusal says tmux was not found"

printf '\nselftest OK: %s assertions passed (raw scratch worktree session, #214/#290/#531)\n' "$pass"
exit 0
