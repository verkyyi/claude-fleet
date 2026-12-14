#!/bin/bash
# fleet-agent-defaults-selftest.sh — ONE default package for both agents (issue #1559,
# EPIC #1524 C12): conf/agent-defaults/ filled by bin/fleet-agent-defaults.py into
# ~/.claude.json (user-scope MCP), $CODEX_HOME/config.toml (approval_policy /
# sandbox_mode / model_reasoning_effort + the same MCP). Docs are untouched by
# apply/check; strip is explicit legacy cleanup (#3125). With bin/mcp-github.sh and
# bin/mcp-fetch.sh as the two servers' wrappers. Hermetic: a sandbox install root
# whose conf/agent-defaults IS the repo's (symlink), a sandbox skills/ of its own.
#
#   1  the shipped defaults: shape, the four servers, the three Codex keys, no
#      `model`, both doc blocks marked; tomllib agrees with the fleet's reader
#   2  empty: {} .claude.json + a one-key config.toml + no docs → every default
#      in; `filled claude 4 · codex 8`; check reads 0 missing (skills once installed)
#   3  own: a same-name server (both agents) and a login's approval_policy are
#      never rewritten; the login's lines survive byte for byte; the personal
#      AGENTS.md text survives byte for byte
#   4  idempotent: a second apply writes nothing, cmp-equal files
#   5  old/partial blocks are untouched; explicit strip preserves personal text
#   6  the override file + --skip shield items; `codex` alone shields that agent
#   7  absent: no .claude.json is never created; no $CODEX_HOME is n/a, not created
#   8  a held .claude.json.lock is never stolen (exit 2, nothing written)
#   9  `mcp_servers = { … }` inline at the top is reported, not extended; the
#      merged file still parses
#  10  malformed defaults are refused (exit 2): `model`, a credential-shaped key,
#      legacy doc templates are no longer installation inputs
#  11  no token anywhere: the shipped files, the wrappers and the merged configs
#  12  the wrappers: github takes `gh auth token` into the env and execs the
#      server with `stdio`; no token → exit 1; fetch execs uvx when present
#  13  the no-tomllib path (macOS /usr/bin/python3 3.9) fills the same files
#  16  Codex's daemon updater off ($CODEX_HOME/app-server-daemon/settings.json
#      updater.autoUpdateEnabled=false): fill only, own/unreadable left, override,
#      fleet-codex-posture.py no-self-update for the launchers
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
ROOT="$(cd "$BIN/.." && pwd)"
SCRIPT="$BIN/fleet-agent-defaults.py"
pass=0
[ -f "$SCRIPT" ] || st_fail "no $SCRIPT"
command -v python3 >/dev/null 2>&1 || st_fail 'python3 missing'
st_sandbox "${TMPDIR:-/tmp}/agent-defaults.XXXXXX"

# --- the sandbox install root: the REPO's conf/agent-defaults + its own skills/ ------
SR="$WORK/root"; mkdir -p "$SR/conf" "$SR/skills/sk1" "$SR/skills/sk2" "$SR/bin"
ln -s "$ROOT/conf/agent-defaults" "$SR/conf/agent-defaults"
printf -- '---\nname: sk1\n---\n<!-- fleet skill -->\n' > "$SR/skills/sk1/SKILL.md"
printf -- '---\nname: sk2\n---\n<!-- fleet skill -->\n' > "$SR/skills/sk2/SKILL.md"
ln -s "$BIN/fleet-agent-defaults.py" "$SR/bin/fleet-agent-defaults.py"
ln -s "$BIN/fleet-hooks-merge.py" "$SR/bin/fleet-hooks-merge.py"
HAS_TOML=0; python3 -c 'import tomllib' 2>/dev/null && HAS_TOML=1
toml_get() { # $1 file $2 python expr over `d` → prints repr, or FAIL when tomllib is absent
  [ "$HAS_TOML" = 1 ] || { echo NOTOML; return; }
  F="$1" E="$2" python3 -c 'import os,tomllib; d=tomllib.load(open(os.environ["F"],"rb")); print(eval(os.environ["E"]))'
}
toml_ok() { [ "$HAS_TOML" = 1 ] || return 0; python3 -c 'import sys,tomllib; tomllib.load(open(sys.argv[1],"rb"))' "$1"; }
json_get() { F="$1" E="$2" python3 -c 'import os,json; d=json.load(open(os.environ["F"])); print(eval(os.environ["E"]))'; }
fresh() { # $1 case dir — an empty login: {} .claude.json, a one-key config.toml, no docs
  rm -rf "$1"; mkdir -p "$1/claude/skills" "$1/codex/skills"
  printf '{}\n' > "$1/claude/.claude.json"
  printf 'cli_auth_credentials_store = "file"\n' > "$1/codex/config.toml"
}
# run <python> <action> <case dir> [extra…]
run() { local py="$1" act="$2" c="$3"; shift 3
  "$py" "$SCRIPT" "$act" --root "$SR" --claude-config "$c/claude/.claude.json" --claude-md "$c/claude/CLAUDE.md" \
    --claude-skills "$c/claude/skills" --codex-home "$c/codex" --override "${OVR:-$WORK/no-override.json}" "$@"
}
install_skills() { for n in sk1 sk2; do mkdir -p "$1/claude/skills/$n" "$1/codex/skills/$n"; cp "$SR/skills/$n/SKILL.md" "$1/claude/skills/$n/"; cp "$SR/skills/$n/SKILL.md" "$1/codex/skills/$n/"; done; }

# --- 1. the shipped defaults -----------------------------------------------------------
D="$ROOT/conf/agent-defaults"
for f in claude/mcp.default.json codex/config.default.toml AGENT.default.md; do
  [ -r "$D/$f" ] || st_fail "conf/agent-defaults/$f missing"
done
[ "$(json_get "$D/claude/mcp.default.json" 'sorted(d["mcpServers"])')" = "['context7', 'fetch', 'github', 'playwright']" ] \
  || st_fail 'mcp.default.json must ship exactly context7 / fetch / github / playwright' "$(cat "$D/claude/mcp.default.json")"
[ "$(json_get "$D/claude/mcp.default.json" 'set(d)')" = "{'mcpServers'}" ] || st_fail 'mcp.default.json has a key besides mcpServers'
grep -q 'gh auth token' "$BIN/mcp-github.sh" || st_fail 'mcp-github.sh does not take the token from gh auth token'
grep -q 'mcp-github.sh' "$D/claude/mcp.default.json" && grep -q 'mcp-github.sh' "$D/codex/config.default.toml" \
  || st_fail 'the github server must run through bin/mcp-github.sh on both agents'
