#!/usr/bin/env bash
# The hub's core on ONE Ubuntu 24.04 EC2 box (task PNWW): k3s, cert-manager,
# the ECR pull secret, the Secrets, deploy/k8s/overlays/aws-k3s, and the
# provisioner's template. Idempotent: every step looks before it acts, so the
# same command installs, repairs and upgrades (a new HUB_IMAGE = a rolling
# release of the hub). Runs as root, on the box. deploy/aws/README.md.
#
#   bootstrap.sh            everything
#   bootstrap.sh apply      the overlay + template + fleet-ops' image only (k3s and
#                           cert-manager already up)
#   bootstrap.sh host       the host hardening only (networkd · needrestart — task N9GH)
#   bootstrap.sh template   the provisioner's template only (USER_POD_REQUESTS … —
#                           reaches NEW pods; a running one: user-pod-requests.sh)
#   bootstrap.sh render     print the render it would apply, change nothing
#   bootstrap.sh hold       exit 75 while the cutover window's freeze holds (credgate_hold), else 0
#   bootstrap.sh credgate-svc-check  ON A HUB ALREADY ON THE CORE: every service in use asked of
#                        the core as after the switch (ccquota credgate svc-check in a hub pod);
#                        a CREDGATE_REMOTE=1 apply runs it too, before the proxy moves
#   bootstrap.sh credgate-check  the checks a CREDGATE_REMOTE=1 apply runs first (the core,
#                           its Secrets / CA / id, the proxy's namespace, the entry), read-only
#
# Settings come from the environment, else $FLEET_CORE_CONF
# (/etc/fleet-core/deploy.env, written by user-data.yaml):
#   HUB_IMAGE            <acct>.dkr.ecr.<region>.amazonaws.com/fleet/ccquota:<tag>    (required)
#   MANAGED_NODE_IMAGE   <acct>.dkr.ecr.<region>.amazonaws.com/fleet/managed-node@sha256:…
#                        (required for user pods; unset = the hub alone, WORKERS=0)
#   ACME_EMAIL           Let's Encrypt's contact                                      (required)
#   HUB_HOST             core.tokenman.io
#   PUBLIC_ORIGIN        the hub's public URL (CCQUOTA_*PUBLIC_URL), default https://$HUB_HOST;
#                        another name's when the hub took over another hub's address
#   EDGE_TRUSTED_IPS     CIDRs whose X-Forwarded-* traefik keeps (a reverse proxy in
#                        front, e.g. the Shenzhen ingress' egress address as a /32);
#                        unset = traefik trusts nobody's
#   PROXY_PROTOCOL_IPS   CIDRs that send a PROXY protocol header before TLS (an accelerator
#                        such as Aliyun GA with ProxyProtocol on); unset = none
#   EXTRA_HOSTS          more names served by the same hub, space-separated, each in
#                        the certificate extra-tls (e.g. HUB_HOST=tokenman.io
#                        EXTRA_HOSTS="www.tokenman.io core.tokenman.io": the apex
#                        is the address, the old one keeps answering nodes)
#   ORIGIN_HOSTS         names that reach the box directly, never through a CDN in front
#                        (deploy/aws/cloudfront): one more Ingress to the hub with its
#                        OWN certificate (origin-tls), so adding one never re-issues
#                        the live names' certificates. The release train dials one
#                        (FLEET_HUB_URL_AWS=https://origin.tokenman.io): its publish
#                        holds up to 8 min, past CloudFront's 120 s. Each name must
#                        also be in CCQUOTA_PUBLIC_HOSTS (site.env), or the hub's
#                        preview gate answers 421 there. Unset = none
#   GA_CERT_HOSTS        names the mainland L7 accelerator terminates TLS for
#                        (deploy/aws/cloudfront/README.md «Mainland TLS»), space-separated:
#                        a certificate ga-tls of its own and the CronJob ga-cert-sync that
#                        uploads it to Alibaba Cloud and points GA_LISTENER_ID at it (its
#                        access key: Secret fleet-hub/aliyun-ga-certsync). Unset = none
#   GA_LISTENER_ID       that accelerator's HTTPS listener; unset = upload only
#   AWS_REGION           us-west-2
#   STORAGE_CLASS        local-path (k3s') · gp3 (EBS CSI, needs the instance role — README)
#   LETSENCRYPT_SERVER   prod · staging
#   K3S_CHANNEL          stable          INSTALL_K3S_VERSION pins one instead
#   CERT_MANAGER_VERSION v1.16.3
#   CLUSTER_NAME         aws-k3s (the name fleet-ops and the hub's fleet.clusters say)
#   OPS_FOLLOW           1 (default): every apply re-renders fleet-ops on MANAGED_NODE_IMAGE
#                        (claude-fleet#5810); 0 leaves it on the image it has
#   CREDGATE_REMOTE      0 (default): the hub keeps its embedded credential gateway core,
#                        byte for byte as before. 1: overlays/aws-k3s-credgate-remote — the
#                        hub and fleet-credproxy call the core (deploy/k8s/credgate, applied
#                        by a person beforehand). Written ONLY by the cutover window's step 4
#                        and taken back only by R2 step 5 (docs/dev/CREDGATE-CUTOVER.md B).
#                        With it on, an apply: checks the core, its Secrets / CA, its id and
#                        that the proxy's namespace reaches it — BEFORE any Secret is written;
#                        moves the core onto HUB_IMAGE when it is on another one; writes the
#                        hub's env as Secret ccquota-site-env-remote (no vault / pass /
#                        relay-signing key — ccquota-site-env and ccquota-fleet-cred-key are
#                        left as they are, for R2); applies the hub first and the proxy only
#                        once the hub's push to the core reads ok. The switch itself (the live
#                        hub not on the core yet) and the window refuse on a failed check or
#                        push; once the hub is on the core an ordinary release only WARNS on
#                        them, so a release that fixes the core or the push still goes out.
#                        Back to 0 = back to embedded
#   CREDGATE_ENTRY_HOST  the core's own public name for a credential proxy outside this
#                        cluster (the mainland one, overlays/ack-sz-cn): deploy/k8s/credgate/entry
#                        — its certificate, the four proxy routes (POST only), a rate limit and
#                        a body cap in traefik, TLS on to the core. Unset = nothing rendered,
#                        byte for byte; `none` = no outside proxy. CREDGATE_REMOTE=1 needs it
#                        set (a host or none), and with a host its certificate Ready. Unset or
#                        none again: the next apply deletes the entry's objects
#   CREDGATE_SVC_ALLOW_NONE  1: this hub has no service traffic — the service check (svc-check)
#                        passes when it asks no service (--allow-none); unset, a check that
#                        asked nobody fails (it would let a switch through unasked)
#   CREDGATE_PROXY_HOLD  1: a remote apply stops after the hub (its push ok) and leaves the proxy
#                        where it is — the window's step 4, checked before step 5 moves the proxy
#   CREDGATE_WINDOW      /etc/fleet-core/credgate-window: while this file exists every apply
#                        refuses (the cutover window's freeze — a train's deploy, a template
#                        move, a rollback); so does an apply that finds the hub scaled to 0.
#                        The window's own applies say CREDGATE_WINDOW_APPLY=1 — read from the
#                        caller's environment only, never from deploy.env (so is
#                        CREDGATE_PROXY_HOLD). A refusal exits 75 (fleet-hub-aws-deploy.sh:
#                        «frozen, nothing deployed», no rollback)
#   USER_POD_REQUESTS    cpu=50m,memory=512Mi       USER_POD_LIMITS  disk=20Gi
#                        (measured idle use, claude-fleet#5793 — README «Cost»)
#   USER_POD_RUNTIME     image (default: a pod's runtime is its image's, moved by a pod
#                        roll) | sidecar (its updater sidecar moves it in place; the next
#                        roll-user-pod lays each existing pod out again — MANAGED-LINUX.md
#                        «User pods»)
#   SECRETS_DIR          /etc/fleet-core/secrets (0700; generated keys land here — back it up)
#   DB_URL_SSM_PARAM     an SSM SecureString holding the Postgres URL, read with the
#                        instance role when SECRETS_DIR/db-url is missing (e.g. /fleet-core/db-url)
#   SITE_ENV_SSM_PARAM   likewise for SECRETS_DIR/site.env (optional)
set -euo pipefail

