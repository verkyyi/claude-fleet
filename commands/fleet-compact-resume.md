# /fleet-compact-resume — pick the work back up after a context compaction

<!-- fleet skill · owner: either -->

Run it after your context was compacted (issue #1441) — typed by a person, or
by you when a summary left you unsure where the work stood. Before every
compaction the fleet saves a recovery map (`bin/precompact-hook.sh`); this
command mutates nothing: it prints that map and git state, and you continue from
there. (The fleet used to submit it by itself after a compaction it had typed;
that automatic layer is retired.)

**Argument** (`$ARGUMENTS`): none.

## 1. Read where you were

Call **`mcp__fleet__brief`** with `kind: resume` (the fleet's tool service — a
Codex session reaches the same tool on its `fleet` server; docs/dev/FLEET-MCP.md).
It prints the line for your seat (a worker's issue + ship contract, or a scratch
session's map check), the recovery map saved before the compaction, and
`git status` + the last three commits.

## 2. Check, then continue

Compare the map with what the brief shows — and, when it names a PR, its state
(`mcp__fleet__pr_verdict` with its `pr`: one read, the merge gate's own word).
Fix any drift in the map's favour of reality, then carry on with its **next step**
in this same turn. Do not stop to ask whether to continue, and do not restate the
map back — the operator has seen it.

If the next step depends on CI, use `mcp__fleet__pr_verdict` with `wait: true`.
Use the native agent to coordinate its subagents. Parent reporting and Fleet
await are retired; inspect an independent Task directly when its work matters.

## 排障

No `fleet` tool in this session (`FLEET_MCP=0`, a session older than the tool
service): the same read is `~/.claude/fleet/bin/fleet-compact-resume.sh --brief`.
