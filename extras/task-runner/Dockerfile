# The shared task runner's image (docs/dev/TASK-RUNNER.md): node, the two agent
# SDKs (each brings its agent's CLI), git, curl, python3, and what the agents'
# shell sandboxes need on Linux (bubblewrap, socat). No fleet code, no tmux,
# no sshd — a turn is one SDK run in a throwaway directory.
#
#   docker build -t <registry>/fleet/task-runner:<sha> extras/task-runner
FROM node:22.20.0-bookworm-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates git curl python3 bubblewrap socat ripgrep \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --omit=dev --no-audit --no-fund \
 && npm cache clean --force \
 && rm -rf /root/.npm
COPY src ./src

# a fixed non-root uid; the Deployment holds it there (runAsNonRoot, read-only root)
RUN useradd --uid 10001 --create-home --home-dir /home/runner runner
USER 10001
ENV NODE_ENV=production TASK_RUNNER_WORKDIR=/tmp/tasks
CMD ["node", "src/main.ts"]