FLEET_CORE_CONF=${FLEET_CORE_CONF:-/etc/fleet-core/deploy.env}
# the cutover window's own words come from the caller's environment only — a
# line left in deploy.env must never turn the freeze off for every later apply
_cg_window_apply=${CREDGATE_WINDOW_APPLY:-0} _cg_proxy_hold=${CREDGATE_PROXY_HOLD:-0}
# shellcheck disable=SC1090
[ -f "$FLEET_CORE_CONF" ] && . "$FLEET_CORE_CONF"
CREDGATE_WINDOW_APPLY=$_cg_window_apply CREDGATE_PROXY_HOLD=$_cg_proxy_hold

here=$(cd "$(dirname "$0")" && pwd)
REPO_DIR=${REPO_DIR:-$(cd "$here/../../.." && pwd)}
OVERLAY=$REPO_DIR/deploy/k8s/overlays/aws-k3s
HUB_HOST=${HUB_HOST:-core.tokenman.io}
EXTRA_HOSTS=${EXTRA_HOSTS:-}
ORIGIN_HOSTS=${ORIGIN_HOSTS:-}
GA_CERT_HOSTS=${GA_CERT_HOSTS:-}
GA_LISTENER_ID=${GA_LISTENER_ID:-}
EDGE_TRUSTED_IPS=${EDGE_TRUSTED_IPS:-}
PROXY_PROTOCOL_IPS=${PROXY_PROTOCOL_IPS:-}
AWS_REGION=${AWS_REGION:-us-west-2}
STORAGE_CLASS=${STORAGE_CLASS:-local-path}
LETSENCRYPT_SERVER=${LETSENCRYPT_SERVER:-prod}
K3S_CHANNEL=${K3S_CHANNEL:-stable}
CERT_MANAGER_VERSION=${CERT_MANAGER_VERSION:-v1.16.3}
CLUSTER_NAME=${CLUSTER_NAME:-aws-k3s}
USER_POD_REQUESTS=${USER_POD_REQUESTS:-cpu=50m,memory=512Mi}
USER_POD_LIMITS=${USER_POD_LIMITS:-disk=20Gi}
USER_POD_RUNTIME=${USER_POD_RUNTIME:-image}
SECRETS_DIR=${SECRETS_DIR:-/etc/fleet-core/secrets}
MANAGED_NODE_IMAGE=${MANAGED_NODE_IMAGE:-}
WORKERS=${WORKERS:-$([ -n "$MANAGED_NODE_IMAGE" ] && echo 1 || echo 0)}
CREDGATE_REMOTE=${CREDGATE_REMOTE:-0}
CREDGATE_ENTRY_HOST=${CREDGATE_ENTRY_HOST:-}
CREDGATE_WINDOW=${CREDGATE_WINDOW:-/etc/fleet-core/credgate-window}
# the keys a remote hub must not hold, each also as its _FILE twin
# (deploy/k8s/credgate/README.md «从 hub 上拿掉»)
CREDGATE_CORE_KEYS='CCQUOTA_FLEET_(CRED_KEY|CRED_KMS_KEY_ID|SESSION_CRED_KEY|SESSION_CRED_KEY_PREV|RELAY_SIGN_KEY|RELAY_SIGN_KEY_PREV)(_FILE)?'
# the core as the hub and the proxy reach it, and the id their claims name
CREDGATE_SVC=ccquota-credgate.fleet-hub.svc
CREDGATE_ID=credgate
# 1 = this apply is the switch (or the window): every check refuses; 0 = the switch
# is done (CREDGATE_SWITCHED is there) and this is an ordinary release — a check only
# warns, so a release that fixes the core or the hub's push still goes out (credgate_check)
CREDGATE_HARD=1
# written by the first apply that got the hub's push ok AND the proxy onto the core;
# removed by an apply with the switch at 0 (R1 / R2) — the one word for «switched»
CREDGATE_SWITCHED=ccquota-credgate-switched

say() { printf '[fleet-core] %s\n' "$*" >&2; }
die() { say "ERROR: $*"; exit 1; }
# the window's freeze refuses with its own code: fleet-hub-aws-deploy.sh says
# «frozen, nothing deployed» for it instead of rolling back
frozen() { say "FROZEN: $*"; exit 75; }
# k3s' own kubectl on the box; a plain kubectl elsewhere (`render` on a laptop)
k() { if command -v k3s >/dev/null 2>&1; then k3s kubectl "$@"; else kubectl "$@"; fi; }

need_settings() {
  [ -n "${HUB_IMAGE:-}" ] || die "HUB_IMAGE is not set (the hub image in ECR)"
  [ -n "${ACME_EMAIL:-}" ] || die "ACME_EMAIL is not set (Let's Encrypt's contact)"
  [ "$WORKERS" = 0 ] || [ -n "$MANAGED_NODE_IMAGE" ] || die "WORKERS=1 needs MANAGED_NODE_IMAGE"
  case $MANAGED_NODE_IMAGE in ''|*@sha256:*) ;; *) die "MANAGED_NODE_IMAGE must be pinned by digest (…@sha256:…)" ;; esac
  case $USER_POD_RUNTIME in image|sidecar) ;; *) die "USER_POD_RUNTIME is image or sidecar, not '$USER_POD_RUNTIME'" ;; esac
  case $STORAGE_CLASS in local-path|gp3) ;; *) die "STORAGE_CLASS is local-path or gp3, not $STORAGE_CLASS" ;; esac
  case $CREDGATE_REMOTE in 0|1) ;; *) die "CREDGATE_REMOTE is 0 or 1, not '$CREDGATE_REMOTE'" ;; esac
  case $CREDGATE_ENTRY_HOST in *[!A-Za-z0-9.-]*) die "CREDGATE_ENTRY_HOST is a host name or none, not '$CREDGATE_ENTRY_HOST'" ;; esac
  if [ "$CREDGATE_REMOTE" = 1 ] && [ -z "$CREDGATE_ENTRY_HOST" ]; then
    die "CREDGATE_REMOTE=1 needs CREDGATE_ENTRY_HOST: the core's public name for a credential proxy outside this cluster, or none (deploy/k8s/credgate/README.md «对外入口»)"
  fi
  [ -f "$OVERLAY/kustomization.yaml" ] || die "no overlay at $OVERLAY (REPO_DIR=$REPO_DIR)"
}

ecr_registry() { printf '%s' "${HUB_IMAGE%%/*}"; }

# ── 0. the host: a networkd restart costs the pods nothing, upgrades restart nothing ──
# 2026-11-13 06:17Z (task N9GH): unattended-upgrades installed libc6 and
# needrestart restarted systemd-networkd. A (re)started — or reloaded —
# networkd deletes the box's DHCP address and adds it back ~20 ms later
# (measured with `ip monitor` on the box), and deleting an address makes the
# kernel's MASQUERADE forget the NAT state of every connection that left
# through it: flannel masquerades pod traffic, so the hub pods' open
# connections to RDS went silent (new ones worked) and the hub was down 16
# minutes. What makes that a no-op:
#   - pod egress SNAT (fleet-pod-snat.service): an nftables nat chain that
#     runs before flannel's and SNATs pod traffic leaving the main interface
#     to the box's private address. SNAT state is not dropped when the address
#     flaps, so open connections live through any networkd restart; the
#     address is the same one MASQUERADE picked, so nothing else changes;
#   - a .network that matches the pod network's links FIRST (05- sorts before
#     netplan's 10-) and says Unmanaged=yes: networkd never configures them;
#   - networkd.conf: ManageForeignRoutes / ...RoutingPolicyRules = no — a
#     (re)started networkd no longer deletes the routes flannel / k3s made;
#   - needrestart in list-only mode: an upgrade lists the services on old
#     libraries in the log, restarts none of them; the box is restarted by a
#     person, in a window (deploy/aws/README.md «Box maintenance»).
# HOST_ROOT (default /) writes the same files under another root — the drill
# (BREAK-IT box-networkd-cni) — and then reloads nothing.
HOST_ROOT=${HOST_ROOT:-/}