if [ "$HAS_TOML" = 1 ]; then
  [ "$(toml_get "$D/codex/config.default.toml" 'sorted(k for k in d if k != "mcp_servers")')" = "['approval_policy', 'check_for_update_on_startup', 'model_reasoning_effort', 'sandbox_mode']" ] \
    || st_fail 'config.default.toml top-level keys are not approval_policy / check_for_update_on_startup / model_reasoning_effort / sandbox_mode' "$(cat "$D/codex/config.default.toml")"
  [ "$(toml_get "$D/codex/config.default.toml" 'sorted(d["mcp_servers"])')" = "['context7', 'fetch', 'github', 'playwright']" ] \
    || st_fail 'config.default.toml must ship the same four servers'
  [ "$(toml_get "$D/codex/config.default.toml" 'd["approval_policy"], d["sandbox_mode"]')" = "('never', 'danger-full-access')" ] \
    || st_fail 'config.default.toml posture is not never / danger-full-access'
fi
grep -q '^model *=' "$D/codex/config.default.toml" && st_fail 'config.default.toml ships `model` — it stays the login'\''s'
# ONE doc for both agents (T588): each agent's block carries the markers, and the
# two differ only inside the fleet:only lines
for a in claude codex; do
  python3 "$SCRIPT" doc "$a" --root "$ROOT" > "$WORK/doc.$a" || st_fail "doc $a failed"
  grep -q '<!-- fleet:agent-defaults begin -->' "$WORK/doc.$a" && grep -q '<!-- fleet:agent-defaults end -->' "$WORK/doc.$a" \
    || st_fail "the $a block lacks the begin/end markers"
  grep -q 'fleet:only' "$WORK/doc.$a" && st_fail "the $a block still carries a fleet:only marker"
done
[ "$(diff "$WORK/doc.claude" "$WORK/doc.codex" | grep -c '^[<>]')" -le 6 ] || st_fail 'the two blocks differ by more than the marked lines' "$(diff "$WORK/doc.claude" "$WORK/doc.codex")"
[ "$(grep -c '^<!-- fleet:only ' "$D/AGENT.default.md")" -le 4 ] || st_fail 'AGENT.default.md marks more than a few agent-only lines'
python3 "$SCRIPT" doc --root "$ROOT" >/dev/null 2>&1 && st_fail 'doc with no agent was accepted'
# the fleet's own TOML reader agrees with tomllib on the shipped file (check on an
# empty login names every top key + server exactly once)
fresh "$WORK/c1"
run python3 check "$WORK/c1" > "$WORK/o1"; rc=$?
[ "$rc" = 1 ] || st_fail "check on an empty login should exit 1 (got $rc)" "$(cat "$WORK/o1")"
head -1 "$WORK/o1" | grep -q '^claude 4 missing · codex 8 missing · skills 4 missing$' || st_fail 'check head line on an empty login' "$(cat "$WORK/o1")"
[ "$(grep -c '^missing    codex\[.*\] mcp ' "$WORK/o1")" = 4 ] || st_fail 'check did not name 4 missing Codex servers' "$(cat "$WORK/o1")"
grep -q '^missing    codex\[.*\] approval_policy (default "never")$' "$WORK/o1" || st_fail 'check did not name approval_policy with its default' "$(cat "$WORK/o1")"
grep -q ' doc ' "$WORK/o1" && st_fail 'check still requires a doc block'
grep -q '^missing    claude skill sk1$' "$WORK/o1" && grep -q '^missing    codex\[.*\] skill sk2$' "$WORK/o1" || st_fail 'check did not count the skills' "$(cat "$WORK/o1")"
st_pass '1 shipped defaults: four servers, three Codex keys, no model, marked doc blocks; check names each missing item once'

# --- 2. empty login → every default in --------------------------------------------------
run python3 apply "$WORK/c1" > "$WORK/o2" || st_fail 'apply on an empty login failed' "$(cat "$WORK/o2")"
grep -q '^filled  claude 4 · codex 8$' "$WORK/o2" || st_fail 'apply summary' "$(cat "$WORK/o2")"
[ "$(grep -c '^set ' "$WORK/o2")" = 13 ] || st_fail 'apply did not print one set per item (+ the daemon updater)' "$(cat "$WORK/o2")"
[ "$(json_get "$WORK/c1/codex/app-server-daemon/settings.json" 'd')" = "{'updater': {'autoUpdateEnabled': False}}" ] \
  || st_fail 'apply did not turn Codex'\''s daemon updater off' "$(cat "$WORK/c1/codex/app-server-daemon/settings.json" 2>&1)"
[ "$(json_get "$WORK/c1/claude/.claude.json" 'sorted(d["mcpServers"])')" = "['context7', 'fetch', 'github', 'playwright']" ] \
  || st_fail '.claude.json did not get the four servers' "$(cat "$WORK/c1/claude/.claude.json")"
[ "$(json_get "$WORK/c1/claude/.claude.json" 'd["mcpServers"]["context7"]')" = "$(json_get "$D/claude/mcp.default.json" 'd["mcpServers"]["context7"]')" ] \
  || st_fail 'the context7 entry is not the default object'
toml_ok "$WORK/c1/codex/config.toml" || st_fail 'merged config.toml does not parse' "$(cat "$WORK/c1/codex/config.toml")"
grep -q '^cli_auth_credentials_store = "file"$' "$WORK/c1/codex/config.toml" || st_fail 'the login'\''s own key vanished'
grep -q '^approval_policy = "never"$' "$WORK/c1/codex/config.toml" && grep -q '^sandbox_mode = "danger-full-access"$' "$WORK/c1/codex/config.toml" \
  && grep -q '^model_reasoning_effort = ' "$WORK/c1/codex/config.toml" || st_fail 'the three Codex keys are not in config.toml' "$(cat "$WORK/c1/codex/config.toml")"
for n in context7 playwright github fetch; do
  grep -q "^\[mcp_servers\.$n\]$" "$WORK/c1/codex/config.toml" || st_fail "config.toml lacks [mcp_servers.$n]" "$(cat "$WORK/c1/codex/config.toml")"
done
if [ "$HAS_TOML" = 1 ]; then
  [ "$(toml_get "$WORK/c1/codex/config.toml" 'd["mcp_servers"]["github"]["args"]')" = "$(toml_get "$D/codex/config.default.toml" 'd["mcp_servers"]["github"]["args"]')" ] \
    || st_fail 'the merged github args differ from the default'
