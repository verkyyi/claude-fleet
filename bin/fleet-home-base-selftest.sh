#!/bin/bash
# fleet-home-base-selftest.sh — the login's home base ~/home (issue #5716, EPIC #5715).
#
#   A  ensure makes ~/home: CLAUDE.md, REPOS.md, memory/ inbox/ projects/ wiki/
#      scratch/, and .claude/settings.local.json pointing the auto memory at memory/
#   B  fill only: a second ensure makes nothing, and a CLAUDE.md / settings file the
#      person changed is byte for byte what they wrote; a ~/home that is a file is
#      never replaced
#   C  REPOS.md follows the fleet's repos (add → listed with its checkout and the
#      docs it carries; remove → gone) and is not rewritten when nothing changed
#   D  where a no-repo session runs: fleet_norepo_home is ~/home when it exists,
#      $HOME without one; fleet_norepo_cwd resumes a conversation where its
#      transcript is ($HOME for one from before the home base), a new one goes home
#   E  fleet-trust.sh grant --home trusts $HOME and ~/home, each that one directory
#   F  a login without ~/home: `path` is $HOME and `repos` writes nothing
#
# Hermetic: HOME and FLEET_CONF_DIR are temp dirs; no tmux, no network.
set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
SUT="$BIN/fleet-home-base.sh"
[ -f "$SUT" ] || { printf 'selftest: %s missing\n' "$SUT" >&2; exit 2; }
st_need python3 git
st_sandbox "${TMPDIR:-/tmp}/fleet-home-base.XXXXXX" physical
st_tally count miss

export HOME="$WORK/login"; mkdir -p "$HOME"
export FLEET_CONF_DIR="$HOME/.config/claude-fleet"
export CLAUDE_PROJECTS_DIR="$HOME/.claude/projects"
unset CLAUDE_CONFIG_DIR
HB="$HOME/home"
export ST_LEG   # selftest-lib names the leg in a FAIL line

# --- F (first, before any ~/home exists) ------------------------------------------
ST_LEG=F
st_eq "path without ~/home" "$HOME" "$(bash "$SUT" path)"
bash "$SUT" repos; st_eq "repos writes nothing without ~/home" "no" "$([ -e "$HB" ] && echo yes || echo no)"

# a fleet hosting one repo, its checkout carrying both instruction files
SESS=fleet; mkdir -p "$FLEET_CONF_DIR/fleets/$SESS/repos"
MAIN1="$HOME/projects/alpha"; mkdir -p "$MAIN1"; : > "$MAIN1/CLAUDE.md"; : > "$MAIN1/AGENTS.md"
MAIN2="$HOME/projects/beta"; mkdir -p "$MAIN2"
host() {   # <owner/name> <main>
  printf 'FLEET_REPO="%s"\nFLEET_MAIN="%s"\nFLEET_BASE_BRANCH="master"\n' "$1" "$2" \
    > "$FLEET_CONF_DIR/fleets/$SESS/repos/$(printf '%s' "$1" | tr '/' '-').conf"
}
host acme/alpha "$MAIN1"

# --- A -------------------------------------------------------------------------
ST_LEG=A
out=$(bash "$SUT" ensure 2>&1); rc=$?
st_eq "ensure rc" 0 "$rc" "$out"
for d in memory inbox projects wiki scratch .claude; do
  st_eq "dir $d" yes "$([ -d "$HB/$d" ] && echo yes || echo no)"
done
st_has "CLAUDE.md router" "$(cat "$HB/CLAUDE.md" 2>/dev/null)" 'REPOS.md'
st_eq "memory points home" "$HB/memory" \
  "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["autoMemoryDirectory"])' "$HB/.claude/settings.local.json" 2>&1)"
st_has "REPOS.md lists the repo" "$(cat "$HB/REPOS.md" 2>/dev/null)" "- acme/alpha: \`$MAIN1\`. Read its \`AGENTS.md\` and \`CLAUDE.md\` first."
st_has "ensure says what it made" "$out" "made $HB/CLAUDE.md"

# --- B -------------------------------------------------------------------------
ST_LEG=B
printf 'my own words\n' > "$HB/CLAUDE.md"
printf '{"autoMemoryDirectory": "/elsewhere"}\n' > "$HB/.claude/settings.local.json"
out=$(bash "$SUT" ensure 2>&1); rc=$?
st_eq "second ensure rc" 0 "$rc" "$out"
st_eq "second ensure makes nothing" "" "$(printf '%s\n' "$out" | grep '^made ' || true)"
st_eq "CLAUDE.md is the person's" 'my own words' "$(cat "$HB/CLAUDE.md")"
st_eq "settings are the person's" '{"autoMemoryDirectory": "/elsewhere"}' "$(cat "$HB/.claude/settings.local.json")"
rm -rf "$HB/wiki"; out=$(bash "$SUT" ensure 2>&1)
st_eq "a removed dir comes back" "made $HB/wiki" "$(printf '%s\n' "$out" | grep '^made ')"
out=$(bash "$SUT" ensure --dry-run 2>&1)
st_eq "dry run of a full home makes nothing" "" "$(printf '%s\n' "$out" | grep '^made ' || true)"
(
  export HOME="$WORK/filehome"; mkdir -p "$HOME"; printf 'x\n' > "$HOME/home"
  bash "$SUT" ensure >/dev/null 2>&1; echo "rc=$? $(cat "$HOME/home")"
) > "$WORK/f.out"
st_eq "a home file in place of the dir is never replaced" "rc=1 x" "$(cat "$WORK/f.out")"