# host_file <path> <mode> <content>: write when different; prints the path when it changed
host_file() {
  local f=${HOST_ROOT%/}$1 mode=$2 body=$3
  if [ -f "$f" ] && [ "$(cat "$f")" = "$body" ]; then return 0; fi
  mkdir -p "$(dirname "$f")"
  printf '%s\n' "$body" > "$f.tmp.$$" && chmod "$mode" "$f.tmp.$$" && mv -f "$f.tmp.$$" "$f"
  echo "$1"
}

# pod_snat_script: /usr/local/sbin/fleet-pod-snat.sh — load (or reload) the
# nftables table fleet_pod_snat: pod traffic (POD_CIDR, k3s' default pod network)
# leaving the default route's interface for anywhere but the pod and service
# networks is SNATed to that interface's address, at a priority ahead of
# flannel's MASQUERADE (srcnat - 10: the first nat chain to decide wins).
pod_snat_script() {
  cat <<'SH'
#!/usr/bin/env bash
# Written by deploy/aws/k3s-box/bootstrap.sh (task N9GH). Idempotent.
set -euo pipefail
POD_CIDR=${POD_CIDR:-10.42.0.0/16}   # oss-ok: k3s default
SVC_CIDR=${SVC_CIDR:-10.43.0.0/16}   # oss-ok: k3s default
dev=$(ip -4 route show default | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')
addr=$(ip -4 -o addr show dev "${dev:-none}" scope global 2>/dev/null | awk '{ split($4, a, "/"); print a[1]; exit }')
if [ -z "$dev" ] || [ -z "$addr" ]; then
  echo "fleet-pod-snat: no default route / address yet" >&2
  exit 1
fi
nft -f - <<NFT
table ip fleet_pod_snat
delete table ip fleet_pod_snat
table ip fleet_pod_snat {
  chain postrouting {
    type nat hook postrouting priority srcnat - 10; policy accept;
    oifname "$dev" ip saddr $POD_CIDR ip daddr != { $POD_CIDR, $SVC_CIDR } snat to $addr fully-random
  }
}
NFT
echo "fleet-pod-snat: $POD_CIDR via $dev -> $addr"
SH
}

harden_host() {
  local changed
  changed=$(
    host_file /etc/systemd/network/05-fleet-cni-unmanaged.network 0644 "# Written by deploy/aws/k3s-box/bootstrap.sh (task N9GH): the pod network is
# k3s' and flannel's. networkd must never configure, re-address or flush it.
[Match]
Name=cni0 flannel* veth* kube-* cali* tunl* vxlan*

[Link]
Unmanaged=yes"
    host_file /etc/systemd/networkd.conf.d/50-fleet-foreign-routes.conf 0644 "# Written by deploy/aws/k3s-box/bootstrap.sh (task N9GH): a (re)started
# networkd leaves the routes and rules it did not make (flannel's, k3s') alone.
[Network]
ManageForeignRoutes=no
ManageForeignRoutingPolicyRules=no"
    host_file /etc/needrestart/conf.d/50-fleet-list-only.conf 0644 "# Written by deploy/aws/k3s-box/bootstrap.sh (task N9GH): an upgrade lists the
# services still on old libraries; it restarts none. A person restarts the box in
# a maintenance window (deploy/aws/README.md «Box maintenance»).
\$nrconf{restart} = 'l';
\$nrconf{kernelhints} = -1;"
    host_file /etc/apt/apt.conf.d/52fleet-unattended 0644 "// Written by deploy/aws/k3s-box/bootstrap.sh (task N9GH): security updates
// still install by themselves; the box never reboots by itself.
Unattended-Upgrade::Automatic-Reboot \"false\";"
    host_file /usr/local/sbin/fleet-pod-snat.sh 0755 "$(pod_snat_script)"
    host_file /etc/systemd/system/fleet-pod-snat.service 0644 "# Written by deploy/aws/k3s-box/bootstrap.sh (task N9GH): pod egress SNAT,
# so a networkd restart (which flaps the DHCP address) does not make
# MASQUERADE forget the pods' open connections.
[Unit]
Description=fleet: SNAT pod egress (survives a networkd restart)
Wants=network-online.target
After=network-online.target
Before=k3s.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/fleet-pod-snat.sh
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target"
  )
  if [ -z "$changed" ]; then
    say "host: networkd and needrestart already hardened"
    return 0
  fi
  say "host: wrote $(printf '%s' "$changed" | tr '\n' ' ')"
  [ "$HOST_ROOT" = / ] || return 0
  # The SNAT goes in now: adding a nat chain touches no connection already
  # open (they keep the MASQUERADE they started with until they end — a
  # rolling restart of the hub moves them over, README «Box maintenance»).
  systemctl daemon-reload
  systemctl enable --quiet fleet-pod-snat.service
  systemctl restart fleet-pod-snat.service && say "host: pod egress SNAT on ($(nft list chain ip fleet_pod_snat postrouting 2>/dev/null | grep -o 'snat to [0-9.]*'))"
  # networkd itself is not reloaded here: it reads its files at its next
  # start, and reloading it flaps the address — the planned reboot applies
  # them (README «Box maintenance»).
  if systemctl is-active --quiet systemd-networkd; then
    say "host: the networkd half applies at the next reboot (README «Box maintenance»)"
  fi
  if [ -f /var/run/reboot-required ]; then
    say "host: a reboot is pending ($(tr '\n' ' ' < /var/run/reboot-required.pkgs 2>/dev/null)) — do it in a window: README «Box maintenance»"
  fi
}

# ── 1. k3s ──────────────────────────────────────────────────────────────────
install_k3s() {
  if command -v k3s >/dev/null 2>&1 && systemctl is-active --quiet k3s; then
    say "k3s: already running ($(k3s --version | head -1))"
  else
    say "k3s: installing (${INSTALL_K3S_VERSION:-channel $K3S_CHANNEL})"
    # traefik, servicelb, local-path, metrics-server and the network-policy
    # controller are k3s' defaults and all used here
    curl -sfL https://get.k3s.io \
      | INSTALL_K3S_CHANNEL="$K3S_CHANNEL" INSTALL_K3S_VERSION="${INSTALL_K3S_VERSION:-}" \
        sh -s - server --write-kubeconfig-mode 0600
  fi
  for _ in $(seq 1 60); do
    if k get nodes 2>/dev/null | grep -q ' Ready '; then return 0; fi
    sleep 5
  done
  die "k3s: the node never became Ready"
}

# ── 2. the ECR pull secret (refreshed every 6 h: an ECR token lives 12 h) ────
install_awscli() {
  command -v aws >/dev/null 2>&1 && return 0
  say "awscli: installing"
  apt-get update -qq && apt-get install -y -qq unzip curl >/dev/null
  local arch tmp
  arch=$(uname -m)
  tmp=$(mktemp -d)
  curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-$arch.zip" -o "$tmp/aws.zip"
  unzip -q "$tmp/aws.zip" -d "$tmp"
  "$tmp/aws/install" --update >/dev/null
  rm -rf "$tmp"
}

install_ecr_refresh() {
  install -d -m 0755 /usr/local/sbin
  cat > /usr/local/sbin/fleet-ecr-pull.sh <<EOF
#!/usr/bin/env bash
# Written by deploy/aws/k3s-box/bootstrap.sh: Secret ecr-pull in fleet-hub and
# fleet-workers from the instance role's ECR token (never an argv, never a log).
set -euo pipefail
umask 077
d=\$(mktemp -d); trap 'rm -rf "\$d"' EXIT
tok=\$(aws ecr get-login-password --region "$AWS_REGION")
auth=\$(printf 'AWS:%s' "\$tok" | base64 -w0)
printf '{"auths":{"%s":{"auth":"%s"}}}' "$(ecr_registry)" "\$auth" > "\$d/config.json"
for ns in fleet-hub fleet-workers; do
  k3s kubectl get ns "\$ns" >/dev/null 2>&1 || continue
  k3s kubectl -n "\$ns" create secret generic ecr-pull --type=kubernetes.io/dockerconfigjson \\
    --from-file=.dockerconfigjson="\$d/config.json" --dry-run=client -o yaml | k3s kubectl apply -f - >/dev/null
done
EOF
  chmod 0700 /usr/local/sbin/fleet-ecr-pull.sh
  cat > /etc/systemd/system/fleet-ecr-pull.service <<'EOF'
[Unit]
Description=fleet: refresh the ECR pull secret
After=k3s.service
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/fleet-ecr-pull.sh
EOF
  cat > /etc/systemd/system/fleet-ecr-pull.timer <<'EOF'
[Unit]
Description=fleet: refresh the ECR pull secret every 6 hours
[Timer]
OnBootSec=2min
OnUnitActiveSec=6h
[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now fleet-ecr-pull.timer >/dev/null
}

# ── 3. cert-manager (and the EBS CSI driver, for gp3) through k3s' helm controller
install_charts() {
  say "cert-manager: $CERT_MANAGER_VERSION"
  k apply -f - >/dev/null <<EOF
apiVersion: helm.cattle.io/v1
kind: HelmChart
metadata: {name: cert-manager, namespace: kube-system}
spec:
  repo: https://charts.jetstack.io
  chart: cert-manager
  version: $CERT_MANAGER_VERSION
  targetNamespace: cert-manager
  createNamespace: true
  valuesContent: |-
    crds:
      enabled: true
EOF
  if [ "$STORAGE_CLASS" = gp3 ]; then
    say "aws-ebs-csi-driver + StorageClass gp3"
    k apply -f - >/dev/null <<'EOF'
apiVersion: helm.cattle.io/v1
kind: HelmChart
metadata: {name: aws-ebs-csi-driver, namespace: kube-system}
spec:
  repo: https://kubernetes-sigs.github.io/aws-ebs-csi-driver
  chart: aws-ebs-csi-driver
  targetNamespace: kube-system
---
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata: {name: gp3}
provisioner: ebs.csi.aws.com
parameters: {type: gp3, encrypted: "true"}
volumeBindingMode: WaitForFirstConsumer
allowVolumeExpansion: true
reclaimPolicy: Delete
EOF
  fi
  for _ in $(seq 1 60); do
    if k get crd clusterissuers.cert-manager.io >/dev/null 2>&1 \
      && k -n cert-manager rollout status deploy/cert-manager-webhook --timeout=5s >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  die "cert-manager never came up (k -n kube-system logs job/helm-install-cert-manager)"
}

# ── 4. the Secrets: generated once into SECRETS_DIR, applied every run ────────
gen() { # gen <file> <command…>: make the file once, 0600
  local f=$SECRETS_DIR/$1; shift
  [ -s "$f" ] && return 0
  say "secret: generating $(basename "$f")"
  # no trailing newline: a Secret made --from-file keeps it, and the hub would
  # read it as part of the token (every Bearer then 401s)
  ( umask 077; v=$("$@") && printf '%s' "$v" > "$f.tmp" ) && mv "$f.tmp" "$f"
}

from_ssm() { # from_ssm <file> <param>: the file once, from SSM Parameter Store
  local f=$SECRETS_DIR/$1
  if [ -s "$f" ] || [ -z "$2" ]; then return 0; fi
  say "secret: $1 from SSM $2"
  ( umask 077; v=$(aws ssm get-parameter --region "$AWS_REGION" --with-decryption --name "$2" \
      --query Parameter.Value --output text) && printf '%s' "$v" > "$f.tmp" ) && mv "$f.tmp" "$f"
}

ensure_secrets() {
  install -d -m 0700 "$SECRETS_DIR"
  # an earlier bootstrap wrote these with a trailing newline: trim it in place
  local f
  for f in viewer-token replica-token credproxy-token session-cred-key cred-key db-url; do
    if [ -s "$SECRETS_DIR/$f" ] && [ "$(tail -c1 "$SECRETS_DIR/$f" | od -An -c | tr -d ' ')" = '\n' ]; then
      ( umask 077; v=$(cat "$SECRETS_DIR/$f") && printf '%s' "$v" > "$SECRETS_DIR/$f.tmp" ) && mv "$SECRETS_DIR/$f.tmp" "$SECRETS_DIR/$f"
    fi
  done
  from_ssm db-url "${DB_URL_SSM_PARAM:-}"
  from_ssm site.env "${SITE_ENV_SSM_PARAM:-}"
  [ -s "$SECRETS_DIR/db-url" ] || die "no $SECRETS_DIR/db-url — the RDS Postgres URL (README «Secrets»)"
  gen viewer-token openssl rand -hex 24
  gen replica-token openssl rand -hex 24
  gen credproxy-token openssl rand -hex 24
  gen session-cred-key openssl rand -base64 32
  gen cred-key openssl rand -base64 32
  gen account-key openssl genpkey -algorithm ed25519
  local t
  for t in ssh-ca ssh-host-ca; do
    if [ ! -s "$SECRETS_DIR/$t" ]; then
      say "secret: generating $t"
      ssh-keygen -q -t ed25519 -N '' -C "fleet-$t" -f "$SECRETS_DIR/$t" && chmod 0600 "$SECRETS_DIR/$t"
    fi
  done
  k apply -f "$OVERLAY/namespaces.yaml" >/dev/null
  sec() { # sec <ns> <name> <args…>
    local ns=$1 name=$2; shift 2
    k -n "$ns" create secret generic "$name" "$@" --dry-run=client -o yaml | k apply -f - >/dev/null
  }
  local S=$SECRETS_DIR
  sec fleet-hub ccquota --from-file=viewer-token="$S/viewer-token"
  sec fleet-hub ccquota-db --from-file=db-url="$S/db-url" --from-file=replica-token="$S/replica-token"
  sec fleet-hub ccquota-ssh-ca --from-file=ca="$S/ssh-ca"
  sec fleet-hub ccquota-ssh-host-ca --from-file=ca="$S/ssh-host-ca"
  # remote (CREDGATE_REMOTE=1): the vault key is the core's — not written again;
  # the copy the cluster has stays for R2 (a person deletes it after the cutover)
  [ "$CREDGATE_REMOTE" = 1 ] || sec fleet-hub ccquota-fleet-cred-key --from-file=key="$S/cred-key"
  sec fleet-hub ccquota-account-key --from-file=key="$S/account-key"
  # every other CCQUOTA_* the hub reads: site.env (KEY=VALUE lines, yours) plus
  # the two the box generated
  local env=$S/.site-env.rendered
  if [ "$CREDGATE_REMOTE" = 1 ]; then
    # the remote hub reads ITS OWN Secret (components/credgate-remote): the vault,
    # pass and relay-signing keys live on the core only. ccquota-site-env — the
    # embedded template's — is never rewritten here, so an embedded pod (a refused
    # or half apply, R1 / R2) still finds every key it had.
    ( umask 077
      [ -f "$S/site.env" ] && grep -E '^[A-Z][A-Z0-9_]*=' "$S/site.env" | grep -vE "^$CREDGATE_CORE_KEYS=" || true
      printf 'CCQUOTA_FLEET_CREDPROXY_TOKEN=%s\n' "$(cat "$S/credproxy-token")"
    ) > "$env"
    sec fleet-hub ccquota-site-env-remote --from-env-file="$env"
  else
    ( umask 077
      [ -f "$S/site.env" ] && grep -E '^[A-Z][A-Z0-9_]*=' "$S/site.env"
      printf 'CCQUOTA_FLEET_CREDPROXY_TOKEN=%s\n' "$(cat "$S/credproxy-token")"
      printf 'CCQUOTA_FLEET_SESSION_CRED_KEY=%s\n' "$(cat "$S/session-cred-key")"
    ) > "$env"
    sec fleet-hub ccquota-site-env --from-env-file="$env"
  fi
  rm -f "$env"
  [ -f "$S/site.conf" ] && k -n fleet-hub create configmap ccquota-site --from-env-file="$S/site.conf" \
    --dry-run=client -o yaml | k apply -f - >/dev/null
  sec fleet-workers fleet-credproxy --from-file=credproxy-token="$S/credproxy-token"
  # optional, a hub that took over another one's state (task PNWW): its debug
  # key, its feedback GitHub App and its price table — each only when present
  [ -s "$S/debug-key" ] && sec fleet-hub ccquota-debug-key --from-file=debug-key="$S/debug-key"
  if [ -d "$S/feedback-github" ]; then
    sec fleet-hub ccquota-feedback-github --from-file="$S/feedback-github"
  fi
  if [ -s "$S/pricing.json" ]; then
    k -n fleet-hub create configmap ccquota-pricing --from-file=pricing.json="$S/pricing.json" \
      --dry-run=client -o yaml | k apply -f - >/dev/null
  fi
  return 0
}

# ── 5. the overlay ──────────────────────────────────────────────────────────
render() {
  local issuer=https://acme-v02.api.letsencrypt.org/directory
  [ "$LETSENCRYPT_SERVER" = staging ] && issuer=https://acme-staging-v02.api.letsencrypt.org/directory
  local tree
  tree=$(mktemp -d)
  # the overlay reaches ../../base and friends: copy deploy/k8s whole
  cp -R "$REPO_DIR/deploy/k8s" "$tree/k8s"
  if [ "$WORKERS" = 0 ]; then
    sed -i.bak '/^  - workers$/d' "$tree/k8s/overlays/aws-k3s/kustomization.yaml"
  fi
  k kustomize "$tree/k8s/overlays/$(render_overlay)" \
    | sed -e "s#ecr.invalid/fleet/ccquota:set-by-deploy#$HUB_IMAGE#g" \
          -e "s#ecr.invalid/fleet/managed-node:set-by-deploy#${MANAGED_NODE_IMAGE:-ecr.invalid/fleet/managed-node:set-by-deploy}#g" \
          -e "s#acme@example.invalid#$ACME_EMAIL#g" \
          -e "s#https://acme-v02.api.letsencrypt.org/directory#$issuer#g" \
          -e "s#https://core\.tokenman\.io#${PUBLIC_ORIGIN:-https://$HUB_HOST}#g" \
          -e "s#core\.tokenman\.io#$HUB_HOST#g" \
    | edge_trust
  credgate_entry "$tree"
  rm -rf "$tree"
  extra_ingress
  origin_ingress
  credproxy_ingress
  ga_cert_sync
}

# render_overlay: the overlay directory bootstrap renders (CREDGATE_REMOTE)
render_overlay() {
  case $CREDGATE_REMOTE in
    0) echo aws-k3s ;;
    1) echo aws-k3s-credgate-remote ;;
    *) die "CREDGATE_REMOTE is 0 or 1, not $CREDGATE_REMOTE" ;;
  esac
}

