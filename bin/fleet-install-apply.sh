#!/bin/bash
# fleet-install-apply.sh — apply one fleet version to THIS login's live install,
# non-interactively (issue #1119, EPIC #1117 C2).
#
# The install has already been moved (fast-forwarded) to --to; this applies
# everything that move implies beyond the files themselves, driven by the diff
# --from..--to so nothing reloads or re-merges unless it actually moved:
#
#   layout    migrate durable state to the per-fleet layout (idempotent, #181)
#   daemons   by diff: a changed plist/unit template is re-rendered and reloaded
#             (macOS bootout+bootstrap; Linux daemon-reload+restart), an added one
#             installed + loaded, a retired one unloaded + removed; a changed
#             KeepAlive spinner script is kickstarted. A script-only change
#             reloads nothing (an interval daemon re-reads its script each tick).
#             A login whose daemons are system LaunchDaemons (`UserName`, label
#             com.claude-fleet.<login>.<x>) keeps that shape; it needs root, and
#             without passwordless sudo the exact commands are printed instead.
#             A system unit installed with its log named in the plist (before
#             the system shape wrote /dev/null there) is re-rendered with root;
#             without it, it keeps running as installed, no command is queued
#             for it, and one `daemons: WARN` line names the operator's
#             `fleet-login-new.sh <login> --daemons-only --apply`.
#             `--no-daemons` skips this step whole (issue #1214): nothing is
#             rendered, loaded or removed, and its one line says so — for a
#             caller that has already found this login's daemons have nowhere
#             to go yet (fleet-login-bootstrap.sh on launchd with neither a
#             gui/<uid> domain nor system LaunchDaemons) and reports them itself,
#             so the hooks, commands and skills still land instead of the whole
#             apply going PARTIAL on a `launchctl bootstrap` that cannot work.
#             A computer that hosts no sessions (承载 off — a pure client, issue
#             #3534) gets only fleet_daemon_client_units (install-sync): every
#             other unit is never added, and one already installed is unloaded
#             and set aside in $FLEET_CONF_DIR/daemons-attic/ — put back and
#             loaded by the first apply after it hosts again.
#   plugin    a plugin install owns commands/skills/hooks: `claude plugin update
#             fleet` replaces the three passes below (unless a copy install sits
#             beside it, in which case both run)
#   plugins   a hosting login (not --bundle): this repo is a Claude Code plugin
#             marketplace (issue #3112) — add it from the install path once,
#             install NOTHING, except carry-over: a part that moved into a
#             plugin and is still installed here (its GONE path) installs that
#             plugin; update an installed one behind the runtime
#             (bin/fleet-plugins.py ensure); uninstall a retired one
#             (fleet-feedback, issue #4904). Before the passes that remove the
#             moved copies. claude.plugins in the override file = skip.
#   hooks     settings-hooks.json changed -> fleet-hooks-merge.py merge
#   settings  every apply that moved -> fleet-hooks-merge.py defaults (issue
#             #1558, folding #1528's keys pass): conf/claude-settings.default.json
#             — the ONE default Claude configuration for every login on a
#             managed machine — filled into ~/.claude/settings.json (its
#             "settings": permissions.defaultMode=bypassPermissions, effort,
#             output style, theme, …; never model / enabledPlugins) and into
#             Claude Code's GLOBAL config ~/.claude.json, or
#             $CLAUDE_CONFIG_DIR/.claude.json (its "globalConfig": today
#             `leftArrowOpensAgents: false` — the only switch for ←'s agents
#             view; settings.json does not reach it — and the first-run answers
#             hasCompletedOnboarding / hasSeenAutoDefaultNudge, issue #2401). FILL ONLY: a key the login
#             lacks is set, a key it has is never overwritten, and the keys
#             listed in ~/.claude/settings.fleet-override.json are never written
#             at all. Not gated on the file changing: a login whose settings lost
#             a key, or whose .claude.json did not exist yet, gets it on its next
#             sync; a complete login writes nothing. Runs on a plugin install too
#             (a plugin cannot set a settings key). FLEET_KEEP_AGENTS_KEY=1 (env
#             or this login's fleet.settings) leaves leftArrowOpensAgents to the
#             login (= listing it in the override file).
#   commands  install added/changed fleet commands, remove retired ones. Gate
#             (#858): a line that IS the marker — exactly
#             `<!-- fleet skill · owner: <owner> -->` — outside a code fence. A
#             file that merely QUOTES the marker (commands/README.md, the
#             _template.md placeholder `worker|hub|either`) is not a command.
#   skills    mirror added/changed skills/<name>/ dirs, remove retired ones;
#             never clobber a personal (unmarked, divergent) skill
#   codex     mirror the same fleet commands as native Codex skills under each
#             known $CODEX_HOME/skills/<command>/SKILL.md, and mirror repo skills
#             there too. Old Codex homes that do not exist are ignored.
#   agents    every apply that moved -> fleet-agent-defaults.py apply (issue
#             #1559, EPIC #1524 C12): conf/agent-defaults/ is the ONE default
#             package for BOTH agents on a managed login — the user-scope MCP
#             servers context7 / playwright / github / fetch into ~/.claude.json
#             AND every known $CODEX_HOME/config.toml, Codex's approval_policy=
#             never / sandbox_mode=danger-full-access / model_reasoning_effort,
#             and one marker-delimited fleet block in ~/.claude/CLAUDE.md and
#             $CODEX_HOME/AGENTS.md. FILL ONLY (#1558's semantics): a server or
#             key the login has is never rewritten, `model` is never shipped,
#             ~/.config/claude-fleet/agent-overrides.json names what is never
#             written. The github token is read by bin/mcp-github.sh from
#             `gh auth token` at start — no merged file carries one. Skills are
#             the two passes above; this one only counts them.
#   home      every apply on a hosting login -> fleet-home-base.sh ensure (issue
#             #5716): the home base ~/home a no-repo session starts in, filled
#             only — a file the person has is never rewritten.
#   codex-plugins  every apply -> fleet-codex-plugins.py sync (issue #3123, T589):
#             every Codex home follows the optional plugins Claude has installed
#             with Codex's OWN installer (`codex plugin marketplace add` · `add` ·
#             `remove`, our marketplace only), after clearing what the old bridge
#             wrote (fleet-plugin-* skills, its config.toml block). None = nothing.
#   credsep   a login marked separated (credsep.json, or FLEET_CRED_SEPARATE=1 as
#             fleet-login-new.sh writes it — a mark, no switch: issue #4675) —
#             bin/fleet-credsep.sh apply (install / refresh the root-owned copy;
#             needs password-less sudo, else one line says what to run). Neither:
#             no line at all.
#   ui        dash launcher / tmux conf changed -> fleet-ui-refresh.sh --all
#   loopmark  give every Claude window on every live fleet the `@loop` mark its
#             transcript says it should carry (fleet_loop_mark.py sweep, #1370): a
#             session that scheduled a ScheduleWakeup / CronCreate before the
#             PostToolUse hook was synced otherwise reads `done` until its next
#             call. Only adds, never clears; a window that already has one is left.
#   reeval    re-ask every idle window on every live fleet the Stop hook's
#             "still waiting?" question (fleet-wait-reeval.sh, #1376): `done` ↔
#             `looping` + @claude_wait for children / a background job / a Loop /
#             a fleet tool call still running (#1880). Never touches working/needs.
#   logins    --sync-logins only (issue #1122): bring this machine's OTHER
#             logins to this commit — fleet-sync-logins.sh, the second command
#             /fleet-sync-install used to end with, folded into this one. A
#             login that set FLEET_INSTALL_SYNC=0 is left alone unless
#             --sync-logins=<a,b> names it. Runs only when every step above
#             passed (never push a version this login could not apply), also on
#             the from==to no-op (this login current, the others may not be).
#             Its lines land here under `logins:`; its exit maps to ok, WARN
#             (blocked / needs sudo — nothing changed there, the rows say what
#             to do) or FAIL (a sync failed → PARTIAL). The install-sync daemon
#             never passes it: each login follows `stable` on its own, and a
#             daemon pushing one login's HEAD onto the others would fight that.
#
#   --bundle  (issue #1725, EPIC #1718 C7) the Agent configuration package alone,
#             on an install that is NOT a git checkout — a client-only computer's
#             ~/.claude/fleet without bin/fleet-up.sh (#1804), which the installer (bin/fleet-install.sh)
#             fills from the hub's /install or GitHub's stable. No --from/--to:
#             every file conf/agent-bundle.manifest lists counts as changed (each
#             pass below compares before it writes, so a current login writes
#             nothing), and one the previous package had and this one does not is
#             gone (the list is kept in $FLEET_CONF_DIR/agent-bundle.state). Runs
#             hooks · settings · commands · codex-skills · skills · agents and a
#             `mod` line; layout, conf, daemons, plugin, ui, loopmark,
#             reeval and logins are a node's and do not run. Hooks are wired
#             through the package's bin/fleet-hook-run.sh (fleet-hooks-merge.py
#             --via) and the github / fetch MCP servers point at its bin/
#             (fleet-agent-defaults.py --scripts-root): there is no ~/.claude/fleet
#             here. A login that HAS the full install (~/.claude/fleet,
#             FLEET_INSTALL_NODE_ROOT) is that install's to apply — one line, exit 0.
#
#   --conf-only
#             (issue #4194) the conf step alone (no --from/--to): a login whose
#             home was cloned from root's home template (fleet-home-template.py)
#             has every other pass done already; its own fleet.conf is what is
#             left — the hub's address from node.env, FLEET_MACHINE_TASKS.
#
#   --tree-from <dir> --tree-to <dir>
#             (issue #2774, EPIC #2770 C4) two version DIRECTORIES instead of two
#             commits: a managed login's ~/.claude/fleet is a link to the machine
#             runtime's <root>/current (issue #4669; the updater's `point`; an
#             older login a tree of links into <root>/<sha>/), with no git in
#             it, so what moved is read by comparing
#             the two trees file by file (.git, .release, tools/, __pycache__ and
#             the top-level links into .shared/ are not the version's), a file's
#             old bytes from <tree-from>. --root must resolve to <tree-to> (the
#             install has been moved); --from / --to only name the versions
#             (default: each dir's name). Every step runs as on the git road;
#             --sync-logins is refused (a managed machine's logins move together,
#             by the updater).
#
# /fleet-sync-install is: ff -> this (--sync-logins) -> report. The install-sync
# daemon (C3) calls it the same way, minus the flag — one implementation of
# "sync once".
#
# Usage:
#   fleet-install-apply.sh --from <sha> --to <sha> [--dry-run] [--root <dir>]
#                          [--sync-logins[=a,b]] [--no-daemons]
#   fleet-install-apply.sh --tree-from <dir> --tree-to <dir> [--from <name> --to <name>]
#                          [--dry-run] [--root <dir>] [--no-daemons]
#   fleet-install-apply.sh --bundle [--root <dir>] [--dry-run]
#   fleet-install-apply.sh --conf-only [--root <dir>] [--dry-run]
#   fleet-install-apply.sh --is-command <file>    # exit 0 iff the #858 gate passes
#   fleet-install-apply.sh --is-skill <dir>       # exit 0 iff the skills pass installs it
#   fleet-install-apply.sh --render-system <unit> [--root <dir>]
#                            # the system-shape plist for <unit> on stdout (#1192):
#                            # Label com.claude-fleet.$FLEET_INSTALL_LOGIN.<unit>,
#                            # UserName that login, __HOME__ = $FLEET_INSTALL_HOME —
#                            # what fleet-login-new.sh --apply installs for a new
#                            # login before it ever signs in
#
#   --from     the rev the install was at before the move
#   --to       the rev it is at now — must resolve to the install's HEAD
#   --dry-run  print what each step WOULD do; change nothing (passed on to the
#              logins step: it plans and prints, syncs nothing)
#   --root     the install (default $FLEET_INSTALL_ROOT, else ~/.claude/fleet)
#   --sync-logins[=a,b]
#              also bring the machine's other logins to --to (all that have
#              auto-update on; `=a,b` exactly those, on or off)
#   --no-daemons
#              skip the daemons step (every other step runs as usual)
#
# Output: one line per step (and one per action inside a step), `<step>: …`, so a
# daemon can log it verbatim. The last line is `apply: ok …` or `apply: PARTIAL …`.
#
# Exit: 0 every step ok · 1 at least one step failed (the lines say which) ·
#       2 usage (bad flag, unknown rev, --to is not HEAD)
#
# Test seams (env): CLAUDE_CONFIG_DIR (~/.claude), FLEET_LAUNCHD_AGENTS_DIR
# (~/Library/LaunchAgents), FLEET_INSTALL_DAEMON_DIR (/Library/LaunchDaemons),
# FLEET_SYSTEMD_USER_DIR (~/.config/systemd/user), FLEET_INSTALL_PLATFORM
# (launchd|systemd|none; default from uname), FLEET_INSTALL_LAUNCHCTL,
# FLEET_INSTALL_SYSTEMCTL, FLEET_INSTALL_SUDO ("sudo -n"), FLEET_INSTALL_CLAUDE
# (claude), FLEET_INSTALL_BREW_PREFIX, FLEET_INSTALL_LOGIN ($USER),
# FLEET_INSTALL_HOME ($HOME — the __HOME__ a template renders to; another
# login's when rendering FOR it, #1192).
set -uo pipefail

SELF="${BASH_SOURCE[0]}"
usage() { sed -n '2,/^set -uo pipefail/p' "$SELF" | sed '$d' | sed 's/^# \{0,1\}//'; }