fi
[ ! -e "$WORK/c1/claude/CLAUDE.md" ] && [ ! -e "$WORK/c1/codex/AGENTS.md" ] \
  || st_fail 'apply created instruction files on a fresh login'
grep -q '^skills  4 not installed yet' "$WORK/o2" || st_fail 'apply did not report the uninstalled skills' "$(cat "$WORK/o2")"
# the skills passes install them → check reads all zeros
install_skills "$WORK/c1"
run python3 check "$WORK/c1" > "$WORK/o2c" || st_fail 'check after apply + skills still unhappy' "$(cat "$WORK/o2c")"
grep -q '^ok claude 0 missing · codex 0 missing · skills 0 missing$' "$WORK/o2c" || st_fail 'check ok line' "$(cat "$WORK/o2c")"
st_pass '2 empty login: configs filled, instruction files absent; check 0 missing'

# --- 3. the login's own is never rewritten ---------------------------------------------------
fresh "$WORK/c3"
cat > "$WORK/c3/claude/.claude.json" <<'EOF'
{
  "numStartups": 3,
  "mcpServers": {
    "playwright": {"type": "stdio", "command": "npx", "args": ["@playwright/mcp@1.2.3", "--headless"], "env": {}},
    "langfuse": {"type": "http", "url": "https://example.invalid/mcp"}
  },
  "projects": {"/x": {"hasTrustDialogAccepted": true}}
}
EOF
cat > "$WORK/c3/codex/config.toml" <<'EOF'
# my codex
approval_policy = "on-request"
model = "gpt-6-sol"

[mcp_servers.fetch]
command = "bash"
args = ["-lc", 'exec "$HOME/.codex/bin/fetch-mcp.sh"']

[projects."/Users/me/x"]
trust_level = "trusted"
EOF
printf '# Global AGENTS.md\n\nMy own rules.\n' > "$WORK/c3/codex/AGENTS.md"
cp "$WORK/c3/codex/config.toml" "$WORK/c3/toml.before"
printf 'Personal Claude rules.\n' > "$WORK/c3/claude/CLAUDE.md"
cp "$WORK/c3/codex/AGENTS.md" "$WORK/c3/agents.before"
cp "$WORK/c3/claude/CLAUDE.md" "$WORK/c3/claude.before"
run python3 apply "$WORK/c3" > "$WORK/o3" || st_fail 'apply over a login'\''s own failed' "$(cat "$WORK/o3")"
[ "$(json_get "$WORK/c3/claude/.claude.json" 'd["mcpServers"]["playwright"]["args"]')" = "['@playwright/mcp@1.2.3', '--headless']" ] \
  || st_fail 'the login'\''s playwright was rewritten' "$(cat "$WORK/c3/claude/.claude.json")"
[ "$(json_get "$WORK/c3/claude/.claude.json" 'sorted(d["mcpServers"])')" = "['context7', 'fetch', 'github', 'langfuse', 'playwright']" ] \
  || st_fail 'the other servers were not added beside the login'\''s' "$(cat "$WORK/c3/claude/.claude.json")"
[ "$(json_get "$WORK/c3/claude/.claude.json" 'd["numStartups"], d["projects"]')" = "(3, {'/x': {'hasTrustDialogAccepted': True}})" ] \
  || st_fail 'another .claude.json key changed'
grep -q '^own            claude mcp playwright — this login'\''s (npx @playwright/mcp@1.2.3 --headless)$' "$WORK/o3" || st_fail 'apply did not report the login'\''s playwright' "$(cat "$WORK/o3")"
grep -q '^set            claude mcp context7$' "$WORK/o3" && ! grep -q '^set            claude mcp playwright' "$WORK/o3" || st_fail 'set lines wrong for the own case' "$(cat "$WORK/o3")"
# every original TOML line is still there, in order; the new keys sit before the first table
toml_ok "$WORK/c3/codex/config.toml" || st_fail 'merged config.toml (own case) does not parse' "$(cat "$WORK/c3/codex/config.toml")"
python3 - "$WORK/c3/toml.before" "$WORK/c3/codex/config.toml" <<'PY' || st_fail 'the login'\''s config.toml lines did not survive in order' "$(cat "$WORK/c3/codex/config.toml")"
import sys
before = open(sys.argv[1]).read().split("\n"); after = open(sys.argv[2]).read().split("\n")
i = 0
for line in before:
    while i < len(after) and after[i] != line: i += 1
    if i == len(after): sys.exit(1)
    i += 1
PY
grep -q '^approval_policy = "on-request"$' "$WORK/c3/codex/config.toml" && [ "$(grep -c '^approval_policy' "$WORK/c3/codex/config.toml")" = 1 ] \
  || st_fail 'approval_policy was rewritten or doubled'
grep -q '^model = "gpt-6-sol"$' "$WORK/c3/codex/config.toml" || st_fail 'the login'\''s model vanished'
[ "$(grep -n '^sandbox_mode = ' "$WORK/c3/codex/config.toml" | cut -d: -f1)" -lt "$(grep -n '^\[mcp_servers.fetch\]' "$WORK/c3/codex/config.toml" | cut -d: -f1)" ] \
  || st_fail 'sandbox_mode was not inserted before the first table' "$(cat "$WORK/c3/codex/config.toml")"
[ "$(grep -c '^\[mcp_servers\.fetch\]' "$WORK/c3/codex/config.toml")" = 1 ] && grep -q 'fetch-mcp.sh' "$WORK/c3/codex/config.toml" \
  || st_fail 'the login'\''s fetch table was rewritten or doubled'
grep -q '^\[mcp_servers\.github\]$' "$WORK/c3/codex/config.toml" && grep -q '^\[mcp_servers\.context7\]$' "$WORK/c3/codex/config.toml" \
  || st_fail 'the missing servers were not appended'
grep -q '^own            codex\[.*\] approval_policy = "on-request" (default "never")$' "$WORK/o3" || st_fail 'apply did not report the login'\''s approval_policy' "$(cat "$WORK/o3")"
grep -q '^own            codex\[.*\] mcp fetch — this login'\''s$' "$WORK/o3" || st_fail 'apply did not report the login'\''s fetch' "$(cat "$WORK/o3")"
cmp -s "$WORK/c3/codex/AGENTS.md" "$WORK/c3/agents.before" && cmp -s "$WORK/c3/claude/CLAUDE.md" "$WORK/c3/claude.before" \
  || st_fail 'apply changed personal instruction files'
grep -q '^filled  claude 3 · codex 6$' "$WORK/o3" || st_fail 'own-case summary' "$(cat "$WORK/o3")"
st_pass '3 own: servers, keys and personal instruction files preserved'