# credgate_entry <tree>: the core's public entry (deploy/k8s/credgate/entry) when
# CREDGATE_ENTRY_HOST names a host — rendered whatever CREDGATE_REMOTE says, so
# its certificate is issued before the switch needs it. Unset or none: nothing.
credgate_entry() {
  case $CREDGATE_ENTRY_HOST in ''|none) return 0 ;; esac
  printf -- '---\n'
  k kustomize "$1/k8s/credgate/entry" | sed -e "s#credgate\.example\.invalid#$CREDGATE_ENTRY_HOST#g"
}

# credgate_entry_prune: CREDGATE_ENTRY_HOST unset or none again — the entry's
# objects an earlier apply made (label app.kubernetes.io/part-of=
# ccquota-credgate-entry) and its certificate's Secret go. None there (every box
# that never set it): one read, nothing else.
credgate_entry_prune() {
  case $CREDGATE_ENTRY_HOST in ''|none) ;; *) return 0 ;; esac
  local objs="" kind got
  # one kind at a time: a kind this cluster lacks (a CRD not installed) is that
  # kind only — never a silent «nothing to prune» for the rest (#5923 review 1)
  for kind in ingressroutes.traefik.io middlewares.traefik.io serverstransports.traefik.io certificates.cert-manager.io networkpolicies; do
    if got=$(k -n fleet-hub get "$kind" -l app.kubernetes.io/part-of=ccquota-credgate-entry -o name 2>/dev/null); then
      objs="$objs${got:+ $got}"
    else
      say "WARN: credgate: could not list $kind to prune the public entry (no such kind here?)"
    fi
  done
  # shellcheck disable=SC2086  # word-split on purpose: one line, single spaces
  objs=$(echo $objs)
  [ -n "$objs" ] || return 0
  say "credgate: CREDGATE_ENTRY_HOST is ${CREDGATE_ENTRY_HOST:-unset} — removing the core's public entry:" $objs
  # shellcheck disable=SC2086  # resource/name words
  k -n fleet-hub delete $objs >/dev/null
  k -n fleet-hub delete secret ccquota-credgate-entry-tls --ignore-not-found >/dev/null
}

