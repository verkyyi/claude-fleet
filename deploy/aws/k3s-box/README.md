# deploy/aws/k3s-box — the box installs itself

The why, the cost, the Secrets and the roll-back are in [../README.md](../README.md).
This directory is what runs on the box.

| File | What |
|---|---|
| `user-data.yaml` | EC2 user data (cloud-init): writes `/etc/fleet-core/deploy.env` (no secret in it), clones this repo to `/opt/claude-fleet` at `FLEET_REPO_REF` (a branch or tag), runs `bootstrap.sh`; output in `/var/log/fleet-core-bootstrap.log` |
| `bootstrap.sh` | as root: the host hardening (networkd keeps off the pod network, needrestart lists only — task N9GH, [../README.md «Box maintenance»](../README.md#box-maintenance)) → k3s (`K3S_CHANNEL`, or `INSTALL_K3S_VERSION`) → awscli → the ECR pull secret and its 6-hourly timer → cert-manager (and the EBS CSI driver for `STORAGE_CLASS=gp3`) through k3s' helm controller → the Secrets (`/etc/fleet-core/secrets`, generated once, the Postgres URL from SSM) → `deploy/k8s/overlays/aws-k3s` with its placeholders filled → the provisioner's template. Every step looks before it acts |
| `restore-user-data.yaml` | EC2 user data for a box rebuilt from a snapshot: pins the old k3s node name (README «A lost box») and runs `bootstrap.sh host` |
| `db-blackhole-drill.sh` | as root, at a quiet time: `networkd` restarts systemd-networkd and passes when the hub keeps its DB connections; `blackhole` drops the hub pods' open Postgres sockets and passes when `/readyz` never hangs and every pod serves again within 60 s, no restart (task N9GH) |
| `user-pod-requests.sh` | read-only: the node(s), every person's pod (its request and use), how many fit at the new request, and the ordered commands that move every pod to it without one losing its place («A full node») |
| `agent-join.sh` · `agent-user-data.yaml` | a second k3s node for people's pods: `check` / `token-to-ssm` on the server, `join` on the new instance («A second node») |
| `rollout-drill.sh` | as root, at a quiet time: `rollout restart` of the hub with machines connected; PASS when every link is back and the worst `hub_restart` gap is under 10 s |

```sh
sudo /opt/claude-fleet/deploy/aws/k3s-box/bootstrap.sh          # install / repair / upgrade
sudo /opt/claude-fleet/deploy/aws/k3s-box/bootstrap.sh apply    # the overlay + template only
sudo /opt/claude-fleet/deploy/aws/k3s-box/bootstrap.sh host     # the host hardening only (applies at the next reboot)
sudo /opt/claude-fleet/deploy/aws/k3s-box/bootstrap.sh render   # print the render, change nothing
sudo /opt/claude-fleet/deploy/aws/k3s-box/rollout-drill.sh 3    # three rolling restarts
sudo /opt/claude-fleet/deploy/aws/k3s-box/db-blackhole-drill.sh networkd   # 2026-11-13, on purpose
sudo /opt/claude-fleet/deploy/aws/k3s-box/db-blackhole-drill.sh blackhole
```

A new hub release: push the image, set `HUB_IMAGE` in `/etc/fleet-core/deploy.env`,
`bootstrap.sh apply`. A new overlay: `git -C /opt/claude-fleet pull`, `bootstrap.sh apply`.

## A full node

(claude-fleet#5793) When the node's **requests** are full, a person's pod waits
`Pending` (`0/1 nodes are available: 1 Insufficient cpu`) and never joins. The
hub says so: fleet-ops lists every user pod the scheduler left unplaced, and one
waiting past 5 minutes raises **`cluster_full`** on the cluster (pushed to every
admin; `GET /v1/fleet/fleet_alerts` has the pods, what ran out and since when).
While it is open the hub starts **no new spare pod** and **rolls no pod** (a
Recreate roll gives its slot up and a waiting pod could take it), and a person
whose pod waits is told 「你的机器 … 在排队：集群资源不够了」 instead of
「一两分钟」 or 「连不上」. It clears once nothing has waited 5 minutes.

What to do, in order:

1. Read it: `sudo ./user-pod-requests.sh` — the nodes, each pod's request and
   use, how many fit at the new request, and the commands.
2. If the pods ask more than the template now promises, move them — the plan's
   commands, **in its order**: the template (`bootstrap.sh template` — new
   pods), then the **Pending** pods' Deployments (they hold no place; recreated
   small they wait small), then the **Running** pods shrink **in place**
   (`kubectl patch pod … --subresource resize`, Kubernetes ≥ 1.33: no restart,
   no session touched, the room appears at once). A running pod's Deployment
   catches up at its next roll — `roll-user-pod` carries the template's
   requests, and the hub only rolls an idle pod on a cluster that is not full.
   *No in-place resize (< 1.33):* leave the running pods; roll an idle one by
   hand only while no pod is Pending (a waiting pod may take its slot), or
   scale the waiting Deployments to 0 for the rolls and back to 1 within 30
   minutes (past that the hub retires a pod it cannot see — `fleet.cluster_pod_retire`).
3. Still over: a second node («A second node») — buying one is the operator's
   call. Meanwhile spares can be turned down (`fleet.spare_max.<cluster>`) so
   people's own pods get the room.

## A second node

An agent node beside the server runs people's pods; the server keeps the
control plane, the hub, the door and the volumes it already holds (local-path
volumes stay on their node — a pod whose home is on the server is placed
there). **Costs money: the operator launches the instance.**

1. **Pick the instance.** amd64 (the managed-node image is amd64-only):
   `m7i.large` (2 vCPU / 8 GiB, ≈ $73 a month) holds ~13 pods at 60m / 544Mi;
   `m7i.xlarge` (≈ $147) ~28 (nothing of the core runs there, so no headroom is
   kept on it). Ubuntu 24.04, the server's VPC and **its subnet's
   AZ** (an EBS volume — `STORAGE_CLASS=gp3` — is AZ-bound), a 100 GiB gp3 root
   (people's homes on local-path live there).
2. **Network.** One security group for both, with a rule letting the group
   reach itself: 6443/tcp (agent → API), 8472/udp (flannel VXLAN, both ways),
   10250/tcp (kubelet: logs, exec, metrics, both ways). Nothing new from the
   internet.
3. **The token.** On the server: `sudo ./agent-join.sh token-to-ssm` (SecureString
   `/fleet-core/k3s-node-token`); the new instance's role gets
   `ssm:GetParameter` on it and `kms:Decrypt` (the server's role is a fine
   start; ECR is pulled with the cluster's `ecr-pull` Secret, no node role).
4. **Launch** with [`agent-user-data.yaml`](agent-user-data.yaml), filled from
   `sudo ./agent-join.sh check` on the server (`K3S_URL`, `INSTALL_K3S_VERSION`
   — the server's exactly). It hardens the host as the server's
   (`bootstrap.sh host`: pod SNAT, networkd, needrestart), reads the token into a
   0600 file and installs the k3s agent labelled `fleet/pool=user-pods`.
5. **Read back** on the server: `k3s kubectl get nodes` (Ready),
   `./user-pod-requests.sh fit` (the fit counts both nodes), the waiting pods
   start, `cluster_full` clears within a reading.

Taking it away: a person's home on local-path lives on the agent's own disk —
**terminating the instance deletes it**, and nothing moves a home between
nodes by itself. First copy every home off it onto the server (which must have
room: `fit`), at a quiet time;
only when no PersistentVolume has the node in its node affinity
(`k3s kubectl get pv -o wide`) `k3s kubectl drain <node> --ignore-daemonsets`,
`k3s kubectl delete node <node>`, terminate.