# --- 4. idempotent ----------------------------------------------------------------------
for f in claude/.claude.json codex/config.toml claude/CLAUDE.md codex/AGENTS.md; do cp "$WORK/c3/$f" "$WORK/c3/$(echo "$f" | tr / _).before"; done
run python3 apply "$WORK/c3" > "$WORK/o4" || st_fail 'second apply failed' "$(cat "$WORK/o4")"
grep -q '^unchanged — ' "$WORK/o4" || st_fail 'second apply was not a no-op' "$(cat "$WORK/o4")"
grep -q '^wrote ' "$WORK/o4" && st_fail 'second apply wrote a file' "$(cat "$WORK/o4")"
for f in claude/.claude.json codex/config.toml claude/CLAUDE.md codex/AGENTS.md; do
  cmp -s "$WORK/c3/$f" "$WORK/c3/$(echo "$f" | tr / _).before" || st_fail "no-op apply rewrote $f"
done
[ -z "$(find "$WORK/c3/claude" "$WORK/c3/codex" -maxdepth 1 -name '*.bak.*' 2>/dev/null)" ] || st_fail 'apply left a backup'
st_pass '4 idempotent: second apply writes nothing, no backup'

# --- 5. legacy blocks are preserved; strip is an explicit, doc-only operation ---------
install_skills "$WORK/c3"
for f in claude/CLAUDE.md codex/AGENTS.md; do
  printf 'Personal before.\r\n<!-- fleet:agent-defaults begin -->\r\nOLD HEADING\r\n<!-- fleet:agent-defaults end -->\r\nPersonal after.\r\n' > "$WORK/c3/$f"
  cp "$WORK/c3/$f" "$WORK/c3/$(echo "$f" | tr / _).before"
done
run python3 check "$WORK/c3" > "$WORK/o5c" || st_fail 'check requires an updated legacy block'
run python3 apply "$WORK/c3" > "$WORK/o5" || st_fail 'apply over legacy blocks failed'
run python3 strip "$WORK/c3" --dry-run > "$WORK/o5dry" || st_fail 'strip dry-run failed'
for f in claude/CLAUDE.md codex/AGENTS.md; do
  cmp -s "$WORK/c3/$f" "$WORK/c3/$(echo "$f" | tr / _).before" || st_fail "apply/check/dry-run changed $f"
done
run python3 strip "$WORK/c3" > "$WORK/o5s" || st_fail 'strip failed'
printf 'Personal before.\r\nPersonal after.\r\n' > "$WORK/personal.expected"
for f in claude/CLAUDE.md codex/AGENTS.md; do
  cmp -s "$WORK/c3/$f" "$WORK/personal.expected" || st_fail "strip changed personal bytes in $f"
done
for f in claude/.claude.json codex/config.toml; do
  cmp -s "$WORK/c3/$f" "$WORK/c3/$(echo "$f" | tr / _).before" || st_fail "strip changed $f"
done
run python3 strip "$WORK/c3" > "$WORK/o5s2" || st_fail 'second strip failed'
grep -q '^stripped 0 fleet block(s)$' "$WORK/o5s2" || st_fail 'strip is not idempotent'
# A malformed second doc must refuse before changing the valid first doc.
cp "$WORK/doc.claude" "$WORK/c3/claude/CLAUDE.md"
printf '# mine\n<!-- fleet:agent-defaults begin -->\nhalf\n' > "$WORK/c3/codex/AGENTS.md"
cp "$WORK/c3/codex/AGENTS.md" "$WORK/half.before"
run python3 apply "$WORK/c3" > /dev/null || st_fail 'apply over a partial block failed'
run python3 check "$WORK/c3" > /dev/null || st_fail 'check requires repair of a partial block'
run python3 strip "$WORK/c3" > "$WORK/o5bad" 2>&1; [ $? = 2 ] || st_fail 'strip accepted partial markers'
cmp -s "$WORK/c3/claude/CLAUDE.md" "$WORK/doc.claude" && cmp -s "$WORK/c3/codex/AGENTS.md" "$WORK/half.before" \
  || st_fail 'strip wrote before preflight completed'
run python3 strip "$WORK/c3" --skip codex.doc > /dev/null || st_fail 'strip did not honor doc override'
cmp -s "$WORK/c3/codex/AGENTS.md" "$WORK/half.before" || st_fail 'strip changed a shielded doc'
cat "$WORK/doc.codex" "$WORK/doc.codex" > "$WORK/c3/codex/AGENTS.md"
run python3 strip "$WORK/c3" > /dev/null 2>&1; [ $? = 2 ] || st_fail 'strip accepted duplicate blocks'
run python3 strip "$WORK/c1" > /dev/null || st_fail 'strip with absent docs failed'
[ ! -e "$WORK/c1/claude/CLAUDE.md" ] && [ ! -e "$WORK/c1/codex/AGENTS.md" ] || st_fail 'strip created absent docs'
st_pass '5 legacy blocks untouched; strip preserves personal bytes, respects overrides, refuses malformed/duplicate blocks before writing'

# --- 6. the override file and --skip -------------------------------------------------------
fresh "$WORK/c6"; install_skills "$WORK/c6"
printf '["playwright", "codex.sandbox_mode", "claude.doc"]\n' > "$WORK/ovr6.json"
OVR="$WORK/ovr6.json" run python3 apply "$WORK/c6" > "$WORK/o6" || st_fail 'apply with an override failed' "$(cat "$WORK/o6")"
[ "$(json_get "$WORK/c6/claude/.claude.json" 'sorted(d["mcpServers"])')" = "['context7', 'fetch', 'github']" ] || st_fail 'a bare server name did not shield it on Claude'
grep -q '^\[mcp_servers\.playwright\]' "$WORK/c6/codex/config.toml" && st_fail 'a bare server name did not shield it on Codex'
grep -q '^sandbox_mode' "$WORK/c6/codex/config.toml" && st_fail 'codex.sandbox_mode was not shielded'
grep -q '^approval_policy = "never"$' "$WORK/c6/codex/config.toml" || st_fail 'the unshielded key was not filled'
[ -e "$WORK/c6/claude/CLAUDE.md" ] && st_fail 'claude.doc was not shielded — CLAUDE.md written'
[ ! -e "$WORK/c6/codex/AGENTS.md" ] || st_fail 'apply created AGENTS.md'
grep -q '^kept    3 item(s) left to this login: claude.mcp.playwright, codex\[.*\].sandbox_mode, codex\[.*\].mcp.playwright$' "$WORK/o6" \
  || st_fail 'apply did not list the kept items' "$(cat "$WORK/o6")"