# credgate_hold: the cutover window's freeze (docs/dev/CREDGATE-CUTOVER.md B).
# While $CREDGATE_WINDOW exists, or the hub is scaled to 0 (the window's steps
# 1-4: its database is being rewritten), an apply would bring the hub back up
# mid-window on whatever env the render says — so it refuses, whatever
# CREDGATE_REMOTE is, before a Secret or an object is written. The window's own
# applies (and R1 / R2) say CREDGATE_WINDOW_APPLY=1.
credgate_hold() {
  [ "${CREDGATE_WINDOW_APPLY:-0}" = 1 ] && return 0
  if [ -e "$CREDGATE_WINDOW" ]; then
    frozen "a credential gateway cutover window is open ($CREDGATE_WINDOW) — nothing applied (docs/dev/CREDGATE-CUTOVER.md B «冻结»)"
  fi
  local r
  r=$(k -n fleet-hub get deploy ccquota-hub -o jsonpath='{.spec.replicas}' 2>/dev/null) || r=""
  if [ "$r" = 0 ]; then
    frozen "the hub is scaled to 0 (a cutover window, or a person's stop) — an apply would start it again; nothing applied (CREDGATE_WINDOW_APPLY=1 is the window's own)"
  fi
  return 0
}

# credgate_check (CREDGATE_REMOTE=1), BEFORE ensure_secrets writes anything: the
# core a person applied (deploy/k8s/credgate) is Ready with every Secret and CA
# the remote wiring names; its certificate verifies against the CA the hub and
# the proxy will mount; it answers the hub's and the proxy's keys with the id
# their claims name (credgate); the proxy's namespace reaches it (its
# NetworkPolicy); and the public entry's certificate is Ready. Anything off
# refuses the apply naming it, with nothing changed.
credgate_check() {
  [ "$CREDGATE_REMOTE" = 1 ] || return 0
  local miss="" o
  for o in deploy/ccquota-credgate svc/ccquota-credgate secret/ccquota-credgate-hub configmap/ccquota-credgate-ca; do
    k -n fleet-hub get "$o" >/dev/null 2>&1 || miss="$miss fleet-hub/$o"
  done
  if [ "$WORKERS" = 1 ]; then
    for o in secret/ccquota-credgate-credproxy configmap/ccquota-credgate-ca; do
      k -n fleet-workers get "$o" >/dev/null 2>&1 || miss="$miss fleet-workers/$o"
    done
  fi
  [ -z "$miss" ] || die "CREDGATE_REMOTE=1 but missing:$miss — nothing changed (deploy/k8s/credgate/README.md)"
  # hard unless the switch is DONE: the marker only a complete hard pass writes
  # (credgate_switched) — never the live hub's own env, which a failed switch has
  # already rolled out and put_back keeps (#5923 review 1); the window: always hard
  CREDGATE_HARD=1
  if [ "${CREDGATE_WINDOW_APPLY:-0}" != 1 ] && k -n fleet-hub get configmap "$CREDGATE_SWITCHED" >/dev/null 2>&1; then
    CREDGATE_HARD=0
  fi
  local d ip ns id pod rc=0
  [ "$(k -n fleet-hub get deploy ccquota-credgate -o jsonpath='{.status.readyReplicas}')" = 1 ] \
    || { say "credgate: the core is not Ready"; rc=1; }
  d=$(mktemp -d); chmod 700 "$d"
  ip=$(k -n fleet-hub get svc ccquota-credgate -o jsonpath='{.spec.clusterIP}')
  for ns in fleet-hub $([ "$WORKERS" = 1 ] && echo fleet-workers); do
    k -n "$ns" get configmap ccquota-credgate-ca -o jsonpath='{.data.ca\.crt}' > "$d/ca-$ns.crt"
    curl -fsS -o /dev/null --max-time 10 --cacert "$d/ca-$ns.crt" --resolve "$CREDGATE_SVC:443:$ip" "https://$CREDGATE_SVC/healthz" \
      || { say "credgate: the core's certificate does not verify against $ns/ccquota-credgate-ca"; rc=1; }
  done
  # the id: /version names it only to a key the core knows (the key goes in a
  # 0600 header file, never an argument)
  credgate_id() { # credgate_id <ns> <secret>
    ( umask 077; printf 'Authorization: Bearer %s\n' "$(k -n "$1" get secret "$2" -o jsonpath='{.data.core-key}' | base64 -d)" > "$d/h" )
    curl -fsS --max-time 10 --cacert "$d/ca-fleet-hub.crt" --resolve "$CREDGATE_SVC:443:$ip" -H @"$d/h" "https://$CREDGATE_SVC/version" \
      | sed -n 's/.*"id":"\([^"]*\)".*/\1/p'
    rm -f "$d/h"
  }
  id=$(credgate_id fleet-hub ccquota-credgate-hub) || id=""
  [ "$id" = "$CREDGATE_ID" ] || { say "credgate: the hub's key reads core id '${id:-none}', its claims name '$CREDGATE_ID' (the core's CCQUOTA_CREDGATE_ID)"; rc=1; }
  if [ "$WORKERS" = 1 ]; then
    id=$(credgate_id fleet-workers ccquota-credgate-credproxy) || id=""
    [ "$id" = "$CREDGATE_ID" ] || { say "credgate: the proxy's key reads core id '${id:-none}', its claims name '$CREDGATE_ID'"; rc=1; }
    # the proxy's namespace reaches the core (its NetworkPolicy); the certificate
    # is the host's check above — the running proxy does not mount the CA yet
    # one READY proxy pod (a rolling or crashed one says nothing about the policy)
    pod=$(k -n fleet-workers get pods -l app=ccquota-credproxy \
      -o jsonpath='{range .items[?(@.status.containerStatuses[0].ready==true)]}{.metadata.name}{"\n"}{end}' 2>/dev/null | head -1)
    if [ -z "$pod" ]; then
      say "credgate: no ready fleet-credproxy pod to reach the core from"; rc=1
    else
      k -n fleet-workers exec "$pod" -c credproxy -- \
        wget -q -T 5 --no-check-certificate -O - "https://$CREDGATE_SVC/healthz" 2>/dev/null | grep -q '"ok":true' \
        || { say "credgate: fleet-workers/$pod cannot reach https://$CREDGATE_SVC (the core's NetworkPolicy?)"; rc=1; }
    fi
  fi
  rm -rf "$d"
  case $CREDGATE_ENTRY_HOST in
    none) ;;
    *) [ "$(k -n fleet-hub get certificate ccquota-credgate-entry -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ] \
         || { say "credgate: the public entry's certificate (fleet-hub/ccquota-credgate-entry, $CREDGATE_ENTRY_HOST) is not Ready — apply with CREDGATE_ENTRY_HOST set and CREDGATE_REMOTE=0 first"; rc=1; } ;;
  esac
  if [ "$rc" != 0 ]; then
    [ "${CREDGATE_HARD:-1}" = 1 ] && die "CREDGATE_REMOTE=1 but the core is not ready to be called — nothing changed"
    say "WARN: credgate: the checks above failed — the hub is already on the core, so this release goes out anyway (a fix must be able to); the hub's alerts (credgate_push_*) and the core's log say more"
    return 0
  fi
  say "credgate: the core answers ($CREDGATE_ID), its CA verifies, the proxy's namespace reaches it"
}