# --- the #858 marker gate ---------------------------------------------------
# A fleet command carries the marker as a line of its own, outside any fenced
# code block, with a concrete owner word. Substring matching installed
# commands/README.md (which documents the marker) as a `/README` skill.
is_command() {
  [ -f "$1" ] || return 1
  awk '
    { sub(/\r$/, "") }
    /^[ \t]*(```|~~~)/ { fence = !fence; next }
    !fence && /^<!-- fleet skill · owner: [a-z][a-z-]* -->$/ { found = 1; exit }
    END { exit found ? 0 : 1 }
  ' "$1"
}
# A fleet SKILL (skills/<name>/) carries the plain `<!-- fleet skill -->` marker in
# its SKILL.md — never the commands' `· owner:` form, which this gate does not
# take (issue #2110: fleet-orchestrate wore the owner form and never installed).
# The ONE skill gate: the skills and codex-skills passes both ask it, and
# fleet-agent-bundle.py's SKILL_MARK is the same string.
is_skill() { [ -f "$1/SKILL.md" ] && grep -qF '<!-- fleet skill -->' "$1/SKILL.md"; }

# --- rendering a daemon template (used by the daemons step and --render-system) --
brew_prefix() {
  if [ -n "${FLEET_INSTALL_BREW_PREFIX:-}" ]; then printf '%s' "$FLEET_INSTALL_BREW_PREFIX"
  else brew --prefix 2>/dev/null || printf '/opt/homebrew'; fi
}
render_tmpl() { # $1 template -> stdout, the gui-shape plist / user unit
  sed -e "s|__HOME__|$RHOME|g" -e "s|__BREW_PREFIX__|$BREW|g" "$1"
}
# system shape: the gui plist + Label com.claude-fleet.<login>.<x>, UserName /
# GroupName, and argv wrapped so the job gets the user's own TMPDIR (a
# LaunchDaemon does not inherit one) — the shape the installed ones carry.
# StandardOutPath / StandardErrorPath are both /dev/null in it: launchd opens
# those files before it switches to UserName. The template's log (a file in the
# login's home) is opened by the wrapper instead, which runs as the login: it
# makes the log's dir when missing (`mkdir -p`, errors dropped) and redirects
# with `command exec`, so a log it cannot open leaves that stream at /dev/null
# and the job still starts (a plain `exec` with a failed redirection ends a
# POSIX shell). A unit installed before this names its log in the plist; see
# fleet_daemon_homelog_units (fleet-daemon-lib.sh) and daemons_launchd.
shq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }
render_system() { # $1 template $2 unit $3 out
  local tmp n i a cmdline='' logs='' dirs=' ' k fd v
  tmp="$3"
  render_tmpl "$1" > "$tmp" || return 1
  n=$(plutil -extract ProgramArguments raw -o - "$tmp" 2>/dev/null) || return 1
  i=0
  while [ "$i" -lt "$n" ]; do
    a=$(plutil -extract "ProgramArguments.$i" raw -o - "$tmp") || return 1
    cmdline="$cmdline $(shq "$a")"
    i=$((i + 1))
  done
  for k in StandardOutPath:1 StandardErrorPath:2; do
    fd=${k#*:} k=${k%:*}
    if v=$(plutil -extract "$k" raw -o - "$tmp" 2>/dev/null) && [ -n "$v" ] && [ "$v" != /dev/null ]; then
      case "$v" in /*) ;; *) return 1 ;; esac
      case "$dirs" in *" ${v%/*} "*) ;; *) logs="${logs}mkdir -p $(shq "${v%/*}") 2>/dev/null; "; dirs="$dirs${v%/*} " ;; esac
      logs="${logs}command exec $fd>>$(shq "$v"); "
    fi
    plutil -replace "$k" -string /dev/null "$tmp" || return 1
  done
  plutil -replace Label -string "$(fleet_daemon_label "$2" system "$LOGIN")" "$tmp" \
    && plutil -replace UserName -string "$LOGIN" "$tmp" \
    && plutil -replace GroupName -string staff "$tmp" \
    && plutil -replace ProgramArguments -json '["/bin/sh","-c"]' "$tmp" \
    && plutil -insert ProgramArguments.2 -string "${logs}TMPDIR=\"\$(getconf DARWIN_USER_TEMP_DIR)\"; export TMPDIR; exec$cmdline" "$tmp"
}

FROM='' TO='' DRY=0 ROOT="${FLEET_INSTALL_ROOT:-$HOME/.claude/fleet}" SYNCL=0 SYNCL_ONLY='' RENDER='' NODAEMONS=0 BUNDLE=0
TREEF='' TREET='' CONFONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --from) FROM="${2:-}"; shift 2 || { usage >&2; exit 2; } ;;
    --to) TO="${2:-}"; shift 2 || { usage >&2; exit 2; } ;;
    --dry-run) DRY=1; shift ;;
    --sync-logins) SYNCL=1; shift ;;
    --sync-logins=*) SYNCL=1; SYNCL_ONLY="${1#--sync-logins=}"; shift ;;
    --no-daemons) NODAEMONS=1; shift ;;
    --bundle) BUNDLE=1; shift ;;
    --conf-only) CONFONLY=1; shift ;;
    --tree-from) TREEF="${2:-}"; shift 2 || { usage >&2; exit 2; } ;;
    --tree-to) TREET="${2:-}"; shift 2 || { usage >&2; exit 2; } ;;
    --root) ROOT="${2:-}"; shift 2 || { usage >&2; exit 2; } ;;
    --is-command) is_command "${2:-}"; exit $? ;;
    --is-skill)   is_skill "${2:-}"; exit $? ;;
    --render-system) RENDER="${2:-}"; shift 2 || { usage >&2; exit 2; } ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'fleet-install-apply: unknown arg %s\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
done
LOGIN="${FLEET_INSTALL_LOGIN:-${USER:-$(id -un)}}"
RHOME="${FLEET_INSTALL_HOME:-$HOME}"
# The daemons' launchd SHAPE (gui LaunchAgents / system LaunchDaemons) and each
# unit's label + plist path in it are the lib's one rule (issue #1495), shared with
# fleet-daemon-loaded.sh — so the doctor looks where this script installs.
# A copy of this script without its lib must not render an empty Label quietly.
# shellcheck source=/dev/null
. "$(dirname "$SELF")/fleet-daemon-lib.sh" 2>/dev/null && command -v fleet_daemon_label >/dev/null 2>&1 \
  || { printf 'fleet-install-apply: fleet-daemon-lib.sh (fleet_daemon_label, #1495) is missing beside %s\n' "$SELF" >&2; exit 2; }

# --- --render-system <unit>: one system-shape plist on stdout, nothing else ------
# fleet-login-new.sh --apply (issue #1192) renders a NEW login's daemons from the
# clone it just made for that login, as the admin, and installs them under
# /Library/LaunchDaemons — so the login's own first-login apply finds every unit
# "already current" and never needs root. Needs no HEAD, no diff: just the template.
if [ -n "$RENDER" ]; then
  tmpl="$ROOT/launchd/com.claude-fleet.$RENDER.plist.tmpl"
  [ -f "$tmpl" ] || { printf 'fleet-install-apply: --render-system: no template %s\n' "$tmpl" >&2; exit 2; }
  command -v plutil >/dev/null 2>&1 || { echo 'fleet-install-apply: --render-system needs plutil' >&2; exit 2; }
  BREW=$(brew_prefix)
  tmp=$(mktemp "${TMPDIR:-/tmp}/fleet-render.XXXXXX") || exit 1
  if render_system "$tmpl" "$RENDER" "$tmp"; then cat "$tmp"; rc=0
  else printf 'fleet-install-apply: --render-system %s failed\n' "$RENDER" >&2; rc=1; fi
  rm -f "$tmp"; exit "$rc"
fi

if [ "$CONFONLY" = 1 ]; then
:   # --conf-only: no versions to compare
from=none to=none
elif [ "$BUNDLE" = 0 ] && { [ -n "$TREEF" ] || [ -n "$TREET" ]; }; then
# two version directories (issue #2774): no git, the trees are the versions
[ -d "$TREEF" ] && [ -d "$TREET" ] \
  || { printf 'fleet-install-apply: --tree-from and --tree-to must both be directories (%s, %s)\n' "$TREEF" "$TREET" >&2; exit 2; }
[ "$SYNCL" = 0 ] || { echo 'fleet-install-apply: --sync-logins is not for --tree-to (the machine updater moves every managed login)' >&2; exit 2; }
TREEF=$(cd "$TREEF" && pwd -P) TREET=$(cd "$TREET" && pwd -P)
[ "$(cd "$ROOT" 2>/dev/null && pwd -P)" = "$TREET" ] \
  || { printf 'fleet-install-apply: --tree-to %s is not the install %s — move the install first\n' "$TREET" "$ROOT" >&2; exit 2; }
from=${FROM:-${TREEF##*/}} to=${TO:-${TREET##*/}}
elif [ "$BUNDLE" = 0 ]; then
[ -n "$FROM" ] && [ -n "$TO" ] || { echo 'fleet-install-apply: --from and --to are required' >&2; exit 2; }
git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1 \
  || { printf 'fleet-install-apply: %s is not a git checkout\n' "$ROOT" >&2; exit 2; }
from=$(git -C "$ROOT" rev-parse --verify --quiet "$FROM^{commit}") \
  || { printf 'fleet-install-apply: --from %s is not a commit in %s\n' "$FROM" "$ROOT" >&2; exit 2; }
to=$(git -C "$ROOT" rev-parse --verify --quiet "$TO^{commit}") \
  || { printf 'fleet-install-apply: --to %s is not a commit in %s\n' "$TO" "$ROOT" >&2; exit 2; }
head=$(git -C "$ROOT" rev-parse HEAD)
[ "$to" = "$head" ] || { printf 'fleet-install-apply: --to %s is not the install HEAD %s — move the install first\n' "${to:0:7}" "${head:0:7}" >&2; exit 2; }
fi

CDIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
AGENTS=$(fleet_daemon_agents_dir)   # the lib's dirs (#1495); the system one is only ever reached through fleet_daemon_plist
SDIR="${FLEET_SYSTEMD_USER_DIR:-$HOME/.config/systemd/user}"
LAUNCHCTL="${FLEET_INSTALL_LAUNCHCTL:-launchctl}"
SYSTEMCTL="${FLEET_INSTALL_SYSTEMCTL:-systemctl}"
SUDO="${FLEET_INSTALL_SUDO-sudo -n}"
CLAUDE="${FLEET_INSTALL_CLAUDE:-claude}"
# a machine that never starts Claude (a Codex-only pod — FLEET_EXEC_REGION=cn-codex,
# bin/fleet_exec_region.py) holds no Claude Code: its `claude` is the refusal
# (bin/fleet-claude-refused.sh), so every pass below that asks claude skips, saying
# why. Not refused ⇒ empty ⇒ as before.
CLAUDE_OFF=$(python3 "$ROOT/bin/fleet_exec_region.py" refused claude 2>/dev/null) || CLAUDE_OFF=''
PLATFORM="${FLEET_INSTALL_PLATFORM:-}"
if [ -z "$PLATFORM" ]; then
  case "$(uname -s)" in Darwin) PLATFORM=launchd ;; Linux) PLATFORM=systemd ;; *) PLATFORM=none ;; esac
fi

# shielded <path> — <path> (claude.skills, claude.commands, codex.skills …) or an
# ancestor of it (claude, codex) is listed in agent-overrides.json (#1559's
# file): this login's own, never written — the skills / commands / codex-skills
# passes honor it too (issue #1725). No file → never (no python spawned).
OVR="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/agent-overrides.json"
shielded() {
  [ -f "$OVR" ] || return 1
  python3 - "$OVR" "$1" <<'PY' 2>/dev/null
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
keys = {k for k in d if isinstance(k, str)} if isinstance(d, (list, dict)) else set()
p = sys.argv[2].split(".")
sys.exit(0 if any(".".join(p[:i]) in keys for i in range(1, len(p) + 1)) else 1)
PY
}

# ver_has <rev> <path> / ver_show <rev> <path> — is <path> in version <rev>, and
# its bytes: a commit's on the git road, the matching tree's (--tree-from for
# $from, --tree-to for $to) on the two-directory one (issue #2774).
ver_dir() { if [ "$1" = "$from" ]; then printf '%s' "$TREEF"; else printf '%s' "$TREET"; fi; }
ver_has() {
  if [ -n "$TREET" ]; then [ -f "$(ver_dir "$1")/$2" ]
  else git -C "$ROOT" cat-file -e "$1:$2" 2>/dev/null; fi
}
ver_show() {
  if [ -n "$TREET" ]; then cat "$(ver_dir "$1")/$2" 2>/dev/null
  else git -C "$ROOT" show "$1:$2" 2>/dev/null; fi
}
# tree_ns <from dir> <to dir> — `git diff --name-status` of two version trees:
# A / M / D per file (no rename detection: a move is a D and an A, which the
# lists below flatten the same way). Not the version's: .git, .release, tools/
# (the runtime's own), __pycache__, .DS_Store, .fleet-linked, and a top-level
# link into ../.shared/ (logs/, epic-pages/ … — what every version shares).
tree_ns() {
  python3 - "$1" "$2" <<'PY'
import filecmp, os, sys
SKIP = {".git", ".release", "__pycache__", ".DS_Store", ".fleet-linked"}

def files(top):
    out = {}
    for d, dirs, fs in os.walk(top):
        rel = os.path.relpath(d, top)
        keep = []
        for n in sorted(dirs):
            p = os.path.join(d, n)
            if n in SKIP or (rel == "." and n == "tools"):
                continue
            if os.path.islink(p):      # a link to a dir: the link itself is the entry
                if not (rel == "." and os.readlink(p).startswith("../.shared")):
                    out[os.path.normpath(os.path.join(rel, n))] = p
                continue
            keep.append(n)
        dirs[:] = keep
        for n in fs:
            p = os.path.join(d, n)
            if n in SKIP or (rel == "." and os.path.islink(p) and os.readlink(p).startswith("../.shared")):
                continue
            out[os.path.normpath(os.path.join(rel, n))] = p
    return out

def same(a, b):
    if os.path.isdir(a) or os.path.isdir(b):
        return os.path.islink(a) and os.path.islink(b) and os.readlink(a) == os.readlink(b)
    try:
        return os.path.realpath(a) == os.path.realpath(b) or filecmp.cmp(a, b, shallow=False)
    except OSError:
        return os.path.islink(a) and os.path.islink(b) and os.readlink(a) == os.readlink(b)

f, t = files(sys.argv[1]), files(sys.argv[2])
for k in sorted(set(f) | set(t)):
    if k not in f:
        print("A\t" + k)
    elif k not in t:
        print("D\t" + k)
    elif not same(f[k], t[k]):
        print("M\t" + k)
PY
}

FAILS=0
DRYFLAG=; [ "$DRY" = 1 ] && DRYFLAG=--dry-run
say() { printf '%s\n' "$*"; }
fail() { FAILS=$((FAILS + 1)); say "$1: FAIL $2"; }
# run <cmd...> — execute, or print under --dry-run
run() { if [ "$DRY" = 1 ]; then say "    would: $*"; return 0; fi; "$@" >/dev/null 2>&1; }

# --- a running EPIC batch? (issue #953) — a warning, never a gate ---------------
# The batch-end /fleet-sync-install is exactly this call, made after the run loop
# cleared its own heartbeat. The install-sync daemon never reaches here under a
# FRESH mark (it defers before the switch, issue #2062), so a fresh mark — any
# batch on this login, one mark each — is a hand sync under a batch that is
# still running: a worker told not to, or a hub that skipped the
# clear. Say so; the operator decides. An older version's lib has no reader → quiet.
if [ -f "$ROOT/bin/fleet-lib.sh" ] \
   && er=$( . "$ROOT/bin/fleet-lib.sh" >/dev/null 2>&1 && fleet_epic_running 2>/dev/null ); then
  say "epic: WARN a batch is running on this login ($er) — syncing mid-batch swaps the floor under its workers (issue #953); the run loop syncs once, at its closing tick (fleet-epic-heartbeat.sh --clear <N> lifts that batch's mark)"
fi

# --- logins (issue #1122) — the last step, on both paths below ---------------
# Opt-in, and silent when not asked for: the daemon's log stays one line per
# thing that happened. The other logins get THIS install's HEAD (--to); a login
# with FLEET_INSTALL_SYNC=0 is skipped unless --sync-logins=<a,b> names it.
logins_step() {
  [ "$SYNCL" = 1 ] || return 0
  sl="$ROOT/bin/fleet-sync-logins.sh"
  [ -f "$sl" ] || { say 'logins: skip — no fleet-sync-logins.sh in this version'; return 0; }
  if [ "$FAILS" -gt 0 ]; then
    say "logins: skip — $FAILS step(s) failed above; fix them, then: bash $sl"; return 0
  fi
  slargs=(--source "$ROOT")
  [ -n "$SYNCL_ONLY" ] && slargs+=(--logins "$SYNCL_ONLY")
  [ "$DRY" = 1 ] && slargs+=(--dry-run)
  out=$(bash "$sl" ${slargs[@]+"${slargs[@]}"} 2>&1); rc=$?
  printf '%s\n' "$out" | sed '/^$/d; s/^/logins:   /'
  tail_=$(printf '%s\n' "$out" | grep -E '^(other logins on this machine: |no other login)' | tail -1)
  tail_=${tail_#other logins on this machine: }
  case "$rc" in
    0|1) say "logins: ok — ${tail_:-nothing to sync}" ;;   # 1 = --dry-run found drift
    4) say "logins: WARN — ${tail_:-a login is blocked}; a blocked login is untouched (local edits, or newer than this install — its row says which; sync from there, or --force by hand)" ;;
    5) say "logins: WARN — ${tail_:-a login needs sudo}; nothing changed for it — run the printed sudo command as an admin" ;;
    *) # the FAILED rows are the message — the tail line does not count failures
       failed=$(printf '%s\n' "$out" | grep -E '^[^ ]+: FAILED — ' | tr '\n' '|' | sed 's/|$//; s/|/ · /g')
       fail logins "${failed:-$(printf '%s\n' "$out" | tail -1)} (exit $rc — a FAILED row names the backup to restore from)" ;;
  esac
}
finish() {   # $1 — what "apply: ok —" says
  if [ "$FAILS" -gt 0 ]; then
    say "apply: PARTIAL — $FAILS step(s) failed at ${to:0:7} (the FAIL lines above name them)"
    exit 1
  fi
  say "apply: ok — $1"
  exit 0
}

# The marked block of ~/.zshenv (conf_pass, FLEET_POOL_SSH): the LAST thing in the
# file, and gone without a trace — the file is what it was before the block went
# in, byte for byte. Its end line says what the write did besides adding the
# block: nothing · made the file · ended the file's last line first.
POOL_SSH_BEGIN='# >>> fleet-pool-ssh: claude / codex / fleet in an ssh command use the shared subscriptions (FLEET_POOL_SSH in fleet.conf; this block stays last) >>>'
# shellcheck disable=SC2016  # zsh's words, written as they are
POOL_SSH_LINE='[[ -o interactive || -z ${SSH_CONNECTION-} || -z ${ZSH_EXECUTION_STRING-} || -n ${TMUX+1} || ! -r ~/.claude/fleet/shell/fleet-pool-ssh.zsh ]] || source ~/.claude/fleet/shell/fleet-pool-ssh.zsh'
POOL_SSH_END='# <<< fleet-pool-ssh'
# pool_ssh_span <file> → "<first> <last>" line numbers of the block; 1 = none (a
# begin line with no end line after it is not a block: nothing is cut)
pool_ssh_span() {
  local b e
  b=$(grep -n '^# >>> fleet-pool-ssh' "$1" 2>/dev/null | head -n 1 | cut -d: -f1)
  [ -n "$b" ] || return 1
  e=$(tail -n +"$b" "$1" | grep -n '^# <<< fleet-pool-ssh' | head -n 1 | cut -d: -f1)
  [ -n "$e" ] || return 1
  printf '%s %s\n' "$b" "$((b + e - 1))"
}
pool_ssh_take() {   # <file>: the block out
  local f="$1" sp b e t="$1.fleet-pool-ssh.$$" how n rc=0
  sp=$(pool_ssh_span "$f") || return 1
  b=${sp% *} e=${sp#* }
  how=$(sed -n "${e}p" "$f")
  # (BSD head has no `-n 0`)
  { { [ "$b" -le 1 ] || head -n "$((b - 1))" "$f"; } && tail -n +"$((e + 1))" "$f"; } > "$t" 2>/dev/null || { rm -f "$t"; return 1; }
  case "$how" in
    *'(made the file)'*)
      if [ ! -s "$t" ]; then rm -f "$t" "$f"; return $?; fi ;;
    *'(ended the last line)'*)   # ours to take back only while nothing follows the block
      if [ -z "$(tail -n +"$((e + 1))" "$f" | head -c 1)" ] && [ -s "$t" ]; then
        n=$(wc -c < "$t") && head -c "$((n - 1))" "$t" > "$t.2" && mv -f "$t.2" "$t" || rc=1
      fi ;;
  esac
  [ "$rc" = 0 ] && cat "$t" > "$f" 2>/dev/null || rc=1
  rm -f "$t" "$t.2"
  return "$rc"
}
pool_ssh_put() {   # <file>: the block, appended
  local f="$1" how=''
  if [ ! -e "$f" ]; then how=' (made the file)'
  elif [ -s "$f" ] && [ -n "$(tail -c 1 "$f")" ]; then how=' (ended the last line)'
  fi
  { [ "$how" != ' (ended the last line)' ] || echo
    printf '%s\n%s\n%s%s <<<\n' "$POOL_SSH_BEGIN" "$POOL_SSH_LINE" "$POOL_SSH_END" "$how"
  } >> "$f" 2>/dev/null
}

# conf_pass — the conf step below, also run alone by --conf-only (issue #4194:
# a home cloned from root's template has every other pass done already)
conf_pass() {
# --- conf (issue #1623): the machine's ONE config file ------------------------------
# Folds the install's fleet.conf, fleet.settings, the fleet conf, shell.conf and
# hub.json's url into $FLEET_CONF_DIR/fleet.conf, each old file kept as .bak.
# Idempotent: a machine already on one file says so and changes nothing.
# FIRST every fleet's identity is frozen (issue #1936): fleet_uuid writes
# fleets/<sess>/identity from today's repo + checkout, so whatever this pass — or
# a later one — does to FLEET_REPO / FLEET_MAIN, the fleet's UUID stays put.
if [ -z "$DRYFLAG" ] && [ -f "$ROOT/bin/fleet-lib.sh" ]; then
  frozen=$( . "$ROOT/bin/fleet-lib.sh" >/dev/null 2>&1 || exit 0
            n=0
            while IFS=$'\t' read -r s _c; do
              [ -n "$s" ] || continue
              [ -f "$(fleet_identity_file "$s")" ] && continue
              fleet_uuid "$s" >/dev/null 2>&1 && n=$((n + 1))
            done <<EOF
$(fleet_each_conf)
EOF
            printf '%s' "$n" )
  [ "${frozen:-0}" = 0 ] || say "conf: froze the identity of $frozen fleet(s)"
fi
if [ -f "$ROOT/bin/fleet-conf.sh" ]; then
  if out=$(bash "$ROOT/bin/fleet-conf.sh" migrate ${DRYFLAG:+"$DRYFLAG"} 2>&1); then
    say "conf: ok — $(printf '%s\n' "$out" | grep -v '^  |' | tail -1 | sed 's/^fleet-conf: //')"
  else
    fail conf "$(printf '%s\n' "$out" | tail -1)"
  fi
else
  say 'conf: skip — no fleet-conf.sh in this version'
fi
# The machine's one reading (issue #3546, EPIC #3500 C1): a login the node daemon
# manages reads memory / load from the daemon's machine-reading task instead of
# probing the machine itself — FLEET_MACHINE_TASKS=off in its fleet.conf, written
# here and taken back here when the login is released (only the line this wrote).
# Quiet unless it changes something; nothing else on any other machine.
if [ "$DRY" != 1 ] && [ -f "$ROOT/bin/fleet-conf.sh" ] && [ -f "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/fleet.conf" ]; then
  _mt=$(bash "$ROOT/bin/fleet-conf.sh" line FLEET_MACHINE_TASKS 2>/dev/null </dev/null)
  # a person's pod (FLEET_USER_POD=1) reads its own: fleet-ops' reading of the
  # pod, pushed into $FLEET_CONF_DIR/cluster/ (issue #3734)
  if fleet_node_manages "$LOGIN" || [ "${FLEET_USER_POD:-}" = 1 ]; then
    [ -n "$_mt" ] || { bash "$ROOT/bin/fleet-conf.sh" set-line FLEET_MACHINE_TASKS 'FLEET_MACHINE_TASKS=off' >/dev/null 2>&1 </dev/null \
      && say 'conf: FLEET_MACHINE_TASKS=off — memory and load come from the machine'; }
  elif [ "$_mt" = 'FLEET_MACHINE_TASKS=off' ]; then
    bash "$ROOT/bin/fleet-conf.sh" drop-line FLEET_MACHINE_TASKS >/dev/null 2>&1 </dev/null \
      && say 'conf: FLEET_MACHINE_TASKS dropped — this login probes the machine itself again'
  fi
  unset _mt
fi
# The shared pool at a managed login's shell (task KEA0): `claude` / `codex` typed
# after an ssh in run on the fleet's subscriptions (shell/fleet-pool.zsh →
# bin/fleet-pool-run.sh). A managed login's ~/.zshrc carries ONE marked block
# sourcing it; a login no longer managed has the block taken out. Only the block
# is ever written; ~/.fleet-pool-off keeps the plain programs.
if [ "$DRY" != 1 ] && [ -f "$ROOT/shell/fleet-pool.zsh" ]; then
  _zr="$HOME/.zshrc"
  _pb='# >>> fleet-pool: claude / codex on the shared subscriptions (touch ~/.fleet-pool-off to stop) >>>'
  _pe='# <<< fleet-pool <<<'
  if fleet_node_manages "$LOGIN"; then
    if ! grep -qF '# >>> fleet-pool' "$_zr" 2>/dev/null; then
      { [ ! -s "$_zr" ] || [ -z "$(tail -c 1 "$_zr")" ] || echo
        printf '%s\n%s\n%s\n' "$_pb" '[ -r ~/.claude/fleet/shell/fleet-pool.zsh ] && source ~/.claude/fleet/shell/fleet-pool.zsh' "$_pe"
      } >> "$_zr" 2>/dev/null && say 'pool: ~/.zshrc — claude / codex use the shared subscriptions'
    fi
  elif grep -qF '# >>> fleet-pool' "$_zr" 2>/dev/null; then
    awk '/^# >>> fleet-pool/{skip=1} !skip{print} /^# <<< fleet-pool/{skip=0}' "$_zr" > "$_zr.fleet-pool.$$" \
      && cat "$_zr.fleet-pool.$$" > "$_zr" && say 'pool: ~/.zshrc block taken out (not a managed login)'
    rm -f "$_zr.fleet-pool.$$"
  fi
  unset _zr _pb _pe
fi
# The same words given as an ssh COMMAND where no entry stands in front (a managed
# Mac's own sshd, port 22; off unless FLEET_POOL_SSH=1): sshd runs the command in a
# non-interactive zsh, which reads ~/.zshenv alone — no function, and the plain
# programs first on PATH. A managed login with the switch on gets ONE marked block
# at the END of ~/.zshenv (after any line there that leads PATH) sourcing
# shell/fleet-pool-ssh.zsh, which puts bin/pool-shim first on PATH for a person's
# ssh command and for nothing else. Kept last (a block with lines after it is moved
# back to the end) and current (a block from an older release is rewritten); taken
# out when the switch is off or the login is no longer managed, the file left byte
# for byte what it was. ~/.fleet-pool-off and FLEET_SHELL_POOL=0 are read where the
# block runs. Quiet unless it changes something. Apply it now:
# fleet-install-apply.sh --conf-only.
if [ "$DRY" != 1 ]; then
  _ze="$HOME/.zshenv"
  _zon=0
  if [ -f "$ROOT/shell/fleet-pool-ssh.zsh" ] && [ -x "$ROOT/bin/pool-shim/claude" ] && fleet_node_manages "$LOGIN"; then
    _zk="${FLEET_POOL_SSH:-}"
    [ -n "$_zk" ] || _zk=$( . "$ROOT/bin/fleet-lib.sh" >/dev/null 2>&1; printf '%s' "${FLEET_POOL_SSH:-}" )
    [ "$_zk" = 1 ] && _zon=1
  fi
  if _zs=$(pool_ssh_span "$_ze"); then
    if [ "$_zon" = 0 ]; then
      if pool_ssh_take "$_ze"; then say 'pool: ~/.zshenv block taken out (FLEET_POOL_SSH off, or not a managed login)'
      else say 'pool: WARN could not take the fleet-pool-ssh block out of ~/.zshenv — left as it was'; fi
    elif [ -n "$(tail -n +"$(( ${_zs#* } + 1 ))" "$_ze" | head -c 1)" ] \
         || [ "$(sed -n "$(( ${_zs% *} + 1 )),$(( ${_zs#* } - 1 ))p" "$_ze")" != "$POOL_SSH_LINE" ] \
         || [ "$(sed -n "${_zs% *}p" "$_ze")" != "$POOL_SSH_BEGIN" ]; then
      if pool_ssh_take "$_ze" && pool_ssh_put "$_ze"; then say 'pool: ~/.zshenv block written again — last in the file, this release'"'"'s words'
      else say 'pool: WARN could not rewrite the fleet-pool-ssh block of ~/.zshenv'; fi
    fi
  elif [ "$_zon" = 1 ]; then
    if pool_ssh_put "$_ze"; then say 'pool: ~/.zshenv — claude / codex / fleet in an ssh command use the shared subscriptions (FLEET_POOL_SSH=1)'
    else say 'pool: WARN could not write ~/.zshenv — claude / codex / fleet in an ssh command stay as they were'; fi
  fi
  unset _ze _zon _zk _zs
fi
# Claude Code's own background processes on the shared pool too (task KEA0, part
# 2; off unless FLEET_POOL_LAUNCH=1): `claude --bg` / `claude agents` are hosted by
# a background service Claude Code starts from its own binary, which never sees
# the pass bin/fleet-pool-run.sh mints. A managed login with the switch on gets
# env.CLAUDE_CODE_PROCESS_WRAPPER in its USER settings (the only file Claude Code
# reads it from) naming bin/fleet-pool-launch.sh through the login's stable path —
# ~/.claude/fleet, never a <root>/<sha> — so every such process mints a pass of
# its own. The fleet's value is taken out again when the switch is off,
# ~/.fleet-pool-off exists, or the login is no longer managed; a value the person
# set is never touched (fleet-hooks-merge.py wrapper: what the fleet wrote is
# remembered in $FLEET_CONF_DIR/pool-launch.json). Quiet unless it changes
# something. Apply it now: fleet-install-apply.sh --conf-only.
if [ "$DRY" != 1 ] && [ -f "$ROOT/bin/fleet-pool-launch.sh" ] && [ -f "$ROOT/bin/fleet-hooks-merge.py" ]; then
  _wl="$HOME/.claude/fleet/bin/fleet-pool-launch.sh"
  _ws="$CDIR/settings.json"
  _wt="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/pool-launch.json"
  _won=0
  if [ -z "$CLAUDE_OFF" ] && [ ! -e "$HOME/.fleet-pool-off" ] && [ -x "$_wl" ] && fleet_node_manages "$LOGIN"; then
    _wk="${FLEET_POOL_LAUNCH:-}"
    [ -n "$_wk" ] || _wk=$( . "$ROOT/bin/fleet-lib.sh" >/dev/null 2>&1; printf '%s' "${FLEET_POOL_LAUNCH:-}" )
    [ "$_wk" = 1 ] && _won=1
  fi
  _wo=''
  if [ "$_won" = 1 ]; then
    _wo=$(python3 "$ROOT/bin/fleet-hooks-merge.py" wrapper --settings "$_ws" --state "$_wt" --launcher "$_wl" 2>&1) \
      || _wo="WARN $(printf '%s\n' "$_wo" | tail -1)"
  elif [ -f "$_wt" ] || grep -q 'fleet-pool-launch' "$_ws" 2>/dev/null; then
    _wo=$(python3 "$ROOT/bin/fleet-hooks-merge.py" wrapper --settings "$_ws" --state "$_wt" --remove --launcher "$_wl" 2>&1) \
      || _wo="WARN $(printf '%s\n' "$_wo" | tail -1)"
  fi
  case "$_wo" in
    'set '*)     say "pool: settings.json — Claude Code's background sessions use the shared subscriptions (CLAUDE_CODE_PROCESS_WRAPPER → $_wl; claude daemon stop --any restarts a running background service)" ;;
    'removed '*) say 'pool: settings.json — CLAUDE_CODE_PROCESS_WRAPPER taken out (FLEET_POOL_LAUNCH off, ~/.fleet-pool-off, or not a managed login)' ;;
    'kept '*)    [ "$_won" = 0 ] || say "pool: settings.json keeps this login's own process wrapper — FLEET_POOL_LAUNCH=1 writes nothing over it" ;;
    'WARN '*)    say "pool: $_wo — CLAUDE_CODE_PROCESS_WRAPPER left as it was" ;;
  esac
  unset _wl _ws _wt _won _wk _wo
fi
# The login's records leave the install (issue #4668): the install is read-only,
# every log / heartbeat / ledger is $FLEET_CONF_DIR/logs. <install>/logs is moved
# there, every apply, until nothing is left in it: an entry the conf dir
# lacks moves as is; a log / ndjson / tsv it has keeps its own lines after the
# old ones; any other (a heartbeat, a cache) is the newer writer's and the old
# copy goes. The daemons' StandardErrorPath needs the directory before a load.
_ld="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/logs"
if [ "$DRY" != 1 ]; then
  mkdir -p "$_ld" 2>/dev/null || fail conf "cannot make $_ld"
  _ln=0
  if [ -d "$ROOT/logs" ]; then   # install-write-ok: the one-time move out
    for _le in "$ROOT/logs"/* "$ROOT/logs"/.[!.]*; do   # install-write-ok: the one-time move out
      [ -e "$_le" ] || [ -L "$_le" ] || continue
      _lb=${_le##*/}
      if [ ! -e "$_ld/$_lb" ]; then mv "$_le" "$_ld/$_lb" 2>/dev/null && _ln=$((_ln + 1))
      else
        case $_lb in
          *.log|*.ndjson|*.tsv) [ -f "$_le" ] && [ -f "$_ld/$_lb" ] && cat "$_ld/$_lb" >> "$_le" 2>/dev/null \
                                  && mv -f "$_le" "$_ld/$_lb" 2>/dev/null && _ln=$((_ln + 1)) ;;
          *) rm -rf "${_le:?}" 2>/dev/null ;;
        esac
      fi
    done
    [ -L "$ROOT/logs" ] || rmdir "$ROOT/logs" 2>/dev/null   # install-write-ok: the one-time move out
  fi
  [ "$_ln" = 0 ] || say "conf: moved $_ln record(s) out of the install into $_ld (#4668)"
  unset _ln _le _lb
fi
unset _ld
# Python's bytecode left the conf dir for the cache dir (issue #4692): the conf dir
# is snapshotted, moved and backed up, and its pycache/ (several MB) once broke a
# home snapshot's 1 MiB Secret. What #4668 wrote there is a cache — removed.
_pc="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/pycache"
if [ "$DRY" != 1 ] && [ -d "$_pc" ] && [ ! -L "$_pc" ]; then
  rm -rf "${_pc:?}" 2>/dev/null && say "conf: removed the old bytecode cache $_pc (#4692)"
fi
unset _pc
}
if [ "$CONFONLY" = 1 ]; then
  conf_pass
  finish "conf only (a home from the template, issue #4194)"
fi

# --- bundle (issue #1725): the package alone, on a client-only install ------------
CLIENT=0
if [ "$BUNDLE" = 1 ]; then
  [ -f "$ROOT/conf/agent-bundle.manifest" ] && [ -f "$ROOT/bin/fleet-agent-bundle.py" ] \
    || { printf 'fleet-install-apply: --bundle: no conf/agent-bundle.manifest + bin/fleet-agent-bundle.py in %s\n' "$ROOT" >&2; exit 2; }
  NODE="${FLEET_INSTALL_NODE_ROOT:-$HOME/.claude/fleet}"
  if [ "$(cd "$ROOT" && pwd -P)" != "$(cd "$NODE" 2>/dev/null && pwd -P)" ]; then
    if [ -f "$NODE/bin/fleet-lib.sh" ]; then
      say "bundle: skip — this login has the full install ($NODE); its sync applies the same package"
      say "apply: ok — nothing to apply from $ROOT"
      exit 0
    fi
    CLIENT=1
  elif [ ! -f "$ROOT/bin/fleet-up.sh" ]; then
    # the install line's base IS ~/.claude/fleet (issue #1804): the part
    # everyone has, no part that runs sessions — wired the client's way
    CLIENT=1
  fi
  BFILES=$(python3 "$ROOT/bin/fleet-agent-bundle.py" files --root "$ROOT") \
    || { echo 'fleet-install-apply: --bundle: fleet-agent-bundle.py files failed' >&2; exit 2; }
  to=$(python3 "$ROOT/bin/fleet-agent-bundle.py" version --root "$ROOT") || exit 2
  BSTATE="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/agent-bundle.state"
  from=$(sed -n '1s/^version //p' "$BSTATE" 2>/dev/null)
  ADDED="$BFILES"
  GONE=$(sed '1d' "$BSTATE" 2>/dev/null | grep -vxF -f <(printf '%s\n' "$BFILES") || true)
  CHANGED=$(printf '%s\n%s\n' "$ADDED" "$GONE" | sed '/^$/d' | sort -u)
  say "range: package ${from:-none}..$to · $(printf '%s\n' "$BFILES" | sed '/^$/d' | wc -l | tr -d ' ') file(s)$([ -n "$GONE" ] && printf ' · %s gone' "$(printf '%s\n' "$GONE" | wc -l | tr -d ' ')")$([ "$DRY" = 1 ] && printf ' (dry-run)')"
else
say "range: ${from:0:7}..${to:0:7}$([ "$DRY" = 1 ] && printf ' (dry-run)')"
if [ "$from" = "$to" ] && [ "$TREEF" = "$TREET" ]; then
  # nothing moved for THIS login — the machine's other logins may still be behind it
  logins_step
  finish "install already at ${to:0:7}, nothing to apply"
fi

# name-status with renames: "<S>\t<path>" or "R<n>\t<old>\t<new>". Flattened to
# two lists — ADDED (A/M/C + a rename's new path) and GONE (D + a rename's old
# path) — which is all every step below needs.
if [ -n "$TREET" ]; then NS=$(tree_ns "$TREEF" "$TREET")
else NS=$(git -C "$ROOT" diff --name-status -M "$from" "$to"); fi
ADDED=$(printf '%s\n' "$NS" | awk -F'\t' '$1 ~ /^[AMCT]/ {print $2} $1 ~ /^R/ {print $3}')
GONE=$(printf '%s\n' "$NS" | awk -F'\t' '$1 ~ /^D/ {print $2} $1 ~ /^R/ {print $2}')
CHANGED=$(printf '%s\n%s\n' "$ADDED" "$GONE" | sed '/^$/d' | sort -u)
say "range: $(printf '%s\n' "$CHANGED" | sed '/^$/d' | wc -l | tr -d ' ') path(s) changed"
fi
touched() { printf '%s\n' "$CHANGED" | grep -qx "$1"; }
# These Python modules remain loaded in the resident spinner until its restart.
spinner_changed() {
  local file
  for file in tmux-spinner.sh tmux-spinner.py fleet-render-watch.py fleet_state_snapshot.py fleet_pending_tool.py \
      fleet_native_proc.py fleet_launch.py fleet_agent_argv.py fleet_runtime.py fleet-codex-rpc.py fleet-codex-session.py; do
    touched "bin/$file" && return 0
  done
  return 1
}
# is_new <path> — present at --to, absent at --from: an upstream addition, which
# this login has never had the chance to install (so "not installed" ≠ opted out)
is_new() { [ -f "$ROOT/$1" ] && ! ver_has "$from" "$1"; }

# layout · conf · daemons are a node's: a --bundle apply skips all three.
if [ "$BUNDLE" = 0 ]; then
# --- layout -------------------------------------------------------------------
if [ -f "$ROOT/bin/fleet-migrate-layout.sh" ]; then
  if out=$(bash "$ROOT/bin/fleet-migrate-layout.sh" ${DRYFLAG:+"$DRYFLAG"} 2>&1); then
    say "layout: ok — $(printf '%s\n' "$out" | tail -1 | sed 's/^fleet-migrate-layout: //')"
  else
    fail layout "$(printf '%s\n' "$out" | tail -1)"
  fi
else
  say 'layout: skip — no migrator in this version'
fi

conf_pass

# --- daemons ------------------------------------------------------------------
same_plist() { # semantic equality — the installed file may be binary or reformatted
  [ -f "$2" ] || return 1
  if command -v plutil >/dev/null 2>&1; then
    cmp -s <(plutil -convert xml1 -o - "$1" 2>/dev/null) <(plutil -convert xml1 -o - "$2" 2>/dev/null)
  else cmp -s "$1" "$2"; fi
}

daemons_launchd() {
  local units shape tmpl u label dst dom pre tmp acted=0 sudo_ok=1 need_root=''
  units=$(printf '%s\n' "$CHANGED" | sed -n 's#^launchd/com\.claude-fleet\.\(.*\)\.plist\.tmpl$#\1#p' | sort -u)
  # shape: this login's installed daemons decide — gui LaunchAgents, or system
  # LaunchDaemons carrying UserName (a guest login), gui when neither exists
  # (fleet_daemon_shape, the rule fleet-daemon-loaded.sh reads by too, #1495).
  shape=$(fleet_daemon_shape "$LOGIN")
  if [ "$shape" = system ]; then
    { [ -z "$SUDO" ] || $SUDO true >/dev/null 2>&1; } || sudo_ok=0
  fi
  # Installed system units that still name their log in the plist (rendered
  # before render_system wrote /dev/null there; fleet_daemon_homelog_units).
  # With root they are re-rendered on this apply even when their template did
  # not move. Without it the login cannot replace them: each is left running as
  # installed, never queued for an admin command here, and ONE line names the
  # operator's command for all of them (the doctor prints the same line).
  local homelog=''
  [ "$shape" = system ] && homelog=$(fleet_daemon_homelog_units "$LOGIN" | tr '\n' ' ')
  if [ -n "$homelog" ] && [ "$sudo_ok" = 1 ]; then
    units=$(printf '%s\n%s\n' "$units" "$(printf '%s' "$homelog" | tr ' ' '\n')" | sed '/^$/d' | sort -u)
  elif [ -n "$homelog" ]; then
    say "daemons: WARN — $(fleet_daemon_homelog_line "$LOGIN" "$(printf '%s' "$homelog" | wc -w | tr -d ' ')")"
  fi
  local spin=0
  spinner_changed && [ "$CLIENT_ONLY" = 0 ] && spin=1
  if [ -z "$units" ] && [ "$spin" = 0 ]; then [ -n "$homelog" ] || say 'daemons: ok — no daemon change, no reload needed'; return; fi
  if [ "$shape" = system ] && ! command -v plutil >/dev/null 2>&1; then
    fail daemons "system LaunchDaemons need plutil to render — not found"; return
  fi
  for u in $units; do
    tmpl="$ROOT/launchd/com.claude-fleet.$u.plist.tmpl"
    label=$(fleet_daemon_label "$u" "$shape" "$LOGIN"); dst=$(fleet_daemon_plist "$u" "$shape" "$LOGIN")
    dom=$(fleet_daemon_domain "$shape"); pre=''; [ "$shape" = system ] && pre="$SUDO"
    if [ ! -f "$tmpl" ]; then                                    # retired
      [ -f "$dst" ] || { say "daemons: skip $u — retired, never installed"; continue; }
      if [ "$shape" = system ] && [ "$sudo_ok" = 0 ]; then
        need_root="$need_root; sudo launchctl bootout system/$label; sudo rm -f $dst"; continue
      fi
      run $pre "$LAUNCHCTL" bootout "$dom/$label"
      if run $pre rm -f "$dst"; then say "daemons: $([ "$DRY" = 1 ] && echo 'would retire' || echo retired) $u (unload + remove)"; acted=1
      else fail daemons "retire $u — could not remove $dst"; fi
      continue
    fi
    if [ "$CLIENT_ONLY" = 1 ] && ! fleet_daemon_for_client "$u"; then
      say "daemons: skip $u — serves sessions, and this computer hosts none (承载 off, issue #3534)"; continue
    fi
    if [ ! -f "$dst" ] && ! is_new "launchd/com.claude-fleet.$u.plist.tmpl"; then
      say "daemons: skip $u — changed, not installed on this login"; continue
    fi
    # an older-shape system unit and no root: left as installed (the WARN above)
    if [ "$sudo_ok" = 0 ] && [ -n "$homelog" ]; then
      case " $homelog " in *" $u "*) continue ;; esac
    fi
    tmp=$(mktemp "${TMPDIR:-/tmp}/fleet-apply.XXXXXX")
    if [ "$shape" = gui ]; then render_tmpl "$tmpl" > "$tmp"; else render_system "$tmpl" "$u" "$tmp"; fi \
      || { rm -f "$tmp"; fail daemons "render $u failed"; continue; }
    if same_plist "$tmp" "$dst"; then rm -f "$tmp"; say "daemons: ok $u — installed plist already current"; continue; fi
    local verb=reloaded; [ -f "$dst" ] || verb=added
    if [ "$shape" = system ] && [ "$sudo_ok" = 0 ]; then
      # keep the rendered plist where the printed commands can find it
      pend="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/logs/install-apply-pending"
      if [ "$DRY" = 0 ] && mkdir -p "$pend" && cp "$tmp" "$pend/$label.plist"; then
        need_root="$need_root; sudo install -m 644 $pend/$label.plist $dst"
      else
        need_root="$need_root; sudo install -m 644 <$u rendered from $tmpl> $dst"
      fi
      [ "$verb" = reloaded ] && need_root="$need_root; sudo launchctl bootout system/$label"
      need_root="$need_root; sudo launchctl bootstrap system $dst"
      rm -f "$tmp"; continue
    fi
    if [ "$DRY" = 1 ]; then
      say "daemons: would ${verb%ed} $u ($dom/$label)"; rm -f "$tmp"; acted=1; continue
    fi
    if [ "$shape" = gui ]; then mkdir -p "$AGENTS" && cp "$tmp" "$dst"
    else $pre install -m 644 "$tmp" "$dst"; fi || { rm -f "$tmp"; fail daemons "write $dst"; continue; }
    rm -f "$tmp"
    [ "$verb" = reloaded ] && $pre "$LAUNCHCTL" bootout "$dom/$label" >/dev/null 2>&1
    if $pre "$LAUNCHCTL" bootstrap "$dom" "$dst" >/dev/null 2>&1; then say "daemons: $verb $u"; acted=1; RESTARTED="$RESTARTED $u"
    else fail daemons "bootstrap $dom $dst — $u is NOT loaded"; fi
    [ "$u" = spinner ] && spin=0
  done
  if [ "$spin" = 1 ]; then
    label=$(fleet_daemon_label spinner "$shape" "$LOGIN"); dst=$(fleet_daemon_plist spinner "$shape" "$LOGIN")
    dom=$(fleet_daemon_domain "$shape"); pre=''; [ "$shape" = system ] && pre="$SUDO"
    if [ ! -f "$dst" ]; then say 'daemons: skip spinner kick — not installed'
    elif [ "$shape" = system ] && [ "$sudo_ok" = 0 ] && is_new bin/tmux-spinner.sh; then
      # A first install (#1192): the script is NEW in this range, so no unit was
      # ever running an older one — the LaunchDaemon the admin installed for this
      # login (RunAtLoad) already runs it. A kick here would only need root the
      # login does not have, and turn a clean first apply into PARTIAL.
      say "daemons: ok spinner — script new since ${from:0:7}, the installed unit runs it (no kick)"
    elif [ "$shape" = system ] && [ "$sudo_ok" = 0 ]; then need_root="$need_root; sudo launchctl kickstart -k system/$label"
    elif [ "$DRY" = 1 ]; then say "daemons: would kickstart -k $dom/$label (spinner script changed)"; acted=1
    elif $pre "$LAUNCHCTL" kickstart -k "$dom/$label" >/dev/null 2>&1; then say 'daemons: kicked spinner (script changed)'; acted=1; RESTARTED="$RESTARTED spinner"
    else fail daemons "kickstart -k $dom/$label"; fi
  fi
  if [ -n "$need_root" ]; then
    fail daemons "no passwordless sudo for this login's system LaunchDaemons — run as an admin:${need_root#;}"
  fi
  [ "$acted" = 1 ] || [ -n "$need_root" ] || [ -n "$homelog" ] || say 'daemons: ok — nothing to reload on this login'
}

daemons_systemd() {
  local units u f any_file dirty=0 acted=0 unit kind
  units=$(printf '%s\n' "$CHANGED" | sed -En 's#^systemd/claude-fleet-(.*)\.(service|timer)$#\1#p' | sort -u)
  local spin=0; spinner_changed && [ "$CLIENT_ONLY" = 0 ] && spin=1
  if [ -z "$units" ] && [ "$spin" = 0 ]; then say 'daemons: ok — no daemon change, no reload needed'; return; fi
  local RESTART='' ENABLE='' DISABLE=''
  for u in $units; do
    if [ "$CLIENT_ONLY" = 1 ] && ! fleet_daemon_for_client "$u" \
       && { [ -f "$ROOT/systemd/claude-fleet-$u.service" ] || [ -f "$ROOT/systemd/claude-fleet-$u.timer" ]; }; then
      say "daemons: skip $u — serves sessions, and this computer hosts none (承载 off, issue #3534)"; continue
    fi
    any_file=0
    for kind in service timer; do [ -f "$ROOT/systemd/claude-fleet-$u.$kind" ] && any_file=1; done
    if [ "$any_file" = 0 ]; then                                  # retired
      if [ -f "$SDIR/claude-fleet-$u.service" ] || [ -f "$SDIR/claude-fleet-$u.timer" ]; then
        DISABLE="$DISABLE $u"
      else say "daemons: skip $u — retired, never installed"; fi
      continue
    fi
    local installed=0 changed=0
    { [ -f "$SDIR/claude-fleet-$u.service" ] || [ -f "$SDIR/claude-fleet-$u.timer" ]; } && installed=1
    if [ "$installed" = 0 ] && ! is_new "systemd/claude-fleet-$u.service" && ! is_new "systemd/claude-fleet-$u.timer"; then
      say "daemons: skip $u — changed, not installed on this login"; continue
    fi
    for kind in service timer; do
      f="$ROOT/systemd/claude-fleet-$u.$kind"; [ -f "$f" ] || continue
      if ! cmp -s <(render_tmpl "$f") "$SDIR/claude-fleet-$u.$kind" 2>/dev/null; then
        changed=1
        if [ "$DRY" = 0 ]; then
          mkdir -p "$SDIR" && render_tmpl "$f" > "$SDIR/claude-fleet-$u.$kind" || fail daemons "write $SDIR/claude-fleet-$u.$kind"
        fi
      fi
    done
    [ "$changed" = 1 ] || { say "daemons: ok $u — installed unit already current"; continue; }
    dirty=1
    if [ "$installed" = 1 ]; then RESTART="$RESTART $u"; else ENABLE="$ENABLE $u"; fi
  done
  unit_of() { if [ -f "$ROOT/systemd/claude-fleet-$1.timer" ] || [ -f "$SDIR/claude-fleet-$1.timer" ]; then printf 'claude-fleet-%s.timer' "$1"; else printf 'claude-fleet-%s.service' "$1"; fi; }
  for u in $DISABLE; do
    unit=$(unit_of "$u")
    run "$SYSTEMCTL" --user disable --now "$unit"
    if [ "$DRY" = 1 ] || rm -f "$SDIR/claude-fleet-$u.service" "$SDIR/claude-fleet-$u.timer"; then
      say "daemons: $([ "$DRY" = 1 ] && echo 'would retire' || echo retired) $u"; dirty=1; acted=1
    else fail daemons "retire $u"; fi
  done
  if [ "$dirty" = 1 ]; then run "$SYSTEMCTL" --user daemon-reload || fail daemons 'systemctl --user daemon-reload'; fi
  for u in $RESTART; do
    unit=$(unit_of "$u")
    if run "$SYSTEMCTL" --user restart "$unit"; then say "daemons: $([ "$DRY" = 1 ] && echo 'would reload' || echo reloaded) $u"; acted=1; RESTARTED="$RESTARTED $u"
    else fail daemons "restart $unit"; fi
    [ "$u" = spinner ] && spin=0
  done
  for u in $ENABLE; do
    unit=$(unit_of "$u")
    if run "$SYSTEMCTL" --user enable --now "$unit"; then say "daemons: $([ "$DRY" = 1 ] && echo 'would add' || echo added) $u"; acted=1; RESTARTED="$RESTARTED $u"
    else fail daemons "enable --now $unit"; fi
  done
  if [ "$spin" = 1 ]; then
    if [ ! -f "$SDIR/claude-fleet-spinner.service" ]; then say 'daemons: skip spinner kick — not installed'
    elif run "$SYSTEMCTL" --user restart claude-fleet-spinner.service; then
      RESTARTED="$RESTARTED spinner"
      say "daemons: $([ "$DRY" = 1 ] && echo 'would kick' || echo kicked) spinner (script changed)"; acted=1
    else fail daemons 'restart claude-fleet-spinner.service'; fi
  fi
  [ "$acted" = 1 ] || say 'daemons: ok — nothing to reload on this login'
}

# resident — a version switch restarts every RESIDENT daemon (KeepAlive /
# Restart=) this login runs, once (issue #2716). The interval ones re-read the
# install each tick; a resident one keeps the code it started with until it is
# restarted — cred-proxy and memguard ran the old version for a day after a
# switch. Not one this apply already (re)loaded or kicked; a system LaunchDaemon
# with no passwordless sudo is named, not failed (the doctor's `daemons-old`
# row says which still runs old code). Nothing moved (from = to) ⇒ nothing.
resident_units() { # launchd | systemd → the resident unit names this version ships
  local f u
  if [ "$1" = launchd ]; then
    for f in "$ROOT"/launchd/com.claude-fleet.*.plist.tmpl; do
      [ -f "$f" ] && grep -q '<key>KeepAlive</key>' "$f" || continue
      u=${f##*/com.claude-fleet.}; printf '%s\n' "${u%.plist.tmpl}"
    done
  else
    for f in "$ROOT"/systemd/claude-fleet-*.service; do
      [ -f "$f" ] && grep -q '^Restart=' "$f" || continue
      u=${f##*/claude-fleet-}; printf '%s\n' "${u%.service}"
    done
  fi
}
daemons_resident() {
  local u shape label dst dom pre kicked='' skipped=''
  [ "${from:-}" != "${to:-}" ] || return 0
  if [ "$PLATFORM" = launchd ]; then
    shape=$(fleet_daemon_shape "$LOGIN"); dom=$(fleet_daemon_domain "$shape")
    pre=''; [ "$shape" = system ] && pre="$SUDO"
  fi
  for u in $(resident_units "$PLATFORM"); do
    case " $RESTARTED " in *" $u "*) continue ;; esac
    if [ "$PLATFORM" = launchd ]; then
      label=$(fleet_daemon_label "$u" "$shape" "$LOGIN"); dst=$(fleet_daemon_plist "$u" "$shape" "$LOGIN")
      [ -f "$dst" ] || continue
      if [ "$DRY" = 1 ]; then kicked="$kicked $u"; continue; fi
      if [ "$shape" = system ] && [ -n "$pre" ] && ! $pre true >/dev/null 2>&1; then skipped="$skipped $u"; continue; fi
      if $pre "$LAUNCHCTL" kickstart -k "$dom/$label" >/dev/null 2>&1; then kicked="$kicked $u"
      else fail daemons "kickstart -k $dom/$label (resident, after the switch)"; fi
    else
      [ -f "$SDIR/claude-fleet-$u.service" ] || continue
      if run "$SYSTEMCTL" --user try-restart "claude-fleet-$u.service"; then kicked="$kicked $u"
      else fail daemons "try-restart claude-fleet-$u.service (resident, after the switch)"; fi
    fi
  done
  [ -n "$kicked" ] && say "daemons: $([ "$DRY" = 1 ] && echo 'would restart' || echo restarted) resident${kicked} (version ${from:0:7} -> ${to:0:7})"
  [ -n "$skipped" ] && say "daemons: resident${skipped} still on ${from:0:7} — system LaunchDaemons, no passwordless sudo: sudo launchctl kickstart -k system/<label>"
  return 0
}

# client — a computer that hosts NO sessions (承载 off: a pure client, issue
# #3534) keeps only fleet_daemon_client_units; every other daemon serves sessions
# on this machine (memguard watches session processes, cleanup reaps worktrees,
# the spinner drives a fleet's bar …) and has nothing to do here. The answer is
# fleet-conf.sh's (the `conf` step above may just have written it): FLEET_HOST=0
# (or the old FLEET_ROLE=client) says so; with nothing written, only a machine
# that reads as client and nothing else (hub.json / the client …, no fleet conf,
# no node.env) is one — a fresh login bootstrapping before its fleet-up still
# gets every daemon. A live fleet server here always wins: never under sessions.
# FLEET_INSTALL_HOST=1|0 is the selftests' seam.
client_only() {
  local hw
  case "${FLEET_INSTALL_HOST:-}" in
    0) ;;
    1) return 1 ;;
    *) [ -f "$ROOT/bin/fleet-conf.sh" ] || return 1
       hw=$(bash "$ROOT/bin/fleet-conf.sh" host --why 2>/dev/null </dev/null)
       case "$hw" in
         0"	"inferred*) [ "$(bash "$ROOT/bin/fleet-conf.sh" role 2>/dev/null </dev/null)" = client ] || return 1 ;;
         0"	"*) ;;
         *) return 1 ;;
       esac ;;
  esac
  [ -f "$ROOT/bin/fleet-lib.sh" ] || return 0
  [ -z "$( . "$ROOT/bin/fleet-lib.sh" >/dev/null 2>&1 && fleet_sockets 2>/dev/null)" ]
}

# daemons_client — the reversible half (issue #3534). On a client: every
# installed session daemon is unloaded and its plist / unit MOVED to
# $FLEET_CONF_DIR/daemons-attic/ (kept, never deleted), its tick stamp forgotten.
# On a computer that hosts again: what the attic holds and this version still
# ships goes back and is loaded. Nothing either way ⇒ silent.
ATTIC="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/daemons-attic"
daemons_client() {
  local f u label dst dom pre shape gone='' back='' need_root=''
  if [ "$PLATFORM" = launchd ]; then
    shape=$(fleet_daemon_shape "$LOGIN"); dom=$(fleet_daemon_domain "$shape")
    pre=''; [ "$shape" = system ] && pre="$SUDO"
    if [ "$CLIENT_ONLY" = 1 ]; then
      for f in "$ROOT"/launchd/com.claude-fleet.*.plist.tmpl; do
        [ -f "$f" ] || continue
        u=${f##*/com.claude-fleet.}; u=${u%.plist.tmpl}
        fleet_daemon_for_client "$u" && continue
        label=$(fleet_daemon_label "$u" "$shape" "$LOGIN"); dst=$(fleet_daemon_plist "$u" "$shape" "$LOGIN")
        [ -f "$dst" ] || continue
        if [ "$shape" = system ] && ! $pre true >/dev/null 2>&1; then
          need_root="$need_root; sudo launchctl bootout system/$label; sudo mv $dst $ATTIC/"; continue
        fi
        if [ "$DRY" = 1 ]; then gone="$gone $u"; continue; fi
        mkdir -p "$ATTIC" || { fail daemons "cannot create $ATTIC"; return; }
        $pre "$LAUNCHCTL" bootout "$dom/$label" >/dev/null 2>&1
        if $pre mv -f "$dst" "$ATTIC/$label.plist"; then gone="$gone $u"; fleet_daemon_forget "$u" "$ROOT"
        else fail daemons "move $dst to $ATTIC"; fi
      done
    else
      for f in "$ATTIC"/*.plist; do
        [ -f "$f" ] || continue
        label=$(basename "$f" .plist); u=${label##*.}
        [ -f "$ROOT/launchd/com.claude-fleet.$u.plist.tmpl" ] || continue
        [ "$(fleet_daemon_label "$u" "$shape" "$LOGIN")" = "$label" ] || continue
        dst=$(fleet_daemon_plist "$u" "$shape" "$LOGIN")
        [ -f "$dst" ] && continue
        if [ "$shape" = system ] && ! $pre true >/dev/null 2>&1; then
          need_root="$need_root; sudo mv $f $dst; sudo launchctl bootstrap system $dst"; continue
        fi
        if [ "$DRY" = 1 ]; then back="$back $u"; continue; fi
        [ "$shape" = gui ] && mkdir -p "$AGENTS"
        if $pre mv -f "$f" "$dst" && $pre "$LAUNCHCTL" bootstrap "$dom" "$dst" >/dev/null 2>&1; then back="$back $u"
        else fail daemons "restore $u from $ATTIC"; fi
      done
    fi
  elif [ "$PLATFORM" = systemd ]; then
    local kind any
    if [ "$CLIENT_ONLY" = 1 ]; then
      for f in "$ROOT"/systemd/claude-fleet-*.service; do
        [ -f "$f" ] || continue
        u=${f##*/claude-fleet-}; u=${u%.service}
        fleet_daemon_for_client "$u" && continue
        any=0; for kind in service timer; do [ -f "$SDIR/claude-fleet-$u.$kind" ] && any=1; done
        [ "$any" = 1 ] || continue
        if [ "$DRY" = 1 ]; then gone="$gone $u"; continue; fi
        mkdir -p "$ATTIC/systemd" || { fail daemons "cannot create $ATTIC/systemd"; return; }
        if [ -f "$SDIR/claude-fleet-$u.timer" ]; then "$SYSTEMCTL" --user disable --now "claude-fleet-$u.timer" >/dev/null 2>&1; fi
        "$SYSTEMCTL" --user disable --now "claude-fleet-$u.service" >/dev/null 2>&1
        for kind in service timer; do
          [ -f "$SDIR/claude-fleet-$u.$kind" ] && mv -f "$SDIR/claude-fleet-$u.$kind" "$ATTIC/systemd/"
        done
        gone="$gone $u"; fleet_daemon_forget "$u" "$ROOT"
      done
      [ -n "$gone" ] && [ "$DRY" = 0 ] && "$SYSTEMCTL" --user daemon-reload >/dev/null 2>&1
    else
      for f in "$ATTIC"/systemd/claude-fleet-*.service; do
        [ -f "$f" ] || continue
        u=${f##*/claude-fleet-}; u=${u%.service}
        [ -f "$ROOT/systemd/claude-fleet-$u.service" ] || continue
        [ -f "$SDIR/claude-fleet-$u.service" ] && continue
        if [ "$DRY" = 1 ]; then back="$back $u"; continue; fi
        mkdir -p "$SDIR"
        for kind in service timer; do
          [ -f "$ATTIC/systemd/claude-fleet-$u.$kind" ] && mv -f "$ATTIC/systemd/claude-fleet-$u.$kind" "$SDIR/"
        done
        back="$back $u"
      done
      if [ -n "$back" ] && [ "$DRY" = 0 ]; then
        "$SYSTEMCTL" --user daemon-reload >/dev/null 2>&1
        for u in $back; do
          if [ -f "$SDIR/claude-fleet-$u.timer" ]; then kind=timer; else kind=service; fi
          "$SYSTEMCTL" --user enable --now "claude-fleet-$u.$kind" >/dev/null 2>&1 || fail daemons "enable --now claude-fleet-$u.$kind"
        done
      fi
    fi
  fi
  [ -n "$gone" ] && say "daemons: $([ "$DRY" = 1 ] && echo 'would set aside' || echo 'set aside') client-only —${gone} (this computer hosts no sessions; kept in ${ATTIC/#$HOME/~}, back when it hosts again)"
  [ -n "$back" ] && say "daemons: $([ "$DRY" = 1 ] && echo 'would restore' || echo restored)${back} from ${ATTIC/#$HOME/~} (this computer hosts sessions again)"
  [ -n "$need_root" ] && fail daemons "no passwordless sudo for this login's system LaunchDaemons — run as an admin:${need_root#;}"
  return 0
}

CLIENT_ONLY=0
if [ "$NODAEMONS" = 0 ] && client_only; then CLIENT_ONLY=1; fi

RESTARTED=''
BREW=$(brew_prefix)
if [ "$NODAEMONS" = 0 ] && [ "$PLATFORM" = launchd ] && fleet_node_manages "$LOGIN"; then
  # issue #2332: the machine daemon runs this login's tasks from the runtime's
  # templates — no per-login plist is rendered or loaded on a managed machine
  say "daemons: skip — $LOGIN's tasks are run by com.claude-fleet.node (managed; no per-login plist)"
elif [ "$NODAEMONS" = 1 ]; then
  # issue #1214: the caller has found these daemons have nowhere to go yet and
  # reports them itself — render, load and remove nothing here
  say 'daemons: skip — --no-daemons (nothing rendered, loaded or removed; the caller reports them)'
else
  case "$PLATFORM" in
    launchd) daemons_launchd; daemons_client; daemons_resident ;;
    systemd) daemons_systemd; daemons_client; daemons_resident ;;
    *) say "daemons: skip — no launchd/systemd on this platform" ;;
  esac
fi

fi   # BUNDLE = 0

# --- plugin -------------------------------------------------------------------
PLUGIN=0 COPY=1
if [ "$BUNDLE" = 0 ] && ls -d "$CDIR"/plugins/cache/*/fleet/*/commands/fleet-handoff.md >/dev/null 2>&1; then PLUGIN=1; fi
if [ "$PLUGIN" = 1 ]; then
  is_command "$CDIR/commands/fleet-handoff.md" || COPY=0
  if printf '%s\n' "$CHANGED" | grep -qE '^(commands/|skills/|hooks/settings-hooks\.json$|\.claude-plugin/)'; then
    if [ -n "$CLAUDE_OFF" ]; then say "plugin: skip — $CLAUDE_OFF"
    elif [ "$DRY" = 1 ]; then say "plugin: would run $CLAUDE plugin update fleet"
    elif "$CLAUDE" plugin update fleet >/dev/null 2>&1; then say 'plugin: updated (takes effect in the next session)'
    else fail plugin "\`$CLAUDE plugin update fleet\` failed — run /plugin update fleet by hand"; fi
  else
    say 'plugin: ok — nothing plugin-side changed'
  fi
  [ "$COPY" = 1 ] || say 'plugin: commands/skills/hooks are the plugin'\''s — copy passes skipped'
fi

# --- plugins (issue #3112, EPIC #3111 C1) -------------------------------------------
# EPIC batches and the other optional parts are standard plugins of this repo's
# marketplace; /plugin installs them, never the sync. Here: add the marketplace
# (from $ROOT as spelled — ~/.claude/fleet, never its resolved version dir), and
# keep what a login already used working (carry-over, before the commands/skills
# passes below remove the moved copies). bin/fleet-plugins.py is the one reader of
# `claude plugin list`.
if [ "$BUNDLE" = 0 ] && [ -f "$ROOT/.claude-plugin/marketplace.json" ] && [ -f "$ROOT/bin/fleet-plugins.py" ]; then
  if shielded claude.plugins; then
    say "plugins: skip — this login keeps its own (claude.plugins in $OVR)"
  elif [ -n "$CLAUDE_OFF" ]; then
    say "plugins: skip — $CLAUDE_OFF"
  elif ! command -v "$CLAUDE" >/dev/null 2>&1; then
    say "plugins: skip — no $CLAUDE on PATH"
  else
    gonef=$(mktemp "${TMPDIR:-/tmp}/fleet-plugins-gone.XXXXXX")
    printf '%s\n' "$GONE" > "$gonef"
    if out=$(python3 "$ROOT/bin/fleet-plugins.py" ensure --root "$ROOT" --claude "$CLAUDE" \
               --claude-dir "$CDIR" --gone "$gonef" ${DRYFLAG:+"$DRYFLAG"} 2>&1); then
      printf '%s\n' "$out"
    else
      printf '%s\n' "$out" | grep -v ': FAIL ' || true
      fail plugins "$(printf '%s\n' "$out" | grep ': FAIL ' | head -1 | sed 's/^plugins: FAIL //')"
    fi
    rm -f "$gonef"
  fi
fi

# --- hooks --------------------------------------------------------------------
if [ "$COPY" = 1 ]; then
  if touched hooks/settings-hooks.json; then
    via=(); [ "$CLIENT" = 1 ] && via=(--via "$ROOT")   # no ~/.claude/fleet here (#1725)
    if out=$(python3 "$ROOT/bin/fleet-hooks-merge.py" merge --source "$ROOT/hooks/settings-hooks.json" \
               --settings "$CDIR/settings.json" ${via[@]+"${via[@]}"} ${DRYFLAG:+"$DRYFLAG"} 2>&1); then
      n=$(printf '%s\n' "$out" | grep -cE '(replaced|removed dup|removed stale|appended)')
      say "hooks: $([ "$DRY" = 1 ] && echo 'would re-merge' || echo 're-merged') — $n change(s)"
      printf '%s\n' "$out" | grep -E '(replaced|removed dup|removed stale|appended)' | sed 's/^/    /'
    else
      fail hooks "fleet-hooks-merge.py merge: $(printf '%s\n' "$out" | tail -1)"
    fi
  else
    say 'hooks: skip — settings-hooks.json unchanged'
  fi
fi

# --- settings (issue #1558; folds the #1528 keys pass) ---------------------------
# Not under $COPY: the plugin wires hooks, but no plugin can set a settings key.
GCONF="${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json"
DEFAULTS="$ROOT/conf/claude-settings.default.json"
if [ -f "$DEFAULTS" ]; then
  keep="${FLEET_KEEP_AGENTS_KEY:-}"
  [ -n "$keep" ] || keep=$( . "$ROOT/bin/fleet-lib.sh" >/dev/null 2>&1; printf '%s' "${FLEET_KEEP_AGENTS_KEY:-}" )
  kskip=(); [ "$keep" = 1 ] && kskip=(--skip leftArrowOpensAgents)
  note=''; [ "$keep" = 1 ] && note=' (leftArrowOpensAgents left to this login: FLEET_KEEP_AGENTS_KEY=1)'
  if out=$(python3 "$ROOT/bin/fleet-hooks-merge.py" defaults --defaults "$DEFAULTS" --settings "$CDIR/settings.json" \
             --config "$GCONF" ${kskip[@]+"${kskip[@]}"} ${DRYFLAG:+"$DRYFLAG"} 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^set ')
    kept=$(printf '%s\n' "$out" | sed -n 's/^kept    //p')
    if [ "$n" -gt 0 ]; then
      say "settings: $([ "$DRY" = 1 ] && echo 'would fill' || echo 'filled') — $n default key(s) this login lacked${kept:+; $kept}$note"
      printf '%s\n' "$out" | grep '^set ' | sed 's/^/    /'
    else
      say "settings: ok — every default key present, or this login's own${kept:+; $kept}$note"
    fi
    if printf '%s\n' "$out" | grep -q '^absent '; then
      say "settings: no $GCONF yet (Claude Code has not run on this login; the next sync fills its key)"
    fi
  else
    fail settings "fleet-hooks-merge.py defaults: $(printf '%s\n' "$out" | tail -1)"
  fi
else
  say 'settings: skip — no conf/claude-settings.default.json in this version'
fi

# --- commands -----------------------------------------------------------------
if [ "$COPY" = 1 ] && shielded claude.commands; then
  say "commands: skip — this login keeps its own (claude.commands in $OVR)"
elif [ "$COPY" = 1 ]; then
  inst=0 rem=0 same=0
  for p in $(printf '%s\n' "$ADDED" | grep -E '^commands/[^/]+\.md$'); do
    b=${p#commands/}; src="$ROOT/$p"; dst="$CDIR/commands/$b"
    is_command "$src" || continue                       # README.md, _template.md, …
    if cmp -s "$src" "$dst" 2>/dev/null; then same=$((same + 1)); continue; fi
    if [ "$DRY" = 1 ]; then say "commands: would install $b"; inst=$((inst + 1)); continue; fi
    if mkdir -p "$CDIR/commands" && cp -p "$src" "$dst"; then inst=$((inst + 1))
    else fail commands "install $b"; fi
  done
  for p in $(printf '%s\n' "$GONE" | grep -E '^commands/[^/]+\.md$'); do
    b=${p#commands/}; dst="$CDIR/commands/$b"
    [ -f "$ROOT/$p" ] && continue                       # renamed away and back
    [ -f "$dst" ] || continue
    if ! is_command "$dst"; then say "commands: WARN $b is retired upstream but the installed copy is not a fleet command — left alone"; continue; fi
    if [ "$DRY" = 1 ]; then say "commands: would remove $b"; rem=$((rem + 1)); continue; fi
    if rm -f "$dst"; then rem=$((rem + 1)); else fail commands "remove $b"; fi
  done
  # #858 residue: a README.md an older sync installed as a `/README` skill. Only
  # when it is byte-identical to a repo version — then it is ours, not personal.
  if [ "$BUNDLE" = 0 ] && [ -f "$CDIR/commands/README.md" ] && ! is_command "$CDIR/commands/README.md"; then
    for rev in "$to" "$from"; do
      if cmp -s <(ver_show "$rev" commands/README.md) "$CDIR/commands/README.md"; then
        if [ "$DRY" = 1 ]; then say 'commands: would remove README.md (installed by the pre-#858 gate)'
        else rm -f "$CDIR/commands/README.md" && say 'commands: removed README.md (installed by the pre-#858 gate)'; fi
        break
      fi
    done
  fi
  if printf '%s\n' "$CHANGED" | grep -qE '^commands/'; then
    say "commands: $([ "$DRY" = 1 ] && echo 'would install' || echo installed) $inst · $([ "$DRY" = 1 ] && echo 'would remove' || echo removed) $rem · current $same"
  else
    say 'commands: skip — no commands/*.md changed'
  fi
fi

# --- codex skills --------------------------------------------------------------
codex_homes() {
  {
    printf '%s\n' "${CODEX_HOME:-$HOME/.codex}"
    [ -n "${FLEET_CODEX_HOME:-}" ] && printf '%s\n' "$FLEET_CODEX_HOME"
    python3 - "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}" <<'PY' 2>/dev/null
import json, pathlib, sys
root = pathlib.Path(sys.argv[1]).expanduser() / "codex" / "accounts.json"
try:
    data = json.loads(root.read_text())
except Exception:
    data = {}
if isinstance(data, dict):
    for value in data.values():
        if isinstance(value, str):
            print(value)
PY
  } | sed '/^$/d' | awk '!seen[$0]++'
}
codex_skill_marked() { [ -f "$1/SKILL.md" ] && grep -qF '<!-- fleet codex command skill -->' "$1/SKILL.md"; }
codex_command_skill() { # $1 source command.md $2 skill-name
  local src="$1" name="$2" title desc
  title=$(sed -n '1s/^# //p' "$src" | sed 's/[[:space:]]\{1,\}/ /g; s/:/ -/g')
  [ -n "$title" ] || title="/$name"
  desc="Run the claude-fleet /$name command as a native Codex skill. Use when the user invokes /$name, \$$name, or asks for this fleet command. Source: commands/$name.md ($title)."
  printf -- '---\nname: %s\ndescription: >-\n  %s\n---\n\n' "$name" "$desc"
  printf '# claude-fleet Codex adapter for /%s\n\n<!-- fleet codex command skill -->\n\n' "$name"
  if [ -r "$ROOT/conf/codex-preamble.md" ]; then
    sed 's/\$ARGUMENTS/the text after this skill name/g' "$ROOT/conf/codex-preamble.md"
    printf '\n---\n\n'
  fi
  sed 's/\$ARGUMENTS/the text after this skill name/g' "$src"
}
if touched conf/codex-preamble.md; then
  codex_command_paths=$(find "$ROOT/commands" -maxdepth 1 -type f -name '*.md' | sed "s#^$ROOT/##" | sort)
else
  codex_command_paths=$(printf '%s\n%s\n' "$ADDED" "$GONE" | grep -E '^commands/[^/]+\.md$' | sort -u)
fi
codex_skill_names=$(printf '%s\n' "$CHANGED" | sed -n 's#^skills/\([^/][^/]*\)/.*#\1#p' | sort -u)
if shielded codex.skills; then
  say "codex-skills: skip — this login keeps its own (codex.skills in $OVR)"
elif [ -z "$codex_command_paths$codex_skill_names" ] && ! touched conf/codex-preamble.md; then
  say 'codex-skills: skip — no commands/*.md, skills/ or codex preamble changed'
else
  homes=$(codex_homes)
  if [ -z "$homes" ]; then
    say 'codex-skills: skip — no Codex homes known'
  else
    inst=0 rem=0 warn=0 homes_n=0
    tmp_skill=$(mktemp "${TMPDIR:-/tmp}/fleet-codex-skill.XXXXXX") || { fail codex-skills "mktemp failed"; tmp_skill=''; }
    while IFS= read -r home; do
      [ -n "$home" ] || continue
      case "$home" in *$'\n'*|*$'\r'*|*$'\t'*) warn=$((warn + 1)); say "codex-skills: WARN skipping unsafe CODEX_HOME path"; continue ;; esac
      if [ ! -d "$home" ]; then
        [ "$home" = "$HOME/.codex" ] || { warn=$((warn + 1)); say "codex-skills: WARN $home is not a directory — skipped"; continue; }
        [ "$BUNDLE" = 0 ] || continue   # a client with no Codex set up: nothing created there (#1725)
      fi
      homes_n=$((homes_n + 1))
      for p in $codex_command_paths; do
        b=${p#commands/}; name=${b%.md}; src="$ROOT/$p"; dst="$home/skills/$name"
        if [ ! -f "$src" ] || ! is_command "$src"; then
          [ -d "$dst" ] || continue
          if ! codex_skill_marked "$dst"; then warn=$((warn + 1)); say "codex-skills: WARN $name is retired upstream but the Codex skill is personal — left alone"; continue; fi
          if [ "$DRY" = 1 ]; then rem=$((rem + 1)); say "codex-skills: would remove $home/skills/$name"; continue; fi
          rm -rf "$dst" && rem=$((rem + 1)) || fail codex-skills "remove $dst"
          continue
        fi
        codex_command_skill "$src" "$name" > "$tmp_skill" || { fail codex-skills "render $name"; continue; }
        if [ -f "$dst/SKILL.md" ] && ! codex_skill_marked "$dst" && ! cmp -s "$tmp_skill" "$dst/SKILL.md"; then
          warn=$((warn + 1)); say "codex-skills: WARN $name is a personal Codex skill — left alone"; continue
        fi
        if cmp -s "$tmp_skill" "$dst/SKILL.md" 2>/dev/null; then continue; fi
        if [ "$DRY" = 1 ]; then inst=$((inst + 1)); say "codex-skills: would install $home/skills/$name"; continue; fi
        mkdir -p "$dst" && cp -p "$tmp_skill" "$dst/SKILL.md" && inst=$((inst + 1)) || fail codex-skills "install $dst"
      done
      for n in $codex_skill_names; do
        src="$ROOT/skills/$n" dst="$home/skills/$n"
        if [ ! -f "$src/SKILL.md" ]; then
          [ -d "$dst" ] || continue
          if ! is_skill "$dst"; then warn=$((warn + 1)); say "codex-skills: WARN $n is retired upstream but the Codex skill is personal — left alone"; continue; fi
          if [ "$DRY" = 1 ]; then rem=$((rem + 1)); say "codex-skills: would remove $home/skills/$n"; continue; fi
          rm -rf "$dst" && rem=$((rem + 1)) || fail codex-skills "remove $dst"
          continue
        fi
        is_skill "$src" || continue
        if [ -f "$dst/SKILL.md" ] && ! is_skill "$dst" && ! cmp -s "$src/SKILL.md" "$dst/SKILL.md"; then
          warn=$((warn + 1)); say "codex-skills: WARN $n is a personal Codex skill — left alone"; continue
        fi
        if [ -d "$dst" ] && diff -rq "$src" "$dst" >/dev/null 2>&1; then continue; fi
        if [ "$DRY" = 1 ]; then inst=$((inst + 1)); say "codex-skills: would install $home/skills/$n"; continue; fi
        find "$dst" -type l -exec rm -f {} + 2>/dev/null
        mkdir -p "$dst" && cp -pRL "$src"/. "$dst"/ && inst=$((inst + 1)) || fail codex-skills "install $dst"
      done
    done <<EOF
$homes
EOF
    [ -n "$tmp_skill" ] && rm -f "$tmp_skill"
    say "codex-skills: $([ "$DRY" = 1 ] && echo 'would install' || echo installed) $inst · $([ "$DRY" = 1 ] && echo 'would remove' || echo removed) $rem · homes $homes_n$([ "$warn" -gt 0 ] && printf ' · WARN %s' "$warn")"
  fi
fi

# --- skills -------------------------------------------------------------------
if [ "$COPY" = 1 ] && shielded claude.skills; then
  say "skills: skip — this login keeps its own (claude.skills in $OVR)"
elif [ "$COPY" = 1 ]; then
  names=$(printf '%s\n' "$CHANGED" | sed -n 's#^skills/\([^/][^/]*\)/.*#\1#p' | sort -u)
  # An installed fleet skill that still holds a symlink is re-copied whatever moved
  # (issue #3988): a managed login's tree links every file into <root>/<sha>/, and an
  # older pass copied those links verbatim — they dangled once that version was swept.
  # One the repo no longer ships, left as nothing but dangling links, is removed.
  heal_rm=0
  for d in "$CDIR"/skills/*/; do
    d=${d%/}; n=${d##*/}
    [ -n "$(find "$d" -type l 2>/dev/null | head -1)" ] || continue
    if [ ! -f "$ROOT/skills/$n/SKILL.md" ]; then
      [ -L "$d/SKILL.md" ] && [ ! -e "$d/SKILL.md" ] && [ -z "$(find "$d" ! -type l ! -type d 2>/dev/null | head -1)" ] || continue
      if [ "$DRY" = 1 ]; then say "skills: would remove $n (retired, only dangling links)"
      else rm -rf "$d" && heal_rm=$((heal_rm + 1)); fi
      continue
    fi
    is_skill "$ROOT/skills/$n" || continue
    printf '%s\n' "$names" | grep -qx "$n" || names=$(printf '%s\n%s\n' "$names" "$n" | sed '/^$/d' | sort -u)
  done
  [ "$heal_rm" = 0 ] || say "skills: removed $heal_rm retired skill(s) left as dangling links"
  if [ -z "$names" ]; then
    say 'skills: skip — no skills/ changed'
  else
    inst=0 rem=0
    for n in $names; do
      src="$ROOT/skills/$n" dst="$CDIR/skills/$n"
      if [ ! -f "$src/SKILL.md" ]; then                  # retired
        [ -d "$dst" ] || continue
        if ! is_skill "$dst"; then say "skills: WARN $n is retired upstream but the installed copy is personal — left alone"; continue; fi
        if [ "$DRY" = 1 ]; then say "skills: would remove $n"; rem=$((rem + 1)); continue; fi
        rm -rf "$dst" && rem=$((rem + 1)) || fail skills "remove $n"
        continue
      fi
      is_skill "$src" || continue
      if [ -f "$dst/SKILL.md" ] && ! is_skill "$dst" && ! cmp -s "$src/SKILL.md" "$dst/SKILL.md"; then
        say "skills: WARN $n is a personal skill that diverges from the repo copy — left alone; reconcile by hand"
        continue
      fi
      if [ -d "$dst" ] && [ -z "$(find "$dst" -type l 2>/dev/null | head -1)" ] \
         && diff -rq "$src" "$dst" >/dev/null 2>&1; then continue; fi   # already current
      if [ "$DRY" = 1 ]; then say "skills: would install $n"; inst=$((inst + 1)); continue; fi
      # -L: the bytes, never a link into a version directory that will be swept (#3988).
      find "$dst" -type l -exec rm -f {} + 2>/dev/null
      if mkdir -p "$dst" && cp -pRL "$src"/. "$dst"/; then inst=$((inst + 1)); else fail skills "install $n"; fi
    done
    say "skills: $([ "$DRY" = 1 ] && echo 'would install' || echo installed) $inst · $([ "$DRY" = 1 ] && echo 'would remove' || echo removed) $rem"
  fi
fi

# --- agents (issue #1559; EPIC #1524 C12) ------------------------------------------
# conf/agent-defaults/ is the ONE default package for BOTH agents on a managed
# login: the user-scope MCP servers (context7 · playwright · github · fetch) into
# ~/.claude.json and $CODEX_HOME/config.toml, Codex's approval_policy /
# sandbox_mode / model_reasoning_effort. Instruction files are left alone (#3125);
# legacy blocks are removed only by an explicit strip. Fill only: a
# server or key the login has is never rewritten; the override file names what is
# never written. Every moving apply; every Codex home the script knows
# (CODEX_HOME, FLEET_CODEX_HOME, codex/accounts.json). Not under $COPY — a plugin
# cannot write these files. After the skills passes, so the skills count (the one
# thing this pass only COUNTS) reads what they just installed.
if [ -d "$ROOT/conf/agent-defaults" ] && [ -f "$ROOT/bin/fleet-agent-defaults.py" ]; then
  sroot=(); [ "$CLIENT" = 1 ] && sroot=(--scripts-root "$ROOT")   # bin/mcp-*.sh live here (#1725)
  if out=$(python3 "$ROOT/bin/fleet-agent-defaults.py" apply --root "$ROOT" --claude-config "$GCONF" ${sroot[@]+"${sroot[@]}"} \
             --claude-md "$CDIR/CLAUDE.md" --claude-skills "$CDIR/skills" \
             --override "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/agent-overrides.json" ${DRYFLAG:+"$DRYFLAG"} 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^set ')
    kept=$(printf '%s\n' "$out" | sed -n 's/^kept    //p')
    if [ "$n" -gt 0 ]; then
      sum=$(printf '%s\n' "$out" | sed -n 's/^filled  \(claude [0-9]* · codex [0-9]*\).*/\1/p')
      say "agents: $([ "$DRY" = 1 ] && echo 'would fill' || echo 'filled') — ${sum:-$n} default item(s) this login lacked${kept:+; $kept}"
      printf '%s\n' "$out" | grep '^set ' | sed 's/^/    /'
    else
      say "agents: ok — every default in place, or this login's own${kept:+; $kept}"
    fi
    printf '%s\n' "$out" | sed -n 's/^absent  /agents: no /p'
    printf '%s\n' "$out" | sed -n 's/^skills  /agents: skills /p'
  else
    fail agents "fleet-agent-defaults.py apply: $(printf '%s\n' "$out" | tail -1)"
  fi
else
  say 'agents: skip — no conf/agent-defaults in this version'
fi
# --- home (issue #5716, EPIC #5715) -----------------------------------------------
# The login's home base ~/home: where a no-repo session starts, with a router
# CLAUDE.md, the auto memory and REPOS.md (bin/fleet-home-base.sh). Fill only — a
# file the person has is never rewritten — on every apply of a login that hosts
# sessions, so a new login gets it from its bootstrap's apply and an old one from
# its next upgrade. A pure client opens no session: nothing.
if [ "$CLIENT" != 1 ] && [ -f "$ROOT/bin/fleet-home-base.sh" ] && client_only; then
  say 'home: skip — this computer hosts no sessions'
elif [ "$CLIENT" != 1 ] && [ -f "$ROOT/bin/fleet-home-base.sh" ]; then
  if out=$(bash "$ROOT/bin/fleet-home-base.sh" ensure ${DRYFLAG:+"$DRYFLAG"} 2>&1); then
    n=$(printf '%s\n' "$out" | grep -c '^made ')
    if [ "$n" -gt 0 ]; then say "home: $([ "$DRY" = 1 ] && echo 'would make' || echo made) $n item(s) in ~/home"
    else say 'home: ok — ~/home in place'; fi
  else
    fail home "fleet-home-base.sh ensure: $(printf '%s\n' "$out" | grep -v '^made ' | tail -1)"
  fi
fi
# Codex follows the optional plugins Claude has installed (issue #3123; T589):
# fleet-codex-plugins.py has Codex's own installer add / upgrade / remove them in
# every Codex home (our marketplace only), and clears the old bridge's
# fleet-plugin-* skills and config.toml block. None installed ⇒ nothing written.
# This is the only place it runs — a Codex launch no longer syncs.
if [ "$BUNDLE" = 0 ] && [ -z "$CLAUDE_OFF" ] && [ -f "$ROOT/bin/fleet-codex-plugins.py" ] && command -v "$CLAUDE" >/dev/null 2>&1; then
  if out=$(FLEET_INSTALL_CLAUDE="$CLAUDE" python3 "$ROOT/bin/fleet-codex-plugins.py" sync --root "$ROOT" \
             --override "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/agent-overrides.json" ${DRYFLAG:+"$DRYFLAG"} 2>&1); then
    say "codex-plugins: $(printf '%s\n' "$out" | tail -1)"
    printf '%s\n' "$out" | grep -E '^(retire|market|add|remove|skip) ' | sed 's/^/    /'
  else
    fail codex-plugins "fleet-codex-plugins.py sync: $(printf '%s\n' "$out" | grep '^FAIL' | head -1)"
  fi
fi
# The core ships fleet-worker. Retired orchestrator/driver templates are removed
# only while byte-for-byte fleet-owned; user edits and deleted templates remain
# untouched. Retiring a template never auto-installs the old EPIC automation.
if [ -d "$ROOT/conf/agent-defaults/claude/agents" ] && [ -f "$ROOT/bin/fleet-agent-def.py" ]; then
  if out=$(CLAUDE_CONFIG_DIR="$CDIR" python3 "$ROOT/bin/fleet-agent-def.py" ship ${DRYFLAG:+--check} 2>&1); then
    w=$(printf '%s\n' "$out" | grep -E '^(wrote|would write)' | awk '{print $NF}' | paste -sd' ' -)
    k=$(printf '%s\n' "$out" | grep -E '^(theirs|deleted)' | awk '{print $2}' | paste -sd' ' -)
    r=$(printf '%s\n' "$out" | awk '$1 == "retired" {print $2} $1 == "would" && $2 == "retire" {print $3}' | paste -sd' ' -)
    if [ -n "$w$r" ]; then say "agent files: $([ "$DRY" = 1 ] && echo 'would write' || echo 'wrote') ${w:-none}${r:+ · $([ "$DRY" = 1 ] && echo 'would retire' || echo 'retired'): $r}${k:+ · kept as theirs: $k}"
    else say "agent files: ok${k:+ — kept as theirs: $k}"; fi
  else
    fail agentfiles "fleet-agent-def.py ship: $(printf '%s\n' "$out" | tail -1)"
  fi
fi

# --- team (issue #1726, EPIC #1718 C8) ----------------------------------------------
# The hub's team layer over what the agents pass just filled — fleet default <
# team < local: fleet-agent-team.py sync fetches /v1/fleet/team-bundle (the node
# token, else this person's connection certificate) and composes it, recording
# every item's source in $FLEET_CONF_DIR/agent-effective.json. Always run (the
# agents pass may have refilled a default the team replaces). No hub and no layer
# ever applied here (exit 3) → no line at all: a login with no hub is byte for
# byte what it was. A hub that does not answer keeps the cached version.
if [ -f "$ROOT/bin/fleet-agent-team.py" ] && [ "$DRY" = 0 ]; then
  out=$(python3 "$ROOT/bin/fleet-agent-team.py" sync --root "$ROOT" --claude-config "$GCONF" ${sroot[@]+"${sroot[@]}"}           --claude-settings "$CDIR/settings.json" --claude-skills "$CDIR/skills"           --override "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/agent-overrides.json" 2>&1); rc=$?
  case "$rc" in
    0) say "team: ok — $(printf '%s\n' "$out" | grep '^team: ' | tail -1 | sed 's/^team: //')" ;;
    3) : ;;
    1) say "team: WARN — $(printf '%s\n' "$out" | grep '^team: ' | head -1 | sed 's/^team: //'); the cached version stays" ;;
    *) say "team: WARN — $(printf '%s\n' "$out" | tail -1 | sed 's/^team: //; s/^fleet-agent-team: //'); nothing applied" ;;
  esac
fi

# --- agentcfg (issue #1782, EPIC #1776 C6) ---------------------------------------
# What a fresh session would be launched with moved with this sync: refresh the
# fingerprint cache ($FLEET_CONF_DIR/global/agent-cfg.expected, one line per agent)
# that the stale-session readers (C7, #1783) compare each window's @agent_cfg to.
# The team pass above refreshes it too when a layer applied; this covers a sync
# that moved only the fleet defaults or the mod. FLEET_AGENT_LOCK / FLEET_MOD are
# read from the login's conf files by the composer itself (nothing is sourced here).
if [ -f "$ROOT/bin/fleet-agent-team.py" ] && [ "$DRY" = 0 ] && [ "$BUNDLE" != 1 ]; then
  if out=$(python3 "$ROOT/bin/fleet-agent-team.py" expected --write --root "$ROOT" --claude-config "$GCONF" \
             --claude-settings "$CDIR/settings.json" --override "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}/agent-overrides.json" 2>&1); then
    say "agentcfg: ok — expected $(printf '%s\n' "$out" | awk '{printf "%s%s %s", (NR>1?" · ":""), $1, $2}')"
  else
    say "agentcfg: WARN — $(printf '%s\n' "$out" | tail -1)"
  fi
fi

# --- credsep (issue #1971, EPIC #1967 C4) ------------------------------------------
# Every node login separated (issue #4607), with no way back (issue #4675): not
# separated → install (root once, via password-less sudo; none → one line saying
# what to run); separated → refresh the root-owned code copy the role account
# runs. A login with neither mark (credsep.json, FLEET_CRED_SEPARATE=1): nothing
# runs here. On a managed machine the root daemon's credsep-enforce separates
# every fleet login anyway; elsewhere the doctor's credsep row is red and the hub
# leases it nothing.
if [ -f "$ROOT/bin/fleet-credsep.sh" ] && [ "$BUNDLE" != 1 ]; then
  _cs_cf="${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}"
  if [ -f "$_cs_cf/credsep.json" ] || grep -qs '^[[:space:]]*\(export[[:space:]]*\)\{0,1\}FLEET_CRED_SEPARATE=["'"'"']\{0,1\}1' \
       "$_cs_cf/fleet.conf" "$_cs_cf/fleet.settings" "$ROOT/fleet.conf" || [ "${FLEET_CRED_SEPARATE:-0}" = 1 ]; then
    say "$(bash "$ROOT/bin/fleet-credsep.sh" apply ${DRYFLAG:+"$DRYFLAG"} 2>&1 | tail -n 1)"
  fi
fi

# --- mod + the package's record (--bundle, issue #1725) ---------------------------
# The mod is files, not a merge: it sits in the package (mod/fleet/) and every
# fleet-launched Claude loads it from there (fleet_mod_dir). The state file is
# what the next --bundle apply diffs against to see what a newer package retired.
if [ "$BUNDLE" = 1 ]; then
  mv_=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("version") or "?")' \
          "$ROOT/mod/fleet/.claude-plugin/plugin.json" 2>/dev/null)
  if [ -n "$mv_" ]; then say "mod: ok — fleet mod $mv_ in $ROOT/mod/fleet"
  else fail mod "no mod/fleet/.claude-plugin/plugin.json in $ROOT"; fi
  if [ "$DRY" = 0 ] && [ "$FAILS" = 0 ]; then
    mkdir -p "$(dirname "$BSTATE")" \
      && { printf 'version %s\n' "$to"; printf '%s\n' "$BFILES"; } > "$BSTATE.tmp" \
      && mv -f "$BSTATE.tmp" "$BSTATE" \
      || fail bundle "could not record $BSTATE"
  fi
  finish "package $to$([ "$DRY" = 1 ] && printf ' (dry-run, nothing changed)')"
fi

# --- ui -------------------------------------------------------------------------
uiargs=()
beforeconf=''
# The bar's two files are sourced BY tmux-attention.conf (issue #1534), so a
# change to either reloads it the same way; so is the human key layer (#1840),
# and the 看台's keys (conf/tmux-view.conf, issue #3000) — built by
# fleet_view.py's key_lines off dash-keymap.sh's table, so a change to either
# rebuilds them too (issue #3085: #3058's --freeze landed in fleet_view.py and
# a server kept its old ⌘P bind).
if touched conf/tmux-attention.conf || touched conf/tmux-bar.conf || touched conf/fleet-palette.conf || touched conf/tmux-fleet-server.conf || touched conf/tmux-node-human.conf || touched conf/tmux-view.conf || touched bin/fleet-quickopen.py || touched bin/fleet_view.py || touched bin/dash-keymap.sh; then
  # The pre-sync conf, straight from --from — never from a shell var a caller
  # might have lost (#295) or a zsh-mangled ref (#325).
  beforeconf=$(mktemp "${TMPDIR:-/tmp}/fleet-apply-conf.XXXXXX")
  ver_show "$from" conf/tmux-attention.conf > "$beforeconf" || : > "$beforeconf"
  # Re-source what the fleet servers start from (issue #1845), not ~/.tmux.conf:
  # an error in the person's file must not keep the new layer off every fleet.
  uiargs+=(--conf "$beforeconf" "$ROOT/conf/tmux-attention.conf" "$ROOT/conf/tmux-fleet-server.conf")
fi
if [ "${#uiargs[@]}" -gt 0 ]; then
  if out=$(bash "$ROOT/bin/fleet-ui-refresh.sh" --all ${uiargs[@]+"${uiargs[@]}"} ${DRYFLAG:+"$DRYFLAG"} 2>&1); then
    say "ui: ok — $(printf '%s\n' "$out" | tail -1)"
  else
    # name the server and tmux's own words, not the summary line (issue #3421)
    fail ui "fleet-ui-refresh.sh: $(printf '%s\n' "$out" | grep -m1 ': FAILED' || printf '%s\n' "$out" | tail -1)"
  fi
else
  say 'ui: skip — dash launcher and tmux conf unchanged'
fi
[ -n "$beforeconf" ] && rm -f "$beforeconf"

# --- loopmark (issue #1370) --------------------------------------------------------
if [ -f "$ROOT/bin/fleet_loop_mark.py" ] && [ -f "$ROOT/bin/fleet-lib.sh" ]; then
  socks=$( # shellcheck source=/dev/null
    . "$ROOT/bin/fleet-lib.sh" >/dev/null 2>&1 && fleet_sockets 2>/dev/null)
  nf=0 lm=0 lw=0 lf=0
  for s in $socks; do
    nf=$((nf + 1))
    [ "$DRY" = 1 ] && continue
    out=$(python3 "$ROOT/bin/fleet_loop_mark.py" sweep --socket-name "$s" 2>/dev/null) || lf=$((lf + 1))
    case "$out" in marked=*' 'windows=*)
      _lmn=${out#marked=}; _lmn=${_lmn%% *}; _lmw=${out#* windows=}; _lmw=${_lmw%% *}
      case "$_lmn$_lmw" in *[!0-9]*) ;; *) lm=$((lm + _lmn)); lw=$((lw + _lmw)) ;; esac ;;
    esac
  done
  # A fleet it could not read is a WARN, not a FAIL: the Stop hook backfills the same
  # window on its next turn, so nothing is lost — only the head start.
  if [ "$DRY" = 1 ]; then say "loopmark: would mark pending Loops on $nf live fleet(s)"
  elif [ "$lf" -gt 0 ]; then say "loopmark: WARN $lf of $nf fleet(s) unreadable; $lm of $lw window(s) marked"
  else say "loopmark: ok — $lm of $lw Claude window(s) marked on $nf live fleet(s)"; fi
else
  say 'loopmark: skip — no @loop mark in this version'
fi

# --- reeval (issue #1376) ----------------------------------------------------------
# After loopmark, so a freshly backfilled @loop is already a reason: every idle
# window's `done` ↔ `looping` + @claude_wait re-asked once (fleet-wait-reeval.sh) —
# a parent that stopped before this version still reads ✓ while its children run.
if [ -f "$ROOT/bin/fleet-wait-reeval.sh" ]; then
  socks=$( # shellcheck source=/dev/null
    . "$ROOT/bin/fleet-lib.sh" >/dev/null 2>&1 && fleet_sockets 2>/dev/null)
  nf=0 rc_=0 rw=0
  for s in $socks; do
    nf=$((nf + 1))
    [ "$DRY" = 1 ] && continue
    out=$(bash "$ROOT/bin/fleet-wait-reeval.sh" --quiet -- "$s" 2>/dev/null | tail -1)
    case "$out" in changed=*' 'windows=*)
      _rc=${out#changed=}; _rc=${_rc%% *}; _rw=${out#* windows=}; _rw=${_rw%% *}
      case "$_rc$_rw" in *[!0-9]*) ;; *) rc_=$((rc_ + _rc)); rw=$((rw + _rw)) ;; esac ;;
    esac
  done
  if [ "$DRY" = 1 ]; then say "reeval: would re-ask idle windows on $nf live fleet(s)"
  else say "reeval: ok — $rc_ of $rw idle window(s) changed on $nf live fleet(s)"; fi
else
  say 'reeval: skip — no fleet-wait-reeval.sh in this version'
fi

# --- oldcfg (issue #2076, EPIC #2074 C3) --------------------------------------------
# Which open sessions THIS version breaks — their start (@agent_cfg_manifest) names a
# hook script, a mod tool's handler or an MCP script the new tree no longer has, the
# C2 judgment (fleet-oldcfg-replay.py) asked per window by fleet-oldcfg-check.sh —
# and which stale ones are looping (a scheduler the idle tick never reopens). Named
# here, with window · repo · issue · state, and NEVER reopened: #2068 B is the
# operator's call (a looping scheduler is reopened by hand, when free). The sweep
# also writes global/agent-cfg.broken, so the sidebar's red is right on the first
# frame after the move rather than one collector tick later.
if [ -f "$ROOT/bin/fleet-oldcfg-check.sh" ] && [ "$BUNDLE" != 1 ]; then
  if [ "$DRY" = 1 ]; then say 'oldcfg: would name the open sessions this version breaks, and the looping ones on an old configuration'
  else
    out=$(bash "$ROOT/bin/fleet-oldcfg-check.sh" --sweep --list --new-dir "$ROOT" 2>&1); rc=$?
    nb=$(printf '%s\n' "$out" | grep -c '^broken	'); nl=$(printf '%s\n' "$out" | grep -c '^looping	')
    if [ "$rc" -gt 2 ]; then say "oldcfg: WARN — $(printf '%s\n' "$out" | tail -1)"
    elif [ "$nb" = 0 ] && [ "$nl" = 0 ]; then say 'oldcfg: ok — no open session breaks on this version; none looping on an old configuration'
    else
      say "oldcfg: 会坏·需重开 $nb · 循环中的配置旧 $nl — not reopened (#2068 B): reopen them when free (a looping one by hand, an idle broken one the cfg-restart tick takes)"
      printf '%s\n' "$out" | grep -E '^(broken|looping)	' \
        | awk -F'\t' '{ printf "    %s  %s:%s  %s  %s  %s%s\n", ($1 == "broken" ? "会坏" : "循环"), $2, $3, $4, $5, $6, ($7 != "" ? "  — " $7 : "") }'
    fi
  fi
else
  say 'oldcfg: skip — no fleet-oldcfg-check.sh in this version'
fi

logins_step
finish "${from:0:7}..${to:0:7}$([ "$DRY" = 1 ] && printf ' (dry-run, nothing changed)')"