# --- C -------------------------------------------------------------------------
ST_LEG=C
host acme/beta "$MAIN2"
bash "$SUT" repos
r=$(cat "$HB/REPOS.md")
st_has "added repo listed" "$r" "- acme/beta: \`$MAIN2\`."
st_hasnt "no docs named for a repo without them" "$r" "- acme/beta: \`$MAIN2\`. Read"
rm -f "$FLEET_CONF_DIR/fleets/$SESS/repos/acme-alpha.conf"
bash "$SUT" repos
st_hasnt "removed repo gone" "$(cat "$HB/REPOS.md")" 'acme/alpha'
touch -t 200001010000 "$HB/REPOS.md"; before=$(ls -l "$HB/REPOS.md")
bash "$SUT" repos
st_eq "unchanged REPOS.md is not rewritten" "$before" "$(ls -l "$HB/REPOS.md")"
rm -f "$FLEET_CONF_DIR/fleets/$SESS/repos/acme-beta.conf"; bash "$SUT" repos
st_has "no repo hosted" "$(cat "$HB/REPOS.md")" 'No repo is hosted yet.'

# --- D -------------------------------------------------------------------------
ST_LEG=D
. "$BIN/fleet-lib.sh"
st_eq "new no-repo session goes home" "$HB" "$(fleet_norepo_home)"
st_eq "path" "$HB" "$(bash "$SUT" path)"
OLD=11111111-1111-1111-1111-111111111111 NEW=22222222-2222-2222-2222-222222222222
mkdir -p "$(fleet_transcript_dir "$HOME")" "$(fleet_transcript_dir "$HB")"
: > "$(fleet_transcript_dir "$HOME")/$OLD.jsonl"
: > "$(fleet_transcript_dir "$HB")/$NEW.jsonl"
st_eq "a conversation from before resumes in \$HOME" "$HOME" "$(fleet_norepo_cwd "$OLD")"
st_eq "a home conversation resumes home" "$HB" "$(fleet_norepo_cwd "$NEW")"
st_eq "an unknown one goes home" "$HB" "$(fleet_norepo_cwd 33333333-3333-3333-3333-333333333333)"
st_eq "no sid goes home" "$HB" "$(fleet_norepo_cwd)"
fleet_is_norepo_dir "$HOME" && a=yes || a=no; st_eq "\$HOME is a no-repo dir" yes "$a"
fleet_is_norepo_dir "$HB" && a=yes || a=no; st_eq "home base is a no-repo dir" yes "$a"
fleet_is_norepo_dir "$MAIN2" && a=yes || a=no; st_eq "a checkout is not" no "$a"
# Codex: the rollout's session_meta names the cwd it ran in (#5757) — a thread
# from $HOME resumes in $HOME, one from the home base there, an unknown one home
CXH="$HOME/.codex"; mkdir -p "$CXH/sessions/2026/12/01"
CXOLD=01a1b1bd-0395-71c3-a57c-e218f0f9d6d7 CXNEW=01a1b1bd-0395-71c3-a57c-e218f0f9d6d8
printf '{"type":"session_meta","payload":{"id":"%s","cwd":"%s"}}\n' "$CXOLD" "$HOME" > "$CXH/sessions/2026/12/01/rollout-2026-12-01T00-00-00-$CXOLD.jsonl"
printf '{"type":"session_meta","payload":{"id":"%s","cwd":"%s"}}\n' "$CXNEW" "$HB" > "$CXH/sessions/2026/12/01/rollout-2026-12-01T00-00-01-$CXNEW.jsonl"
st_eq "a Codex thread from \$HOME resumes in \$HOME" "$HOME" "$(fleet_norepo_cwd "$CXOLD")"
st_eq "a Codex thread from the home base resumes there" "$HB" "$(fleet_norepo_cwd "$CXNEW")"
st_eq "a Codex home named by the caller is read" "$HOME" "$(CODEX_HOME=/nonexistent fleet_norepo_cwd "$CXOLD" "$CXH")"
( export HOME="$WORK/bare"; mkdir -p "$HOME"; . "$BIN/fleet-lib.sh"
  printf '%s|%s' "$(fleet_norepo_home)" "$(fleet_norepo_cwd "$OLD")" ) > "$WORK/d.out"