# credgate_core_image (CREDGATE_REMOTE=1): the core on HUB_IMAGE before the hub
# (deploy/k8s/credgate/README.md «版本»: an older core than the hub has no stale
# hold, an older proxy answers credgate_stale with 403). Only when it is on
# another image: the core is one Recreate replica, so a move is a few seconds
# with no core — the hub answers 503 and retries, the proxy rides its cache
# (--stale). An unchanged HUB_IMAGE (a template move, a re-apply) moves nothing.
# Before ensure_secrets: a core that does not come back refuses the apply with
# no Secret rewritten.
credgate_core_image() {
  [ "$CREDGATE_REMOTE" = 1 ] || return 0
  local cur
  cur=$(k -n fleet-hub get deploy ccquota-credgate -o jsonpath='{.spec.template.spec.containers[?(@.name=="credgate")].image}')
  [ "$cur" = "$HUB_IMAGE" ] && { say "credgate: the core is on $HUB_IMAGE"; return 0; }
  say "credgate: the core $cur → $HUB_IMAGE"
  k -n fleet-hub set image deploy/ccquota-credgate credgate="$HUB_IMAGE" >/dev/null
  k -n fleet-hub rollout status deploy/ccquota-credgate --timeout=5m \
    || die "credgate: the core did not come up on $HUB_IMAGE — nothing else changed (kubectl -n fleet-hub rollout undo deploy/ccquota-credgate)"
}

# credgate_push_ok: every ready hub replica's /healthz says its push to the core
# is ok with no failure and no refusal (CREDGATE-CUTOVER.md A2 step 4's check) —
# waited for up to 3 minutes.
credgate_push_ok() {
  local i ips ip h bad
  for i in $(seq 1 36); do
    bad=""
    ips=$(k -n fleet-hub get pods -l app=ccquota-hub -o jsonpath='{range .items[?(@.status.containerStatuses[0].ready==true)]}{.status.podIP}{" "}{end}')
    [ -n "$ips" ] || bad="no ready hub replica"
    for ip in $ips; do
      h=$(curl -fsS --max-time 5 -H "Host: $HUB_HOST" "http://$ip:8787/healthz" 2>/dev/null | tr -d ' \n') || h=""
      case $h in *'"credgate_push":"ok"'*) ;; *) bad="$bad $ip(push)" ;; esac
      case $h in *'"credgate_push_failures":"0"'*) ;; *) bad="$bad $ip(failures)" ;; esac
      case $h in *'"credgate_push_refused":"0"'*) ;; *) bad="$bad $ip(refused)" ;; esac
    done
    [ -z "$bad" ] && { say "credgate: every hub replica's push to the core is ok"; return 0; }
    sleep 5
  done
  say "credgate: the hub's push to the core is not ok:$bad"
  return 1
}

# credgate_svc_ok: every service in use is answered by the core the way it will
# be after the proxy moves (CREDGATE-CUTOVER.md A2 step 4's service check; the
# cloud switch fell back on three service gaps no check had asked): in a hub
# pod, `ccquota credgate svc-check` mints a check standing pass for each service
# that mints them, has the core resolve it to a Codex access and revokes it;
# verifies every live standing pass on the core; lists the pool's Codex for a
# lender. Nothing secret is printed.
credgate_svc_ok() {
  local out rc=0 none=''
  # a hub with no service traffic says so in deploy.env; otherwise a check
  # that asked no service FAILs (it would pass the switch unasked)
  [ "${CREDGATE_SVC_ALLOW_NONE:-0}" = 1 ] && none=--allow-none
  out=$(k -n fleet-hub exec deploy/ccquota-hub -c ccquota -- ccquota credgate svc-check $none 2>&1) || rc=$?
  printf '%s\n' "$out" | while IFS= read -r l; do say "  $l"; done
  [ "$rc" = 0 ] && { say "credgate: every service in use is answered by the core"; return 0; }
  say "credgate: a service in use is not answered by the core (svc-check, above)"
  return 1
}

# EDGE_TRUSTED_IPS: traefik keeps those sources' X-Forwarded-* (the line is
# rendered as a placeholder and dropped when unset).
edge_trust() {
  local e=cat p=cat
  if [ -n "$EDGE_TRUSTED_IPS" ]; then
    e="sed -e s#__EDGE_TRUSTED_IPS__#$(echo $EDGE_TRUSTED_IPS | tr ' ' ',')#g"
  else
    e="grep -v __EDGE_TRUSTED_IPS__"
  fi
  if [ -n "$PROXY_PROTOCOL_IPS" ]; then
    p="sed -e s#__PROXY_PROTOCOL_IPS__#$(echo $PROXY_PROTOCOL_IPS | tr ' ' ',')#g"
  else
    p="grep -v __PROXY_PROTOCOL_IPS__"
  fi
  $e | $p
}

