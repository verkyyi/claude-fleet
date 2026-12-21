# Context: the directory produced by prepare-image.sh (a verified hub release).
#
# The dev toolchain every login gets (#3348) is its own stage, `tools`: fetched
# and checked by sha256, nothing else. TOOLS names where the image takes it from
# — this stage by default (a build anywhere outside CN); the release train's
# in-cluster build (#3855, train-build.sh) names the copy the train pushed from
# a GitHub-hosted runner, `<image>:<tools-tag.sh>`, because GitHub's release
# assets and dl.k8s.io crawl from Shenzhen. The tag is this stage's own text, so
# a pin moved here is a new tools image.
#
# BASE is the image's own base: Docker Hub's by default; the train's in-cluster
# build names the copy the `node tools` job pushed beside the tools image,
# `<image>@<digest of base-debian-trixie-slim>`, because Docker Hub's mirror from
# Shenzhen answered 502 for a whole train (#4159).
ARG BASE=debian:trixie-slim
ARG TOOLS=tools
FROM debian:trixie-slim AS tools
# Every tar runs --no-same-owner: as root tar keeps the archive's owner, and
# node's uid 1001 on /usr/local/lib made the shared proxy's launcher `untrusted`
# — the pod never went Ready (#3421; asserted below). Node versions a repo pins
# (.nvmrc) come from fnm at run time through the CN mirrors /etc/fleet-devnet.env
# names (fleet-node-linux.py). The tree lands under /opt/tools/usr/local and the
# image copies it onto /usr/local.
ARG NODE_VERSION=24.21.0 NODE_SHA256=fd8e59d5a511510f6a298afb548f18c7d2b1be404d8b4a27d94fbe49f56cb2d6
ARG GO_VERSION=1.27.2 GO_SHA256=ecbadb99091a3f46e31f5f934b068b1864eafa7995211b39eaddf76996045fe5
ARG KUBECTL_VERSION=1.37.1 KUBECTL_SHA256=65691ff77eb6fa44c908b77a1082c9f092c3b9733b5cefabec0d1104890e21a8
ARG FNM_VERSION=1.39.0 FNM_SHA256=7807664f39d39fc518da1c35ba0181e4b3267603c4b1dedeb4b5fc6ae440a224
ARG ALIYUN_VERSION=3.5.1 ALIYUN_SHA256=3a9a45b9c7899228074135612d2b7ebbf32abb97826d825787cb454cd3011bdc
ARG UV_VERSION=0.13.0 UV_SHA256=1468ebd5a5541121837c5a2817b9972ba6090fa6caa3d142620850a47fb75154
RUN apt-get update -qq && apt-get install -y --no-install-recommends ca-certificates curl python3 xz-utils \
    && rm -rf /var/lib/apt/lists/*
RUN set -eu; T=/opt/tools/usr/local; mkdir -p "$T/bin"; cd /tmp; \
    get() { curl -fsSL --retry 3 -o "$1" "$2"; echo "$3  $1" | sha256sum -c -; }; \
    get node.txz "https://nodejs.org/dist/v$NODE_VERSION/node-v$NODE_VERSION-linux-x64.tar.xz" "$NODE_SHA256"; \
    tar --no-same-owner -xJf node.txz -C "$T" --strip-components=1 --exclude='*/CHANGELOG.md' --exclude='*/README.md' --exclude='*/LICENSE'; \
    get go.tgz "https://go.dev/dl/go$GO_VERSION.linux-amd64.tar.gz" "$GO_SHA256"; \
    tar --no-same-owner -xzf go.tgz -C "$T"; ln -sfn /usr/local/go/bin/go /usr/local/go/bin/gofmt "$T/bin/"; \
    get kubectl "https://dl.k8s.io/release/v$KUBECTL_VERSION/bin/linux/amd64/kubectl" "$KUBECTL_SHA256"; \
    install -m 755 kubectl "$T/bin/kubectl"; \
    get fnm.zip "https://github.com/Schniz/fnm/releases/download/v$FNM_VERSION/fnm-linux.zip" "$FNM_SHA256"; \
    python3 -m zipfile -e fnm.zip fnm.d; install -m 755 fnm.d/fnm "$T/bin/fnm"; \
    get aliyun.tgz "https://github.com/aliyun/aliyun-cli/releases/download/v$ALIYUN_VERSION/aliyun-cli-linux-$ALIYUN_VERSION-amd64.tgz" "$ALIYUN_SHA256"; \
    tar --no-same-owner -xzf aliyun.tgz -C "$T/bin" aliyun; chmod 755 "$T/bin/aliyun"; \
    curl -fsSL --retry 3 -o uv.tgz "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/uv-x86_64-unknown-linux-gnu.tar.gz"; \
    echo "$UV_SHA256  uv.tgz" | sha256sum -c -; \
    tar --no-same-owner -xzf uv.tgz --strip-components=1 -C "$T/bin" uv-x86_64-unknown-linux-gnu/uv uv-x86_64-unknown-linux-gnu/uvx; \
    rm -rf /tmp/*