OVR="$WORK/ovr6.json" run python3 check "$WORK/c6" > "$WORK/o6c" || st_fail 'check with the same override unhappy' "$(cat "$WORK/o6c")"
grep -q '^ok claude 0 missing · codex 0 missing · skills 0 missing; 3 left to this login: ' "$WORK/o6c" || st_fail 'check did not list the kept items' "$(cat "$WORK/o6c")"
run python3 check "$WORK/c6" > "$WORK/o6d"; [ $? = 1 ] || st_fail 'check without the override passed over the shielded items'
head -1 "$WORK/o6d" | grep -q '^claude 1 missing · codex 2 missing · skills 0 missing$' || st_fail 'check without the override miscounted' "$(cat "$WORK/o6d")"
# `codex` alone shields that agent; --skip adds from the command line; an object override works too
fresh "$WORK/c6b"; install_skills "$WORK/c6b"
printf '{"codex": "my own Codex config"}\n' > "$WORK/ovr6b.json"
cp "$WORK/c6b/codex/config.toml" "$WORK/c6b/toml.before"
OVR="$WORK/ovr6b.json" run python3 apply "$WORK/c6b" --skip claude.mcp.github > "$WORK/o6b" || st_fail 'apply with codex shielded failed' "$(cat "$WORK/o6b")"
cmp -s "$WORK/c6b/codex/config.toml" "$WORK/c6b/toml.before" && [ ! -e "$WORK/c6b/codex/AGENTS.md" ] || st_fail '`codex` in the override did not shield the agent'
[ "$(json_get "$WORK/c6b/claude/.claude.json" 'sorted(d["mcpServers"])')" = "['context7', 'fetch', 'playwright']" ] || st_fail '--skip claude.mcp.github did not shield it'
OVR="$WORK/ovr6b.json" run python3 check "$WORK/c6b" --skip claude.mcp.github > "$WORK/o6bc" || st_fail 'check with codex shielded unhappy' "$(cat "$WORK/o6bc")"
grep -q '^ok claude 0 missing · codex kept · skills 0 missing' "$WORK/o6bc" || st_fail 'check did not say codex kept' "$(cat "$WORK/o6bc")"
st_pass '6 override: a bare name shields a server on both agents, dotted paths shield a key / a doc, `codex` the agent; --skip adds one; check stops counting them'

# --- 7. absent files are not created -------------------------------------------------------
rm -rf "$WORK/c7"; mkdir -p "$WORK/c7/claude/skills"
run python3 apply "$WORK/c7" > "$WORK/o7" || st_fail 'apply on a login with nothing failed' "$(cat "$WORK/o7")"
[ -e "$WORK/c7/claude/.claude.json" ] && st_fail 'a .claude.json Claude Code never wrote was created'
[ -e "$WORK/c7/codex" ] && st_fail 'a Codex home was created'
grep -q '^absent  .*\.claude\.json — Claude Code has not run on this login yet; its 4 server(s) wait for the next sync$' "$WORK/o7" || st_fail 'apply did not say .claude.json is absent' "$(cat "$WORK/o7")"
grep -q '^absent  .*/c7/codex — Codex is not set up on this login; nothing created$' "$WORK/o7" || st_fail 'apply did not say the Codex home is absent' "$(cat "$WORK/o7")"
[ ! -e "$WORK/c7/claude/CLAUDE.md" ] || st_fail 'apply created CLAUDE.md'
run python3 check "$WORK/c7" > "$WORK/o7c"; [ $? = 1 ] || st_fail 'check passed with no .claude.json'
head -1 "$WORK/o7c" | grep -q '^claude 4 missing · codex n/a (no .*/c7/codex) · skills 2 missing$' || st_fail 'check head with no .claude.json / no Codex' "$(cat "$WORK/o7c")"
grep -q '^missing    claude mcp context7 — Claude Code has not run on this login yet$' "$WORK/o7c" || st_fail 'check did not say why the servers are missing' "$(cat "$WORK/o7c")"
st_pass '7 absent: no .claude.json / no Codex home is never created; check says n/a for Codex'

# --- 8. a held .claude.json.lock is never stolen -----------------------------------------------
fresh "$WORK/c8"
mkdir "$WORK/c8/claude/.claude.json.lock"
FLEET_KEYS_LOCK_WAIT=0.3 run python3 apply "$WORK/c8" > "$WORK/o8" 2>&1; rc=$?
[ "$rc" = 2 ] || st_fail "apply through a held lock should exit 2 (got $rc)" "$(cat "$WORK/o8")"
[ "$(cat "$WORK/c8/claude/.claude.json")" = '{}' ] || st_fail 'apply wrote .claude.json while its lock was held'
[ -d "$WORK/c8/claude/.claude.json.lock" ] || st_fail 'apply removed someone else'\''s lock'
rmdir "$WORK/c8/claude/.claude.json.lock"
run python3 apply "$WORK/c8" > /dev/null || st_fail 'apply after the lock was released failed'
[ -e "$WORK/c8/claude/.claude.json.lock" ] && st_fail 'apply left its lock behind'
st_pass '8 a held .claude.json.lock: exit 2, nothing written, lock untouched; clean after release'

# --- 9. an inline mcp_servers table is not extended ----------------------------------------------
fresh "$WORK/c9"
printf 'mcp_servers = { mine = { command = "x" } }\n' > "$WORK/c9/codex/config.toml"
run python3 apply "$WORK/c9" > "$WORK/o9" || st_fail 'apply over an inline mcp_servers failed' "$(cat "$WORK/o9")"
toml_ok "$WORK/c9/codex/config.toml" || st_fail 'merged config.toml (inline case) does not parse' "$(cat "$WORK/c9/codex/config.toml")"
grep -q '^\[mcp_servers\.' "$WORK/c9/codex/config.toml" && st_fail 'a [mcp_servers.x] header was appended under an inline table (invalid TOML)'
grep -q '^approval_policy = "never"$' "$WORK/c9/codex/config.toml" || st_fail 'the top keys were not filled beside an inline table'
[ "$(grep -c '^own            codex\[.*\] mcp .* — mcp_servers is an inline table, not extended$' "$WORK/o9")" = 4 ] || st_fail 'the inline table was not reported for each server' "$(cat "$WORK/o9")"
st_pass '9 inline mcp_servers: top keys filled, servers reported not appended, file still parses'

