#!/bin/bash
# fleet-home-sync-selftest.sh — the home base follows its person (claude-fleet#5715, phase 2).
#
# Two machines (two HOMEs) and one hub (FLEET_HOME_SYNC_FAKE_HUB: the endpoint's
# version rule over a file; the endpoint itself is tokenledger's TestHomeBase*):
#
#   A  the first machine's sync sends version 1, with its memory in it
#   B  a new machine whose ~/home is the untouched template takes the hub's history
#   C  both write: the memory index merges as a union, new files from each side meet
#   D  the same file changed on both: this machine keeps its copy, the other lands
#      beside it as <file>.from-<host>, and inbox/ says so
#   E  a file whose new lines look like a secret is never committed, and is named
#   F  a machine that already has its own ~/home (no sync yet) is merged, never
#      overwritten
#   G  the ignored files stay per machine (REPOS.md, .claude/settings.local.json,
#      scratch/); a tick inside FLEET_HOME_SYNC_SECS does nothing; FLEET_HOME_SYNC=0
#      turns it off; no ~/home: nothing
#   H  Playwright MCP's .playwright-mcp/ is never synced; one already synced before
#      it was ignored leaves the synced tree on the next sync and stays on disk here
#
# Hermetic: temp HOMEs, a temp hub directory; no network, no tmux.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_need python3 git
st_sandbox "${TMPDIR:-/tmp}/fleet-home-sync.XXXXXX" physical
st_tally count miss
export ST_LEG
HUB="$WORK/hub"; mkdir -p "$HUB"
export FLEET_HOME_SYNC_FAKE_HUB="$HUB" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
IDX=MEMORY.md   # Claude's memory index file

machine() {   # <name> <cmd...> — run as that machine
  local m=$1; shift
  HOME="$WORK/$m" FLEET_CONF_DIR="$WORK/$m/.conf" FLEET_HOME_SYNC_HOST="$m" "$@"
}
make_home() { mkdir -p "$WORK/$1"; machine "$1" bash "$BIN/fleet-home-base.sh" ensure >/dev/null; }
sync() { machine "$1" python3 "$BIN/fleet-home-sync.py" sync; }
hub_version() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$HUB/home-base.json"; }

# --- A ---------------------------------------------------------------------------
ST_LEG=A
make_home alpha
printf 'alpha remembers\n' > "$WORK/alpha/home/memory/a.md"
printf -- '- [a](a.md) — alpha\n' > "$WORK/alpha/home/memory/$IDX"
out=$(sync alpha 2>&1)
st_has "first sync sends version 1" "$out" 'sent version 1'
st_eq "hub at version 1" 1 "$(hub_version)"

# --- B ---------------------------------------------------------------------------
ST_LEG=B
make_home beta
out=$(sync beta 2>&1)
st_has "a template-only machine takes the hub's history" "$out" 'took the home base from the hub'
st_eq "its memory arrived" 'alpha remembers' "$(cat "$WORK/beta/home/memory/a.md" 2>&1)"
# the last file of a folder deleted on one machine: git drops the folder on the
# other — the layout CLAUDE.md promises comes back
printf 'handoff\n' > "$WORK/alpha/home/inbox/h.md"; sync alpha >/dev/null 2>&1; sync beta >/dev/null 2>&1
rm "$WORK/alpha/home/inbox/h.md"; sync alpha >/dev/null 2>&1; sync beta >/dev/null 2>&1
for m in alpha beta; do
  st_eq "$m keeps inbox/ after its last file went" yes "$([ -d "$WORK/$m/home/inbox" ] && echo yes || echo no)"
done

# --- C ---------------------------------------------------------------------------
ST_LEG=C
printf 'beta remembers\n' > "$WORK/beta/home/memory/b.md"
printf -- '- [b](b.md) — beta\n' >> "$WORK/beta/home/memory/$IDX"
printf 'alpha again\n' > "$WORK/alpha/home/memory/a2.md"
printf -- '- [a2](a2.md) — alpha again\n' >> "$WORK/alpha/home/memory/$IDX"
sync alpha >/dev/null 2>&1
out=$(sync beta 2>&1)
st_has "beta merges" "$out" 'merged version'
st_has "beta sends" "$out" 'sent version'
sync alpha >/dev/null 2>&1
for m in alpha beta; do
  idx=$(cat "$WORK/$m/home/memory/$IDX")
  st_has "$m index has a" "$idx" '— alpha'
  st_has "$m index has a2" "$idx" '— alpha again'
  st_has "$m index has b" "$idx" '— beta'
  st_eq "$m has b.md" 'beta remembers' "$(cat "$WORK/$m/home/memory/b.md" 2>&1)"
  st_eq "$m has a2.md" 'alpha again' "$(cat "$WORK/$m/home/memory/a2.md" 2>&1)"
done

# --- D ---------------------------------------------------------------------------
ST_LEG=D
printf 'plan by alpha\n' > "$WORK/alpha/home/wiki/plan.md"; sync alpha >/dev/null 2>&1; sync beta >/dev/null 2>&1
printf 'alpha edit\n' > "$WORK/alpha/home/wiki/plan.md"
printf 'beta edit\n' > "$WORK/beta/home/wiki/plan.md"
sync alpha >/dev/null 2>&1
out=$(sync beta 2>&1)
st_has "conflict reported" "$out" 'conflict(s) with alpha set aside'
st_eq "beta keeps its copy" 'beta edit' "$(cat "$WORK/beta/home/wiki/plan.md")"
st_eq "alpha's copy beside it" 'alpha edit' "$(cat "$WORK/beta/home/wiki/plan.md.from-alpha" 2>&1)"
st_has "inbox note" "$(cat "$WORK"/beta/home/inbox/*-sync-conflict-alpha.md 2>&1)" 'wiki/plan.md'
st_eq "beta's tree is clean" '' "$(git -C "$WORK/beta/home" status --porcelain)"

