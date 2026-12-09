#!/bin/bash
# mcp-fetch.sh — start the reference `fetch` MCP server (mcp-server-fetch) on
# whatever Python runner this login has (issue #1559, EPIC #1524 C12).
# conf/agent-defaults wires it as the `fetch` server for Claude and Codex:
#
#   bash -lc 'exec "$HOME/.claude/fleet/bin/mcp-fetch.sh"'
#
# Runtime, first found wins:
#   mcp-server-fetch on PATH, or in uv's tool bin dir (`uv tool dir --bin`, which a
#                                 `bash -lc` PATH may lack) — an installed tool (the
#                                 managed Linux image ships one, #3548) — no index
#                                 round trip
#   uv tool install, then that    with uv but no installed tool: install it ONCE for
#                                 the login and run the installed binary (issue #5883)
#   uvx mcp-server-fetch          only when the install failed (offline, …)
#   pipx run mcp-server-fetch
#   python3 -m mcp_server_fetch   when the package is installed in that python
# None → one stderr line naming the install step, exit 1: the server shows as
# failed in `claude mcp list` / `codex mcp list` instead of silently missing.
#
# Why never uvx while an install can be had (issue #5883): `uv tool uvx` stays the
# server's parent for the whole session and holds a shared lock on uv's cache, so
# with one per session `uv cache clean|prune` waits forever and the cache (8 GB on
# one login) is never given back. An installed tool runs from its own venv and holds
# no lock. Everything the install prints goes to stderr: stdout is the MCP stream.
set -uo pipefail
installed() {
  command -v mcp-server-fetch 2>/dev/null && return 0
  command -v uv >/dev/null 2>&1 || return 1
  local d; d=$(uv tool dir --bin 2>/dev/null) || return 1
  [ -n "$d" ] && [ -x "$d/mcp-server-fetch" ] && printf '%s\n' "$d/mcp-server-fetch"
}
if bin=$(installed); then
  exec "$bin" "$@"
fi
if command -v uv >/dev/null 2>&1; then
  uv tool install --quiet mcp-server-fetch </dev/null >&2 2>&1 || :
  if bin=$(installed); then
    exec "$bin" "$@"
  fi
fi
if command -v uvx >/dev/null 2>&1; then
  exec uvx mcp-server-fetch "$@"
fi
if command -v pipx >/dev/null 2>&1; then
  exec pipx run mcp-server-fetch "$@"
fi
if command -v python3 >/dev/null 2>&1 && python3 -c 'import mcp_server_fetch' >/dev/null 2>&1; then
  exec python3 -m mcp_server_fetch "$@"
fi
echo 'mcp-fetch: no runner for mcp-server-fetch — brew install uv (uvx), or pipx' >&2
exit 1