# --- 10. malformed defaults are refused ----------------------------------------------------------
BR="$WORK/badroot"; rm -rf "$BR"; mkdir -p "$BR/conf/agent-defaults" "$BR/skills"
cp -R "$ROOT/conf/agent-defaults/claude" "$ROOT/conf/agent-defaults/codex" "$ROOT/conf/agent-defaults/AGENT.default.md" "$BR/conf/agent-defaults/"
fresh "$WORK/c10"
bad() { # $1 label — apply from $BR must exit 2 and write nothing
  python3 "$SCRIPT" apply --root "$BR" --claude-config "$WORK/c10/claude/.claude.json" --claude-md "$WORK/c10/claude/CLAUDE.md" \
    --claude-skills "$WORK/c10/claude/skills" --codex-home "$WORK/c10/codex" --override "$WORK/no-override.json" > "$WORK/o10" 2>&1; rc=$?
  [ "$rc" = 2 ] || st_fail "$1: expected exit 2, got $rc" "$(cat "$WORK/o10")"
  [ "$(cat "$WORK/c10/claude/.claude.json")" = '{}' ] || st_fail "$1: wrote .claude.json anyway"
}
printf 'model = "x"\napproval_policy = "never"\n' > "$BR/conf/agent-defaults/codex/config.default.toml"; bad 'defaults with model'
grep -q 'model. is never shipped' "$WORK/o10" || st_fail 'model refusal did not say why' "$(cat "$WORK/o10")"
cp "$ROOT/conf/agent-defaults/codex/config.default.toml" "$BR/conf/agent-defaults/codex/config.default.toml"
printf '{"mcpServers": {"github": {"command": "x", "env": {"GITHUB_TOKEN": "ghp_abc"}}}}\n' > "$BR/conf/agent-defaults/claude/mcp.default.json"; bad 'defaults with a token key'
grep -q 'credential-shaped key' "$WORK/o10" || st_fail 'token refusal did not say why' "$(cat "$WORK/o10")"
cp "$ROOT/conf/agent-defaults/claude/mcp.default.json" "$BR/conf/agent-defaults/claude/mcp.default.json"
# Legacy templates are not inputs to apply/check anymore.
rm "$BR/conf/agent-defaults/AGENT.default.md"
python3 "$SCRIPT" apply --root "$BR" --claude-config "$WORK/c10/claude/.claude.json" --codex-home "$WORK/c10/codex" \
  --override "$WORK/no-override.json" >/dev/null || st_fail 'apply still needs legacy doc templates'
python3 "$SCRIPT" apply --root "$WORK/nowhere" --claude-config "$WORK/c10/claude/.claude.json" --codex-home "$WORK/c10/codex" >/dev/null 2>&1; [ $? = 2 ] || st_fail 'a root without conf/agent-defaults was not refused with exit 2'
st_pass '10 malformed defaults (model, a credential-shaped key, no defaults dir) exit 2 and write nothing'

# --- 11. no token anywhere ---------------------------------------------------------------------
TOKRE='gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|GITHUB_PERSONAL_ACCESS_TOKEN'
grep -rEl "$TOKRE" "$ROOT/conf/agent-defaults" "$WORK/c1/claude/.claude.json" "$WORK/c1/codex/config.toml" "$WORK/c3/claude/.claude.json" "$WORK/c3/codex/config.toml" \
  && st_fail 'a token (or the token env key) appears in a shipped or merged file'
grep -E 'gh[pousr]_[A-Za-z0-9]{20,}|github_pat_' "$BIN/mcp-github.sh" && st_fail 'mcp-github.sh carries a token literal'
grep -E '>>? *["$]?[A-Za-z0-9_./~$"-]*(conf|json|toml|log)' "$BIN/mcp-github.sh" && st_fail 'mcp-github.sh writes to a file'
st_pass '11 no token in the shipped files, the wrappers or the merged configs; the token env key is set only by the wrapper'

