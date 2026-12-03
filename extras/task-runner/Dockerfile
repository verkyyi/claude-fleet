# The shared task runner's image (docs/dev/TASK-RUNNER.md): node, the two agent
# SDKs (each brings its agent's native CLI), git, curl, python3, and what the
# agents' shell sandboxes need on Linux (bubblewrap, socat). No fleet code, no
# tmux, no sshd — a turn is one SDK run in a throwaway directory.
#
#   docker build --platform linux/amd64 -t <registry>/fleet/task-runner:<sha> extras/task-runner
#
# Size: the two agent CLIs are most of it (Claude ~373 MB, Codex ~298 MB, both
# static, already stripped). Kept out: npm's second copy of Claude for musl
# (npm installs both libcs; this is glibc), Codex's opt-in code-mode host
# (features.code_mode_host, never set here) and its voice bundle, the Anthropic
# API SDK (a types-only dependency of the agent SDK: nothing imports it at run
# time), npm/corepack and the node headers (the runner needs the node binary
# alone), ripgrep (each CLI carries its own) and Perl (~50 MB, which git
# depends on only for its Perl scripts — send-email, svn, …; git itself is C).
FROM node:22.20.0-bookworm-slim AS deps
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --omit=dev --no-audit --no-fund \
 && rm -rf node_modules/@anthropic-ai/claude-agent-sdk-linux-*-musl \
 && rm -rf node_modules/@openai/codex-linux-*/vendor/*/codex-resources \
 && rm -f node_modules/@openai/codex-linux-*/vendor/*/bin/codex-code-mode-host \
 && rm -rf node_modules/@anthropic-ai/sdk \
 && test -x "$(ls -d node_modules/@anthropic-ai/claude-agent-sdk-linux-*/claude)" \
 && test -x "$(ls -d node_modules/@openai/codex-linux-*/vendor/*/bin/codex)"

FROM debian:bookworm-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates git curl python3 bubblewrap socat \
 && dpkg --remove --force-depends perl perl-modules-5.36 libperl5.36 liberror-perl \
 && rm -rf /var/lib/apt/lists/* /usr/share/doc /usr/share/man /usr/share/info /usr/share/locale \
 && git --version && python3 -c "import json, ssl"
COPY --from=deps /usr/local/bin/node /usr/local/bin/node
WORKDIR /app
COPY --from=deps /app/node_modules ./node_modules
COPY package.json ./
COPY src ./src

# a fixed non-root uid; the Deployment holds it there (runAsNonRoot, read-only root)
RUN useradd --uid 10001 --create-home --home-dir /home/runner runner
USER 10001
ENV NODE_ENV=production TASK_RUNNER_WORKDIR=/tmp/tasks
CMD ["node", "src/main.ts"]
