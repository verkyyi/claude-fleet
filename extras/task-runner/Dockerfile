# The shared task runner's image (docs/dev/TASK-RUNNER.md): node, the two agent
# SDKs (each brings its agent's native CLI), git, curl, python3, and what the
# agents' shell sandboxes need on Linux (bubblewrap, socat). No fleet code, no
# tmux, no sshd — a turn is one SDK run in a throwaway directory.
#
#   docker build --platform linux/amd64 -t <registry>/fleet/task-runner:<sha> extras/task-runner
#
# Two images from this one file (docs/dev/TASK-RUNNER.md «Sites»):
#   (default, the last stage `full`)  the AWS runner: Claude and Codex
#   --target codex                    the Shenzhen ACK runner: Codex ONLY — no Claude
#                                     SDK, no Claude CLI, nothing @anthropic-ai in the
#                                     image (checked at build); TASK_RUNNER_SITE=ack;
#                                     plus iptables for its egress guard (an init container)
#
# Size: the two agent CLIs are most of it (Claude ~373 MB, Codex ~298 MB, both
# static, already stripped). Kept out: npm's second copy of Claude for musl
# (npm installs both libcs; this is glibc), Codex's voice bundle (its own bwrap
# and code-mode host stay: every Codex command runs through them), the Anthropic
# API SDK (a types-only dependency of the agent SDK: nothing imports it at run
# time), npm/corepack and the node headers (the runner needs the node binary
# alone), ripgrep (each CLI carries its own) and Perl (~50 MB, which git
# depends on only for its Perl scripts — send-email, svn, …; git itself is C).
# The light engine (src/light.ts) adds @openai/agents-core + agents-openai, openai
# and zod (~50 MB as installed); its type declarations, source maps and openai's
# TypeScript sources are dropped (nothing loads them at run time).
FROM node:22.20.0-bookworm-slim AS deps
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --omit=dev --no-audit --no-fund \
 && rm -rf node_modules/@anthropic-ai/claude-agent-sdk-linux-*-musl \
 && rm -rf node_modules/@openai/codex-linux-*/vendor/*/codex-resources/voice \
 && rm -rf node_modules/@anthropic-ai/sdk \
 && find node_modules -type f \( -name '*.d.ts' -o -name '*.d.mts' -o -name '*.d.cts' -o -name '*.map' \) -delete \
 && rm -rf node_modules/openai/src \
 && test -x "$(ls -d node_modules/@anthropic-ai/claude-agent-sdk-linux-*/claude)" \
 && test -x "$(ls -d node_modules/@openai/codex-linux-*/vendor/*/bin/codex)" \
 && test -x "$(ls -d node_modules/@openai/codex-linux-*/vendor/*/bin/codex-code-mode-host)" \
 && test -x "$(ls -d node_modules/@openai/codex-linux-*/vendor/*/codex-resources/bwrap)"

# the Codex-only dependency tree: every @anthropic-ai package out (the agent SDK
# and its platform CLI), and the build fails if anything Claude is left
FROM deps AS deps-codex
RUN rm -rf node_modules/@anthropic-ai \
 && find node_modules/.bin -xtype l -delete \
 && ! find node_modules -iname '*anthropic*' -o -iname 'claude*' | grep -q . \
 && test -x "$(ls -d node_modules/@openai/codex-linux-*/vendor/*/bin/codex)"

# the Shenzhen ACK runner: Codex only (Claude may not run inside ACK); iptables
# for its egress guard, installed in the OS layer (os-setup.sh)
FROM debian:bookworm-slim AS codex
COPY os-setup.sh /tmp/os-setup.sh
RUN sh /tmp/os-setup.sh iptables && rm /tmp/os-setup.sh
COPY --from=deps /usr/local/bin/node /usr/local/bin/node
WORKDIR /app
COPY package.json ./
COPY src ./src
RUN useradd --uid 10001 --create-home --home-dir /home/runner runner
COPY --from=deps-codex /app/node_modules ./node_modules
RUN ! find / -xdev \( -iname '*anthropic*' -o -iname 'claude' -o -iname 'claude-*' \) -not -path '/proc/*' 2>/dev/null | grep -q .
USER 10001
ENV NODE_ENV=production TASK_RUNNER_WORKDIR=/tmp/tasks TASK_RUNNER_SITE=ack TASK_RUNNER_AGENTS=codex
CMD ["node", "src/main.ts"]

# the AWS runner (the default target, the last stage): Claude and Codex
FROM debian:bookworm-slim AS full
COPY os-setup.sh /tmp/os-setup.sh
RUN sh /tmp/os-setup.sh && rm /tmp/os-setup.sh
COPY --from=deps /usr/local/bin/node /usr/local/bin/node
WORKDIR /app
COPY package.json ./
COPY src ./src
# a fixed non-root uid; the Deployment holds it there (runAsNonRoot, read-only root)
RUN useradd --uid 10001 --create-home --home-dir /home/runner runner
COPY --from=deps /app/node_modules ./node_modules
USER 10001
ENV NODE_ENV=production TASK_RUNNER_WORKDIR=/tmp/tasks
CMD ["node", "src/main.ts"]