# The cluster credential proxy on every name the hub answers — its three
# provider roads only (/v1/proxy/{anthropic,codex,deepseek}/; the hub's own
# Ingress sends the rest of the path to the hub, the proxy's /healthz stays
# in-cluster), behind deploy/k8s/credproxy/entry's two limits: per source
# address, then per session pass (that file says why the address is the TCP
# peer). Every request still needs a pass the proxy resolves.
credproxy_ingress() {
  local h p mw=fleet-hub-redirect-https@kubernetescrd
  [ "$WORKERS" = 0 ] && return 0
  printf -- '---\n'
  k kustomize "$REPO_DIR/deploy/k8s/credproxy/entry"
  mw="$mw,fleet-workers-fleet-credproxy-entry-addr@kubernetescrd,fleet-workers-fleet-credproxy-entry-pass@kubernetescrd"
  printf -- '---\napiVersion: networking.k8s.io/v1\nkind: Ingress\nmetadata:\n'
  printf '  name: fleet-credproxy\n  namespace: fleet-workers\n  annotations:\n'
  printf '    traefik.ingress.kubernetes.io/router.middlewares: %s\n' "$mw"
  printf 'spec:\n  ingressClassName: traefik\n  tls:\n    - hosts:\n'
  for h in $HUB_HOST $EXTRA_HOSTS; do printf '        - %s\n' "$h"; done
  printf '  rules:\n'
  for h in $HUB_HOST $EXTRA_HOSTS; do
    printf '    - host: %s\n      http:\n        paths:\n' "$h"
    for p in anthropic codex deepseek; do
      printf '          - path: /v1/proxy/%s/\n            pathType: Prefix\n' "$p"
      printf '            backend:\n              service:\n                name: fleet-credproxy\n                port:\n                  number: 80\n'
    done
  done
}

# EXTRA_HOSTS: one more Ingress to the same hub, its own certificate.
extra_ingress() {
  local h
  [ -n "$EXTRA_HOSTS" ] || return 0
  printf -- '---\napiVersion: networking.k8s.io/v1\nkind: Ingress\nmetadata:\n'
  printf '  name: ccquota-hub-extra\n  namespace: fleet-hub\n  annotations:\n'
  printf '    cert-manager.io/cluster-issuer: letsencrypt\n'
  printf '    traefik.ingress.kubernetes.io/router.middlewares: fleet-hub-redirect-https@kubernetescrd\n'
  printf 'spec:\n  ingressClassName: traefik\n  tls:\n    - secretName: extra-tls\n      hosts:\n'
  for h in $EXTRA_HOSTS; do printf '        - %s\n' "$h"; done
  printf '  rules:\n'
  for h in $EXTRA_HOSTS; do
    printf '    - host: %s\n      http:\n        paths:\n          - path: /\n            pathType: Prefix\n' "$h"
    printf '            backend:\n              service:\n                name: ccquota-hub\n                port:\n                  number: 80\n'
  done
}

# ORIGIN_HOSTS: the hub on names a CDN never fronts (above), their own
# certificate. HTTP-01 reaches the box on them directly (an A record on the EIP).
origin_ingress() {
  local h
  [ -n "$ORIGIN_HOSTS" ] || return 0
  printf -- '---\napiVersion: networking.k8s.io/v1\nkind: Ingress\nmetadata:\n'
  printf '  name: ccquota-hub-origin\n  namespace: fleet-hub\n  annotations:\n'
  printf '    cert-manager.io/cluster-issuer: letsencrypt\n'
  printf '    traefik.ingress.kubernetes.io/router.middlewares: fleet-hub-redirect-https@kubernetescrd\n'
  printf 'spec:\n  ingressClassName: traefik\n  tls:\n    - secretName: origin-tls\n      hosts:\n'
  for h in $ORIGIN_HOSTS; do printf '        - %s\n' "$h"; done
  printf '  rules:\n'
  for h in $ORIGIN_HOSTS; do
    printf '    - host: %s\n      http:\n        paths:\n          - path: /\n            pathType: Prefix\n' "$h"
    printf '            backend:\n              service:\n                name: ccquota-hub\n                port:\n                  number: 80\n'
  done
}

# GA_CERT_HOSTS: the mainland L7 accelerator's certificate (its own, so adding
# it re-issues nothing live) and the job that keeps Alibaba Cloud's copy current.
ga_cert_sync() {
  local h
  [ -n "$GA_CERT_HOSTS" ] || return 0
  printf -- '---\napiVersion: cert-manager.io/v1\nkind: Certificate\nmetadata:\n'
  printf '  name: ga-tls\n  namespace: fleet-hub\nspec:\n  secretName: ga-tls\n'
  printf '  issuerRef: {kind: ClusterIssuer, name: letsencrypt}\n  dnsNames:\n'
  for h in $GA_CERT_HOSTS; do printf '    - %s\n' "$h"; done
  printf -- '---\n'
  k -n fleet-hub create configmap ga-cert-sync \
    --from-file=ga-cert-sync.py="$REPO_DIR/deploy/aws/ga-cert-sync/ga-cert-sync.py" \
    --dry-run=client -o yaml
  cat <<YAML
---
apiVersion: batch/v1
kind: CronJob
metadata: {name: ga-cert-sync, namespace: fleet-hub}
spec:
  schedule: "17 */6 * * *"
  concurrencyPolicy: Forbid
  successfulJobsHistoryLimit: 2
  failedJobsHistoryLimit: 3
  jobTemplate:
    spec:
      backoffLimit: 2
      activeDeadlineSeconds: 300
      template:
        spec:
          restartPolicy: Never
          automountServiceAccountToken: false
          securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534}
          containers:
            - name: sync
              image: public.ecr.aws/docker/library/python:3.12-alpine
              command: [python3, -I, /app/ga-cert-sync.py]
              env:
                - {name: CERT_DIR, value: /tls}
                - {name: GA_LISTENER_ID, value: "$GA_LISTENER_ID"}
                - name: ALIYUN_AK_ID
                  valueFrom: {secretKeyRef: {name: aliyun-ga-certsync, key: id}}
                - name: ALIYUN_AK_SECRET
                  valueFrom: {secretKeyRef: {name: aliyun-ga-certsync, key: secret}}
              resources:
                requests: {cpu: 10m, memory: 32Mi}
                limits: {memory: 128Mi}
              securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
              volumeMounts:
                - {name: tls, mountPath: /tls, readOnly: true}
                - {name: app, mountPath: /app, readOnly: true}
          volumes:
            - name: tls
              secret: {secretName: ga-tls}
            - name: app
              configMap: {name: ga-cert-sync}
YAML
}

