#!/usr/bin/env bash
# fleet-exec-region-selftest.sh — the one «which agent never starts here» rule,
# written twice: bin/fleet-lib.sh (fleet_exec_region / fleet_agent_refused_here,
# for bash) and bin/fleet_exec_region.py (for the Python that cannot source it —
# fleet-pod-update.py, fleet-node-update.py's doctor, fleet-install-apply.sh and
# fleet-doctor.sh through it). Held here to one answer and one sentence, and the
# refusal a Codex-only pod links as its `claude` (bin/fleet-claude-refused.sh)
# to that sentence.
#
#   A  every region (none · cn · cn-codex · a bogus one), from the environment and
#      from the devnet file: the shell and the Python refuse the same agents with
#      the same words
#   B  the refusal stub: exit 1, that sentence on stderr, nothing on stdout
#   C  the readers that ask claude itself skip on a refusing machine: the doctor's
#      claude / tools / plugins / agentdef rows and install-apply's three claude
#      passes go through the rule (a lint: each names its gate)
set -u
BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PY="$BIN/fleet_exec_region.py"
fails=0
ok()  { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
T=$(mktemp -d "${TMPDIR:-/tmp}/fer.XXXXXX"); trap 'rm -rf "$T"' EXIT
unset FLEET_EXEC_REGION
export FLEET_DEVNET_ENV="$T/none.env"

sh_says() {   # <agent> → the shell's sentence, or -
  bash -c '. "$1/fleet-lib.sh" >/dev/null 2>&1; fleet_agent_refused_here "$2" || printf -' _ "$BIN" "$1" 2>/dev/null
}
py_says() { python3 "$PY" refused "$1" 2>/dev/null || printf -; }

# --- A ------------------------------------------------------------------------
for how in env file; do
  for r in '' cn cn-codex bogus; do
    if [ "$how" = env ]; then
      export FLEET_EXEC_REGION="$r"; export FLEET_DEVNET_ENV="$T/none.env"
    else
      unset FLEET_EXEC_REGION; printf 'X=1\nFLEET_EXEC_REGION=%s\n' "$r" > "$T/devnet.env"
      export FLEET_DEVNET_ENV="$T/devnet.env"
    fi
    sr=$(bash -c '. "$1/fleet-lib.sh" >/dev/null 2>&1; fleet_exec_region' _ "$BIN" 2>/dev/null)
    pr=$(python3 "$PY" 2>/dev/null)
    [ "$sr" = "$pr" ] || bad "A $how region=${r:-none}: shell says '$sr', python '$pr'"
    for a in claude codex; do
      s=$(sh_says "$a"); p=$(py_says "$a")
      if [ "$s" = "$p" ]; then ok "A $how region=${r:-none} $a: ${s:0:40}"
      else bad "A $how region=${r:-none} $a: shell '$s' ≠ python '$p'"; fi
    done
  done
done
export FLEET_EXEC_REGION=cn-codex FLEET_DEVNET_ENV="$T/none.env"
[ "$(py_says claude)" != - ] || bad "A cn-codex refuses no claude"
[ "$(py_says codex)" = - ] || bad "A cn-codex refuses codex"
[ "$(python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import fleet_exec_region as e; print(",".join(e.refused_tools()))' "$BIN")" = claude ] \
  || bad "A cn-codex: refused_tools is not (claude,)"

# --- B ------------------------------------------------------------------------
why=$(py_says claude)
out=$("$BIN/fleet-claude-refused.sh" --version 2>"$T/err"); rc=$?
if [ "$rc" = 1 ] && [ -z "$out" ] && grep -qF -- "$why" "$T/err"; then ok "B the stub refuses with the rule's sentence"
else bad "B stub: rc=$rc out='$out' err='$(cat "$T/err")' want '$why'"; fi

# --- C ------------------------------------------------------------------------
d="$BIN/fleet-doctor.sh"
grep -q '_claude_off=$(python3 "$(dirname "$0")/fleet_exec_region.py" refused claude' "$d" || bad "C doctor computes no _claude_off"
for gate in 'info claude "not on this machine' '\[ -z "\$_claude_off" \] || _tl_tools=tmux' \
            'if \[ -z "\$_claude_off" \] && \[ -f "\$_plg" \]' '\[ -z "\$_claude_off" \] || _cb='; do
  grep -q -- "$gate" "$d" && ok "C doctor gate: $gate" || bad "C doctor lacks: $gate"
done
i="$BIN/fleet-install-apply.sh"
grep -q 'CLAUDE_OFF=$(python3 "$ROOT/bin/fleet_exec_region.py" refused claude' "$i" || bad "C install-apply computes no CLAUDE_OFF"
n=$(grep -c 'CLAUDE_OFF' "$i")
[ "$n" -ge 4 ] && ok "C install-apply gates its claude passes ($n)" || bad "C install-apply names CLAUDE_OFF $n times, want ≥ 4"
# and the doctor really says it, on a refusing machine and not elsewhere
dout=$(FLEET_EXEC_REGION=cn-codex HOME="$T/home" FLEET_CONF_DIR="$T/conf" sh "$d" 2>/dev/null | grep -E '^ *[A-Z]+ +claude ' | head -1)
case "$dout" in *"not on this machine"*) ok "C doctor's claude row: $dout" ;; *) bad "C doctor's claude row on cn-codex: '$dout'" ;; esac

[ "$fails" = 0 ] && { echo "PASS fleet-exec-region-selftest"; exit 0; }
echo "FAIL fleet-exec-region-selftest ($fails)"; exit 1
