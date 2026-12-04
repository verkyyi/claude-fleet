#!/bin/bash
# task-runner-selftest.sh — the shared task runner (extras/task-runner,
# docs/dev/TASK-RUNNER.md) without an SDK or a hub: extras/task-runner/test/runner.test.ts
# drives src/engine.ts, src/worker.ts, src/agents.ts and src/util.ts with a fake
# agent and an in-memory hub — the child's environment is an allowlist, a turn's
# directory goes, a follow-up resumes from the archive, an output carrying the
# pass is dropped, the worker beats, hears a stop and hands in; test/site.test.ts
# drives src/site.ts (an ack runner is Codex only); test/light.test.ts drives the
# light engine — src/light.ts (a light Claude run has no Bash, whatever the prompt
# says; escalate / final_answer on both agents), src/ssrf.ts + src/fetch.ts
# (web_fetch refuses private / metadata addresses, a redirect to one, a name that
# rebinds) and the worker's two slot pools; test/light-sdk.test.ts runs the real
# Agents SDK against a fake Responses endpoint (skipped with no node_modules,
# as here). Then the ACK runner's files,
# read statically: the Dockerfile's codex target (os-setup.sh) carries no Claude,
# and deploy/k8s/overlays/ack-sz-cn/task-runner runs that image as site ack behind
# its egress guard.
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
node --test test/*.test.ts || { echo "FAIL: task-runner-selftest: node --test"; exit 1; }
ACK="$BIN/../deploy/k8s/overlays/ack-sz-cn/task-runner"
AWS="$BIN/../deploy/k8s/overlays/aws-k3s/task-runner"
python3 - "$DIR/Dockerfile" "$ACK/deployment.yaml" "$ACK/kustomization.yaml" "$ACK/networkpolicy.yaml" "$AWS/deployment.yaml" "$AWS/apparmor/tokenman-runner" <<'PY' || exit 1
import re, sys
df, dep, kus, np, awsdep, aa = (open(p).read() for p in sys.argv[1:])
fails = []
# a full turn's shell: Codex runs every command through its code-mode host and
# its own bwrap — a slimmer image without them answers without ever running one
for keep in ('codex-code-mode-host', 'codex-resources/bwrap'):
    if 'test -x "$(ls -d node_modules/@openai/codex-linux-*/vendor/*/%s' % keep.replace('codex-code-mode-host', 'bin/codex-code-mode-host') not in df:
        fails.append('Dockerfile: the build must check %s is there' % keep)
if re.search(r'rm -[rf]+ node_modules/@openai/codex-linux-\*/vendor/\*/(codex-resources|bin/codex-code-mode-host)\s', df):
    fails.append('Dockerfile: deletes the Codex code-mode host or codex-resources (only codex-resources/voice may go)')
# the aws runner's sandbox on Ubuntu 24.04 (docs/dev/TASK-RUNNER.md, step 3)
for want in ('hostUsers: false', 'procMount: Unmasked', 'appArmorProfile: {type: Localhost, localhostProfile: tokenman-runner}'):
    if want not in awsdep:
        fails.append('aws deployment.yaml lacks %r (the agents\' bwrap sandbox cannot start without it)' % want)
if 'profile tokenman-runner flags=(unconfined)' not in aa or 'userns,' not in aa:
    fails.append('apparmor/tokenman-runner: the profile must be unconfined plus userns')
# the ack nodes cannot start a shell sandbox: the ack runner runs light only
if '{name: TASK_RUNNER_ENGINES, value: light}' not in dep:
    fails.append('ack deployment.yaml: TASK_RUNNER_ENGINES must be light (no shell sandbox on the ack nodes)')
codex = df.split('AS codex', 1)[1].split('\nFROM ', 1)[0]
if 'deps-codex' not in codex or "-iname '*anthropic*'" not in codex:
    fails.append('Dockerfile: the codex target must take deps-codex and check for anything anthropic')
if 'COPY --from=deps /app/node_modules' in codex:
    fails.append('Dockerfile: the codex target copies the full (Claude) node_modules')
if 'rm -rf node_modules/@anthropic-ai' not in df.split('AS deps-codex', 1)[1].split('FROM ', 1)[0]:
    fails.append('Dockerfile: deps-codex must delete @anthropic-ai')
if not df.rstrip().split('\nFROM ')[-1].startswith('debian:bookworm-slim AS full'):
    fails.append('Dockerfile: the default (last) stage must be the aws image, full')
for want in ('fleet-task-runner-codex-image', '{name: TASK_RUNNER_SITE, value: ack}', '{name: TASK_RUNNER_AGENTS, value: codex}',
             'name: egress-guard', '100.100.100.200/32', '10.0.0.0/8 172.16.0.0/12', 'replicas: 0',
             'npd2dc6ce9873c4afea0d28d60ca835bd9', 'runAsNonRoot: true'):
    if want not in dep:
        fails.append('ack deployment.yaml lacks %r' % want)
if re.search(r'(?i)anthropic|claude', dep.split('containers:\n        - name: runner', 1)[1]):
    fails.append('ack deployment.yaml: the runner container names Claude')
if 'namespace: tokenman-runner' not in kus or 'task-runner-codex' not in kus:
    fails.append('ack kustomization.yaml: namespace tokenman-runner and the codex image')
if 'name: default-deny' not in np or '100.100.100.200/32' not in np:
    fails.append('ack networkpolicy.yaml: default deny and the metadata address refused')
for f in fails:
    print('FAIL: task-runner-selftest:', f)
sys.exit(1 if fails else 0)
PY
echo "task-runner-selftest OK"