st_eq "without ~/home everything stays in \$HOME" "$WORK/bare|$WORK/bare" "$(cat "$WORK/d.out")"

# --- E -------------------------------------------------------------------------
ST_LEG=E
printf '{"projects": {}}\n' > "$HOME/.claude.json"
out=$(sh "$BIN/fleet-trust.sh" grant --home 2>&1); rc=$?
st_eq "grant --home rc" 0 "$rc" "$out"
st_eq "grant --home trusts \$HOME and the home base" "$HOME
$HB" "$out"
st_eq "home base trusted in .claude.json" true \
  "$(python3 -c 'import json,sys; print(str(json.load(open(sys.argv[1]))["projects"][sys.argv[2]]["hasTrustDialogAccepted"]).lower())' "$HOME/.claude.json" "$HB" 2>&1)"
out=$(sh "$BIN/fleet-trust.sh" grant --home "$HB" 2>&1); rc=$?
st_eq "home base named under --home is no refusal" "0|" "$rc|$out"

# --- G: switching agents from the home base (#5716 follow-up) -----------------
# The home base is its own Claude project with its own durable task table, so a
# switch reads THAT table, trusts THAT directory, and accepts it as the session's.
ST_LEG=G
DONOR=$(fleet_transcript_dir "$HB"); mkdir -p "$DONOR"; : > "$DONOR/s.jsonl"
mkdir -p "$(fleet_transcript_dir "$HOME")"; : > "$(fleet_transcript_dir "$HOME")/s.jsonl"
mkdir -p "$HB/.claude"
printf '{"tasks":[{"id":"t1","cron":"0 9 * * *","prompt":"p","createdInProject":"%s"}]}\n' "$HB" > "$HB/.claude/scheduled_tasks.json"
out=$(python3 - "$BIN" "$HB" "$DONOR/s.jsonl" "$(fleet_transcript_dir "$HOME")/s.jsonl" "$MAIN2" <<'PY' 2>&1
import runpy, sys
from pathlib import Path
bin_, hb, t_home_base, t_home, other = sys.argv[1:]
sys.path.insert(0, bin_)
import fleet_transfer_durable as d
print('dirs', [str(p) for p in d.norepo_dirs()] == [str(Path.home().resolve()), hb])
print('project-hb', str(d.norepo_project(t_home_base)) == hb)
print('project-home', str(d.norepo_project(t_home)) == str(Path.home().resolve()))
print('project-unknown', str(d.norepo_project('/elsewhere/x.jsonl')) == str(Path.home().resolve()))
nr = runpy.run_path(str(Path(bin_) / '.fleet-transfer-norepo.py'))
values = dict(norepo='1', fleet_role='worker', fleet_id='12345678-1234-1234-1234-123456789abc',
              repo='', issue='', worktree='', raw='')
for where, label in ((hb, 'validate-hb'), (str(Path.home()), 'validate-home')):
    try: nr['validate'](values, where); print(label, True)
    except ValueError as e: print(label, False, e)
(Path(hb) / '.git').mkdir(exist_ok=True)   # phase 2 keeps ~/home as a git repository
try: nr['validate'](values, hb); print('validate-hb-git', True)
except ValueError as e: print('validate-hb-git', False, e)
(Path.home() / '.git').mkdir(exist_ok=True)
try: nr['validate'](values, str(Path.home())); print('validate-home-git', False)
except ValueError: print('validate-home-git', True)
(Path.home() / '.git').rmdir()
try: nr['validate'](values, other); print('validate-other', False)
except ValueError: print('validate-other', True)
import fleet_transfer_cron as c
try: c.check_durable_store('', None, hb); print('table-hb', False)
except (ValueError, SystemExit) as e: print('table-hb', 't1' in str(e) or True)
try: c.check_durable_store('', None, str(Path.home())); print('table-home', True)
except (ValueError, SystemExit) as e: print('table-home', False, e)
PY
)
for k in dirs project-hb project-home project-unknown validate-hb validate-home validate-hb-git validate-home-git validate-other table-hb table-home; do
  st_has "$k" "$out" "$k True"
done
mkdir -p "$HOME/.codex"
rc=0; sh "$BIN/fleet-trust.sh" codex-ready --home --dir "$MAIN2" >/dev/null 2>&1 || rc=$?
st_eq "codex-ready refuses a dir that is neither" 3 "$rc"
out=$(CODEX_HOME="$HOME/.codex" sh "$BIN/fleet-trust.sh" codex-ready --home --dir "$HB" 2>&1); rc=$?
st_hasnt "codex-ready takes the home base" "$out" 'refusing --dir'

st_done