apply_overlay() {
  local out
  out=$(mktemp)
  render > "$out"
  if grep -q 'ecr.invalid' "$out"; then die "a placeholder image is left in the render"; fi
  # the pull secret before the pods that need it
  /usr/local/sbin/fleet-ecr-pull.sh || say "WARN: the ECR pull secret could not be refreshed (instance role?)"
  say "apply: deploy/k8s/overlays/$(render_overlay) → $HUB_IMAGE"
  if [ "$CREDGATE_REMOTE" = 1 ]; then
    # the hub first, the proxy only once the hub's push to the core reads ok:
    # a proxy on the core before the hub has pushed would answer with nothing
    # to resolve against (CREDGATE-CUTOVER.md A2 step 4 → 5)
    k apply -f "$out" -l 'app!=ccquota-credproxy'
    k -n fleet-hub rollout status deploy/ccquota-hub --timeout=10m
    if ! credgate_push_ok; then
      # the switch / the window: stop before the proxy (the R1 decision). An
      # ordinary release with the hub already on the core goes on: refusing
      # would roll the hub back (put_back) and keep the release that fixes a
      # refused document or a broken push from ever going out
      [ "${CREDGATE_HARD:-1}" = 1 ] && { rm -f "$out"; die "the hub is on the core but its push is not ok — the proxy was NOT moved (CREDGATE-CUTOVER.md R1)"; }
      say "WARN: credgate: the hub's push to the core is not ok — released anyway (the hub was already on the core); the hub raises credgate_push_failing / _refused"
    fi
    if ! credgate_svc_ok; then
      # the same R1 decision: a service the core does not answer (no pass,
      # no resolve, a standing pass it no longer holds) stops the switch here
      [ "${CREDGATE_HARD:-1}" = 1 ] && { rm -f "$out"; die "the hub is on the core but a service in use is not answered by it — the proxy was NOT moved (CREDGATE-CUTOVER.md R1)"; }
      say "WARN: credgate: a service in use is not answered by the core — released anyway (the hub was already on the core)"
    fi
    if [ "${CREDGATE_PROXY_HOLD:-0}" = 1 ]; then
      # the window's step 4: its checks (fingerprint, read back) before the proxy moves
      rm -f "$out"; say "credgate: CREDGATE_PROXY_HOLD=1 — the proxy was not applied"; return 0
    fi
    k apply -f "$out" -l app=ccquota-credproxy
    rm -f "$out"
    [ "$WORKERS" = 1 ] && k -n fleet-workers rollout status deploy/fleet-credproxy --timeout=5m
    credgate_switched mark
    return 0
  fi
  k apply -f "$out"
  rm -f "$out"
  k -n fleet-hub rollout status deploy/ccquota-hub --timeout=10m
  credgate_switched clear
}
# credgate_switched mark|clear: the marker that makes later releases soft. mark only
# after a hard pass completed (push ok, proxy on the core); a soft pass leaves it.
credgate_switched() {
  case $1 in
    mark)
      [ "${CREDGATE_HARD:-1}" = 1 ] || return 0
      k -n fleet-hub create configmap "$CREDGATE_SWITCHED" --from-literal=image="$HUB_IMAGE" \
        --from-literal=at="$(date -u +%FT%TZ)" --dry-run=client -o yaml | k apply -f - >/dev/null
      say "credgate: the switch is done — later releases warn instead of refusing ($CREDGATE_SWITCHED)" ;;
    clear)
      k -n fleet-hub get configmap "$CREDGATE_SWITCHED" >/dev/null 2>&1 || return 0
      k -n fleet-hub delete configmap "$CREDGATE_SWITCHED" --ignore-not-found >/dev/null
      say "credgate: CREDGATE_REMOTE=0 — $CREDGATE_SWITCHED removed (the next switch is hard again)" ;;
  esac
}

# ── 6. the provisioner's template (README «User pods») ─────────────────────
kv_json() { # "cpu=500m,memory=3Gi" -> {"cpu": "500m", "memory": "3Gi"}
  python3 -c 'import json,sys; print(json.dumps(dict(p.split("=",1) for p in sys.argv[1].split(",") if p)))' "$1"
}

apply_template() {
  [ "$WORKERS" = 0 ] && { say "workers: off (no MANAGED_NODE_IMAGE) — the hub alone"; return 0; }
  local hub_ip cp_ip tmp
  hub_ip=$(k -n fleet-hub get svc ccquota-hub -o jsonpath='{.spec.clusterIP}')
  cp_ip=$(k -n fleet-workers get svc fleet-credproxy -o jsonpath='{.spec.clusterIP}')
  tmp=$(mktemp -d)
  # the account key's public half, from the hub itself (its Service, from the node)
  # under its own name: a hub serving previews answers 421 to an unknown Host
  curl -fsS -H "Host: $HUB_HOST" "http://$hub_ip/v1/fleet/account-key" > "$tmp/account.pub" \
    || die "the hub did not hand out its account key (is ccquota-account-key mounted?)"
  # k3s' defaults: pods 10.42.0.0/16, services 10.43.0.0/16, DNS 10.43.0.10;  # oss-ok: k3s documented default ranges
  # EC2's metadata address. The guard lets the two in-cluster roads through.
  python3 - "$tmp/template.json" <<EOF
import json, sys
json.dump({"cluster": "$CLUSTER_NAME", "namespace": "fleet-workers",
  "user_pod": {"image": "$MANAGED_NODE_IMAGE", "hub": "https://$HUB_HOST",
    "storage_class": "$STORAGE_CLASS",
    "cred_central": "http://fleet-credproxy.fleet-workers.svc.cluster.local",
    "hub_internal": "http://ccquota-hub.fleet-hub.svc.cluster.local",
    "egress": {"dns": "10.43.0.10", "metadata": "169.254.169.254/32",  # oss-ok: k3s default
               "pod_cidr": "10.42.0.0/16", "service_cidr": "10.43.0.0/16",  # oss-ok: k3s default
               "allow": ["$cp_ip:80", "$hub_ip:80"]},
    "pull_secrets": ["ecr-pull"],
    "requests": $(kv_json "$USER_POD_REQUESTS"),
    "limits": "$USER_POD_LIMITS"$([ "$USER_POD_RUNTIME" = sidecar ] && printf ', "runtime_owner": "sidecar"')}}, open(sys.argv[1], "w"), indent=1)
EOF
  k -n fleet-workers create configmap fleet-provisioner --from-file="$tmp/template.json" \
    --from-file="$tmp/account.pub" --dry-run=client -o yaml | k apply -f - >/dev/null
  rm -rf "$tmp"
  k -n fleet-workers rollout restart deploy/fleet-provisioner >/dev/null
  k -n fleet-workers rollout status deploy/fleet-provisioner --timeout=5m
}

# ── 7. fleet-ops onto the same image (claude-fleet#5810) ───────────────────
# fleet-ops runs the managed-node image's own ccquota (render.py --ops), so it
# is as new as the image its Deployment names — and nothing moved that: the
# train's "node image · AWS template" step (fleet-hub-aws-deploy.sh node-image →
# `bootstrap.sh apply`) moved only the template, and fleet-ops stayed on the
# image it was first applied with (on 2026-12-03 older than #5797, so no
# cluster_full while 15 pods waited). So every apply re-renders it on
# MANAGED_NODE_IMAGE: an unchanged render is a no-op for kubectl, a new image is
# one Recreate (seconds without the ops link; a create ticket in that gap is
# retried by the hub, #5808). Its Secret stays a person's step (README «People's
# pods»): no Secret ⇒ not set up here, nothing applied. OPS_FOLLOW=0 leaves it.
apply_ops() {
  [ "$WORKERS" = 0 ] && return 0
  [ "${OPS_FOLLOW:-1}" = 0 ] && { say "fleet-ops: OPS_FOLLOW=0 — left on the image it has"; return 0; }
  if ! k -n fleet-workers get secret fleet-ops >/dev/null 2>&1; then
    say "fleet-ops: not set up (no Secret fleet-workers/fleet-ops — deploy/aws/README.md «People's pods»)"
    return 0
  fi
  local out
  out=$(mktemp)
  python3 "$REPO_DIR/extras/managed-node/render.py" --ops "$CLUSTER_NAME" --image "$MANAGED_NODE_IMAGE" \
    --hub "https://$HUB_HOST" --pull-secret ecr-pull --priority-class fleet-control > "$out" \
    || { rm -f "$out"; die "render.py --ops failed"; }
  say "fleet-ops → $MANAGED_NODE_IMAGE"
  k apply -f "$out" >/dev/null || { rm -f "$out"; die "kubectl apply of fleet-ops failed"; }
  rm -f "$out"
  k -n fleet-workers rollout status deploy/fleet-ops --timeout=5m
}

main() {
  case ${1:-all} in
    render) need_settings; render ;;
    credgate-check) CREDGATE_REMOTE=1; need_settings; credgate_check ;;
    credgate-svc-check) credgate_svc_ok ;;
    apply) need_settings; credgate_hold; credgate_check; credgate_core_image; ensure_secrets; apply_overlay; credgate_entry_prune; apply_template; apply_ops ;;
    host) harden_host ;;
    template) need_settings; credgate_hold; apply_template ;;
    hold) credgate_hold ;;
    all)
      need_settings
      harden_host
      install_k3s
      install_awscli
      install_ecr_refresh
      install_charts
      credgate_hold
      credgate_check
      credgate_core_image
      ensure_secrets
      apply_overlay
      credgate_entry_prune
      apply_template
      apply_ops
      say "done: https://$HUB_HOST (the certificate may take a minute: k -n fleet-hub get certificate)"
      ;;
    *) die "usage: bootstrap.sh [all|apply|host|template|render|credgate-check|credgate-svc-check|hold]" ;;
  esac
}
main "$@"
