#!/bin/sh
# fleet-claude-refused.sh — what `claude` is on a machine that never starts one.
#
# A Codex-only pod (FLEET_EXEC_REGION=cn-codex, #5944) fetches no Claude Code
# binary at all (fleet-pod-update.py skips the release's claude artifact): its
# updater links current/tools/bin/claude here instead, so the image's
# /usr/local/bin/claude, a person typing `claude` and any script that runs it get
# this one sentence — fleet_agent_refused_here's, the same fleet-claude.sh
# refuses with — never a dangling link's «No such file or directory». Nothing
# else links it: on every other machine this file is never run.
echo "claude: this machine runs Codex only (FLEET_EXEC_REGION=cn-codex) — no Claude session starts here; refusing to start" >&2
exit 1