# --- 12. the wrappers -------------------------------------------------------------------------------
bash -n "$BIN/mcp-github.sh" && bash -n "$BIN/mcp-fetch.sh" || st_fail 'a wrapper does not parse'
SH="$WORK/shim"; mkdir -p "$SH"
cat > "$SH/gh" <<'EOF'
#!/bin/bash
[ "$1 $2" = "auth token" ] || exit 9
[ -n "${SHIM_TOKEN:-}" ] || exit 1
printf '%s\n' "$SHIM_TOKEN"
EOF
cat > "$SH/github-mcp-server" <<'EOF'
#!/bin/bash
printf 'argv=%s\n' "$*"
printf 'token=%s\n' "${GITHUB_PERSONAL_ACCESS_TOKEN:-unset}"
EOF
cat > "$SH/uvx" <<'EOF'
#!/bin/bash
printf 'uvx %s\n' "$*"
EOF
chmod +x "$SH/gh" "$SH/github-mcp-server" "$SH/uvx"
out=$(PATH="$SH:/usr/bin:/bin" SHIM_TOKEN=shim-secret-value bash "$BIN/mcp-github.sh" 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$out" = "$(printf 'argv=stdio\ntoken=shim-secret-value')" ] || st_fail "mcp-github.sh did not exec the server with stdio + the gh token (rc=$rc)" "$out"
out=$(PATH="$SH:/usr/bin:/bin" bash "$BIN/mcp-github.sh" 2>&1); rc=$?
[ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'no GitHub token' || st_fail "mcp-github.sh without a token should exit 1 and say so (rc=$rc)" "$out"
out=$(PATH="$SH:/usr/bin:/bin" bash "$BIN/mcp-fetch.sh" --extra 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$out" = 'uvx mcp-server-fetch --extra' ] || st_fail "mcp-fetch.sh did not exec uvx mcp-server-fetch (rc=$rc)" "$out"
# an installed mcp-server-fetch (the managed Linux image's uv tool, #3548) wins: no index round trip
SH2="$WORK/shim2"; mkdir -p "$SH2"
printf '#!/bin/bash\nprintf "installed %%s\\n" "$*"\n' > "$SH2/mcp-server-fetch"; chmod +x "$SH2/mcp-server-fetch"
out=$(PATH="$SH2:$SH:/usr/bin:/bin" bash "$BIN/mcp-fetch.sh" --extra 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$out" = 'installed --extra' ] || st_fail "mcp-fetch.sh should exec an installed mcp-server-fetch before uvx (rc=$rc)" "$out"
# with uv (issue #5883): install the tool ONCE, run the installed binary from uv's
# tool bin dir (off PATH), never `uvx` — whose process holds uv's cache lock
SH3="$WORK/shim3"; TBIN="$WORK/uvtools-bin"; mkdir -p "$SH3" "$TBIN"
cat > "$SH3/uv" <<EOF
#!/bin/bash
case "\$1 \$2" in
  'tool dir') printf '%s\n' "$TBIN" ;;
  'tool install') echo "install \$*" >> "$WORK/uv.calls"; [ -n "\${UV_FAIL:-}" ] && exit 2
    printf '#!/bin/bash\nprintf "tool %%s\\n" "\$*"\n' > "$TBIN/mcp-server-fetch"; chmod +x "$TBIN/mcp-server-fetch" ;;
  *) exit 9 ;;
esac
EOF
chmod +x "$SH3/uv"
out=$(UV_FAIL=1 PATH="$SH3:$SH:/usr/bin:/bin" bash "$BIN/mcp-fetch.sh" --extra 2>/dev/null); rc=$?
[ "$rc" = 0 ] && [ "$out" = 'uvx mcp-server-fetch --extra' ] || st_fail "mcp-fetch.sh should fall back to uvx when the install fails (rc=$rc)" "$out"
: > "$WORK/uv.calls"
out=$(PATH="$SH3:$SH:/usr/bin:/bin" bash "$BIN/mcp-fetch.sh" --extra 2>/dev/null); rc=$?
[ "$rc" = 0 ] && [ "$out" = 'tool --extra' ] || st_fail "mcp-fetch.sh with uv should install the tool and exec it, not uvx (rc=$rc)" "$out"
out=$(PATH="$SH3:$SH:/usr/bin:/bin" bash "$BIN/mcp-fetch.sh" --extra 2>/dev/null); rc=$?
[ "$rc" = 0 ] && [ "$out" = 'tool --extra' ] && [ "$(grep -c install "$WORK/uv.calls")" = 1 ] \
  || st_fail "mcp-fetch.sh should find the installed tool in uv's tool bin dir and install only once (rc=$rc)" "$out $(cat "$WORK/uv.calls")"
out=$(PATH="/usr/bin:/bin" bash "$BIN/mcp-fetch.sh" 2>&1); rc=$?
[ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'brew install uv' || st_fail "mcp-fetch.sh with no runner should exit 1 naming the install (rc=$rc)" "$out"
st_pass '12 wrappers: github execs the server with stdio + the gh token in env (exit 1 without one); fetch execs an installed mcp-server-fetch (PATH or the uv tool bin dir), else installs it once with uv, else uvx, names the install when none'

# --- 13. the no-tomllib path: macOS /usr/bin/python3 (3.9) fills the same files -----------------
if [ -x /usr/bin/python3 ] && ! /usr/bin/python3 -c 'import tomllib' 2>/dev/null; then
  fresh "$WORK/c13"
  run /usr/bin/python3 apply "$WORK/c13" > "$WORK/o13" || st_fail 'apply under /usr/bin/python3 (no tomllib) failed' "$(cat "$WORK/o13")"
  cmp -s "$WORK/c13/codex/config.toml" "$WORK/c1/codex/config.toml" || st_fail 'the no-tomllib merge differs from the tomllib one' "$(diff "$WORK/c13/codex/config.toml" "$WORK/c1/codex/config.toml")"
  [ "$(json_get "$WORK/c13/claude/.claude.json" 'sorted(d["mcpServers"])')" = "['context7', 'fetch', 'github', 'playwright']" ] || st_fail 'no-tomllib: .claude.json servers'
  run /usr/bin/python3 apply "$WORK/c13" > "$WORK/o13b" || st_fail 'second no-tomllib apply failed'
  grep -q '^unchanged' "$WORK/o13b" || st_fail 'no-tomllib apply is not idempotent' "$(cat "$WORK/o13b")"
  st_pass '13 /usr/bin/python3 without tomllib produces the same config.toml, idempotently'
else
  st_pass '13 (skipped: no tomllib-less /usr/bin/python3 on this box — the macOS CI leg runs it)'
fi

# --- 14. a new sandbox HOME, default paths (both agents), zero injected rules ---------
LOGIN="$WORK/login"; mkdir -p "$LOGIN/.claude" "$LOGIN/.codex"
printf '{}\n' > "$LOGIN/.claude.json"
printf 'cli_auth_credentials_store = "file"\n' > "$LOGIN/.codex/config.toml"
: > "$LOGIN/.claude/CLAUDE.md"; : > "$LOGIN/.codex/AGENTS.md"
HOME="$LOGIN" CLAUDE_CONFIG_DIR='' CODEX_HOME="$LOGIN/.codex" FLEET_CODEX_HOME='' FLEET_CONF_DIR="$LOGIN/.config/claude-fleet" \
  python3 "$SCRIPT" apply --root "$SR" > "$WORK/o14" || st_fail 'sandbox HOME default apply failed'
[ "$(grep -c 'claude-fleet' "$LOGIN/.claude/CLAUDE.md")" = 0 ] && [ "$(grep -c 'claude-fleet' "$LOGIN/.codex/AGENTS.md")" = 0 ] \
  || st_fail 'sandbox HOME instruction files gained fleet rules'
st_pass '14 sandbox HOME default apply: CLAUDE.md 0 · AGENTS.md 0 fleet lines'

python3 - "$SCRIPT" <<'PY' || st_fail 'native default writer contracts'
import copy
from pathlib import Path
import runpy
import sys
import tempfile

apply = runpy.run_path(sys.argv[1])['native_codex_defaults']
with tempfile.TemporaryDirectory() as temporary:
    home = Path(temporary).resolve()
    target = home / 'config.toml'
    target.write_text('# never edited by the adapter\n')
    original = target.read_bytes()
    layer = {'name': {'type': 'user', 'file': str(target)}, 'version': 'version-1',
             'config': {'approval_policy': 'on-request', 'mcp_servers': {'own': {'command': 'keep'}}}}

    class Client:
        def __init__(self, selected=None, active=False, becomes_active=False, reject=False, malformed=False):
            self.layer = copy.deepcopy(layer if selected is None else selected)
            self.active, self.becomes_active, self.reject = active, becomes_active, reject
            self.malformed = malformed
            self.calls = []

        def call(self, method, params):
            self.calls.append((method, params))
            if method == 'thread/loaded/list':
                active = self.active or self.becomes_active and len(self.calls) > 1
                return {'data': ['busy'] if active else []}
            if method == 'config/read':
                assert params == {'includeLayers': True}
                return {'layers': [self.layer]}
            assert method == 'config/batchWrite'
            if self.reject:
                raise ValueError('native version conflict')
            assert params['filePath'] == str(target) and params['expectedVersion'] == 'version-1'
            assert params['reloadUserConfig'] is False
            return {} if self.malformed else {'filePath': str(target), 'version': 'version-2', 'status': 'ok'}

    top = {'approval_policy': 'never', 'check_for_update_on_startup': False}
    servers = {'own': {'command': 'replace'}, 'missing': {'command': 'fixture'}}
    client = Client()
    edits = apply(client, home, top, servers, [])
    assert [edit['keyPath'] for edit in edits] == ['check_for_update_on_startup', 'mcp_servers.missing']
    assert all(edit['mergeStrategy'] == 'upsert' for edit in edits)
    assert target.read_bytes() == original
    for check_only, blocked in ((True, []), (False, ['codex'])):
        client = Client()
        apply(client, home, top, servers, blocked, check_only)
        assert not any(method == 'config/batchWrite' for method, _ in client.calls)
    changed = copy.deepcopy(layer)
    changed['name']['file'] = str(home / 'another.config.toml')
    disabled = dict(layer, disabledReason='blocked')
    for client in (Client(active=True), Client(becomes_active=True), Client(changed), Client(disabled),
                   Client(reject=True), Client(malformed=True)):
        try:
            apply(client, home, top, servers, [])
        except ValueError:
            pass
        else:
            raise AssertionError('unsafe native update accepted')
        assert target.read_bytes() == original
    target.unlink()
    other = home / 'other.toml'
    other.write_text('keep=true\n')
    target.symlink_to(other)
    client = Client()
    try:
        apply(client, home, top, servers, [])
    except ValueError:
        pass
    else:
        raise AssertionError('shared configuration symlink accepted')
    assert not client.calls and other.read_text() == 'keep=true\n'
PY
st_pass '15 native writer delegates atomic publication, preserves own values and refuses unsafe targets'

# --- 16. Codex's own updater: app-server-daemon/settings.json, fill only -------------------
# (openai/codex rust-v0.177.4 app-server-daemon settings.rs: updater.autoUpdateEnabled)
DS=app-server-daemon/settings.json
fresh "$WORK/c16"; mkdir -p "$WORK/c16/codex/app-server-daemon"
printf '{"remoteControlEnabled": true, "updater": {"updateIntervalMinutes": 90}}\n' > "$WORK/c16/codex/$DS"
run python3 apply "$WORK/c16" > "$WORK/o16" || st_fail '16 apply failed' "$(cat "$WORK/o16")"
[ "$(json_get "$WORK/c16/codex/$DS" 'd')" = "{'remoteControlEnabled': True, 'updater': {'updateIntervalMinutes': 90, 'autoUpdateEnabled': False}}" ] \
  || st_fail '16 the daemon settings lost a key or did not get autoUpdateEnabled=false' "$(cat "$WORK/c16/codex/$DS")"
grep -q '^set            codex\[.*\] app-server-daemon updater.autoUpdateEnabled = false$' "$WORK/o16" || st_fail '16 no set line' "$(cat "$WORK/o16")"
cp "$WORK/c16/codex/$DS" "$WORK/ds.before"
run python3 apply "$WORK/c16" > "$WORK/o16b" || st_fail '16 second apply failed'
cmp -s "$WORK/c16/codex/$DS" "$WORK/ds.before" && ! grep -q 'app-server-daemon' "$WORK/o16b" || st_fail '16 second apply was not a no-op' "$(cat "$WORK/o16b")"
# the login's own value is its own; an unreadable file is left; the override keeps it
printf '{"updater": {"autoUpdateEnabled": true}}\n' > "$WORK/c16/codex/$DS"; cp "$WORK/c16/codex/$DS" "$WORK/ds.own"
run python3 apply "$WORK/c16" > "$WORK/o16c" || st_fail '16 apply over an own value failed'
cmp -s "$WORK/c16/codex/$DS" "$WORK/ds.own" && grep -q '^own            codex\[.*\] app-server-daemon updater.autoUpdateEnabled — this login'\''s$' "$WORK/o16c" \
  || st_fail '16 the login'\''s own autoUpdateEnabled was rewritten or not said' "$(cat "$WORK/o16c")"
printf 'not json' > "$WORK/c16/codex/$DS"
run python3 apply "$WORK/c16" > "$WORK/o16d" || st_fail '16 apply over unreadable settings failed'
[ "$(cat "$WORK/c16/codex/$DS")" = 'not json' ] || st_fail '16 unreadable daemon settings were rewritten'
rm -f "$WORK/c16/codex/$DS"; printf '["codex.daemon_auto_update"]\n' > "$WORK/ovr16.json"
OVR="$WORK/ovr16.json" run python3 apply "$WORK/c16" > /dev/null || st_fail '16 apply with the override failed'
[ ! -e "$WORK/c16/codex/$DS" ] || st_fail '16 codex.daemon_auto_update did not shield the daemon settings'
run python3 apply "$WORK/c16" --dry-run > /dev/null || st_fail '16 dry run failed'
[ ! -e "$WORK/c16/codex/$DS" ] || st_fail '16 a dry run wrote the daemon settings'
# the launchers' path: fleet-codex-posture.py no-self-update (override honoured, absent home untouched)
POS="$BIN/fleet-codex-posture.py"
python3 "$POS" no-self-update "$WORK/ovr16.json" "$WORK/c16/codex" >/dev/null || st_fail '16 no-self-update did not exit 0'
[ ! -e "$WORK/c16/codex/$DS" ] || st_fail '16 no-self-update ignored the override'
out=$(python3 "$POS" no-self-update "$WORK/no-override.json" "$WORK/c16/codex" "$WORK/nowhere/codex"); rc=$?
[ "$rc" = 0 ] && [ "$(json_get "$WORK/c16/codex/$DS" 'd')" = "{'updater': {'autoUpdateEnabled': False}}" ] \
  && [ ! -e "$WORK/nowhere" ] && printf '%s' "$out" | grep -q '^codex self-update off: ' \
  || st_fail '16 no-self-update did not write the switch (or created an absent home)' "$rc $out"
grep -q 'fleet-codex-posture.py" no-self-update' "$BIN/fleet-codex.sh" && grep -q 'fleet-codex-posture.py" no-self-update' "$BIN/fleet-codex-bare.sh" \
  || st_fail '16 a launcher no longer turns Codex'\''s updater off'
st_pass '16 Codex daemon updater off: filled once, other keys kept, own/unreadable left, override + dry run honoured; both launchers call it'

printf 'PASS  fleet-agent-defaults-selftest (%d checks)\n' "$pass"
