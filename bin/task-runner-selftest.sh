#!/bin/bash
# task-runner-selftest.sh — the shared task runner (extras/task-runner,
# docs/dev/TASK-RUNNER.md) without an SDK or a hub: extras/task-runner/test/runner.test.ts
# drives src/engine.ts, src/worker.ts, src/agents.ts and src/util.ts with a fake
# agent and an in-memory hub — the child's environment is an allowlist, a turn's
# directory goes, a follow-up resumes from the archive, an output carrying the
# pass is dropped, the worker beats, hears a stop and hands in.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
DIR="$BIN/../extras/task-runner"
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP task-runner-selftest: node not found"; exit 0
fi
# the runner is TypeScript run by Node's own type stripping (22.18+)
if ! node -e 'const [a,b]=process.versions.node.split(".").map(Number); process.exit(a>22||(a===22&&b>=18)?0:1)'; then
  echo "SKIP task-runner-selftest: node >= 22.18 not found ($(node --version))"; exit 0
fi
cd "$DIR" || exit 1
if node --test test/*.test.ts; then
  echo "task-runner-selftest OK"
else
  echo "FAIL: task-runner-selftest: node --test"; exit 1
fi
