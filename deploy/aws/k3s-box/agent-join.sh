#!/usr/bin/env bash
# agent-join.sh — a second (third, …) k3s node for the hub's core cluster: an
# AGENT that runs people's pods beside the one server box (claude-fleet#5793).
# The server keeps the control plane, the hub, the door and every local-path
# volume it already holds; the scheduler places new and waiting pods on
# whichever node has room. deploy/aws/k3s-box/README.md «A second node».
#
#   on the SERVER box (as root):
#     agent-join.sh check         read-only: what a new node needs — the k3s
#                                 version to pin, the server's private address,
#                                 the token parameter, the nodes and their room
#     agent-join.sh token-to-ssm  put the cluster's join token into SSM Parameter
#                                 Store (SecureString, K3S_TOKEN_SSM_PARAM) so a
#                                 new node reads it with its instance role — it is
#                                 never in user data, a commit or a log
#   on the NEW instance (as root; agent-user-data.yaml runs it):
#     agent-join.sh join          host hardening (bootstrap.sh host: pod SNAT,
#                                 networkd, needrestart), the token from SSM into
#                                 a 0600 file, k3s agent at the server's version
#
# Settings: the environment, else $FLEET_AGENT_CONF (/etc/fleet-core/agent.env):
#   K3S_URL               https://<server private IP>:6443           (join: required)
#   INSTALL_K3S_VERSION   the server's version, exactly (check prints it) (join: required)
#   K3S_TOKEN_SSM_PARAM   /fleet-core/k3s-node-token
#   AWS_REGION            us-west-2
#   NODE_LABELS           fleet/pool=user-pods (comma-separated k=v)
#   SECRETS_DIR           /etc/fleet-core/secrets
#   REPO_DIR              this checkout (for bootstrap.sh host)
#
# Nothing here buys an instance, changes one or touches a running pod: the
# instance is the operator's to launch (README «A second node» — its type, its
# security group, its role).
set -euo pipefail

FLEET_AGENT_CONF=${FLEET_AGENT_CONF:-/etc/fleet-core/agent.env}
# shellcheck disable=SC1090
[ -f "$FLEET_AGENT_CONF" ] && { set -a; . "$FLEET_AGENT_CONF"; set +a; }
K3S_TOKEN_SSM_PARAM=${K3S_TOKEN_SSM_PARAM:-/fleet-core/k3s-node-token}
AWS_REGION=${AWS_REGION:-us-west-2}
NODE_LABELS=${NODE_LABELS:-fleet/pool=user-pods}
SECRETS_DIR=${SECRETS_DIR:-/etc/fleet-core/secrets}
REPO_DIR=${REPO_DIR:-$(cd "$(dirname "$0")/../../.." && pwd)}
SERVER_TOKEN=${SERVER_TOKEN:-/var/lib/rancher/k3s/server/node-token}

say() { printf '[agent-join] %s\n' "$*" >&2; }
die() { say "ERROR: $*"; exit 1; }

check() {
  command -v k3s >/dev/null 2>&1 || die "no k3s here: run check on the server box"
  local ver ip
  ver=$(k3s --version | awk 'NR==1{print $3}')
  ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit } }')
  echo "INSTALL_K3S_VERSION=$ver"
  echo "K3S_URL=https://${ip:-<server private IP>}:6443"
  echo "K3S_TOKEN_SSM_PARAM=$K3S_TOKEN_SSM_PARAM"
  if command -v aws >/dev/null 2>&1 && aws --region "$AWS_REGION" ssm describe-parameters \
      --parameter-filters "Key=Name,Values=$K3S_TOKEN_SSM_PARAM" --query 'Parameters[0].Name' --output text 2>/dev/null \
      | grep -qx -- "$K3S_TOKEN_SSM_PARAM"; then
    echo "# the token parameter exists"
  else
    echo "# the token parameter is missing (or this role cannot see it): agent-join.sh token-to-ssm"
  fi
  echo "# nodes:"
  k3s kubectl get nodes -o wide | sed 's/^/#   /'
  local fit="$REPO_DIR/deploy/aws/k3s-box/user-pod-requests.sh"
  [ -x "$fit" ] && "$fit" fit | sed 's/^/# /'
  return 0
}