FROM ${TOOLS} AS toolsrc

# trixie: OpenSSH 10.0 — the entry port's sshd needs PerSourcePenalties (9.8+, #3092)
FROM ${BASE}
ENV DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8 LC_ALL=C.UTF-8 \
    FLEET_NODE_ROOT=/var/db/fleet-node/runtime FLEET_NODE_STATE=/var/db/fleet-node \
    FLEET_NODE_SEED=/opt/claude-fleet/seed \
    FLEET_NODE_LOG=/var/log/fleet-node FLEET_NODE_USERS=/home \
    FLEET_NODE_SERVICE=foreground FLEET_NODE_UPDATE_OWNER=node \
    FLEET_NODE_LOGIN=none \
    PATH=/var/db/fleet-node/runtime/current/tools/bin:/var/db/fleet-node/runtime/current/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# Where packages come from at build time: unset = upstream. The in-cluster build
# names CN mirrors (train-build.sh); apt checks its signatures either way, and
# the installed bytes do not depend on the road.
ARG DEBIAN_MIRROR= NPM_REGISTRY= PIP_INDEX=
# The second block of packages is what a headless Chromium links (BREAK-IT
# pod-browser-cannot-start): the image hands every session the playwright MCP
# server, and a pod — its login's uid, no capability — can apt-install nothing
# at run time. They are the 21 names Playwright lists for Debian 13's Chromium
# (what `playwright install-deps chromium` would pick), spelled out so a review
# reads them; then three fonts, or a page renders boxes: Liberation (Latin),
# WenQuanYi Zen Hei (Chinese, 16 MB — Noto CJK is 89 MB) and Noto Color Emoji.
# About 265 MB unpacked, 190 of it Mesa's LLVM that libgbm1 depends on. The
# browser build itself is NOT here: `@playwright/mcp@latest` moves its revision,
# so it is downloaded once into the login's home (~/.cache/ms-playwright, on the
# pod's disk). devnet/browser-libs.sh checks all of it below.
RUN [ -z "$DEBIAN_MIRROR" ] || sed -i "s#http://deb.debian.org/debian#$DEBIAN_MIRROR#g" /etc/apt/sources.list.d/debian.sources; \
    apt-get update -qq && apt-get install -y --no-install-recommends \
    ca-certificates curl git gh python3 zsh tini procps openssh-client openssh-server \
    jq ripgrep less sudo passwd iptables xz-utils libevent-2.1-7t64 libncursesw6 locales tzdata \
    libasound2t64 libatk-bridge2.0-0t64 libatk1.0-0t64 libatspi2.0-0t64 libcairo2 libcups2t64 \
    libdbus-1-3 libdrm2 libgbm1 libglib2.0-0t64 libnspr4 libnss3 libpango-1.0-0 libx11-6 libxcb1 \
    libxcomposite1 libxdamage1 libxext6 libxfixes3 libxkbcommon0 libxrandr2 \
    fontconfig fonts-liberation fonts-wqy-zenhei fonts-noto-color-emoji \
    && rm -rf /var/lib/apt/lists/* \
    && { [ -z "$DEBIAN_MIRROR" ] || sed -i "s#$DEBIAN_MIRROR#http://deb.debian.org/debian#g" /etc/apt/sources.list.d/debian.sources; } \
    && groupadd --gid 499 fleetcred \
    && useradd --uid 499 --gid 499 --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin fleetcred \
    # a person's pod's updater sidecar (render.py --runtime-owner sidecar): the
    # one writer of its runtime volume, neither root nor any login
    && groupadd --gid 497 fleetupd \
    && useradd --uid 497 --gid 497 --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin fleetupd \
    # the door's one jump account (claude-fleet#4193): no shell, no session, a tunnel
    # to its key owner's own pod only (bin/fleet-door-keys.py). `*`, never `!` —
    # the door's `UsePAM no` sshd refuses a locked account even with its key (#4161)
    && groupadd --gid 498 fleet-jump \
    && useradd --uid 498 --gid 498 --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin \
       --password '*' fleet-jump \
    && [ "$(getent shadow fleet-jump | cut -d: -f2)" = '*' ] \
    && ssh-keygen -q -t ed25519 -N '' -f /tmp/hk \
    && mkdir -p /run/sshd && /usr/sbin/sshd -T -f /dev/null -o HostKey=/tmp/hk \
       | grep -Ei '^persourcepenalties ' | grep -Eqv ' no$' \
    && rm -f /tmp/hk /tmp/hk.pub \
    # openssh-server's install made host keys in this layer — one set for every
    # pod and door built from it (claude-fleet#4127). Each instance makes its own
    # (a machine on its disk, a pod per start, the door from its Secret).
    && rm -f /etc/ssh/ssh_host_*
COPY --from=toolsrc /opt/tools/usr/local/ /usr/local/
RUN corepack enable --install-directory /usr/local/bin \
    && node --version && go version && kubectl version --client && fnm --version && aliyun version \
    && corepack --version && uv --version
# The default MCP servers (conf/agent-defaults: context7 · playwright · github ·
# fetch), preinstalled so a session starts them from disk (#3548): `npx -y <pkg>`
# runs a global install with no registry round trip, mcp-github.sh finds
# mcp-server-github's npx road the same way, and mcp-fetch.sh runs the uv tool's
# mcp-server-fetch. A pin moves by editing these ARGs (uv's is the tools
# stage's); `@latest` specs still ask the registry — the cluster's fleet-npm
# (deploy/k8s/caches), never the internet. .github/workflows/mcp-pin.yml moves
# them weekly (bin/fleet-mcp-pin-bump.py: each to its npm / PyPI latest, never
# backwards; one PR, branch chore/mcp-pin-bump, merged on a green gate). The two
# ARG lines are left out of the pod image key (conf/pod-image-inputs.list), so a
# bump alone builds no image and rolls no pod: the new pins reach pods with the
# next image a real input change builds, in that image's roll wave. Keep each
# ARG on its one line — the bump script and that key match them by line.
ARG MCP_NPM="@upstash/context7-mcp@4.9.15 @playwright/mcp@0.0.88 @modelcontextprotocol/server-github@2025.4.8"
ARG MCP_FETCH_VERSION=2026.12.18
RUN set -eu; cd /tmp; \
    npm install -g --no-audit --no-fund ${NPM_REGISTRY:+--registry "$NPM_REGISTRY"} $MCP_NPM; \
    export UV_DEFAULT_INDEX="${PIP_INDEX:-https://pypi.org/simple}"; \
    UV_TOOL_DIR=/usr/local/lib/uv-tools UV_TOOL_BIN_DIR=/usr/local/bin UV_PYTHON=/usr/bin/python3 UV_PYTHON_DOWNLOADS=never \
      uv tool install --no-cache "mcp-server-fetch==$MCP_FETCH_VERSION"; \
    chown -R root:root /usr/local; chmod -R go-w /usr/local/lib/node_modules /usr/local/lib/uv-tools; \
    rm -rf /tmp/* /root/.npm /root/.cache; \
    for b in context7-mcp playwright-mcp mcp-server-github mcp-server-fetch uv uvx; do command -v "$b"; done
# Every shell reads the node's machine-wide dev settings (mirrors, the GitHub
# relay) — written at each start by fleet-node-linux.py, absent = nothing set;
# gh alone goes through the relay (git is told by /etc/gitconfig). The same file
# names the playwright MCP server's browser: Playwright's own Chromium.
COPY devnet/ /usr/local/lib/fleet-devnet/
# A base image or a package rename that drops one of Chromium's libraries, or
# the fonts, fails the build here — not somebody's session.
RUN sh /usr/local/lib/fleet-devnet/browser-libs.sh
RUN install -m 755 /usr/local/lib/fleet-devnet/gh /usr/local/bin/gh \
    && install -m 644 /usr/local/lib/fleet-devnet/profile.sh /etc/profile.d/fleet-devnet.sh \
    && printf '\n# fleet: machine-wide dev settings (#3348)\n[ -r /etc/profile.d/fleet-devnet.sh ] && . /etc/profile.d/fleet-devnet.sh\n' \
       | tee -a /etc/zsh/zshenv >> /etc/bash.bashrc
COPY runtime/ /opt/fleet-release/
COPY image-stage.py /usr/local/lib/fleet-image-stage.py
# The image's release is only a SEED (#3212): the first boot copies it onto the
# persistent volume (FLEET_NODE_ROOT), and from then on the machine updater moves
# `current` there as on a Mac — a container restart never goes back to it. The
# tools on PATH follow the disk's `current`, never the image's (#3030 item 1).
# /var/lib/fleet-runtime is where the tools are found whoever owns the runtime:
# a person's pod with the updater sidecar mounts its runtime volume there
# (read-only); everywhere else nothing is mounted and its `current` is this
# layer's link to the volume's /var/db/fleet-node/runtime/current, as before.
# `codex` is the release's bin/pod-agent/codex: on a person's own pod with no
# session behind it, a pass from the hub instead of OpenAI's sign-in screen
# (bin/fleet-codex-bare.sh); everywhere else it runs tools/bin/codex untouched.
RUN python3 /usr/local/lib/fleet-image-stage.py stage /opt/fleet-release /opt/claude-fleet/seed \
    && mkdir -p /run/sshd /var/db/fleet-node /var/db/fleet-cred /home /var/lib/fleet-pod-update /run/fleet-pod-report \
    && mkdir -p /var/lib/fleet-runtime && ln -sfn /var/db/fleet-node/runtime/current /var/lib/fleet-runtime/current \
    && for t in tmux claude; do ln -sfn /var/lib/fleet-runtime/current/tools/bin/$t /usr/local/bin/$t; done \
    && ln -sfn /var/lib/fleet-runtime/current/bin/pod-agent/codex /usr/local/bin/codex \
    && ln -sfn /var/lib/fleet-runtime/current/bin/ccquota /usr/local/bin/ccquota
COPY release.pub /etc/fleet-release.pub
# Root runs only root-owned code from a root-owned path (fleet-node-supervisor.py
# trusted()); credsep's LIB is /usr/local/lib/claude-fleet/credsep (#3421).
RUN bad=$(find /usr/local \( ! -user root -o ! -group root \) -print | head -5); \
    [ -z "$bad" ] || { echo "image: /usr/local is not root's: $bad" >&2; exit 1; }; \
    for d in / /usr /usr/local /usr/local/lib; do \
      [ "$(stat -c '%u %g' "$d")" = '0 0' ] && [ -z "$(find "$d" -maxdepth 0 -perm /022)" ] \
        || { echo "image: $d is not root's alone" >&2; exit 1; }; done
# No host privileges or Kubernetes API credentials are needed. iptables is for the
# egress-guard init container only (#3281); the fleet container has no NET_ADMIN.
# FLEET_NODE_UPDATE_OWNER=image turns the self-update off (the old image-owned way).
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/bin/python3", "-I", "/usr/local/lib/fleet-image-stage.py", "boot"]