# --- E ---------------------------------------------------------------------------
ST_LEG=E
printf 'token = ghp_%s\n' "$(printf 'x%.0s' $(seq 1 36))" > "$WORK/beta/home/projects/leak.md"
printf 'fine\n' > "$WORK/beta/home/projects/ok.md"
out=$(sync beta 2>&1)
st_has "secret named" "$out" 'looks like a secret: projects/leak.md'
st_eq "secret not committed" '' "$(git -C "$WORK/beta/home" log --all --format=%H -- projects/leak.md)"
st_hasnt "secret not in the hub" "$(python3 -c 'import json,sys,base64; print(base64.b64decode(json.load(open(sys.argv[1]))["bundle"]))' "$HUB/home-base.json" | tr -d '\n')" 'ghp_xxxx'
sync alpha >/dev/null 2>&1
st_eq "the rest went" 'fine' "$(cat "$WORK/alpha/home/projects/ok.md" 2>&1)"
rm -f "$WORK/beta/home/projects/leak.md"

# --- F ---------------------------------------------------------------------------
ST_LEG=F
make_home gamma
printf 'gamma own note\n' > "$WORK/gamma/home/memory/g.md"
printf 'my own words\n' > "$WORK/gamma/home/CLAUDE.md"
out=$(sync gamma 2>&1)
st_hasnt "an existing home base is not replaced" "$out" 'took the home base from the hub'
st_eq "its own note stays" 'gamma own note' "$(cat "$WORK/gamma/home/memory/g.md" 2>&1)"
st_eq "the hub's notes arrive" 'alpha remembers' "$(cat "$WORK/gamma/home/memory/a.md" 2>&1)"
st_eq "its CLAUDE.md stays its own" 'my own words' "$(cat "$WORK/gamma/home/CLAUDE.md")"

# --- G ---------------------------------------------------------------------------
ST_LEG=G
for f in REPOS.md .claude/settings.local.json; do
  st_eq "$f stays per machine" '' "$(git -C "$WORK/alpha/home" ls-files -- "$f")"
done
printf 'tmp\n' > "$WORK/alpha/home/scratch/t.txt"; sync alpha >/dev/null 2>&1
st_eq "scratch stays per machine" '' "$(git -C "$WORK/alpha/home" ls-files -- scratch)"
printf 'x\n' > "$WORK/alpha/home/memory/t.md"
machine alpha python3 "$BIN/fleet-home-sync.py" tick >/dev/null 2>&1   # the first tick runs
printf 'y\n' > "$WORK/alpha/home/memory/t2.md"
out=$(machine alpha python3 "$BIN/fleet-home-sync.py" tick 2>&1)
st_eq "a tick inside the interval does nothing" '' "$out"
out=$(FLEET_HOME_SYNC=0 FLEET_HOME_SYNC_SECS=0 machine alpha python3 "$BIN/fleet-home-sync.py" tick 2>&1)
st_eq "FLEET_HOME_SYNC=0 is off" '' "$out"
out=$(FLEET_HOME_SYNC_SECS=0 machine alpha python3 "$BIN/fleet-home-sync.py" tick 2>&1)
st_has "an elapsed interval syncs" "$out" 'sent version'
mkdir -p "$WORK/none"
out=$(machine none python3 "$BIN/fleet-home-sync.py" tick 2>&1); rc=$?
st_eq "no ~/home: nothing" "0|" "$rc|$out"

# --- H ---------------------------------------------------------------------------
ST_LEG=H
mkdir -p "$WORK/alpha/home/.playwright-mcp"
printf 'log\n' > "$WORK/alpha/home/.playwright-mcp/console-1.log"
sync alpha >/dev/null 2>&1
st_eq ".playwright-mcp/ is not synced" '' "$(git -C "$WORK/alpha/home" ls-files -- .playwright-mcp)"
# a home base that synced it before the pattern was ignored: the script as it was
# then (no .playwright-mcp/ in IGNORE) sends it, and beta takes it
OLD="$WORK/old-home-sync.py"
python3 - "$BIN/fleet-home-sync.py" "$OLD" <<'PY'
import sys; s = open(sys.argv[1]).read()
open(sys.argv[2], 'w').write(s.replace(", '.playwright-mcp/']", "]").replace('    untrack_ignored()\n', ''))
PY
sed -i.bak '/^\.playwright-mcp\/$/d' "$WORK/alpha/home/.gitignore"; rm -f "$WORK/alpha/home/.gitignore.bak"
machine alpha python3 "$OLD" sync >/dev/null 2>&1
sync beta >/dev/null 2>&1
st_eq "(setup) the old script synced it" '.playwright-mcp/console-1.log' "$(git -C "$WORK/beta/home" ls-files -- .playwright-mcp)"
out=$(sync alpha 2>&1)
st_eq "an already-synced ignored file leaves the tree" '' "$(git -C "$WORK/alpha/home" ls-files -- .playwright-mcp)"
st_eq "and stays on disk" 'log' "$(cat "$WORK/alpha/home/.playwright-mcp/console-1.log" 2>&1)"
st_eq "alpha's tree is clean" '' "$(git -C "$WORK/alpha/home" status --porcelain)"
sync beta >/dev/null 2>&1
st_eq "the hub's tree no longer has it" '' "$(git -C "$WORK/beta/home" ls-tree -r --name-only HEAD -- .playwright-mcp)"
out=$(sync alpha 2>&1)
st_hasnt "nothing tracked to drop: no-op" "$out" 'committed'

st_done
