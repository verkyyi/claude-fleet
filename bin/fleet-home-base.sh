#!/bin/bash
# fleet-home-base.sh — the login's home base `~/home` (issue #5716, EPIC #5715):
# the directory a session with no repo starts in (fleet_norepo_home), holding a
# router CLAUDE.md, Claude's auto memory and the person's own material — context,
# not code. A repo session never runs under it, so its CLAUDE.md is no repo
# session's ancestor file (it would be, written in $HOME itself).
#
#   ensure [--dry-run]  make ~/home and fill its template, then `repos`. FILL ONLY:
#                       a file or directory that exists is never rewritten, so
#                       CLAUDE.md is the person's from its first write on, and an
#                       upgrade changes nothing they made. Prints one line per
#                       thing it made (`made <path>`), nothing when all is there.
#   repos               rewrite ~/home/REPOS.md — fleet's own file — from the repos
#                       this login's fleet hosts; rewritten only when it changed.
#                       Nothing when ~/home does not exist (a login without one).
#   path                the directory a NEW no-repo session starts in: ~/home, or
#                       $HOME when this login has none.
#
# Memory: ~/home/.claude/settings.local.json points Claude Code's auto memory at
# ~/home/memory (`autoMemoryDirectory`), written only when that file is absent.
# Callers: fleet-install-apply.sh (`home`, every apply on a hosting login — so a
# new login gets it from its bootstrap's apply, an old one from its next upgrade),
# fleet-repo.sh add / remove (`repos`). fleet-home-base-selftest.sh pins it.
set -uo pipefail
BIN=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=fleet-lib.sh
. "$BIN/fleet-lib.sh"

HB="$HOME/home"
DRY=0

made() { printf 'made %s\n' "$1"; }

# put <path> — stdin becomes <path> when it does not exist (fill only, atomic).
put() {
  local f="$1" tmp
  if [ -e "$f" ] || [ -L "$f" ]; then cat >/dev/null; return 0; fi
  if [ "$DRY" = 1 ]; then cat >/dev/null; made "$f"; return 0; fi
  tmp="$f.tmp.$$"
  cat > "$tmp" && mv -f "$tmp" "$f" || { rm -f "$tmp"; printf 'fleet-home-base: cannot write %s\n' "$f" >&2; return 1; }
  made "$f"
}

# dir <path> — make <path> when it does not exist.
dir() {
  [ -d "$1" ] && return 0
  if [ -e "$1" ] || [ -L "$1" ]; then printf 'fleet-home-base: %s exists and is not a directory — left as it is\n' "$1" >&2; return 1; fi
  [ "$DRY" = 1 ] || mkdir -p "$1" || return 1
  made "$1"
}

ensure() {
  local hb rc=0 d
  # ~/home that is a file, or a link to nowhere, is the person's: never replaced.
  if { [ -e "$HB" ] || [ -L "$HB" ]; } && [ ! -d "$HB" ]; then
    printf 'fleet-home-base: %s exists and is not a directory — no home base made\n' "$HB" >&2
    return 1
  fi
  dir "$HB" || return 1
  if [ "$DRY" = 1 ] && [ ! -d "$HB" ]; then hb=$HB; else hb=$(cd "$HB" && pwd -P); fi
  for d in memory inbox projects wiki scratch .claude; do dir "$hb/$d" || rc=1; done
  [ "$DRY" = 1 ] && [ ! -d "$hb" ] && return "$rc"
  put "$hb/CLAUDE.md" <<'EOF' || rc=1
# Home base

This is your home base: the directory a session with no repo starts in. It holds context, not code. The file is yours to edit; fleet wrote it once and never rewrites it.

## Layout

- `memory/`: Claude's auto memory for sessions started here, one file per memory.
- `inbox/`: incoming material and handoffs between sessions, one file per task named `YYYY-MM-DD-<topic>.md`, so parallel sessions never write the same file. File it into `projects/` or delete it once handled.
- `projects/<name>/`: working material for one piece of work: briefs, drafts, data, decisions.
- `wiki/`: reference that spans projects.
- `scratch/`: throwaway.

## Repos

`REPOS.md` lists the repos this login hosts and where each checkout is; fleet rewrites it whenever a repo is added or removed. Read a repo's code there by absolute path, and read that repo's own `CLAUDE.md` / `AGENTS.md` first: it is not loaded from here. A change to a repo's code is made in a session started on that repo.
EOF
  # a JSON string of the path: Claude Code reads this file as JSON
  python3 -c 'import json,sys; print(json.dumps({"autoMemoryDirectory": sys.argv[1]}, indent=2))' "$hb/memory" \
    | put "$hb/.claude/settings.local.json" || rc=1
  [ "$DRY" = 1 ] || repos || rc=1
  return "$rc"
}

# The fleets of this login (one, EPIC #977 — a directory per fleet under fleets/).
login_fleets() {
  local d
  for d in "$FLEET_CONF_DIR"/fleets/*/; do
    [ -d "$d" ] || continue
    d=${d%/}; printf '%s\n' "${d##*/}"
  done
}

repos() {
  local hb out tmp sess r main docs f n=0
  [ -d "$HB" ] || return 0
  hb=$(cd "$HB" && pwd -P)
  out="# Repos on this login

<!-- Written by fleet (bin/fleet-home-base.sh repos) whenever a repo is added or removed. Edits here are overwritten; write your own notes in CLAUDE.md. -->

Each repo's base checkout is read-only; a change to its code is made in a session started on that repo, which works in its own worktree beside the checkout.
"
  while IFS= read -r sess; do
    [ -n "$sess" ] || continue
    while IFS= read -r r; do
      [ -n "$r" ] || continue
      main=$(fleet_repo_conf_get "$sess" "$r" FLEET_MAIN 2>/dev/null) || main=''
      docs=''
      for f in AGENTS.md CLAUDE.md; do
        [ -n "$main" ] && [ -f "$main/$f" ] && docs="${docs:+$docs and }\`$f\`"
      done
      out="$out
- $r: \`${main:-unknown}\`.${docs:+ Read its $docs first.}"
      n=$((n + 1))
    done <<EOF_REPOS
$(fleet_repos "$sess")
EOF_REPOS
  done <<EOF_FLEETS
$(login_fleets)
EOF_FLEETS
  [ "$n" -gt 0 ] || out="$out
No repo is hosted yet.
"
  tmp="$hb/.REPOS.md.tmp.$$"
  printf '%s\n' "$out" > "$tmp" || { rm -f "$tmp"; printf 'fleet-home-base: cannot write %s/REPOS.md\n' "$hb" >&2; return 1; }
  if cmp -s "$tmp" "$hb/REPOS.md"; then rm -f "$tmp"; return 0; fi
  mv -f "$tmp" "$hb/REPOS.md" || { rm -f "$tmp"; printf 'fleet-home-base: cannot write %s/REPOS.md\n' "$hb" >&2; return 1; }
}

case "${1:-}" in
  ensure) [ "${2:-}" = --dry-run ] && DRY=1; ensure ;;
  repos)  repos ;;
  path)   fleet_norepo_home; echo ;;
  *) printf 'usage: fleet-home-base.sh ensure [--dry-run] | repos | path\n' >&2; exit 2 ;;
esac