token_to_ssm() {
  [ -r "$SERVER_TOKEN" ] || die "no $SERVER_TOKEN: run token-to-ssm on the server box, as root"
  command -v aws >/dev/null 2>&1 || die "no aws CLI (bootstrap.sh installs it)"
  # file:// keeps the token off every argv and out of the shell's history
  aws --region "$AWS_REGION" ssm put-parameter --name "$K3S_TOKEN_SSM_PARAM" --type SecureString \
    --overwrite --value "file://$SERVER_TOKEN" >/dev/null
  say "token stored in SSM $K3S_TOKEN_SSM_PARAM (SecureString); a new node's role needs ssm:GetParameter on it"
}

join() {
  [ "$(id -u)" = 0 ] || die "join runs as root"
  [ -n "${K3S_URL:-}" ] || die "K3S_URL is required (agent-join.sh check on the server prints it)"
  [ -n "${INSTALL_K3S_VERSION:-}" ] || die "INSTALL_K3S_VERSION is required: the server's version, exactly (check prints it)"
  case $K3S_URL in https://*:6443) ;; *) die "K3S_URL is https://<server private IP>:6443, not $K3S_URL" ;; esac
  if command -v k3s >/dev/null 2>&1 && systemctl is-active --quiet k3s-agent; then
    say "k3s agent already running ($(k3s --version | head -1)) — nothing to do"
    return 0
  fi
  # the host the same way the server is (pod egress SNAT survives a networkd
  # restart, networkd leaves flannel alone, upgrades restart nothing)
  "$REPO_DIR/deploy/aws/k3s-box/bootstrap.sh" host
  install -d -m 0700 "$SECRETS_DIR"
  local tok="$SECRETS_DIR/k3s-node-token"
  if [ ! -s "$tok" ]; then
    command -v aws >/dev/null 2>&1 || {
      apt-get update -qq && apt-get install -y -qq unzip curl >/dev/null
      local tmp arch; arch=$(uname -m); tmp=$(mktemp -d)
      curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-$arch.zip" -o "$tmp/aws.zip"
      unzip -q "$tmp/aws.zip" -d "$tmp" && "$tmp/aws/install" --update >/dev/null; rm -rf "$tmp"
    }
    ( umask 077
      aws --region "$AWS_REGION" ssm get-parameter --name "$K3S_TOKEN_SSM_PARAM" --with-decryption \
        --query Parameter.Value --output text > "$tok.tmp" ) || { rm -f "$tok.tmp"; die "cannot read $K3S_TOKEN_SSM_PARAM (the instance role needs ssm:GetParameter + kms:Decrypt)"; }
    [ -s "$tok.tmp" ] || { rm -f "$tok.tmp"; die "$K3S_TOKEN_SSM_PARAM is empty"; }
    mv -f "$tok.tmp" "$tok"
  fi
  local labels=() l _l=()
  IFS=, read -r -a _l <<< "$NODE_LABELS"
  for l in ${_l[@]+"${_l[@]}"}; do
    [ -n "$l" ] && labels+=(--node-label "$l")
  done
  say "k3s agent $INSTALL_K3S_VERSION → $K3S_URL (labels: $NODE_LABELS)"
  curl -sfL https://get.k3s.io \
    | INSTALL_K3S_VERSION="$INSTALL_K3S_VERSION" K3S_URL="$K3S_URL" K3S_TOKEN_FILE="$tok" \
      sh -s - agent ${labels[@]+"${labels[@]}"}
  for _ in $(seq 1 60); do
    if systemctl is-active --quiet k3s-agent; then
      say "k3s agent running — on the server: k3s kubectl get nodes (Ready within a minute), then user-pod-requests.sh fit"
      return 0
    fi
    sleep 5
  done
  die "k3s-agent never became active: journalctl -u k3s-agent (6443/tcp to the server, 8472/udp and 10250/tcp both ways)"
}

case ${1:-} in
  check) check ;;
  token-to-ssm) token_to_ssm ;;
  join) join ;;
  *) echo "usage: agent-join.sh check|token-to-ssm|join" >&2; exit 2 ;;
esac
